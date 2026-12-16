;;; test-niwa-resource-legacy.el --- Legacy citation evidence -*- lexical-binding: t -*-

;;; Commentary:
;; Compare the evidence a caller opens, not just the address it receives.
;; See fixtures/legacy-resources/README.md for the baseline and consumer map.

;;; Code:

(require 'niwa-execution-spool-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-execution-spool-test-support"))
(require 'niwa-tools)
(require 'niwa-artifact-store)
(require 'niwa-collaboration)
(require 'niwa-collaboration-guest)
(require 'niwa-coordination)
(require 'niwa-mentions)
(require 'niwa-pending-inputs)
(require 'niwa-recovery)
(require 'niwa-view)
(require 'niwa-view-composer)
(require 'niwa-view-input-files)
(require 'niwa-session-rewind)
(require 'niwa-turn)
(require 'niwa-history-test-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-history-test-helpers"))

(defun test-niwa-legacy--read (session address)
  "Read ADDRESS in SESSION, removing only the tool's line numbers."
  (let ((reply (test-niwa-spool--tool session 'read address)))
    (should-not (eq 'error (plist-get reply :status)))
    (replace-regexp-in-string "^ *[0-9]+\t" "" (plist-get reply :result))))

(niwa-deftest niwa-resource-legacy-output ()
  ,test
  (test)
  :doc "a session log and a workspace deliverable can have identical names"
  (let* ((root (make-temp-file "niwa-legacy-" t))
         (workspace (niwa-workspace--create :root root))
         (home (file-name-concat root "first"))
         (owner (niwa-session--create :workspace workspace :save-path home))
         (peer (niwa-session--create :workspace workspace
                                     :save-path (file-name-concat root "second")))
         (results (file-name-concat home "tool-results"))
         (address "artifact://build"))
    (unwind-protect
        (progn
          (make-directory results t)
          (with-temp-file (file-name-concat results "build") (insert "build failed\n"))
          (niwa-artifact-store-create-meta workspace "build" "index.html")
          (with-temp-file (niwa-artifact-store-file-path workspace "build" "index.html")
            (insert "<p>build passed</p>\n"))
          (should (string-search address (test-niwa-legacy--read owner "artifact://")))
          (let ((page (niwa-artifact-store-read-file workspace "build" "index.html"))
                (log (test-niwa-legacy--read owner address)))
            (should (equal "<p>build passed</p>\n" page))
            (should (equal "build failed\n" log))
            (should-not (equal page log)))
          (should (equal "File not found: artifact://build"
                         (error-message-string
                          (should-error (test-niwa-spool--tool peer 'read address))))))
      (delete-directory root t)))
  :doc "shared handoffs cross sessions, not workspaces; escapes decode once"
  (let* ((root (make-temp-file "niwa-handoff-" t))
         (workspace (niwa-workspace--create :root root))
         (sender (niwa-session--create :workspace workspace
                                       :save-path (file-name-concat root "sender")))
         (peer (niwa-session--create :workspace workspace :save-path root))
         (other (niwa-session--create
                 :workspace (niwa-workspace--create :root (file-name-concat root "other"))))
         (shared (niwa-resource-work-shared-directory workspace))
         (niwa-resource--shared-accesses (make-hash-table :test #'equal))
         (address "work://shared/%C3%A9%20%2523%3F.md"))
    (unwind-protect
        (progn
          (make-directory shared t)
          (with-temp-file (file-name-concat shared "é %23?.md") (insert "See artifact://build\n"))
          (with-temp-file (file-name-concat shared "é #?.md") (insert "Wrong note\n"))
          (should (string-search address (test-niwa-legacy--read sender "work://shared/")))
          (should (equal "Wrong note\n"
                         (test-niwa-legacy--read peer "work://shared/%C3%A9%20%23%3F.md")))
          (let ((note (test-niwa-legacy--read peer address)))
            (should (equal "See artifact://build\n" note))
            ;; The handoff does not carry the writer's session context.
            (make-directory (file-name-concat root "sender" "tool-results") t)
            (with-temp-file (file-name-concat root "sender" "tool-results" "build")
              (insert "sender build\n"))
            (make-directory (file-name-concat root "tool-results"))
            (with-temp-file (file-name-concat root "tool-results" "build")
              (insert "peer build\n"))
            (let ((link (cadr (split-string note))))
              (should (equal "sender build\n" (test-niwa-legacy--read sender link)))
              (should (equal "peer build\n" (test-niwa-legacy--read peer link)))))
          (should (string-search "File not found"
                                 (error-message-string
                                  (should-error (test-niwa-spool--tool other 'read address))))))
      (delete-directory root t))))

(defun test-niwa-legacy--segments (session)
  "List saved segment addresses for the sole fixture SESSION."
  (sort (split-string (plist-get (test-niwa-spool--tool
                                  session 'glob "history://saved" :pattern "**/*.org")
                                 :result)
                      "\n" t)
        #'string<))

(defun test-niwa-legacy--projection (address items)
  "Return the legacy saved Read text for ADDRESS and ordered evidence ITEMS."
  (concat "Source: " address "\nHistorical conversation; later corrections supersede earlier statements.\n\n"
          (mapconcat (lambda (item)
                       (format "--- evidence item; provenance: %s ---\n%s\n--- end evidence item ---"
                               (car item) (cadr item)))
                     items "\n\n")))

(niwa-deftest niwa-resource-legacy-history (:quiet t)
  ,test
  (test)
  :doc "a copied tool exchange continues without copying standalone mail"
  (let* ((root (make-temp-file "niwa-continued-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (mail (concat "<agent-message type=\"MAIL\" sender=\"/root/check\" recipient=\"/root\">\n"
                       "Still pending.\n</agent-message>"))
         (tail (concat "Check build.\n\n"
                       (propertize "Checking." 'gptel 'response)
                       "\n\n#+begin_tool (Read :file_path \"artifact://build\")\n"
                       (propertize "(:name \"Read\" :args (:file_path \"artifact://build\"))\n\nbuild failed\n"
                                   'gptel '(tool . "call-log"))
                       "#+end_tool\n\n"))
         (exchange '((user "Check build.") (assistant "Checking.")
                     (tool-call "(:name \"Read\" :args (:file_path \"artifact://build\"))")
                     (tool-result "build failed")))
         (source (test-niwa-history-search--source workspace "continued" ""))
         (session (car source))
         (buffer (cdr source)))
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (let ((data (list :messages [])))
              (setf (niwa-session-messages session)
                    (list (list :id "legacy-mail" :type 'MAIL :sender "/root/check"
                                :recipient "/root" :payload "Still pending.")))
              (niwa-tools--handle-message-inject
               (gptel-make-fsm :info (list :buffer buffer :backend nil :data data)))
              (should (equal (vector (list :role "user" :content mail))
                             (plist-get data :messages)))
              (should (equal '((:type mailbox-receipt :id "legacy-mail"))
                             (niwa-transcript-audit-records (buffer-string) 'mailbox-receipt)))
              (should-not (niwa-session-messages session)))
            (goto-char (point-max))
            (insert "\n\n" tail))
          (should (niwa-session-artifacts-rotate-segment session buffer "Build" :tail-text tail))
          (with-current-buffer buffer
            (goto-char (point-max))
            (insert (propertize "Failed.\n" 'gptel 'response))
            (niwa-session-artifacts-save session buffer)
            (set-buffer-modified-p nil))
          (kill-buffer buffer)
          (pcase-let ((`(,before ,after) (test-niwa-legacy--segments session))
                      (peer (niwa-session-create "peer" workspace)))
            (should (string-suffix-p "/segment-0001.chat.org" before))
            (should (string-suffix-p "/segment-0002.chat.org" after))
            (should (equal (test-niwa-legacy--read peer before)
                           (test-niwa-legacy--projection
                            before (cons (list 'agent-message mail) exchange))))
            (should (equal (test-niwa-legacy--read peer after)
                           (test-niwa-legacy--projection
                            after (append exchange '((assistant "Failed."))))))
            (niwa-coordination-register-task workspace (niwa-session-session-id peer) t)
            (dolist (address (list before after))
              (let ((denied (test-niwa-spool--tool peer 'read address)))
                (should (eq 'error (plist-get denied :status)))
                (should (string-search "Saved conversation is unavailable" (plist-get denied :result)))
                (should-not (string-search "Check build" (plist-get denied :result)))))))
      (test-niwa-session-persistence--release-and-kill buffer session)
      (delete-directory root t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-resource-legacy-rewind (:quiet t)
  ,test
  (test)
  :doc "rewriting the first turn reuses its segment citation"
  (let* ((root (make-temp-file "niwa-reused-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (session (niwa-session-create "rewrite" workspace))
         (buffer (generate-new-buffer " *legacy-rewind*")))
    (unwind-protect
        (with-current-buffer buffer
          (niwa--transcript-org-mode)
          (setq-local niwa--session session niwa--workspace workspace)
          (niwa-session-set-root-buffer session buffer)
          (niwa-transcript-enable-gptel-mode)
          (cl-labels ((turn (answer)
                        (goto-char (point-max))
                        (niwa-request-begin session)
                        (insert "Result?\n" (propertize answer 'gptel 'response))
                        (setf (niwa-session-turn-count session) 1)
                        (niwa-session-artifacts-save session buffer t)
                        (niwa-request-end)))
            (turn "Failed.\n")
            (let* ((address (car (test-niwa-legacy--segments session)))
                   (original (test-niwa-legacy--read session address))
                   (target (cdar (niwa-session-rewind--prompt-candidates session))))
              (should (equal original (test-niwa-legacy--projection
                                       address '((user "Result?") (assistant "Failed.")))))
              (should (niwa-session-rewind-rewind buffer target 'before 'conversation (lambda (_) t)))
              (should (zerop (niwa-session-turn-count session)))
              (turn "Passed.\n")
              (let ((replacement (test-niwa-legacy--read session address)))
                (should (equal replacement (test-niwa-legacy--projection
                                            address '((user "Result?") (assistant "Passed.")))))
                (should-not (equal original replacement))))))
      (test-niwa-session-persistence--release-and-kill buffer session)
      (delete-directory root t)
      (niwa-workspace-clear-registry))))

(defun test-niwa-legacy--images (input session)
  "Expand INPUT for SESSION and encode the images without sending a request."
  (let* ((expansion (niwa-mentions-expand-user-input input session t))
         (gptel--known-backends nil)
         (backend (gptel-make-ollama "Legacy upload" :models '(m)))
         (prompt (car (gptel--parse-list backend (list (cons 'prompt (plist-get expansion :text)))))))
    (plist-get (niwa-mentions-wrap-prompt-media
                prompt (plist-get expansion :media-contexts) backend gptel-model nil)
               :images)))

(niwa-deftest niwa-resource-legacy-media ()
  ,test
  (test)
  :doc "a guest image token names a workspace file, not immutable upload bytes"
  (let* ((root (make-temp-file "niwa-upload-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (black "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGNgAAAAAgABSK+kcQAAAABJRU5ErkJggg==")
         (white "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGP4DwABAQEAsTj2FAAAAABJRU5ErkJggg=="))
    (unwind-protect
        (niwa-view-test--with-buffers
          (with-current-buffer data-buf
            (setq-local niwa--session (niwa-session-create "upload" workspace)
                        gptel-model (make-symbol "png-reader"))
            (put gptel-model :capabilities '(media))
            (put gptel-model :mime-types '("image/png"))
            (let* ((session niwa--session)
                   (niwa-collaboration--rooms (niwa-test-room-registry))
                   (paths (with-current-buffer view-buf
                            (setq-local niwa--session session)
                            (niwa-collaboration--save-guest-attachments
                             (list (list :mime "image/png" :data black)))))
                   (path (car paths))
                   (entry (niwa-view-enqueue-external-follow-up
                           data-buf "Look" :paths paths :guest-id "g1"
                           :guest-room "upload" :guest-role 'full))
                   (input (plist-get entry :input))
                   delivered)
              (should (file-in-directory-p path (file-name-concat root ".niwa" "state" "media")))
              (should (equal paths (niwa-mentions-file-paths-in-text input)))
              (should (equal paths (plist-get entry :dropped-file-grants)))
              ;; Stop at submission, before any provider I/O.
              (cl-letf (((symbol-function 'niwa-view--submit-planned-input)
                         (lambda (text before _block _dispatch after &rest _)
                           (funcall before)
                           (with-current-buffer data-buf
                             (setq delivered (test-niwa-legacy--images text session))
                             (insert text))
                           (funcall after))))
                (niwa-view--drain-follow-up data-buf)
                (should-not delivered)
                (should-not (niwa-session-active-dropped-file-grants session))
                (should (equal (list entry) (niwa-session-pending-follow-ups session)))
                (puthash data-buf (list :room-id "upload" :data-buffer data-buf :session session
                                        :guests (make-hash-table :test #'eql))
                         niwa-collaboration--rooms)
                (niwa-view--drain-follow-up data-buf))
              (should (equal (vector black) delivered))
              (should (equal paths (niwa-session-active-dropped-file-grants session)))
              (should-not (niwa-session-pending-follow-ups session))
              (let ((gptel-model (make-symbol "text-only")))
                (should-not (test-niwa-legacy--images input session)))
              (delete-file path)
              (let ((missing (niwa-mentions-expand-user-input input session t)))
                (should-not (plist-get missing :media-contexts))
                (should (string-search "does not exist" (plist-get missing :text))))
              (let ((coding-system-for-write 'binary))
                (write-region (base64-decode-string white) nil path nil 'silent))
              (should (equal (vector white) (test-niwa-legacy--images input session))))))
      (delete-directory root t)
      (niwa-workspace-clear-registry))))

(provide 'test-niwa-resource-legacy)
;;; test-niwa-resource-legacy.el ends here
