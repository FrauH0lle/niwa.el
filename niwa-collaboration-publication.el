;;; niwa-collaboration-publication.el --- Browser review of draft pull requests -*- lexical-binding: t; -*-

;;; Commentary:

;; A workspace lobby's owner links can read each staged draft pull request
;; exactly as Emacs shows it (`niwa-publication-view': destination, commits,
;; full diff, test report, title, body and the hash to approve).  Only an
;; owner whose access derives from live host authority may approve or reject:
;; the check runs on every frame, so revoking the host owner or invitation
;; takes effect at once, and a direct workspace owner link never decides.
;; The lobby dispatches "publication-list", "publication-view",
;; "publication-approve" and "publication-reject" to
;; `niwa-collaboration-publication-handle'.  Approving publishes at once,
;; which rechecks the approver; the browser never skips the exact hash.
;;
;; The same frames carry a second kind of record: an Outbox reply draft
;; (`:kind "reply"', never a pull request).  Its review shows the exact text,
;; destination and the public-posting warning; approving posts that text once
;; through the Outbox's own approval and delivery checks, rejecting revokes it.
;; An id selects its own store, so a reply decision never reaches a pull request
;; or the reverse.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'niwa-collaboration)
(require 'niwa-workspace)
(require 'niwa-workspace-inbox)
(require 'niwa-workspace-outbox)
(require 'niwa-publication-review)

;; `niwa-collaboration-owner'
(declare-function niwa-collaboration--owner "niwa-collaboration-owner" (room peer))
(autoload 'niwa-collaboration--owner "niwa-collaboration-owner")

;; `niwa-collaboration-guest'
(declare-function niwa-collaboration--request-id-p "niwa-collaboration-guest" (value))
(autoload 'niwa-collaboration--request-id-p "niwa-collaboration-guest")

;; `niwa-collaboration-invitation'
(declare-function niwa-collaboration-invitation-derived-owner-p
                  "niwa-collaboration-invitation" (lobby guest))
(defvar niwa-collaboration-lobby--lobbies)

(defconst niwa-collaboration-publication--listed 50
  "Most publications one list frame carries.")

(defun niwa-collaboration-publication--flag (value)
  "Return VALUE as a JSON boolean."
  (if value t :json-false))

(defun niwa-collaboration-publication--decider (lobby peer)
  "Return PEER's guest in LOBBY if its owner access derives from host authority.
Fail closed while the invitation module is unavailable."
  (when-let* ((guest (niwa-collaboration--owner lobby peer))
              ((or (fboundp 'niwa-collaboration-invitation-derived-owner-p)
                   (require 'niwa-collaboration-invitation nil t)))
              ((niwa-collaboration-invitation-derived-owner-p lobby guest)))
    guest))

(defconst niwa-collaboration-publication--reply-statuses
  '(draft-only sending sent unknown refused gone)
  "Outbox send statuses an owner can still act on or needs to see.")

(defun niwa-collaboration-publication--reply-item (send)
  "Return the list item for Outbox reply SEND."
  (list :id (plist-get send :id) :kind "reply" :status (symbol-name (plist-get send :status))
        :connection (plist-get send :connection) :threadId (plist-get send :thread-id)
        :title (truncate-string-to-width
                (car (split-string (string-trim (plist-get send :text)) "\n")) 80 nil nil "…")
        :open (niwa-collaboration-publication--flag (eq 'draft-only (plist-get send :status)))))

(defun niwa-collaboration-publication--list-frame (workspace)
  "Return WORKSPACE's publication list frame: pull requests, then reply drafts."
  (list :t "publication-list"
        :items (vconcat
                (mapcar (lambda (r)
                          (list :id (plist-get r :id) :kind "pr" :status (symbol-name (plist-get r :status))
                                :repository (plist-get r :repository) :branch (plist-get r :branch)
                                :title (plist-get r :title)
                                :standing (niwa-collaboration-publication--flag
                                           (plist-get (plist-get r :approver) :standing))
                                :open (niwa-collaboration-publication--flag
                                       (memq (plist-get r :status) '(pending approved)))))
                        (take niwa-collaboration-publication--listed (niwa-publication-list workspace)))
                (mapcar #'niwa-collaboration-publication--reply-item
                        (take niwa-collaboration-publication--listed
                              (seq-filter (lambda (send)
                                            (memq (plist-get send :status)
                                                  niwa-collaboration-publication--reply-statuses))
                                          (niwa-workspace-outbox-sends workspace)))))))

(defun niwa-collaboration-publication--reply-view (workspace send)
  "Return the exact review facts of Outbox reply SEND in WORKSPACE."
  (let ((connection (plist-get send :connection)))
    (list :id (plist-get send :id) :kind "reply" :status (symbol-name (plist-get send :status))
          :connection connection :threadId (plist-get send :thread-id) :text (plist-get send :text)
          :reason (and (plist-get send :reason) (format "%s" (plist-get send :reason)))
          :disclosure (concat "Approving posts the text below as a comment on this thread. Everyone who can read "
                              "the thread can see it. Rejecting posts nothing. In reply to event: "
                              (plist-get send :event-ref))
          :hash (niwa-workspace-outbox-review-hash send)
          :canPost (niwa-collaboration-publication--flag (niwa-workspace-outbox-adapter workspace connection))
          :open (niwa-collaboration-publication--flag (eq 'draft-only (plist-get send :status))))))

(defun niwa-collaboration-publication--pr-view (workspace id)
  "Return pull request ID's exact review facts in WORKSPACE with browser key names."
  (let* ((v (niwa-publication-view workspace id)) (receipt (plist-get v :receipt)))
    (list :id (plist-get v :id) :kind "pr" :status (symbol-name (plist-get v :status))
          :connection (plist-get v :connection) :repository (plist-get v :repository)
          :baseBranch (plist-get v :base-branch) :baseSha (plist-get v :base-sha)
          :branch (plist-get v :branch) :headSha (plist-get v :head-sha)
          :treeSha (plist-get v :tree-sha) :expectedRemoteHead (plist-get v :expected-remote-head)
          :commits (vconcat (plist-get v :commits)) :stat (plist-get v :stat)
          :diff (plist-get v :diff) :diffSha (plist-get v :diff-sha) :tests (plist-get v :tests)
          :title (plist-get v :title) :body (plist-get v :body)
          :receipt (and receipt (list :url (plist-get receipt :url) :remoteId (plist-get receipt :remote-id)
                                      :threadId (plist-get receipt :thread-id)))
          :reason (and (plist-get v :reason) (format "%s" (plist-get v :reason)))
          :followUpFailed (niwa-collaboration-publication--flag (plist-get v :announce-error))
          :standing (niwa-collaboration-publication--flag (plist-get v :standing))
          :disclosure (plist-get v :disclosure) :hash (plist-get v :hash)
          :open (niwa-collaboration-publication--flag (plist-get v :open)))))

(defun niwa-collaboration-publication--view (workspace id)
  "Return the exact review facts of reply draft or pull request ID in WORKSPACE."
  (if-let* ((send (niwa-workspace-outbox-find-send workspace id)))
      (niwa-collaboration-publication--reply-view workspace send)
    (niwa-collaboration-publication--pr-view workspace id)))

(defun niwa-collaboration-publication--decide-reply (workspace frame)
  "Apply FRAME's decision to the Outbox reply it names in WORKSPACE."
  (let ((id (plist-get frame :id)))
    (if (equal (plist-get frame :t) "publication-reject")
        (progn (condition-case err (niwa-workspace-outbox-revoke workspace id)
                 (error (user-error "%s" (error-message-string err))))
               (list :ok t :status "rejected"))
      (unless (stringp (plist-get frame :hash)) (user-error "The review hash is missing"))
      (let ((status (niwa-workspace-outbox-approve-reviewed workspace id (plist-get frame :hash))))
        (if (memq status '(sent sending approved))
            (list :ok t :status (symbol-name status))
          (list :ok :json-false :status (symbol-name status)
                :message (format "Not posted (%s)" status)))))))

(defun niwa-collaboration-publication--decide-pr (workspace frame approver)
  "Apply FRAME's decision to a pull request in WORKSPACE for APPROVER."
  (let ((id (plist-get frame :id)) (hash (plist-get frame :hash)))
    (if (equal (plist-get frame :t) "publication-reject")
        (progn (niwa-publication-reject workspace id) (list :ok t :status "rejected"))
      (unless (stringp hash) (user-error "The review hash is missing"))
      (niwa-publication-approve workspace id hash (list :invitation (plist-get approver :invitation)))
      (let ((status (niwa-publication-publish workspace id)))
        (if (memq status '(published publishing))
            (list :ok t :status (symbol-name status))
          (list :ok :json-false :status (symbol-name status)
                :message (if (eq status 'unknown) "Publication could not be confirmed. Check the remote."
                           (format "Not published (%s)" status))))))))

(defun niwa-collaboration-publication--decide (workspace frame approver)
  "Apply FRAME's decision in WORKSPACE for APPROVER and return the reply fields.
The id picks the store: an Outbox reply draft never reaches the publisher."
  (let ((id (plist-get frame :id)))
    (unless (stringp id) (user-error "Choose a publication"))
    (if (niwa-workspace-outbox-find-send workspace id)
        (niwa-collaboration-publication--decide-reply workspace frame)
      (niwa-collaboration-publication--decide-pr workspace frame approver))))

(defun niwa-collaboration-publication-broadcast (workspace)
  "Send WORKSPACE's publication list to every owner link of its lobby."
  (when (hash-table-p (bound-and-true-p niwa-collaboration-lobby--lobbies))
    (maphash
     (lambda (_root lobby)
       (when (equal (niwa-workspace-root workspace) (niwa-workspace-root (plist-get lobby :workspace)))
         (maphash (lambda (peer guest)
                    (when (plist-get guest :owner)
                      (niwa-collaboration--send-guarded
                       lobby peer (niwa-collaboration-publication--list-frame workspace))))
                  (plist-get lobby :guests))))
     niwa-collaboration-lobby--lobbies)))

(defun niwa-collaboration-publication-handle (lobby peer frame)
  "Handle a publication FRAME from PEER in workspace LOBBY.
Any owner link may list and view.  Deciding needs live host authority."
  (when (niwa-collaboration--owner lobby peer)
    (let* ((workspace (plist-get lobby :workspace)) (type (plist-get frame :t))
           (id (plist-get frame :id)) (req (plist-get frame :reqId))
           (decider (niwa-collaboration-publication--decider lobby peer))
           (reply (lambda (frame) (niwa-collaboration--send-guarded lobby peer frame))))
      (pcase type
        ("publication-list" (funcall reply (niwa-collaboration-publication--list-frame workspace)))
        ("publication-view"
         (funcall reply
                  (condition-case err
                      (list :t "publication" :ok t :canDecide (niwa-collaboration-publication--flag decider)
                            :view (niwa-collaboration-publication--view workspace id))
                    (user-error (list :t "publication" :ok :json-false :id id :message (error-message-string err))))))
        ((or "publication-approve" "publication-reject")
         (when (niwa-collaboration--request-id-p req)
           (funcall reply
                    (append (list :t "publication-decision" :reqId req :id id)
                            (condition-case err
                                (progn (unless decider (user-error "Approval needs the host owner link"))
                                       (niwa-collaboration-publication--decide workspace frame decider))
                              (user-error (list :ok :json-false :message (error-message-string err)))
                              ;; Never echo an unexpected error: it could quote the frame.
                              (error (list :ok :json-false :message "The decision failed")))))))))))

(with-eval-after-load 'niwa-publication
  (add-hook 'niwa-publication-changed-functions #'niwa-collaboration-publication-broadcast))
(add-hook 'niwa-workspace-outbox-changed-functions #'niwa-collaboration-publication-broadcast)

(provide 'niwa-collaboration-publication)
;;; niwa-collaboration-publication.el ends here
