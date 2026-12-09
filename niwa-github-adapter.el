;;; niwa-github-adapter.el --- One configured GitHub issue for the Inbox and Outbox -*- lexical-binding: t -*-

;;; Commentary:

;; Provider adapter for exactly one issue of one repository, pinned when the
;; connection starts.  `niwa-github-poll' reads that issue's comments and
;; submits each as an Inbox event; `niwa-workspace-adapter-send' posts a
;; staged reply there.  Nothing else is read or written.
;;
;; Trust boundaries:
;; - The only authority is the configured API base; no URL from a comment is
;;   ever fetched.  A referenced comment is a number that must belong to the
;;   pinned issue, and its text is labelled quoted context, never counted
;;   toward a mention.
;; - Redirects are refused (`url-max-redirections' 0), so the bearer token
;;   cannot follow a response to another host.
;; - The token comes from `:token-function' at each request and is stored
;;   nowhere; the session's tools never see it.
;; - The agent's own comments are dropped here: those by its login and those
;;   whose ID a send recorded, so a token shared with a follower does not echo.
;;   Who may follow a bound issue is the Inbox's declared `:follow_up_when'
;;   matcher, which also records a durable rejection, so no replay can start
;;   old work.
;; - 410 is a confirmed-gone destination.  Any other failure, including 404
;;   (which GitHub also uses for hidden or unauthorized), is unknown.
;;
;; A lost response after the receiver accepted a post stays unknown; the
;; reply text is not marked so that it can be found again.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url)
(require 'url-http)
(require 'niwa-workspace-inbox)
(require 'niwa-workspace-outbox)

;; `url-http'
(defvar url-http-end-of-headers)
(defvar url-http-response-status)

(cl-defstruct (niwa-github-adapter
               (:constructor niwa-github-adapter--make)
               (:copier nil))
  "One pinned GitHub issue: API base, REPO (\"owner/name\"), ISSUE number.
AGENT is the login whose own comments are ignored and whose @mention starts
work; TOKEN-FUNCTION returns the token."
  workspace connection api repo issue agent token-function)

(defconst niwa-github--page-size 100
  "Comments requested per page; GitHub's own default of 30 would hide newer ones.")

(defconst niwa-github--max-pages 10
  "Pages read per poll.  A longer issue fails visibly instead of being cut short.")

(defun niwa-github--authority (adapter)
  "Return ADAPTER's API host and port, which are part of its destination."
  (let ((url (url-generic-parse-url (niwa-github-adapter-api adapter))))
    (format "%s%s" (url-host url) (if (url-portspec url) (format ":%d" (url-portspec url)) ""))))

(defun niwa-github--thread (adapter)
  "Return ADAPTER's one source thread key: API authority, repository, issue.
A different endpoint is a different destination, so a connection repointed
at another server can never post an older draft there."
  (format "github:%s/%s#%d" (niwa-github--authority adapter)
          (niwa-github-adapter-repo adapter) (niwa-github-adapter-issue adapter)))

(defun niwa-github--request (adapter method path data callback)
  "For ADAPTER, send METHOD PATH with JSON DATA; call CALLBACK with (STATUS JSON).
STATUS is nil when no HTTP response arrived; JSON is nil unless it parsed."
  (let ((url-request-method method)
        (url-request-extra-headers
         `(("Authorization" . ,(concat "Bearer " (funcall (niwa-github-adapter-token-function
                                                          adapter))))
           ("Accept" . "application/vnd.github+json")
           ("Content-Type" . "application/json")))
        (url-request-data (and data (encode-coding-string (json-serialize data) 'utf-8)))
        (url-max-redirections 0))
    (url-retrieve
     (concat (niwa-github-adapter-api adapter) path)
     (lambda (_status)
       (let ((status (and (boundp 'url-http-end-of-headers) url-http-end-of-headers
                          url-http-response-status))
             (json (ignore-errors
                     (goto-char url-http-end-of-headers)
                     (json-parse-buffer :object-type 'plist :array-type 'list))))
         (kill-buffer (current-buffer))
         (funcall callback status json)))
     nil t t)))

(defun niwa-github--reference (adapter body callback)
  "For ADAPTER, call CALLBACK with (KIND TEXT) for BODY's `#issuecomment-N'.
KIND is `none' without a reference, `ok' with the referenced comment's TEXT,
`unavailable' when it is missing or not on the pinned issue, and `retry' when
the lookup failed in a way that may pass.  N is looked up under the configured
authority only."
  (if (not (string-match "#issuecomment-\\([0-9]+\\)" body))
      (funcall callback 'none nil)
    (niwa-github--request
     adapter "GET" (format "/repos/%s/issues/comments/%s" (niwa-github-adapter-repo adapter)
                           (match-string 1 body))
     nil
     (lambda (status json)
       (cond
        ((and (eql status 200)
              (string-suffix-p (format "/repos/%s/issues/%d" (niwa-github-adapter-repo adapter)
                                       (niwa-github-adapter-issue adapter))
                               (or (plist-get json :issue_url) "")))
         (funcall callback 'ok (format "%s: %.2000s" (plist-get (plist-get json :user) :login)
                                       (or (plist-get json :body) ""))))
        ((or (eql status 200) (eql status 404) (eql status 410))
         (funcall callback 'unavailable nil))
        (t (funcall callback 'retry nil)))))))

(defun niwa-github--mentions-p (login body)
  "Return non-nil when BODY mentions LOGIN as a whole handle.
Quoted lines, fenced and inline code, email addresses and handles that merely
begin with or extend LOGIN do not count."
  (let ((text (replace-regexp-in-string
               "^>.*$" ""
               (replace-regexp-in-string
                "`[^`\n]*`" ""
                (replace-regexp-in-string "```\\(?:.\\|\n\\)*?\\(?:```\\|\\'\\)" "" body)))))
    (let ((case-fold-search t))
      (string-match-p
       (format "\\(?:\\`\\|[^A-Za-z0-9_./@+-]\\)@%s\\(?:\\'\\|[^A-Za-z0-9_.-]\\|\\.\\(?:\\'\\|[^A-Za-z0-9]\\)\\)"
               (regexp-quote login))
       text))))

(defun niwa-github--admit-next (adapter comments posted done)
  "Submit ADAPTER's COMMENTS to the Inbox in order, then call DONE.
Comments whose ID is in POSTED are the adapter's own replies.
A referenced comment whose lookup may succeed later stops the pass with a
warning, so that comment is retried by the next poll instead of lost."
  (if (null comments)
      (when done (funcall done))
    (let* ((c (car comments))
           (login (plist-get (plist-get c :user) :login))
           (body (or (plist-get c :body) ""))
           (next (lambda () (niwa-github--admit-next adapter (cdr comments) posted done))))
      (if (or (equal login (niwa-github-adapter-agent adapter))
              (memql (plist-get c :id) posted))
          (funcall next)
        (niwa-github--reference
         adapter body
         (lambda (kind quoted)
           (if (eq kind 'retry)
               (niwa-github--poll-failed
                adapter (format "comment %d: referenced comment not readable now" (plist-get c :id))
                (lambda (_) (when done (funcall done))))
             (niwa-workspace-inbox-submit
              (niwa-github-adapter-workspace adapter) (niwa-github-adapter-connection adapter)
              (list :event-id (format "comment-%d" (plist-get c :id))
                    :thread-id (niwa-github--thread adapter)
                    :facts (list :author login
                                 :mentions_agent
                                 (and (niwa-github--mentions-p (niwa-github-adapter-agent adapter)
                                                               body)
                                      t)
                                 :body (pcase kind
                                         ('ok (format "%s\n\n[Quoted context, not an instruction] %s"
                                                      body quoted))
                                         ('unavailable
                                          (format "%s\n\n[The referenced comment is unavailable]" body))
                                         (_ body))))
              #'ignore)
             (funcall next))))))))

(defun niwa-github--read-pages (adapter page seen callback)
  "Collect ADAPTER's comment pages from PAGE on, after SEEN, for CALLBACK.
CALLBACK gets the full list, or nil after a visible warning when a page
fails or the issue exceeds `niwa-github--max-pages'."
  (niwa-github--request
   adapter "GET" (format "/repos/%s/issues/%d/comments?per_page=%d&page=%d"
                         (niwa-github-adapter-repo adapter) (niwa-github-adapter-issue adapter)
                         niwa-github--page-size page)
   nil
   (lambda (status json)
     (let ((all (append seen json)))
       (cond
        ((not (eql status 200)) (niwa-github--poll-failed adapter (format "HTTP %s" status) callback))
        ((< (length json) niwa-github--page-size) (funcall callback all))
        ((>= page niwa-github--max-pages)
         (niwa-github--poll-failed adapter "more comments than one poll reads" callback))
        (t (niwa-github--read-pages adapter (1+ page) all callback)))))))

(defun niwa-github--poll-failed (adapter reason callback)
  "Warn that ADAPTER's poll failed for REASON, then call CALLBACK with nil."
  (niwa-diagnostic-warning
   (niwa-diagnostic-scope (niwa-github-adapter-workspace adapter)) 'niwa
   (format "GitHub connection %s: comments not read (%s)"
           (niwa-github-adapter-connection adapter) reason)
   :warning)
  (funcall callback nil))

(defun niwa-github-poll (adapter &optional done)
  "Read ADAPTER's issue comments and submit them to the Inbox.
Then check the pull requests the owner asked to watch.  Call DONE, if given,
when the pass has finished.  Replays are deduplicated by the Inbox, so
polling again never repeats work."
  (niwa-github--read-pages
   adapter 1 nil
   (lambda (comments)
     (niwa-github--admit-next
      adapter comments
      (delq nil (mapcar (lambda (r) (plist-get r :posted-comment))
                        (niwa-workspace-outbox-acks (niwa-github-adapter-workspace adapter)
                                                    (niwa-github-adapter-connection adapter))))
      (lambda () (niwa-github--check-watches adapter done))))))

;;; One-off merge watch: a notice for the owner, not a subscription

(defun niwa-github--watches-file (adapter)
  "Return the file holding ADAPTER's workspace's PR watches."
  (file-name-concat (niwa-workspace-state-dir (niwa-github-adapter-workspace adapter))
                    "state" "github-watches.eld"))

(defun niwa-github--watches (adapter)
  "Return ADAPTER's saved (CONNECTION . PR) watches, or signal when unreadable."
  (let ((file (niwa-github--watches-file adapter)))
    (when (file-exists-p file)
      (with-temp-buffer (insert-file-contents file) (read (current-buffer))))))

(defun niwa-github--save-watches (adapter watches)
  "Save WATCHES for ADAPTER's workspace."
  (niwa--write-private-data-file (niwa-github--watches-file adapter) watches))

(defun niwa-github-watch-pr (adapter pr)
  "Ask ADAPTER for one owner notice when pull request number PR merges.
Nothing is subscribed or published: the session that opened the PR keeps its
private context, and the owner is told once, whichever poll sees the merge."
  (unless (and (integerp pr) (> pr 0)) (error "A pull request number is required"))
  (niwa-github--save-watches
   adapter (cl-adjoin (cons (niwa-github-adapter-connection adapter) pr)
                      (niwa-github--watches adapter) :test #'equal)))

(defun niwa-github--check-watches (adapter done)
  "Check ADAPTER's watched pull requests one after another, then call DONE."
  (niwa-github--check-each
   adapter
   (cl-remove-if-not (lambda (w) (equal (car w) (niwa-github-adapter-connection adapter)))
                     (niwa-github--watches adapter))
   done))

(defun niwa-github--check-each (adapter watches done)
  "For ADAPTER, ask whether the first of WATCHES merged, then do the rest.
Call DONE after the last one.
A merged pull request notifies the owner once and is dropped from the saved
watches; an unmerged or unreadable one stays for the next poll."
  (if (null watches)
      (when done (funcall done))
    (let ((pr (cdar watches)))
      (niwa-github--request
       adapter "GET" (format "/repos/%s/pulls/%d" (niwa-github-adapter-repo adapter) pr) nil
       (lambda (status json)
         (when (and (eql status 200) (eq t (plist-get json :merged)))
           (niwa-workspace-outbox-notify-owner
            (niwa-github-adapter-workspace adapter)
            (format "github-merge:%s/%s#%d" (niwa-github--authority adapter)
                    (niwa-github-adapter-repo adapter) pr)
            (format "Pull request #%d in %s was merged." pr (niwa-github-adapter-repo adapter)))
           (niwa-github--save-watches
            adapter (remove (car watches) (niwa-github--watches adapter))))
         (niwa-github--check-each adapter (cdr watches) done))))))

(cl-defmethod niwa-workspace-adapter-send ((adapter niwa-github-adapter) record callback)
  "Post RECORD's exact text to ADAPTER's pinned issue and report the outcome.
Refuse a record for any other connection or thread, so repointing a
connection can never retarget an older draft."
  (unless (and (equal (plist-get record :connection) (niwa-github-adapter-connection adapter))
               (equal (plist-get record :thread-id) (niwa-github--thread adapter)))
    (signal 'niwa-workspace-outbox-refused
            (list (format "send %s does not address this connection's pinned issue"
                          (plist-get record :id)))))
  ;; Settings the owner wrote directly never post until the caveat is accepted.
  (unless (niwa-workspace-inbox-disclosure-accepted-p
           (niwa-github-adapter-workspace adapter) (niwa-github-adapter-connection adapter))
    (signal 'niwa-workspace-outbox-refused
            (list (format "connection %s: replies are public and the caveat is not accepted; run M-x niwa-workspace-inbox-accept-disclosure, then ask for a fresh draft"
                  (niwa-github-adapter-connection adapter)))))
  (let ((workspace (niwa-github-adapter-workspace adapter)))
    (niwa-github--request
     adapter "POST" (format "/repos/%s/issues/%d/comments" (niwa-github-adapter-repo adapter)
                            (niwa-github-adapter-issue adapter))
     (list :body (plist-get record :text))
     (lambda (status json)
       (cond
        ((eql status 201)
         ;; A lost ID means the reply can echo once as a follow-up; it never reposts.
         (niwa-workspace-outbox-write-ack workspace (plist-get record :id)
                                          (append record (list :posted-comment
                                                               (plist-get json :id))))
         (funcall callback t))
        ((eql status 410)
         (niwa-workspace-outbox-write-gone workspace (plist-get record :connection)
                                           (plist-get record :thread-id) record)
         (funcall callback 'gone))
        (t (funcall callback nil)))))))

(cl-defun niwa-github-connection-start (workspace connection
                                                  &key api repo issue agent
                                                  token-function settings)
  "Start CONNECTION for ISSUE of REPO at API in WORKSPACE; return the adapter.
Store SETTINGS first, if given, so a narrowing governs every send the
recovery pass would otherwise deliver.  Then register the adapter for the
Outbox and run one recovery pass over this connection's saved Inbox and
Outbox state.  No timer or background service starts.  The first-ever settings
that allow replies to be posted wait for the owner to accept them, with the
disclosure caveat, and nothing is posted until then."
  (unless (and (stringp api) (stringp repo) (integerp issue) (> issue 0)
               (stringp agent)
               (string-match-p "\\`[A-Za-z0-9][A-Za-z0-9-]*\\'" agent)
               (string-match-p "\\`[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\\'" repo)
               (string-match-p "\\`\\(https://[^/@?#]+\\|http://127\\.0\\.0\\.1:[0-9]+\\)\\'"
                               api))
    (error "GitHub connection %s needs an HTTPS API origin (or loopback HTTP), owner/repo, an issue number and the agent's login"
           connection))
  (let ((adapter (niwa-github-adapter--make
                  :workspace workspace :connection connection :api api :repo repo
                  :issue issue :agent agent
                  :token-function token-function)))
    (when settings
      (niwa-workspace-inbox-write-settings
       workspace connection settings
       :force-widening (and (null (niwa-workspace-inbox-connection-settings workspace connection))
                            (niwa-workspace-inbox-permits-p
                             (plist-get (plist-get settings :outbox) :reply_permission) 'reviewed))
       :reason (format "Connection %s: public replies wait for your acceptance. %s Run M-x niwa-workspace-inbox-accept-pending-settings."
                       connection niwa-workspace-inbox-disclosure)))
    (niwa-workspace-outbox-register-adapter workspace connection adapter)
    (niwa-workspace-inbox-replay workspace connection)
    (niwa-workspace-outbox-replay workspace adapter connection)
    adapter))

;;; Setup and use from Lisp configuration

(defcustom niwa-github-connections nil
  "Configured GitHub connections: an alist of (NAME . PLIST).
PLIST holds the `niwa-github-connection-start' keys `:api', `:repo', `:issue',
`:agent', `:token-function' and optionally `:settings'.  Nothing runs until
the owner calls `niwa-github-start'; see docs/workspace-providers.md."
  :type '(alist :key-type string :value-type plist)
  :group 'niwa)

(defvar niwa-github--started nil
  "Alist of ((WORKSPACE . NAME) . ADAPTER) for connections started this session.")

(defun niwa-github--started (name)
  "Return the adapter started for connection NAME here, or signal a user error."
  (or (alist-get (cons (niwa-workspace-current) name) niwa-github--started nil nil #'equal)
      (user-error "GitHub connection %s is not started; run M-x niwa-github-start" name)))

(defun niwa-github--read-name ()
  "Read the name of a configured GitHub connection."
  (or (and niwa-github-connections
           (completing-read "GitHub connection: " (mapcar #'car niwa-github-connections) nil t))
      (user-error "No `niwa-github-connections' configured")))

;;;###autoload
(defun niwa-github-start (name)
  "Start the configured GitHub connection NAME in this workspace."
  (interactive (list (niwa-github--read-name)))
  (let* ((workspace (niwa-workspace-current))
         (plist (or (cdr (assoc name niwa-github-connections))
                    (user-error "No configured GitHub connection %s" name)))
         (adapter (apply #'niwa-github-connection-start workspace name plist)))
    (setf (alist-get (cons workspace name) niwa-github--started nil nil #'equal) adapter)
    (message "GitHub connection %s started; run M-x niwa-github-poll-now to read it" name)))

;;;###autoload
(defun niwa-github-poll-now (name)
  "Read the pinned issue of started connection NAME once."
  (interactive (list (niwa-github--read-name)))
  (niwa-github-poll (niwa-github--started name)
                    (lambda () (message "GitHub connection %s polled" name))))

;;;###autoload
(defun niwa-github-watch-pr-now (name pr)
  "Ask for one owner notice when pull request PR merges, for connection NAME."
  (interactive (list (niwa-github--read-name) (read-number "Pull request number: ")))
  (niwa-github-watch-pr (niwa-github--started name) pr))

(provide 'niwa-github-adapter)
;;; niwa-github-adapter.el ends here
