;;; test-niwa-note-resource.el -- Model-facing note reads -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise read, glob and grep over real workspace notes and source files.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa)
(require 'niwa-agents)
(require 'niwa-execution)
(require 'niwa-mentions)
(require 'niwa-notes)
(require 'niwa-permission-rules)
(require 'niwa-persistence)
(require 'niwa-pipeline)
(require 'niwa-resource)
(require 'niwa-resource-capf)
(require 'niwa-session-artifacts)
(require 'niwa-session-control-fs)
(require 'niwa-system)
(require 'niwa-tool-fs-read)
(require 'niwa-tool-fs-search)
(require 'niwa-view-markdown)
(require 'niwa-workspace)

(defmacro niwa-resource-notes-test--workspace (&rest body)
  "Run BODY with real notes in an isolated workspace."
  (declare (indent 0))
  `(let* ((root (make-temp-file "resource-notes-" t))
          (niwa--instruction-states (make-hash-table :test #'equal))
          (niwa-workspace--registry (make-hash-table :test #'equal))
          (niwa-instruction-store--dirty nil)
          (niwa-instruction-store--failed nil)
          (workspace (niwa-workspace-get-or-create 'file root root "notes"))
          (session (niwa-session--create :workspace workspace :working-directory root))
          (file (file-name-concat root "source.el"))
          note address)
     (unwind-protect
         (progn
           (make-directory (file-name-concat root ".niwa"))
           (write-region "before\n(marked-code)\nafter\n" nil file nil 'silent)
           (with-current-buffer (find-file-noselect file)
             (setq-local niwa--workspace workspace)
             (goto-char (point-min))
             (forward-line 1)
             (setq note (niwa-note-create "Review this\nsecond thought"))
             (niwa-note-set-tags '(review parser) note)
             (setq address (concat "workspace://notes/" (overlay-get note 'niwa-uuid))))
           ,@body)
       (when-let* ((buffer (find-buffer-visiting file)))
         (with-current-buffer buffer (set-buffer-modified-p nil))
         (kill-buffer buffer))
       (setq niwa-instruction-store--dirty nil)
       (remove-hook 'post-command-hook #'niwa-instruction-store-flush)
       (niwa-execution-teardown-all)
       (delete-directory root t))))

(defun niwa-resource-notes-test--tool (session operation args)
  "Run model file-tool OPERATION with ARGS in SESSION."
  (let* ((address (plist-get args (if (eq operation 'read) :file_path :path)))
         (attempt (niwa-resource-prepare operation address (list :session session :args args)))
         (niwa-resource-current-attempts (list (cons address attempt)))
         (niwa--session session)
         done result)
    (unwind-protect
        (progn
          (if (eq operation 'read)
              (setq result (niwa-test--read args) done t)
            (funcall (if (eq operation 'glob) #'niwa-tool-fs-search-glob
                       #'niwa-tool-fs-search-grep)
                     (lambda (value) (setq result value done t)) args))
          (with-timeout (10 (ert-fail "Note tool did not settle"))
            (while (not done) (accept-process-output nil 0.01)))
          result)
      (niwa-resource-discard-attempts (list attempt)))))

(defun niwa-resource-notes-test--call (success name &rest args)
  "Run registered NAME with ARGS and assert expected SUCCESS."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome
     (niwa-tool-ensure name) (lambda (value) (setq outcome value)) args)
    (with-timeout (10 (ert-fail "Note tool did not settle"))
      (while (not outcome) (accept-process-output nil 0.01)))
    (ert-info ((format "%s %S: %S" name args outcome))
      (should (eq success (eq 'success (plist-get outcome :status))))
      (plist-get outcome :result))))

(niwa-deftest niwa-resource-workspace-notes (:quiet t)
  ,test
  (test)
  :doc "follow workspace discovery to the same UUID as the marked source"
  (niwa-resource-notes-test--workspace
    (with-temp-buffer
      (setq-local niwa--session session)
      (let* ((root (niwa-resource-notes-test--call t "read" :file_path "workspace://"))
             (collection (progn (should (string-match "workspace://notes/" root))
                                (match-string 0 root)))
             (listing (niwa-resource-notes-test--call t "read" :file_path collection))
             (link (concat collection (overlay-get note 'niwa-uuid))))
        (should (string-search link listing))
        (should (string-search "(marked-code)"
                               (niwa-resource-notes-test--call t "read" :file_path link))))))
  :doc "complete the collection, not the notes themselves"
  (niwa-resource-notes-test--workspace
    (with-temp-buffer
      (setq-local niwa--session session)
      (insert "workspace://n")
      (let ((result (niwa-resource-capf)))
        (should result)
        (should (equal '("workspace://notes/") (all-completions "" (nth 2 result))))))))

(niwa-deftest niwa-resource-workspace-note-identity (:quiet t)
  ,test
  (test)
  :doc "after store replacement only dispatch-time queries follow the new holder of #1"
  (niwa-resource-notes-test--workspace
    (with-temp-buffer
      (setq-local niwa--session session)
      (let ((bound (niwa-mentions-prepare-user-input "@note:1 @ref:1" session))
            (queries (niwa-mentions-prepare-user-input "@note:{review} @ref:{review}" session)))
        (niwa-instruction-store-flush t)
        (kill-buffer (overlay-buffer note))
        (niwa--clear-instruction-state workspace)
        ;; Ordinary expiry retires numbers. A fresh store can issue #1 again.
        (delete-file (niwa-instruction-store-path workspace))
        (with-current-buffer (find-file-noselect file)
          (setq-local niwa--workspace workspace)
          (goto-char (point-min))
          (let ((replacement (niwa-note-create "Replacement")))
            (should (= 1 (overlay-get replacement 'niwa-id)))
            (niwa-note-set-tags '(review) replacement)))
        (niwa-instruction-store-flush t)
        (kill-buffer (find-buffer-visiting file))
        (niwa--clear-instruction-state workspace)
        (should-not (string-search address (niwa-resource-notes-test--call
                                            t "read" :file_path "workspace://notes/")))
        (niwa-resource-notes-test--call nil "read" :file_path address)
        (let ((text (plist-get (niwa-mentions-expand-user-input
                                (niwa-mentions-prepare-user-input bound session) session) :text)))
          (should (string-match-p "unavailable.*unavailable" text)))
        (insert bound)
        (niwa-view--decorate-markdown-in-range (point-min) (point-max))
        (save-window-excursion
          (should-error (button-activate (button-at (point-min))) :type 'user-error))
        (dolist (query (split-string queries))
          (let* ((expansion (niwa-mentions-expand-user-input query session))
                 (body (plist-get (car (plist-get expansion :reminder-items)) :body)))
            (should (string-search "Replacement" body))
            (should-not (string-search "Review this" body)))))))
  :doc "an unanchored stored range cannot expose unrelated replacement code"
  (niwa-resource-notes-test--workspace
    (niwa-instruction-store-flush t)
    (kill-buffer (overlay-buffer note))
    (niwa--clear-instruction-state workspace)
    (let ((store (niwa-instruction-store-path workspace)))
      (with-temp-buffer
        (insert-file-contents store)
        (goto-char (point-min))
        (search-forward ":anchor ")
        (delete-region (point) (scan-sexps (point) 1))
        (insert "nil")
        (write-region nil nil store nil 'silent)))
    (write-region "before\n(unrelated!!)\nafter\n" nil file nil 'silent)
    (with-temp-buffer
      (setq-local niwa--session session)
      (let ((text (niwa-resource-notes-test--call t "read" :file_path address)))
        (should (string-search "Code unavailable" text))
        (should-not (string-search "unrelated" text)))))
  :doc "inaccessible live source is not disclosed in exact reads or search"
  (niwa-resource-notes-test--workspace
    (with-temp-buffer
      (setq-local niwa--session session)
      (let* ((niwa-protected-paths (list (cons file 'inaccessible)))
             (text (niwa-resource-notes-test--call t "read" :file_path address)))
        (should (string-search "Review this" text))
        (should (string-search "Code unavailable" text))
        (should-not (string-search "marked-code" text))
        (should-not (string-search "source.el" text))
        (dolist (path (list "workspace://notes/" address))
          (should-not (string-search address (niwa-resource-notes-test--call
                                             t "grep" :pattern "marked-code" :path path))))
        (setq niwa-protected-paths (list (cons file 'read-only)))
        (should (string-search "(marked-code)"
                               (niwa-resource-notes-test--call t "read" :file_path address))))))
  :doc "neither a vanished file nor a deleted range is a current live source"
  (niwa-resource-notes-test--workspace
    (with-temp-buffer
      (setq-local niwa--session session)
      (dolist (loss '(range file))
        (with-current-buffer (overlay-buffer note)
          (if (eq loss 'range)
              (delete-region (overlay-start note) (overlay-end note))
            (goto-char (overlay-start note))
            (insert "stale-code")
            (delete-file file)))
        (let ((text (niwa-resource-notes-test--call t "read" :file_path address)))
          (should (string-search "Code unavailable" text))
          (should-not (string-match-p "marked-code\\|stale-code" text))))))
  :doc "cold inspection does not install notes, publish changes or start a conversation"
  (niwa-resource-notes-test--workspace
    (niwa-instruction-store-flush t)
    (niwa--clear-instruction-state workspace)
    (with-temp-buffer
      (setq-local niwa--session session)
      (let ((store (niwa-instruction-store-path workspace))
            (before (file-attributes (niwa-instruction-store-path workspace)))
            (window (selected-window)))
        (insert "Unsent draft")
        (should-not (niwa-notes-open workspace))
        (should (string-search address (niwa-resource-notes-test--call
                                        t "glob" :pattern "????????-*" :path "workspace://notes/")))
        (should (string-search address (niwa-resource-notes-test--call
                                        t "grep" :pattern "Review this" :path address)))
        (should (string-search "unsent" (niwa-resource-notes-test--call t "read" :file_path address)))
        (should (eq (selected-window) window))
        (should (equal "Unsent draft" (buffer-string)))
        (should (= (point) (point-max)))
        (should-not (niwa-session-save-path session))
        (should (equal (file-attribute-modification-time before)
                       (file-attribute-modification-time (file-attributes store))))
        (should-not (niwa-notes-open workspace))))))

(niwa-deftest niwa-resource-workspace-note-tools (:quiet t)
  ,test
  (test)
  :doc "follow a bounded search hit and its character offset through registered tools"
  (niwa-resource-notes-test--workspace
    (with-temp-buffer
      (setq-local niwa--session session)
      (niwa-note-edit "Review λ一\nReview again" note)
      (let* ((hit (niwa-resource-notes-test--call
                   t "grep" :pattern "Review" :path "workspace://notes/"
                   :output_mode "content" :head_limit 1))
             (parts (progn (should (string-match "\\(workspace://notes/[^:]+\\):\\([0-9]+\\):Review λ一" hit))
                           (list (match-string 1 hit) (string-to-number (match-string 2 hit)))))
             (text (niwa-resource-notes-test--call
                    t "read" :file_path (car parts) :offset (cadr parts) :limit 1 :char_offset 7)))
        (should (equal address (car parts)))
        (should-not (string-search "Review again" hit))
        (should (string-search "λ一" text))
        (should-not (string-search "Review" text)))))
  :doc "neither invalid direct guesses nor patches can select or modify the note"
  (niwa-resource-notes-test--workspace
    (with-temp-buffer
      (setq-local niwa--session session)
      (dolist (guess (list "workspace://notes/1" (concat address ".md") (concat address "/")
                           "workspace://notes/AAAA1111-2222-3333-4444-555555555555"
                           (format "notes://%s.md" (overlay-get note 'niwa-uuid))))
        (niwa-resource-notes-test--call nil "read" :file_path guess))
      (niwa-session-artifacts-assert-new-mutation-authority session)
      (dolist (path (list "workspace://notes/" address))
        (niwa-resource-notes-test--call nil "apply-patch" :patch
                                        (concat "*** Begin Patch\n*** Delete File: " path "\n*** End Patch")))
      (should (string-search "Review this" (niwa-resource-notes-test--call t "read" :file_path address)))))
  :doc "a rendered collection link opens the retained note document in its caller's workspace"
  (niwa-resource-notes-test--workspace
    (niwa-note-done note)
    (save-window-excursion
      (with-temp-buffer
        (switch-to-buffer (current-buffer))
        (setq-local niwa--session session)
        (insert "workspace://notes/\n" address)
        (niwa-view--decorate-markdown-in-range (point-min) (point-max))
        (let (buffers)
          (unwind-protect
              (cl-labels ((follow (link)
                            (goto-char (point-min))
                            (search-forward link)
                            (button-activate (button-at (1- (point))))
                            (let ((shown (window-buffer (next-window))))
                              (should-not (eq shown (current-buffer)))
                              (push shown buffers)
                              shown)))
                (with-current-buffer (follow address)
                  (should (string-search "closed (done)" (buffer-string))))
                (with-current-buffer (follow "workspace://notes/")
                  (with-current-buffer (follow address)
                    (should buffer-read-only)
                    (should (string-search "closed (done)" (buffer-string)))
                    (should (string-search "Review this" (buffer-string))))))
            (mapc #'kill-buffer buffers))))))
  :doc "expiry hides a retained UUID without pruning it on inspection"
  (niwa-resource-notes-test--workspace
    (with-temp-buffer
      (setq-local niwa--session session)
      (niwa-note-done note)
      (niwa-instruction-store-flush t)
      (let ((niwa-notes-closed-max-age-days 0))
        (niwa-resource-notes-test--call nil "read" :file_path address)
        (should-not (string-search address (niwa-resource-notes-test--call
                                            t "glob" :pattern "*" :path "workspace://notes/"))))
      (should (string-search "closed (done)" (niwa-resource-notes-test--call t "read" :file_path address)))))
  :doc "cancelling note grep discards the snapshot and ignores late output"
  (niwa-resource-notes-test--workspace
    (with-temp-buffer
      (setq-local niwa--session session)
      (let (snapshot deliver outcomes cancel)
        (cl-letf (((symbol-function 'niwa-execution-start-helper)
                   (lambda (callback _name _command _paths _input &rest options)
                     (setq snapshot default-directory deliver callback)
                     (plist-get options :teardown-callback))))
          (setq cancel (niwa-pipeline-run-tool-outcome
                        (niwa-tool-ensure "grep") (lambda (value) (push value outcomes))
                        '(:path "workspace://notes/" :pattern "marked-code"))))
        (should (file-exists-p (file-name-concat snapshot (overlay-get note 'niwa-uuid))))
        (funcall cancel)
        (should-not (file-exists-p snapshot))
        (funcall deliver '(:exit-code 0 :output "late"))
        (should (= 1 (length outcomes)))
        (should (eq 'cancelled (plist-get (car outcomes) :reason)))))))

(niwa-deftest niwa-resource-workspace-note-delivery
  (:quiet t :doc "Revoke access after grep matches live code or a path without code")
  (niwa-resource-notes-test--workspace
    (with-current-buffer (overlay-buffer note)
      (goto-char (overlay-start note))
      (insert "unsaved note code"))
    (with-temp-buffer
      (setq-local niwa--session session)
      (dolist (path (list address "workspace://notes/"))
        (unless (equal path address)
          (with-current-buffer (overlay-buffer note)
            (delete-region (overlay-start note) (overlay-end note))))
        (dolist (revoke '(nil t))
          (let ((start (symbol-function 'niwa-execution-start-helper))
                (pattern (if (equal path address) "unsaved note code" "source.el"))
                pending outcome)
            (cl-letf (((symbol-function 'niwa-execution-start-helper)
                       (lambda (deliver &rest args)
                         (apply start (lambda (value) (setq pending (lambda () (funcall deliver value)))) args))))
              (niwa-pipeline-run-tool-outcome
               (niwa-tool-ensure "grep") (lambda (value) (setq outcome value))
               (list :pattern pattern :path path :output_mode "content")))
            (niwa-test--await 10 "Missing pending note matches" pending)
            (should-not outcome)
            (let ((niwa-protected-paths (list (cons file (if revoke 'inaccessible 'read-only)))))
              (when revoke
                (should-not (string-search pattern (niwa-resource-notes-test--call t "read" :file_path address))))
              (funcall pending))
            (if revoke
                (progn
                  (should-not (string-search pattern (plist-get outcome :result)))
                  (should (eq 'error (plist-get outcome :status))))
              (should (eq 'success (plist-get outcome :status)))
              (should (string-search pattern (plist-get outcome :result))))))))))

(defun niwa-resource-notes-test--store-errors (root address &rest guidance)
  "Check GUIDANCE for ADDRESS and its collection without revealing ROOT."
  (dolist (path (list address "workspace://notes/"))
    (dolist (message (list (niwa-resource-notes-test--call nil "read" :file_path path)
                           (niwa-resource-notes-test--call nil "glob" :pattern "*" :path path)
                           (niwa-resource-notes-test--call nil "grep" :pattern "Review" :path path)))
      (should (string-match-p (concat (regexp-quote path) "\\(?:[ )]\\|\\'\\)") message))
      (dolist (private (list root ".niwa" "instructions.el"))
        (should-not (string-search private message)))
      (dolist (action guidance) (should (string-search action message))))))

(niwa-deftest niwa-resource-workspace-note-corrupt-store
  (:quiet t :doc "Corrupt note stores report only the requested address and a repair action")
  (niwa-resource-notes-test--workspace
    (write-region "not an instruction store" nil (niwa-instruction-store-path workspace) nil 'silent)
    (with-temp-buffer
      (setq-local niwa--session session)
      (niwa-resource-notes-test--store-errors root address "unreadable" "niwa-load-instructions"))))

(niwa-deftest niwa-resource-workspace-note-access
  (:quiet t :doc "Store access failure suggests checking permissions, not replacing the store")
  (niwa-resource-notes-test--workspace
    (with-temp-buffer
      (setq-local niwa--session session)
      (let ((store (niwa-instruction-store-path workspace))
            (legacy (file-name-concat root ".niwa" "instructions.el"))
            denied
            (run (symbol-function 'niwa-session-control-fs-run-program)))
        (cl-letf (((symbol-function 'niwa-session-control-fs-run-program)
                   (lambda (operations &rest args)
                     (if (equal (plist-get (car operations) :path) store)
                         (mapcar (lambda (op)
                                   (if (equal (plist-get op :path) denied)
                                       (list :status 'failed :path denied :diagnostic "Permission denied")
                                     '(:status absent)))
                                 operations)
                       (apply run operations args)))))
          (setq denied store)
          (should (string-search store (error-message-string
                                        (should-error (niwa-instruction-store-observe workspace)
                                                      :type 'file-error))))
          (niwa-resource-notes-test--store-errors root address "permissions")
          (setq denied legacy)
          (niwa-resource-notes-test--store-errors root address "permissions"))))))

(niwa-deftest niwa-resource-workspace-note-changed
  (:quiet t :doc "Competing writes and missing stores retain their distinct recovery actions")
  (niwa-resource-notes-test--workspace
    (niwa-instruction-store-flush t)
    (niwa-note-edit "Local change" note)
    (with-temp-buffer
      (setq-local niwa--session session)
      (let ((store (niwa-instruction-store-path workspace)))
        (write-region "\n" nil store t 'silent)
        (niwa-resource-notes-test--store-errors root address "synchronize workspace notes")
        (delete-file store)
        (niwa-resource-notes-test--store-errors root address "disappeared" "check workspace storage")))))

(niwa-deftest niwa-resource-workspace-note-legacy
  (:quiet t :doc "Only ordinary store observation names the legacy file during migration")
  (niwa-resource-notes-test--workspace
    (niwa-instruction-store-flush t)
    (let ((legacy (file-name-concat root ".niwa" "instructions.el")))
      (rename-file (niwa-instruction-store-path workspace) legacy)
      (should (string-search legacy (error-message-string
                                     (should-error (niwa-instruction-store-observe workspace)
                                                   :type 'user-error))))
      (with-temp-buffer
        (setq-local niwa--session session)
        (niwa-resource-notes-test--store-errors root address "close Niwa" "scripts/migrate-sessions.el")
        (niwa--clear-instruction-state workspace)
        (niwa-resource-notes-test--store-errors root address "close Niwa" "scripts/migrate-sessions.el")))))

(niwa-deftest niwa-tool-fs-read/notes (:quiet t)
  ,test
  (test)
  :doc "lists notes and reads text, tags, author, state, location and current code"
  (niwa-resource-notes-test--workspace
    (let ((listing (niwa-resource-notes-test--tool session 'read '(:file_path "workspace://notes/"))))
      (should (string-search address (plist-get listing :result))))
    (with-current-buffer (overlay-buffer note)
      (goto-char (overlay-start note))
      (insert "current-"))
    (let ((text (plist-get (niwa-resource-notes-test--tool
                           session 'read (list :file_path address)) :result)))
      (dolist (expected '("Review this" "second thought" "review" "parser"
                          "user" "unsent" "source.el:2" "current-(marked-code)"))
        (should (string-search expected text)))
      (should-not (string-search root text))))
  :doc "reads re-anchored current source after reload without visiting source buffers"
  (niwa-resource-notes-test--workspace
    (niwa-instruction-store-flush t)
    (kill-buffer (overlay-buffer note))
    (niwa--clear-instruction-state workspace)
    (write-region "new-before\nbefore\n(marked-code)\nafter\n" nil file nil 'silent)
    (let ((text (plist-get (niwa-resource-notes-test--tool
                           session 'read (list :file_path address)) :result)))
      (should (string-search "source.el:3" text))
      (should (string-search "(marked-code)" text))
      (should-not (find-buffer-visiting file))))
  :doc "closed notes remain readable with their number, UUID and close reason"
  (niwa-resource-notes-test--workspace
    (niwa-note-done note)
    (niwa-instruction-store-flush t)
    (kill-buffer (find-buffer-visiting file))
    (niwa--clear-instruction-state workspace)
    (let ((listing (plist-get (niwa-resource-notes-test--tool
                              session 'read '(:file_path "workspace://notes/")) :result))
          (text (plist-get (niwa-resource-notes-test--tool
                           session 'read (list :file_path address)) :result)))
      (dolist (value (list listing text))
        (should (string-search address value))
        (should (string-search "#1" value))
        (should (string-search "closed" value))
        (should (string-search "done" value)))
      (should (string-search "(marked-code)" text))
      (should-not (find-buffer-visiting file))))
  :doc "missing or changed unopened sources do not return old anchor text as current code"
  (niwa-resource-notes-test--workspace
    (niwa-instruction-store-flush t)
    (kill-buffer (overlay-buffer note))
    (dolist (state '(changed missing))
      (if (eq state 'changed)
          (write-region "unrelated replacement\n" nil file nil 'silent)
        (delete-file file))
      (let ((text (plist-get (niwa-resource-notes-test--tool
                             session 'read (list :file_path address)) :result)))
        (should (string-search "Review this" text))
        (should (string-search "Code unavailable" text))
        (should-not (string-search "marked-code" text)))))
  :doc "prepared reads see later note edits instead of preparation-time content"
  (niwa-resource-notes-test--workspace
    (let* ((attempt (niwa-resource-prepare 'read address (list :session session)))
           (niwa-resource-current-attempts (list (cons address attempt))))
      (unwind-protect
          (progn
            (niwa-note-edit "Updated after preparation" note)
            (let ((text (plist-get (niwa-test--read (list :file_path address)) :result)))
              (should (string-search "Updated after preparation" text))
              (should-not (string-search "Review this" text))))
        (niwa-resource-discard-attempts (list attempt)))))
  :doc "an unsaved-buffer note exposes metadata without inventing source authority"
  (niwa-resource-notes-test--workspace
    (with-current-buffer (overlay-buffer note)
      (set-visited-file-name nil t)
      (unwind-protect
          (let ((text (plist-get (niwa-resource-notes-test--tool
                                 session 'read (list :file_path address)) :result)))
            (should (string-search "Review this" text))
            (should (string-search "unsaved buffer" text))
            (should (string-search "Code unavailable" text))
            (should-not (string-search "(marked-code)" text)))
        (set-buffer-modified-p nil)
        (kill-buffer (current-buffer)))))
  :doc "unreadable store errors name the logical address without private storage paths"
  (niwa-resource-notes-test--workspace
    (write-region "not an instruction store" nil
                  (niwa-instruction-store-path workspace) nil 'silent)
    (let* ((attempt (niwa-resource-prepare 'read "workspace://notes/" (list :session session)))
           (failure (should-error (niwa-resource-execute attempt)))
           (message (error-message-string failure)))
      (should (string-search "workspace://notes/" message))
      (should (string-search "unreadable" message))
      (should-not (string-search root message)))))

(niwa-deftest niwa-tool-fs-search-grep/notes (:quiet t)
  ,test
  (test)
  :doc "searches note text and source with followable addresses and read line numbers"
  (niwa-resource-notes-test--workspace
    (dolist (path (list "workspace://notes/" address))
      (dolist (mode '("files_with_matches" "content" "count"))
        (let* ((result (niwa-resource-notes-test--tool
                        session 'grep (list :path path :pattern "marked-code" :output_mode mode)))
               (text (plist-get result :result)))
          (should-not (eq 'error (plist-get result :status)))
          (should (string-search address text))
          (should-not (string-search root text))
          (pcase mode
            ("content"
             (should (string-match (concat (regexp-quote address) ":\\([0-9]+\\):") text))
             (let* ((line (string-to-number (match-string 1 text)))
                    (read (niwa-resource-notes-test--tool
                           session 'read (list :file_path address :offset line :limit 1))))
               (should (string-search "(marked-code)" (plist-get read :result)))))
            ("count" (should (string-search (concat address ":1") text)))
            (_ (should (equal address (string-trim text)))))))))
  :doc "search reads each unopened source once even when it has several notes"
  (niwa-resource-notes-test--workspace
    (with-current-buffer (overlay-buffer note)
      (goto-char (point-min))
      (niwa-note-create "Another note"))
    (niwa-instruction-store-flush t)
    (kill-buffer (find-buffer-visiting file))
    (let* ((reads 0)
          (file-name-handler-alist
           (cons (cons (concat "\\`" (regexp-quote file) "\\'")
                       (lambda (operation &rest args)
                         (when (eq operation 'insert-file-contents) (cl-incf reads))
                         (let ((file-name-handler-alist nil)) (apply operation args))))
                 file-name-handler-alist)))
      (niwa-resource-notes-test--tool
       session 'grep '(:path "workspace://notes/" :pattern "note" :output_mode "content"))
      (should (= 1 reads))
      (should-not (find-buffer-visiting file)))))

(niwa-deftest niwa-tool-fs-search-glob/notes (:quiet t)
  ,test
  (test)
  :doc "lists only matching note addresses without reading source content"
  (niwa-resource-notes-test--workspace
    (dolist (path (list "workspace://notes/" address))
      (let ((result (niwa-resource-notes-test--tool
                     session 'glob (list :path path :pattern "*"))))
        (should-not (eq 'error (plist-get result :status)))
        (should (equal address (string-trim (plist-get result :result))))))
    (let ((result (niwa-resource-notes-test--tool
                   session 'glob '(:path "workspace://notes/" :pattern "not-a-note*"))))
      (should-not (string-search address (plist-get result :result))))))

(niwa-deftest niwa-resource-prepare/notes (:quiet t)
  ,test
  (test)
  :doc "rejects patches and malformed selections before execution"
  (dolist (address '("workspace://notes/" "workspace://notes/00000000-0000-0000-0000-000000000000"))
    (should-error (niwa-resource-prepare 'apply-patch address nil)
                  :type 'niwa-resource-error))
  (dolist (address '("workspace://notes/1" "workspace://notes/other/file.md" "workspace://notes/../secret"
                     "workspace://notes/%2Fsecret" "workspace://notes/?workspace=other" "workspace://notes/#fragment"))
    (should-error (niwa-resource-prepare 'read address nil)
                  :type 'niwa-resource-error))
  :doc "requires the session's workspace, not an explicit alternative owner"
  (niwa-resource-notes-test--workspace
    (dolist (owner (list nil (niwa-session--create)))
      (let ((attempt (niwa-resource-prepare 'read "workspace://notes/"
                                             (list :session owner :workspace workspace))))
        (should-error (niwa-resource-execute attempt)
                      :type 'niwa-resource-unavailable))))
  :doc "a UUID from another workspace never selects the same display number"
  (niwa-resource-notes-test--workspace
    (let* ((other-root (make-temp-file "other-note-workspace-" t))
           (other (niwa-workspace-get-or-create 'file other-root other-root "other"))
           (other-session (niwa-session--create :workspace other)))
      (unwind-protect
          (progn
            (should (string-search "No notes" (plist-get (niwa-resource-notes-test--tool
                                                          other-session 'read '(:file_path "workspace://notes/")) :result)))
            (let ((attempt (niwa-resource-prepare 'read address
                                                   (list :session other-session :workspace workspace))))
              (should-error (niwa-resource-execute attempt)
                            :type 'niwa-resource-unavailable)))
        (delete-directory other-root t)))))

(niwa-deftest niwa-system--resource-roster/notes (:quiet t)
  ,test
  (test)
  :doc "advertises workspace note discovery without attaching note text or code"
  (niwa-resource-notes-test--workspace
    (let* ((context (niwa-system-context--create :session session :workspace workspace
                                                   :working-directory root))
           (roster (niwa-system--resource-roster context)))
      (should (string-search "workspace://" roster))
      (should (string-search "read-only" roster))
      (should-not (string-search "Review this" roster))
      (should-not (string-search "(marked-code)" roster)))))

(provide 'test-niwa-note-resource)
;;; test-niwa-note-resource.el ends here
