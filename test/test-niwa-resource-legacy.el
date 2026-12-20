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
(require 'niwa-session-fork)
(require 'niwa-migrate-session
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           ".." "scripts" "migrate-sessions.el"))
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
         (owner (niwa-session--create :session-id "owner" :workspace workspace :save-path home))
         (peer (niwa-session--create :workspace workspace
                                     :save-path (file-name-concat root "second")))
         (results (file-name-concat home "tool-results"))
         (address "sessions://owner/executions/output/build"))
    (unwind-protect
        (progn
          (make-directory results t)
          (with-temp-file (file-name-concat results "build") (insert "build failed\n"))
          (niwa-artifact-store-create-meta workspace "build" "index.html")
          (with-temp-file (niwa-artifact-store-file-path workspace "build" "index.html")
            (insert "<p>build passed</p>\n"))
          (should (string-search address (test-niwa-legacy--read owner "sessions://owner/executions/output/")))
          (let ((page (niwa-artifact-store-read-file workspace "build" "index.html"))
                (log (test-niwa-legacy--read owner address)))
            (should (equal "<p>build passed</p>\n" page))
            (should (equal "build failed\n" log))
            (should-not (equal page log)))
          (should (string-search "Session output unavailable"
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
         (address "workspace://work/%C3%A9%20%2523%3F.md"))
    (unwind-protect
        (progn
          (make-directory shared t)
          (with-temp-file (file-name-concat shared "é %23?.md") (insert "See artifact://build\n"))
          (with-temp-file (file-name-concat shared "é #?.md") (insert "Wrong note\n"))
          (should (string-search address (test-niwa-legacy--read sender "workspace://work/")))
          (should (equal "Wrong note\n"
                         (test-niwa-legacy--read peer "workspace://work/%C3%A9%20%23%3F.md")))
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
              (dolist (session (list sender peer))
                ;; A fresh explicit lookup names only a workspace deliverable.
                (should-error (test-niwa-legacy--read session link) :type 'niwa-resource-unavailable))))
          (should (string-search "File not found"
                                 (error-message-string
                                  (should-error (test-niwa-spool--tool other 'read address))))))
      (delete-directory root t))))

(defun test-niwa-legacy--items (items)
  "Return the exact projected evidence ITEMS."
  (mapconcat (lambda (item)
               (format "--- evidence item; provenance: %s ---\n%s\n--- end evidence item ---"
                       (car item) (cadr item)))
             items "\n\n"))

(niwa-deftest niwa-history-search-read-evidence (:quiet t)
  ,test
  (test)
  :doc "a transient side transcript is not an independent root exchange"
  (let* ((root (make-temp-file "niwa-side-citation-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (parent (test-niwa-history-search--source workspace "parent" ""))
         (session (niwa-session-create "side" workspace)))
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--session session)
          (niwa-session-set-root-buffer session (current-buffer))
          (setf (niwa-session-audit-session session) (car parent))
          (should-not (niwa-request-exchange-id (niwa-request-begin session)))
          (niwa-request-end))
      (test-niwa-session-persistence--release-and-kill (cdr parent) (car parent))
      (delete-directory root t)
      (niwa-workspace-clear-registry)))

  :doc "a copied exchange and a genuine repetition survive reopen, fork and rewind"
  (let* ((root (make-temp-file "niwa-citation-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (source (test-niwa-history-search--source workspace "original" ""))
         (session (car source)) (buffer (cdr source))
         (peer (niwa-session-create "peer" workspace))
         (sid (niwa-session-session-id session))
         (tail (concat "Again?\n\n" (propertize "Yes." 'gptel 'response) "\n\n"))
         (expected (test-niwa-legacy--items '((user "Again?") (assistant "Yes.")
                                             (assistant "Continuing.") (assistant "Yes."))))
         (base (format "sessions://%s/history/turns/" sid))
         child fork id removed replacement)
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (goto-char (point-max))
            (setq id (niwa-request-exchange-id (niwa-request-begin session)))
            (insert tail)
            (niwa-session-artifacts-rotate-segment session buffer "Summary" :tail-text tail)
            (goto-char (point-max))
            (let ((middle (propertize "Continuing.\n\n" 'gptel 'response)))
              (insert middle)
              (niwa-session-artifacts-rotate-segment session buffer "Summary 2" :tail-text (concat tail middle)))
            (goto-char (point-max))
            (insert (propertize "Yes." 'gptel 'response))
            (setf (niwa-session-turn-count session) 1)
            (niwa-session-artifacts-save session buffer t)
            (niwa-request-end)
            (should (equal expected (niwa-history-search-read-evidence peer sid id)))
            (setq removed (niwa-request-exchange-id (niwa-request-begin session)))
            (goto-char (point-max))
            (insert "\n\nResult?\n" (propertize "Failed." 'gptel 'response))
            (setf (niwa-session-turn-count session) 2)
            (niwa-session-artifacts-save session buffer t)
            (niwa-request-end))
          (test-niwa-session-persistence--release-and-kill buffer session)
          (setq buffer (niwa-session-persistence-restore (niwa-session-save-path session) nil nil workspace)
                session (buffer-local-value 'niwa--session buffer))
          (let ((target (list :fork-point-id
                              (plist-get (cadr (assq 3 (niwa-session-prompt-index session))) :fork-point-id))))
            (setq child (niwa-session-fork-create buffer target 'conversation)
                  fork (buffer-local-value 'niwa--session child))
            (let* ((metadata (test-niwa-legacy--read peer (concat "sessions://" (niwa-session-session-id fork))))
                   (origin (concat base removed)))
              (should (string-search origin metadata))
              (should (string-search "Failed." (test-niwa-legacy--read peer origin))))
            (should (niwa-session-rewind-rewind buffer target 'before 'conversation (lambda (_) t))))
          (with-current-buffer buffer
            (goto-char (point-max))
            (setq replacement (niwa-request-exchange-id (niwa-request-begin session)))
            (insert "\n\nResult?\n" (propertize "Passed." 'gptel 'response))
            (setf (niwa-session-turn-count session) 2)
            (niwa-session-artifacts-save session buffer t)
            (niwa-request-end))
          (should-not (equal removed replacement))
          (should (eq 'error (plist-get (test-niwa-spool--tool peer 'read (concat base removed)) :status)))
          (should (string-search "Passed." (test-niwa-legacy--read peer (concat base replacement))))
          (should-not (string-search base (test-niwa-legacy--read peer (concat "sessions://" (niwa-session-session-id fork)))))
          (should-error (niwa-history-search-read-evidence peer sid removed))
          (should (equal (test-niwa-legacy--items '((user "Result?") (assistant "Failed.")))
                         (niwa-history-search-read-evidence peer (niwa-session-session-id fork) removed)))
          (dolist (owner (list sid (niwa-session-session-id fork)))
            (should (equal expected (niwa-history-search-read-evidence peer owner id)))
            (should (equal expected (test-niwa-legacy--read peer (format "sessions://%s/history/turns/%s" owner id)))))
          (with-current-buffer buffer
            (org-entry-put (point-min) "NIWA_INHERITED" (concat "1 " (make-string 64 ?a)))
            (niwa-session-artifacts-save session buffer)
            (should-error (niwa-history-search-read-evidence peer sid id)))
          (niwa-coordination-register-task workspace (niwa-session-session-id peer) t)
          (should-error (niwa-history-search-read-evidence peer (niwa-session-session-id fork) id)))
      (when fork (test-niwa-session-persistence--release-and-kill child fork))
      (test-niwa-session-persistence--release-and-kill buffer session)
      (delete-directory root t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-migrate-session-history-range (:quiet t)
  ,test
  (test)
  :doc "a closed 0.9 publication proves exact multi-turn and standalone mail evidence"
  (dolist (kind '(turns mail copied))
    (let* ((root (make-temp-file "niwa-old-citation-" t))
           (workspace (test-niwa-session-persistence--make-workspace root))
           (peer (niwa-session-create "peer" workspace))
           (current niwa-session-codec-format-version)
           (niwa-session-codec-format-version "v0.9.0")
           (source (test-niwa-history-search--source workspace "legacy" ""))
           (session (car source)) (buffer (cdr source))
           (sid (niwa-session-session-id session))
           (logical (if (eq kind 'copied) "segment-0002.chat.org" "segment-0001.chat.org"))
           (mail "<agent-message type=\"MAIL\" sender=\"/root/check\" recipient=\"/root\">\nStill pending.\n</agent-message>")
           (items (pcase kind
                    ('turns '((user "First?") (assistant "Yes.") (user "Second?") (assistant "Yes.")))
                    ('copied '((user "Again?") (assistant "Yes.") (assistant "Yes.")))
                    ('mail (list (list 'agent-message mail)))))
           dir entry id)
      (unwind-protect
          (progn
            (with-current-buffer buffer
              (pcase kind
                ('turns
                 (dolist (question '("First?" "Second?"))
                    (goto-char (point-max))
                    (insert "\n\n" question "\n" (propertize "Yes." 'gptel 'response))
                    (cl-incf (niwa-session-turn-count session))
                    (niwa-session-artifacts-save session buffer t)))
                ('copied
                 (let ((tail (concat "Again?\n\n" (propertize "Yes." 'gptel 'response) "\n\n")))
                   (goto-char (point-max))
                   (insert "Omit this.\n" (propertize "Before the copy.\n\n" 'gptel 'response) tail)
                   (niwa-session-artifacts-rotate-segment session buffer "Summary" :tail-text tail)
                   ;; Old successor drawers recorded only a prompt count.
                   (org-entry-delete (point-min) "NIWA_INHERITED")
                   (goto-char (point-max))
                   (insert (propertize "Yes." 'gptel 'response))
                   (niwa-session-artifacts-save session buffer)))
                ('mail
                 (setf (niwa-session-messages session)
                       (list (list :id "legacy-mail" :type 'MAIL :sender "/root/check"
                                   :recipient "/root" :payload "Still pending.")))
                 (niwa-tools--handle-message-inject
                  (gptel-make-fsm :info (list :buffer buffer :backend nil :data (list :messages []))))
                 (niwa-session-artifacts-save session buffer))))
            (test-niwa-session-persistence--release-and-kill buffer session)
            (setq dir (niwa-session-save-path session))
            (let* ((pub (niwa-session-publication-read dir))
                   (old (niwa-migrate-session--read (plist-get pub :sidecar)))
                   (first (cadar (plist-get old :prompt-index))))
              (should (equal "v0.9.0" (plist-get old :version)))
              (should-not (plist-get first :exchange-id))
              (setq id (plist-get first :fork-point-id)
                    entry (cdr (assoc logical (plist-get pub :artifacts)))))
            (let* ((niwa-session-codec-format-version current)
                   (published (file-relative-name (plist-get entry :published) dir))
                   (digest (plist-get entry :sha256))
                   (result (cdar (niwa-migrate-sessions dir))))
              (should (equal "v0.13.0" current))
              (should (eq 'migrated (plist-get result :status)))
              (let ((snapshot (niwa-migrate-session--snapshot dir)))
                (should (eq 'current (plist-get (cdar (niwa-migrate-sessions dir)) :status)))
                (should (equal snapshot (niwa-migrate-session--snapshot dir))))
              (should-error (niwa-migrate-session-history-range dir sid logical nil digest))
              (should-error (niwa-migrate-session-history-range dir sid "segment-0003.chat.org" published digest))
              (should-error (niwa-migrate-session-history-range dir "other" logical published digest))
              (should-error (niwa-migrate-session-history-range dir sid logical published (make-string 64 ?a)))
              (let ((proof (niwa-migrate-session-history-range dir sid logical published digest)))
                (should (equal (test-niwa-legacy--items items)
                               (niwa-history-search-read-evidence peer sid proof)))
                (when (eq kind 'turns)
                  (should (stringp id))
                  (should (equal (test-niwa-legacy--items '((user "First?") (assistant "Yes.")))
                                 (test-niwa-legacy--read peer (format "sessions://%s/history/turns/%s" sid id))))
                  (let* ((data (niwa-migrate-session--read (plist-get (niwa-session-publication-read dir) :sidecar)))
                         (second (nth 2 (car (plist-get data :prompt-index)))))
                    (should (stringp (plist-get second :exchange-id)))
                    (dolist (invalid (list id (make-string 32 ?A)))
                      (plist-put second :exchange-id invalid)
                      (should-error (niwa-session-codec-validate-current-sidecar data))))
                  (setq buffer (niwa-session-persistence-restore dir nil nil workspace)
                        session (buffer-local-value 'niwa--session buffer))
                  (with-current-buffer buffer
                    (niwa-request-begin session)
                    (goto-char (point-max))
                    (insert "\n\nThird?\n" (propertize "Yes." 'gptel 'response))
                    (cl-incf (niwa-session-turn-count session))
                    (niwa-session-artifacts-save session buffer t)
                    (niwa-request-end))
                  ;; A new publication is not proof of the old range.
                  (should-error (niwa-history-search-read-evidence peer sid proof))
                  (should (equal (test-niwa-legacy--items '((user "First?") (assistant "Yes.")))
                                 (niwa-history-search-read-evidence peer sid id))))
                (niwa-coordination-register-task workspace (niwa-session-session-id peer) t)
                (should-error (niwa-history-search-read-evidence peer sid proof)))))
        (test-niwa-session-persistence--release-and-kill buffer session)
        (delete-directory root t)
        (niwa-workspace-clear-registry)))))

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
                       "#+end_tool\n\n#+begin_tool (Read :file_path \"README.md\")\n"
                       (propertize "(:name \"Read\" :args (:file_path \"README.md\"))\n\nRun make.\n"
                                   'gptel '(tool . "call-readme"))
                       "#+end_tool\n\n"))
         (exchange '((user "Check build.") (assistant "Checking.")
                     (tool-call "(:name \"Read\" :args (:file_path \"README.md\"))")
                     (tool-result "Run make.")))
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
          (let* ((peer (niwa-session-create "peer" workspace))
                 (sid (niwa-session-session-id session))
                 (directory (niwa-session-save-path session))
                 (publication (niwa-session-publication-read directory))
                 (address (string-trim (plist-get (test-niwa-spool--tool
                                                   peer 'grep "workspace://history/" :pattern "Still pending") :result))))
            (should (equal address (format "sessions://%s/history/root" sid)))
            (pcase-dolist (`(,name ,items)
                           `(("segment-0001.chat.org" ,(cons (list 'agent-message mail) exchange))
                             ("segment-0002.chat.org" ,(append exchange '((assistant "Failed."))))))
              (with-temp-buffer
                (niwa-history-search-restore-artifact publication name)
                (should (string-search "(:name \"Read\" :args (:file_path \"artifact://build\"))\n\nbuild failed\n"
                                       (buffer-string))))
              (let* ((artifact (cdr (assoc name (plist-get publication :artifacts))))
                     (proof (list :session-id sid :sha256 (plist-get artifact :sha256)
                                  :published (file-relative-name (plist-get artifact :published) directory))))
                (should (equal (test-niwa-legacy--items items) (niwa-history-search-read-evidence peer sid proof)))))
            (should (equal (test-niwa-legacy--read peer address)
                           (test-niwa-legacy--items (append (list (list 'agent-message mail)) exchange '((assistant "Failed."))))))
            (niwa-coordination-register-task workspace (niwa-session-session-id peer) t)
            (dolist (address (list address (file-name-directory address)))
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
  :doc "rewriting the first turn invalidates the search citation even when the segment name is reused"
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
                        (let ((id (niwa-request-exchange-id (niwa-request-begin session))))
                          (should (stringp id))
                          (insert "Result?\n" (propertize answer 'gptel 'response))
                          (niwa-session-artifacts-save session buffer)
                          (should (equal id (plist-get (cadar (niwa-session-prompt-index session))
                                                       :exchange-id)))
                          (setf (niwa-session-turn-count session) 1)
                          (niwa-session-artifacts-save session buffer t)
                          (niwa-request-end)
                          id)))
            (let* ((id (turn "Failed.\n"))
                   (sid (niwa-session-session-id session))
                   (address (string-trim (plist-get (test-niwa-spool--tool
                                                     session 'grep "workspace://history/" :pattern "Failed") :result)))
                   (original (test-niwa-legacy--read session address))
                   (target (cdar (niwa-session-rewind--prompt-candidates session))))
              (should (equal address (format "sessions://%s/history/turns/%s" sid id)))
              (should (equal original (test-niwa-legacy--items '((user "Result?") (assistant "Failed.")))))
              (should (equal id (plist-get target :exchange-id)))
              (should (equal (niwa-history-search-read-evidence session sid id) original))
              (should (niwa-session-rewind-rewind buffer target 'before 'conversation (lambda (_) t)))
              (should (zerop (niwa-session-turn-count session)))
              (should-not (equal id (turn "Passed.\n")))
              (should-error (niwa-history-search-read-evidence session sid id))
              (should (eq 'error (plist-get (test-niwa-spool--tool session 'read address) :status)))
              (let* ((next (string-trim (plist-get (test-niwa-spool--tool
                                                    session 'grep "workspace://history/" :pattern "Passed") :result)))
                     (replacement (test-niwa-legacy--read session next)))
                (should-not (equal address next))
                (should (equal replacement (test-niwa-legacy--items '((user "Result?") (assistant "Passed.")))))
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
