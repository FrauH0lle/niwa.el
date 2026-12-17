;;; test-niwa-outbox-resource.el --- Read-only Outbox inspection -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the registered tools against disposable workspace records.

;;; Code:

(require 'niwa-workspace-inbox-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-inbox-test-support"))
(require 'niwa-publication-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-publication-test-support"))
(require 'niwa-workspace-writer-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-writer-test-support"))
(require 'niwa-chat)
(require 'niwa-execution)
(require 'niwa-pipeline)
(require 'niwa-resource)
(require 'niwa-resource-capf)
(require 'niwa-tools)
(require 'niwa-view-markdown)

(defun niwa-outbox-resource-test--outcome (name &rest args)
  "Run NAME with ARGS and return its settled outcome."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome
     (niwa-tool-ensure name) (lambda (value) (setq outcome value)) args)
    (niwa-test--await 10 "Outbox operation did not settle" outcome)
    outcome))

(defun niwa-outbox-resource-test--call (success name &rest args)
  "Run NAME with ARGS and assert expected SUCCESS."
  (let ((outcome (apply #'niwa-outbox-resource-test--outcome name args)))
    (ert-info ((format "%s %S: %S" name args outcome))
      (should (eq success (eq 'success (plist-get outcome :status))))
      (plist-get outcome :result))))

(defun niwa-outbox-resource-test--read (address)
  "Read ADDRESS as the current caller."
  (niwa-outbox-resource-test--call t "read" :file_path address))

(niwa-deftest niwa-outbox-resource-replies
  (:doc "The creator follows opaque IDs, not event names; no other root can guess a draft")
  (niwa-inbox-test--with-workspace
    (let ((creator (niwa--chat-buffer "Creator" t workspace))
          (other (niwa--chat-buffer "Other" t workspace)))
      (with-current-buffer creator
        (let ((sid (niwa-session-session-id niwa--session)))
          (niwa-workspace-inbox--bind workspace connection "ticket:7" sid)
          (let* ((draft (niwa-workspace-outbox-stage workspace connection "év/#%" "Secret text" sid "ticket:7" t))
                 (staged (niwa-workspace-outbox-stage workspace connection "év/#%" "Public later" sid "ticket:7"))
                 (root "workspace://outbox/")
                 (link (concat root "send%3A%C3%A9v%2F%23%25%3A" (car (last (split-string (plist-get draft :id) ":")))))
                 (next (concat root (niwa-resource-encode-component (plist-get staged :id)))))
            (should (string-search root (niwa-outbox-resource-test--read "workspace://")))
            (let ((listing (niwa-outbox-resource-test--read root)))
              (dolist (field (list link next "draft-only" "staged" "reply" connection))
                (should (string-search field listing)))
              (should-not (string-search "Secret text" listing)))
            (should (string-search "Secret text" (niwa-outbox-resource-test--read link)))
            (should (string-search "Public later" (niwa-outbox-resource-test--read next)))
            (with-current-buffer other
              (niwa-workspace-inbox-set-observer workspace connection "ticket:7" (niwa-session-session-id niwa--session) t)
              (should-not (string-search connection (niwa-outbox-resource-test--read root)))
              (dolist (address (list link next))
                (niwa-outbox-resource-test--call nil "read" :file_path address))
              (should (equal sid (niwa-workspace-inbox-route workspace connection "ticket:7"))))
            (should (equal (list staged draft) (niwa-workspace-outbox-sends workspace)))))))))

(niwa-deftest niwa-outbox-resource-search
  (:doc "glob matches recorded IDs; grep cites read lines and never indexes another creator's draft")
  (niwa-inbox-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Creator" t workspace)
      (let* ((sid (niwa-session-session-id niwa--session))
             (record (niwa-workspace-outbox-stage workspace connection "evt/4" "First\nRésumé tail" sid "th" t))
             (root "workspace://outbox/")
             (link (concat root (niwa-resource-encode-component (plist-get record :id)))))
        (niwa-workspace-outbox-stage workspace connection "evt/4" "Résumé private" "other" "th" t)
        (should (equal link (string-trim (niwa-outbox-resource-test--call
                                         t "glob" :pattern "send:evt/4:*" :path root))))
        (should-not (string-search link (niwa-outbox-resource-test--call t "glob" :pattern "*tail*" :path root)))
        (dolist (path (list root link))
          (let ((hit (niwa-outbox-resource-test--call t "grep" :pattern "Résumé" :path path :output_mode "content")))
            (should-not (string-search "private" hit))
            (should (string-match (concat (regexp-quote link) ":\\([0-9]+\\):Résumé tail") hit))
            (let* ((line (string-to-number (match-string 1 hit)))
                   (page (niwa-outbox-resource-test--call t "read" :file_path link :offset line :limit 1 :char_offset 7)))
              (should-not (string-search "Résumé" page))
              (should (string-search "tail" page))))
          (should (equal link (string-trim (niwa-outbox-resource-test--call t "grep" :pattern "tail" :path path)))))
        (niwa-outbox-resource-test--call nil "glob" :pattern "*" :path link)
        (niwa-outbox-resource-test--call nil "grep" :pattern "tail" :path root :type "elisp")
        (niwa-outbox-resource-test--call nil "apply-patch" :patch
                                         (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" link))
        (dolist (bad '("a/b" "a/" "*" "%2E%2E" "%xy" "a?q" "a#b"))
          (niwa-outbox-resource-test--call nil "read" :file_path (concat root bad)))
        (should (equal record (niwa-workspace-outbox-find-send workspace (plist-get record :id))))))))

(niwa-deftest niwa-outbox-resource-cancel
  (:doc "grep sends only permitted text to the helper and removes it on cancellation" :quiet t)
  (niwa-inbox-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Creator" t workspace)
      (niwa-workspace-outbox-stage workspace connection "a" "Visible" (niwa-session-session-id niwa--session) "th" t)
      (niwa-workspace-outbox-stage workspace connection "b" "Private" "other" "th" t)
      (let (snapshot deliver outcomes cancel)
        (cl-letf (((symbol-function 'niwa-execution-start-helper)
                   (lambda (callback _name _command _paths _input &rest options)
                     (setq snapshot default-directory deliver callback)
                     (plist-get options :teardown-callback))))
          (setq cancel (niwa-pipeline-run-tool-outcome
                        (niwa-tool-ensure "grep") (lambda (value) (push value outcomes))
                        '(:path "workspace://outbox/" :pattern "."))))
        (unwind-protect
            (with-temp-buffer
              (dolist (file (directory-files-recursively snapshot ".")) (insert-file-contents file))
              (should (string-search "Visible" (buffer-string)))
              (should-not (string-search "Private" (buffer-string))))
          (funcall cancel))
        (should-not (file-exists-p snapshot))
        (funcall deliver '(:exit-code 0 :output "Visible"))
        (should (= (length outcomes) 1))
        (should (eq 'cancelled (plist-get (car outcomes) :reason)))))))

(niwa-deftest niwa-outbox-resource-completion
  (:doc "Complete the collection even before an Outbox exists, without scanning content")
  (niwa-inbox-test--with-workspace
    (with-temp-buffer
      (setq-local niwa--session (niwa-session-create "Caller" workspace))
      (insert "workspace://out")
      (should (equal '("workspace://outbox/") (nth 2 (niwa-resource-capf))))
      (should-not (file-exists-p (niwa-workspace-outbox--file workspace))))))

(niwa-deftest niwa-outbox-resource-citation
  (:doc "A grep citation opens the item at the matching line in the original caller's context" :quiet t)
  (niwa-inbox-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Caller" t workspace))
           (session (buffer-local-value 'niwa--session caller)))
      (niwa-workspace-outbox-stage workspace connection "ref/4" "Intro\nMatch" (niwa-session-session-id session) "th" t)
      (save-window-excursion
        (with-temp-buffer
          (switch-to-buffer (current-buffer))
          (setq-local niwa--session session)
          (insert (niwa-outbox-resource-test--call t "grep" :pattern "Match" :path "workspace://outbox/" :output_mode "content"))
          (niwa-view--decorate-markdown-in-range (point-min) (point-max))
          (goto-char (point-min))
          (search-forward "workspace://outbox/")
          (button-activate (button-at (point)))
          (let ((shown (window-buffer (next-window))))
            (should-not (memq shown (list caller (current-buffer))))
            (unwind-protect
                (with-current-buffer shown
                  (should buffer-read-only)
                  (should (looking-at "Match")))
              (kill-buffer shown))))))))

(niwa-deftest niwa-outbox-resource-receipt
  (:doc "Only confirmed, published receipts reach workspace chat, even as a subscriber" :quiet t)
  (niwa-inbox-test--with-workspace
    (let* ((writer (niwa--chat-buffer "Writer" t workspace))
           (sid (niwa-session-session-id (buffer-local-value 'niwa--session writer)))
           (chat (niwa-coordination-chat workspace))
           (other (niwa--chat-buffer "Unrelated" t workspace))
           (root "workspace://outbox/")
           (posts 0)
           (adapter (make-niwa-writer-test--gate
                     :run (lambda (record callback)
                            (cl-incf posts)
                            (niwa-workspace-outbox-write-ack workspace (plist-get record :id) record)
                            (funcall callback t)))))
      (niwa-workspace-outbox-register-adapter workspace connection adapter)
      (niwa-workspace-inbox--bind workspace connection "ticket" sid)
      (niwa-workspace-inbox-set-observer workspace connection "ticket" (niwa-coordination-workspace-chat-id workspace) t)
      (let* ((draft (niwa-workspace-outbox-stage workspace connection "event" "Never-copy-this" sid "ticket" t))
             (id (plist-get draft :id))
             (link (concat root (niwa-resource-encode-component id))))
        (with-current-buffer chat
          (niwa-outbox-resource-test--call nil "read" :file_path link)
          (should-not (string-search link (niwa-outbox-resource-test--read root)))
          (should-not (string-search link (niwa-outbox-resource-test--call t "glob" :pattern "*" :path root)))
          (niwa-outbox-resource-test--call nil "grep" :pattern "Never-copy" :path link)
          (should-not (string-search link (niwa-outbox-resource-test--call t "grep" :pattern "Never-copy" :path root))))
        (niwa-workspace-outbox-approve workspace id (niwa-workspace-outbox-review-hash draft))
        (with-current-buffer writer
          (should (string-search "approved" (niwa-outbox-resource-test--read link))))
        (with-current-buffer chat (niwa-outbox-resource-test--call nil "read" :file_path link))
        (should (zerop posts))
        (niwa-workspace-outbox-deliver workspace id adapter)
        (niwa-test--await 5 "Missing chat receipt"
          (eq t (plist-get (niwa-workspace-outbox-find-send workspace id) :chat-receipt)))
        ;; A legacy coordination store may have no initialization marker.
        (let ((marker (niwa-coordination--initialization-marker workspace)))
          (delete-file marker)
          (with-current-buffer chat (should (string-search "receipt" (niwa-outbox-resource-test--read link))))
          (should-not (file-exists-p marker)))
        (with-current-buffer chat
          (let ((receipt (niwa-outbox-resource-test--read link)))
            (dolist (field (list link "sent" "receipt" (format "workspace://inbox/%s/threads/ticket" connection)))
              (should (string-search field receipt)))
            (should-not (string-search "Never-copy" receipt)))
          (should (string-search link (niwa-outbox-resource-test--call t "glob" :pattern "*" :path root)))
          (dolist (path (list root link))
            (should (string-search link (niwa-outbox-resource-test--call t "grep" :pattern "sent" :path path)))
            (should-not (string-search link (niwa-outbox-resource-test--call t "grep" :pattern "Never-copy" :path path)))))
        (with-current-buffer other (niwa-outbox-resource-test--call nil "read" :file_path link))
        (with-temp-buffer
          (setq-local niwa--session (niwa-session-create "Reopened" (test-niwa-session-persistence--make-workspace
                                                                  (niwa-workspace-root workspace))))
          (setf (niwa-session-session-id niwa--session) (niwa-coordination-workspace-chat-id workspace))
          (let ((text (niwa-outbox-resource-test--read link)))
            (should (string-search "receipt only" text))
            (should-not (string-search "Never-copy" text))))
        (should (equal sid (niwa-workspace-inbox-route workspace connection "ticket")))
        (should (= 1 (length (niwa-workspace-outbox-sends workspace))))
        (with-current-buffer writer (should (string-search "Never-copy" (niwa-outbox-resource-test--read link))))
        (should (= 1 posts))))))

(niwa-deftest niwa-outbox-resource-delayed
  (:doc "Pending grep cannot outlive chat access or deliver creator text to a receipt reader" :quiet t)
  (niwa-inbox-test--with-workspace
    (let ((link "workspace://outbox/send%3Atest")
          (start (symbol-function 'niwa-execution-start-helper)))
      (niwa-coordination-chat workspace)
      (niwa-workspace-outbox--write
       workspace '(:sends ((:id "send:test" :session-id "writer" :connection "route" :thread-id "thread"
                            :text "Private reply" :status sent :chat-receipt t))))
      (dolist (creator '(nil t))
        (with-temp-buffer
          (setq-local niwa--session (niwa-session-create "Caller" workspace))
          (setf (niwa-session-session-id niwa--session)
                (if creator "writer" (niwa-coordination-workspace-chat-id workspace)))
          (let ((pattern (if creator "Private reply" "Thread: workspace://inbox/route/threads/thread")) pending outcome)
            (should (string-search pattern (niwa-outbox-resource-test--read link)))
            (cl-letf (((symbol-function 'niwa-execution-start-helper)
                       (lambda (deliver &rest args)
                         (apply start (lambda (value) (setq pending (lambda () (funcall deliver value)))) args))))
              (niwa-pipeline-run-tool-outcome
               (niwa-tool-ensure "grep") (lambda (value) (setq outcome value))
               (list :pattern pattern :path (if creator link "workspace://outbox/") :output_mode "content"))
              (niwa-test--await 10 "Missing pending Outbox search" pending))
            (should-not outcome)
            (if creator
                (progn
                  (setf (niwa-session-session-id niwa--session) (niwa-coordination-workspace-chat-id workspace))
                  (should (string-search "receipt only" (niwa-outbox-resource-test--read link))))
              (niwa-coordination--with-store
               workspace (lambda (store) (niwa-coordination--write workspace (plist-put store :chat-id "new"))))
              (niwa-outbox-resource-test--call nil "read" :file_path link))
            (with-temp-buffer (funcall pending))
            (should-not (string-search pattern (plist-get outcome :result)))
            (should (eq 'error (plist-get outcome :status)))
            (should (string-search "Cannot verify access" (plist-get outcome :result)))))))))

(niwa-deftest niwa-outbox-resource-routing
  (:doc "Existing routing receipts keep their recorded ID and kind, never the template" :quiet t)
  (niwa-inbox-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (let ((link "workspace://outbox/send%3Aroute%3Aabc")
            (record (list :id "send:route:abc" :connection connection :thread-id "thread"
                          :routing-reply t :session-id "writer" :text "Template text" :status 'sent)))
        (niwa-workspace-outbox--write workspace (list :sends (list (append record '(:chat-receipt pending)))))
        (niwa-outbox-resource-test--call nil "read" :file_path link)
        (niwa-workspace-outbox--write workspace (list :sends (list (append record '(:chat-receipt t)))))
        (let ((text (niwa-outbox-resource-test--read link)))
          (dolist (field (list link "routing-reply" "Saved Outbox observed"))
            (should (string-search field text)))
          (should-not (string-search "Template text" text)))))))

(niwa-deftest niwa-outbox-resource-publication
  (:doc "The same flat publication ID leads from private review to a recorded receipt and follow-up" :quiet t)
  (niwa-inbox-test--with-workspace
    (niwa-pub-test--with-checkout dir
      (with-current-buffer (niwa--chat-buffer "Author" t workspace)
        (let ((sid (niwa-session-session-id niwa--session))
              (adapter (make-niwa-pub-test-adapter :workspace workspace :mode 'sent))
              (root "workspace://outbox/")
              (args '(:title "Fix it" :body "Draft words" :tests "Passed locally")))
          (niwa-workspace-inbox--bind workspace connection "issue:6" sid)
          (niwa-workspace-outbox-register-adapter workspace connection adapter)
          (let* ((record (niwa-publication-stage workspace connection sid "issue:6" dir
                                                 (cons :branch (cons "niwa/feature" args))))
                 (id (plist-get record :id))
                 (link (concat root (niwa-resource-encode-component id)))
                 (listing (niwa-outbox-resource-test--read root))
                 (text (niwa-outbox-resource-test--read link)))
            (dolist (field (list link connection "pull-request" "review"))
              (should (string-search field listing)))
            (dolist (field (list "owner/repo" "niwa/feature" "Fix it" "Draft words" "Passed locally"
                                 "+VERSION = 1" (niwa-pub-test--git dir "rev-parse" "HEAD")))
              (should (string-search field text)))
            (should-not (string-search (plist-get record :bundle) text))
            (should (string-search link (niwa-outbox-resource-test--call t "grep" :pattern "Draft words" :path root)))
            (should-not (niwa-pub-test-adapter-calls adapter))
            (niwa-publication-approve workspace id (plist-get record :request-hash))
            (should (eq 'published (niwa-publication-publish workspace id)))
            (let ((receipt (niwa-outbox-resource-test--read link)))
              (should (string-search "published" receipt))
              (should (string-search "https://example.invalid/pr/2" receipt)))
            (with-current-buffer (niwa-coordination-chat workspace)
              (niwa-outbox-resource-test--call nil "read" :file_path link)
              (should-not (string-search link (niwa-outbox-resource-test--read root))))
            (niwa-pub-test--commit dir "hello.py" "VERSION = 2\n" "update")
            (let* ((update (niwa-publication-stage workspace connection sid "issue:6" dir
                                                   (cons :update-of (cons id args))))
                   (next (concat root (niwa-resource-encode-component (plist-get update :id))))
                   (updated (niwa-outbox-resource-test--read next))
                   (head (niwa-pub-test--git dir "rev-parse" "HEAD^")))
              (should (string-search link updated))
              (should (string-search "not posted" updated))
              (should (string-search (plist-get record :base-sha) updated))
              (should (string-search (concat "Incremental diff from prior receipt head " head) updated))
              (should (string-search "-VERSION = 1" updated))
              (should (string-search "+VERSION = 2" updated))
              (should-not (string-search "+VERSION = 2" (niwa-outbox-resource-test--read link)))
              (niwa-publication--write workspace (list (plist-put (copy-sequence update) :expected-remote-head nil)))
              (niwa-outbox-resource-test--call nil "read" :file_path link)
              (let ((incomplete (niwa-outbox-resource-test--read next)))
                (should-not (string-search link incomplete))
                (should (string-search "prior receipt head unavailable" incomplete))))
            (should (= (length (niwa-pub-test-adapter-calls adapter)) 1))))))))

(niwa-deftest niwa-outbox-resource-remote-store
  (:quiet t :doc "Without a coordination marker only true absence is an empty remote Outbox")
  (niwa-coordination-test--with-workspace
    (niwa-test--with-local-shell-tramp '("outbox")
      (let* ((project (test-niwa-session-persistence--make-workspace (concat "/niwamock:outbox:" root "/target")))
             (publication (eq ,key :items))
             (remote (if publication (niwa-publication--file project) (niwa-workspace-outbox--file project)))
             (file (file-local-name remote))
             (state (file-name-directory file))
             (marker (file-local-name (niwa-coordination--initialization-marker project)))
             (id (if publication "pub:1" "send:1"))
             (base "workspace://outbox/")
             (link (concat base (niwa-resource-encode-component id)))
             (present (memq ,mode '(present warm)))
             (remote-file-name-inhibit-cache (not (or present (eq ,mode 'cached-unreadable))))
             results)
        (make-directory state t)
        (with-temp-buffer
          (setq-local niwa--session (niwa-session-create "Caller" project nil "owner"))
          (should-not (file-exists-p marker))
          (should-not (file-exists-p (file-local-name (niwa-coordination--file project))))
          ;; Missing sibling stores can incidentally invalidate a cached miss.
          (when (eq ,mode 'warm)
            (with-temp-file (file-local-name (niwa-coordination--file project)) (insert "(:tasks nil)"))
            (with-temp-file (file-name-concat state (if publication "outbox.eld" "publications.eld"))
              (insert (if publication "(:sends nil)" "(:items nil)"))))
          (should-not (file-exists-p remote))
          (should (string-search "Saved Outbox observed" (niwa-outbox-resource-test--read base)))
          (should (string-search "No files found" (niwa-outbox-resource-test--call t "glob" :pattern "*" :path base)))
          (should-not (file-exists-p remote))
          ;; A different client writes without invalidating this TRAMP connection's miss.
          (with-temp-file file
            (prin1 (list ,key (list (append (list :id id :session-id "owner" :connection "route")
                                             (if publication '(:repository "org/repo" :status pending :body "Synthetic")
                                               '(:status staged :text "Synthetic"))))) (current-buffer)))
          (unless remote-file-name-inhibit-cache (should-not (file-exists-p remote)))
          (unwind-protect
              (progn
                (pcase ,mode
                  ('no-search (set-file-modes state #o600)
                              (when (file-accessible-directory-p state) (ert-skip "Can bypass directory modes")))
                  ((or 'unreadable 'cached-unreadable)
                   (set-file-modes file 0)
                   (when (file-readable-p file) (ert-skip "Can bypass file modes"))))
                (setq results (list (niwa-outbox-resource-test--outcome "read" :file_path base)
                                    (niwa-outbox-resource-test--outcome "read" :file_path link)
                                    (niwa-outbox-resource-test--outcome "glob" :path base :pattern "*")
                                    (niwa-outbox-resource-test--outcome "grep" :path base :pattern "Synthetic"))))
            (set-file-modes state #o700)
            (set-file-modes file #o600))
          (should-not (file-exists-p marker))
          (let ((remote-file-name-inhibit-cache t))
            (should (string-search "Synthetic" (niwa-outbox-resource-test--read link))))
          (ert-info ((format "%s %s: %S" ,key ,mode results))
            (dolist (outcome results)
              (if present
                  (progn (should (eq 'success (plist-get outcome :status)))
                         (should (string-search link (plist-get outcome :result))))
                (should (eq 'error (plist-get outcome :status)))
                (should (string-search "Saved Outbox unavailable" (plist-get outcome :result))))))))))
  (key mode)
  :sends 'present :items 'present
  :sends 'no-search :items 'no-search
  :sends 'unreadable :items 'unreadable
  :sends 'cached-unreadable :items 'cached-unreadable
  :sends 'warm :items 'warm)

(niwa-deftest niwa-outbox-resource-invalid-store
  (:doc "Absent and empty stores inspect cleanly; malformed saved forms fail without repair")
  (niwa-inbox-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Caller" t workspace)
      (let ((root "workspace://outbox/"))
        (dolist (entry (list (cons (niwa-workspace-outbox--file workspace) :sends)
                             (cons (niwa-publication--file workspace) :items)))
          (pcase-let ((`(,file . ,key) entry))
            (should (string-search "Saved Outbox" (niwa-outbox-resource-test--read root)))
            (should-not (file-exists-p file))
            (make-directory (file-name-directory file) t)
            (with-temp-file file (prin1 (list key nil) (current-buffer)))
            (should (string-search "Saved Outbox" (niwa-outbox-resource-test--read root)))
            (dolist (form (list '(:unexpected "Private") nil (list key) (list key '("Private"))))
              (with-temp-file file (prin1 form (current-buffer)))
              (let ((failure (niwa-outbox-resource-test--call nil "read" :file_path root)))
                (should (string-search "Saved Outbox unavailable" failure))
                (should-not (string-search "Private" failure)))
              (should (equal (prin1-to-string form) (with-temp-buffer (insert-file-contents file) (buffer-string)))))
            (delete-file file)))))))

(niwa-deftest niwa-outbox-resource-unavailable
  (:doc "An unreadable saved store is not an empty Outbox; errors contain no private paths or bytes")
  (niwa-inbox-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Caller" t workspace)
      (let ((root "workspace://outbox/"))
        (should (string-search "Saved Outbox" (niwa-outbox-resource-test--read root)))
        (dolist (file (list (niwa-publication--file workspace) (niwa-workspace-outbox--file workspace)))
          (make-directory (file-name-directory file) t)
          (with-temp-file file (insert "(:broken Private-text"))
          (dolist (failure (list (niwa-outbox-resource-test--call nil "read" :file_path root)
                                 (niwa-outbox-resource-test--call nil "glob" :pattern "*" :path root)
                                 (niwa-outbox-resource-test--call nil "grep" :pattern "Private" :path root)))
            (should (string-search "unavailable" failure))
            (should-not (string-search (file-name-nondirectory file) failure))
            (should-not (string-search "Private-text" failure)))
          (delete-file file))))))

(niwa-deftest niwa-outbox-resource-interruption
  (:doc "Reopen without evidence never infers success or initiates recovery" :quiet t)
  (niwa-inbox-test--with-workspace
    (let* ((writer (niwa--chat-buffer "Writer" t workspace))
           (sid (niwa-session-session-id (buffer-local-value 'niwa--session writer)))
           (posts 0)
           (adapter (make-niwa-writer-test--gate :run (lambda (_record _callback) (cl-incf posts)))))
      (niwa-workspace-inbox--bind workspace connection "ticket" sid)
      (let* ((record (niwa-workspace-outbox-stage workspace connection "lost" "Do not repeat" sid "ticket"))
             (id (plist-get record :id))
             (link (concat "workspace://outbox/" (niwa-resource-encode-component id))))
        (niwa-workspace-outbox-deliver workspace id adapter)
        (should (= posts 1))
        (let ((kill-buffer-query-functions nil)) (kill-buffer writer))
        (let ((reopened (test-niwa-session-persistence--make-workspace (niwa-workspace-root workspace))))
          (with-temp-buffer
            (setq-local niwa--session (niwa-session-create "Reopened" reopened))
            (setf (niwa-session-session-id niwa--session) sid)
            (let ((item (niwa-outbox-resource-test--read link)))
              (should (string-search "sending" item))
              (should (string-search "unconfirmed" item)))
            (should (eq 'sending (plist-get (niwa-workspace-outbox-find-send reopened id) :status)))
            (niwa-workspace-outbox-replay reopened adapter connection)
            (let* ((unknown (niwa-workspace-outbox-find-send reopened id))
                   (item (niwa-outbox-resource-test--read link)))
              (should (eq 'unknown (plist-get unknown :status)))
              (should (string-search "unknown" item))
              (should (string-search "Do not repeat" item))
              (should (string-search link (niwa-outbox-resource-test--call t "grep" :pattern "unknown" :path link)))
              (should (equal unknown (niwa-workspace-outbox-find-send reopened id)))
              (should (= posts 1)))))))))

(provide 'test-niwa-outbox-resource)
;;; test-niwa-outbox-resource.el ends here
