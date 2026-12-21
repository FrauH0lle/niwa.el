;;; test-niwa-plan-draft.el --- Private Plan execution and handoff -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the shared draft through the Plan launch, tool and handoff entries.

;;; Code:

(require 'niwa-chat)
(require 'niwa-claude-code)
(require 'niwa-note-draft)
(require 'niwa-pipeline)
(require 'niwa-plan-handoff)
(require 'niwa-plan-mode)
(require 'niwa-presets)
(require 'niwa-prompt-index)
(require 'niwa-reminders)
(require 'niwa-session-naming)
(require 'niwa-session-persistence)
(require 'niwa-tool-exec)
(require 'niwa-tools)
(require 'niwa-workspace)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))

(defun test-niwa-plan-draft--git (directory &rest args)
  "Run Git in fixture DIRECTORY with ARGS and return its output."
  (let ((default-directory (file-name-as-directory directory)))
    (with-temp-buffer
      (should (zerop (apply #'process-file "git" nil t nil args)))
      (buffer-string))))

(defun test-niwa-plan-draft--read (path)
  "Return the literal fixture bytes in PATH."
  (with-temp-buffer
    (insert-file-contents-literally path)
    (buffer-string)))

(defun test-niwa-plan-draft--tool (name &rest args)
  "Run registered tool NAME with ARGS and wait for its outcome."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome
     (niwa-tool-ensure name) (lambda (value) (setq outcome value)) args)
    (niwa-test--await 10 (format "%s did not settle" name) outcome)
    outcome))

(niwa-deftest niwa-plan-draft (:quiet t)
  ,test
  (test)
  :doc "experiments in a dirty linked-worktree copy, resumes and hands off only the plan"
  (let* ((parent (make-temp-file "niwa-plan-draft-fixture-" t))
         (main (file-name-concat parent "main"))
         (checkout (file-name-as-directory (file-name-concat parent "linked")))
         (user-emacs-directory (file-name-as-directory (file-name-concat parent "emacs")))
         (plan "# Isolated experiment\n\nUse the observed input.")
         source prepared interrupted workspace draft origin-bytes)
    (unwind-protect
        (save-window-excursion
          (make-directory main)
          (test-niwa-plan-draft--git main "init" "-q")
          (write-region "HEAD\n" nil (file-name-concat main "input.txt") nil 'silent)
          (write-region "fixture.cfg\n" nil (file-name-concat main ".gitignore") nil 'silent)
          (write-region "check:\n\tgrep -qx 'ignored input' input.txt\n" nil
                        (file-name-concat main "Makefile") nil 'silent)
          (test-niwa-plan-draft--git main "add" "input.txt" ".gitignore" "Makefile")
          (test-niwa-plan-draft--git main "-c" "user.email=test@example.invalid"
                                     "-c" "user.name=Test" "commit" "-qm" "fixture")
          (test-niwa-plan-draft--git main "worktree" "add" "-qb" "fixture" checkout)
          (write-region "dirty seed\n" nil (file-name-concat checkout "input.txt") nil 'silent)
          (write-region "ignored input\n" nil (file-name-concat checkout "fixture.cfg") nil 'silent)
          (write-region "extra file\n" nil (file-name-concat checkout "untracked.txt") nil 'silent)
          (setq workspace (niwa-workspace-for-directory checkout)
                origin-bytes (test-niwa-plan-draft--git checkout "ls-files" "--stage"))
          (niwa-tools-register)
          (with-temp-buffer
            (setq-local default-directory checkout niwa--workspace workspace)
            (cl-letf (((symbol-function 'niwa-note-draft-select-ignored)
                       (lambda (choices) (should (member "fixture.cfg" choices)) '("fixture.cfg")))
                      ((symbol-function 'niwa-note-draft-confirm)
                       (lambda (inventory &optional _omitted)
                         (should (member '("fixture.cfg" nil) inventory)) t))
                      ((symbol-function 'niwa--display-chat-buffer) #'identity))
              (setq source (niwa-plan-draft))))
          (with-current-buffer source
            (setq draft (niwa-plan-mode-draft-root niwa--session))
            (should (equal draft default-directory))
            (should-not (file-in-directory-p draft checkout))
            (should-error (niwa-plan-mode-exit niwa--session) :type 'user-error)
            (should (equal "extra file\n"
                           (test-niwa-plan-draft--read (file-name-concat draft "untracked.txt"))))
            (let ((result (test-niwa-plan-draft--tool
                           "bash" :command "cat fixture.cfg >> input.txt && make check && pwd"
                           :description "Build with saved fixture")))
              (ert-info ((format "bash result: %S" result))
                (should (eq (plist-get result :status) 'success))
                (should (string-search (directory-file-name draft) (plist-get result :result)))))
            (let ((result (test-niwa-plan-draft--tool
                           "apply-patch" :patch (concat "*** Begin Patch\n*** Add File: experiment.txt\n"
                                                        "+Draft only\n*** End Patch"))))
              (ert-info ((format "Patch result: %S" result))
                (should (eq (plist-get result :status) 'success))))
            (let ((original (file-name-concat checkout "input.txt")))
              (should-not (eq (plist-get (test-niwa-plan-draft--tool
                                          "read" :file_path original) :status) 'success))
              (should-not (eq (plist-get
                               (test-niwa-plan-draft--tool
                                "apply-patch" :patch
                                (format (concat "*** Begin Patch\n*** Add File: not-applied.txt\n"
                                                "+Draft only\n*** Update File: %s\n@@\n-dirty seed\n+Unexpected\n"
                                                "*** End Patch") original))
                               :status) 'success))
              (should-not (file-exists-p (file-name-concat draft "not-applied.txt")))
              (should (equal "dirty seed\n" (test-niwa-plan-draft--read original))))
            (let ((outside (file-name-concat checkout "escaped.txt"))
                  result)
              (niwa-tool-patch-handler
               (lambda (value) (setq result value))
               (list :patch (format (concat "*** Begin Patch\n*** Update File: experiment.txt\n"
                                            "*** Move to: %s\n@@\n-Draft only\n+Moved\n*** End Patch")
                                    outside)))
              (should (eq 'error (plist-get result :status)))
              (should (string-match-p "inside the private" (plist-get result :result)))
              (should-not (file-exists-p outside))
              (should (equal "Draft only\n" (test-niwa-plan-draft--read
                                             (file-name-concat draft "experiment.txt")))))
            (let ((id (niwa-session-session-id niwa--session)))
              (niwa-session-artifacts-save niwa--session source)
              (kill-buffer (buffer-local-value 'niwa--view-buffer source))
              (should-not (buffer-live-p source))
              (let ((user-emacs-directory (file-name-concat parent "other-emacs/")))
                (should-error (niwa-session-persistence-resume-id workspace id)
                              :type 'user-error))
              (let ((moved (file-name-concat parent "moved-draft")))
                (rename-file (directory-file-name draft) moved)
                (unwind-protect
                    (should-error (niwa-session-persistence-resume-id workspace id)
                                  :type 'user-error)
                  (rename-file moved (directory-file-name draft))))
              (setq source (niwa-session-persistence-resume-id workspace id))))
          (with-current-buffer source
            (should (equal draft default-directory))
            (should (equal draft (niwa-plan-mode-draft-root niwa--session)))
            (should (equal "dirty seed\nignored input\n"
                           (test-niwa-plan-draft--read (file-name-concat draft "input.txt"))))
            (should (equal "Draft only\n"
                           (test-niwa-plan-draft--read (file-name-concat draft "experiment.txt"))))
            (goto-char (point-max))
            (insert "\n* Planning premise\n\n"
                    (propertize "The experiment uses the ignored fixture.\n" 'gptel 'response))
            (setf (niwa-session-turn-count niwa--session) 1)
            (niwa-session-artifacts-update-prompt-index niwa--session source)
            (should (niwa-session-artifacts--ensure-latest-fork-point niwa--session source))
            (niwa-session-artifacts-save niwa--session source)
            (set-window-buffer (selected-window) niwa--view-buffer)
            (let ((fork (symbol-function 'niwa-plan-handoff--worktree-fork))
                  (selection '(:location here :context current :execution direct :model-provider "fixture:model")))
              (cl-letf (((symbol-function 'niwa-plan-handoff--worktree-fork)
                         (lambda (&rest args)
                           (setq interrupted (apply fork args))
                           (error "Fixture interruption after fork publication"))))
                (niwa-plan-mode--accept plan source niwa--session selection))
              (let ((record (plist-get (niwa-session-plan-metadata niwa--session)
                                       :implementation-retry)))
                (should (eq 'prepare-origin (plist-get record :step)))
                (should-not (plist-get record :target-save-path)))
              (cl-letf (((symbol-function 'niwa-plan-handoff--submit)
                         (lambda (session buffer record)
                           (setq prepared (list session buffer record)))))
                (niwa-retry-plan-implementation niwa--session source))))
          (pcase-let ((`(,session ,buffer ,record) prepared))
            (should (buffer-live-p buffer))
            (should (eq buffer interrupted))
            (should (equal checkout (niwa-session-working-directory session)))
            (should-not (niwa-session-draft session))
            (should-not (niwa-session-plan-mode session))
            (should-not (niwa-session-file-snapshots session))
            (should (equal plan (niwa-plan-read-artifact session (plist-get record :accepted))))
            (should (with-current-buffer buffer (string-search "Planning premise" (buffer-string))))
            (should (eq (window-buffer) (buffer-local-value 'niwa--view-buffer buffer))))
          (should (equal "dirty seed\n"
                         (test-niwa-plan-draft--read (file-name-concat checkout "input.txt"))))
          (should-not (file-exists-p (file-name-concat checkout "experiment.txt")))
          (should (equal origin-bytes (test-niwa-plan-draft--git checkout "ls-files" "--stage")))
          (niwa-test--await 5 "The planning session was not closed" (not (buffer-live-p source))))
      (dolist (buffer (delete-dups (list source interrupted (cadr prepared))))
        (when (buffer-live-p buffer) (niwa-chat-discard-buffers buffer)))
      (niwa-workspace-clear-registry)
      (delete-directory parent t))))

(defun test-niwa-plan-draft--native-origin (foreign)
  "Accept a Claude Plan at the origin, after takeover when FOREIGN."
  (let* ((parent (make-temp-file "niwa-plan-native-origin-" t))
         (checkout (file-name-as-directory (file-name-concat parent "origin")))
         (history (file-name-concat parent "history"))
         (trace (file-name-concat parent "trace.jsonl"))
         (user-emacs-directory (file-name-as-directory (file-name-concat parent "emacs")))
         (niwa-claude-code-directory (file-name-concat parent "claude"))
         (acp--shutdown-grace-period 0)
         (process-environment (copy-sequence process-environment))
         (gptel--known-backends nil)
         (gptel-backend (niwa-claude-code-register))
         (gptel-model 'sonnet)
         (plan "# Use measured inputs\n\nImplement the expected result.")
         (selection '(:location here :context current :execution direct :model-provider "Claude Code:sonnet"))
         source child session draft workspace takeover)
    (unwind-protect
        (save-window-excursion
          (make-directory checkout)
          (make-directory history)
          (write-region "[]" nil (file-name-concat history "fixture-session.json") nil 'silent)
          (test-niwa-plan-draft--git checkout "init" "-q")
          (write-region "original\n" nil (file-name-concat checkout "input.txt") nil 'silent)
          (setenv "NIWA_ACP_TEST_HISTORY" history)
          (setenv "NIWA_ACP_TEST_TRACE" trace)
          (setenv "NIWA_ACP_TEST_MISSING_CAP" "fork")
          (setq workspace (niwa-workspace-for-directory checkout))
          (niwa-tools-register)
          (niwa--define-presets)
          (cl-letf (((symbol-function 'niwa-note-draft-confirm) (lambda (&rest _) t))
                    ((symbol-function 'niwa--display-chat-buffer)
                     (lambda (buffer) (niwa--ensure-chat-preset buffer) buffer))
                    ((symbol-function 'niwa-session-naming-consider) #'ignore)
                    ((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                    ((symbol-function 'niwa-claude-code-launch)
                     (niwa-engine-test--claude-launch
                      (lambda (_system _mcp _model _effort &optional id _hook)
                        (if (or id takeover)
                            '(:meta ((fixtureSessionId . "fixture-fork")
                                     (responseMessageId . "implementation-answer")
                                     (responseText . "Implemented in the original checkout")
                                     (toolBatches . [[((name . "bash") (id . "implementation-check")
                                                          (args . ((command . "grep -Fxq original input.txt && pwd > implementation.cwd")
                                                                   (description . "Check implementation checkout"))))]])))
                          `(:meta ((responseMessageId . "planning-answer")
                                   (responseText . ,(format "<proposed_plan>\n%s\n</proposed_plan>\n" plan)))))))))
            (with-temp-buffer
              (setq-local default-directory checkout niwa--workspace workspace)
              (setq source (niwa-plan-draft)))
            (with-current-buffer source
              (setq session niwa--session draft (niwa-plan-mode-draft-root session))
              (niwa--submit-generated-turn "Native premise kept only in the initial prompt"))
            (niwa-test--await 10 "Native Plan did not settle"
              (and (not (niwa-turn-busy-p source)) (niwa-engine-external-history-p session t)))
            (should (plist-get (cadr (assoc 1 (niwa-session-prompt-index session))) :fork-point-id))
            (when foreign
              (setq takeover t niwa-claude-code-directory (file-name-concat parent "other-claude"))
              (write-region "[]" nil (file-name-concat history "fixture-fork.json") nil 'silent))
            (write-region "experiment\n" nil (file-name-concat draft "input.txt") nil 'silent)
            (set-window-buffer (selected-window) (buffer-local-value 'niwa--view-buffer source))
            (niwa-plan-mode--accept plan source session selection)
            (unless foreign
              (niwa-test--await 10 "Missing native fork capability was not reported"
                (plist-get (plist-get (niwa-session-plan-metadata session) :implementation-retry) :failure))
              (let ((record (plist-get (niwa-session-plan-metadata session) :implementation-retry)))
                (should (string-search "session/fork" (plist-get record :failure)))
                (should (plist-get record :fork-point-id)))
              (should (buffer-live-p source))
              (should-not (file-exists-p (file-name-concat history "fixture-fork.json")))
              (setenv "NIWA_ACP_TEST_MISSING_CAP" nil)
              (let ((restore (symbol-function 'niwa-session-persistence-restore)))
                (cl-letf (((symbol-function 'niwa-session-persistence-restore)
                           (lambda (path &optional reason &rest args)
                             (if (equal reason "fork")
                                 (error "Fixture child restore failed")
                               (apply restore path reason args)))))
                  (niwa-retry-plan-implementation session source)
                  (niwa-test--await 10 "Failed child restore was not reported"
                    (equal "Fixture child restore failed"
                           (plist-get (plist-get (niwa-session-plan-metadata session)
                                                 :implementation-retry) :failure)))))
              (niwa-test--await 5 "Failed child restore leaked its native history"
                (not (file-exists-p (file-name-concat history "fixture-fork.json"))))
              (let ((restore (symbol-function 'niwa-session-persistence-restore))
                    (find-live (symbol-function 'niwa-session-persistence-find-live-buffer))
                    (delete (symbol-function 'delete-directory))
                    published deletion-attempted)
                (cl-letf (((symbol-function 'niwa-session-persistence-restore)
                           (lambda (path &optional reason &rest args)
                             (if (equal reason "fork")
                                 (progn (setq published path) (error "Fixture child restore failed"))
                               (apply restore path reason args))))
                          ((symbol-function 'niwa-session-persistence-find-live-buffer)
                           (lambda (&rest args)
                             (when (and published (not deletion-attempted)) (signal 'quit nil))
                             (apply find-live args)))
                          ((symbol-function 'delete-directory)
                           (lambda (path &rest args)
                             (when (equal path published)
                               (setq deletion-attempted t)
                               (should inhibit-quit)
                               (signal 'file-error '("Fixture child deletion failed")))
                             (apply delete path args))))
                  (niwa-retry-plan-implementation session source)
                  (niwa-test--await 10 "Failed child deletion did not finish"
                    (and published (not (memq session niwa-claude-code-fork--sessions))))
                  (should (file-exists-p (file-name-concat history "fixture-fork.json")))
                  (should deletion-attempted)
                  (should (file-directory-p published))))
              (niwa-retry-plan-implementation session source))
            (niwa-test--await 10 "Native Plan did not hand off"
              (and (not (buffer-live-p source))
                   (setq child (buffer-local-value 'niwa--data-buffer (window-buffer)))))
            (niwa-test--await 10 "Native implementation did not settle"
              (not (niwa-turn-busy-p child)))
            (with-current-buffer child
              (should (equal checkout default-directory))
              (should-not (niwa-session-draft niwa--session))
              (should (equal "fixture-fork"
                             (plist-get (cdr (assoc "root" (niwa-session-external-conversations niwa--session))) :id)))
              (should (string-search "Implemented in the original checkout" (buffer-string))))
            (should (equal "original\n" (test-niwa-plan-draft--read (file-name-concat checkout "input.txt"))))
            (should (equal "experiment\n" (test-niwa-plan-draft--read (file-name-concat draft "input.txt"))))
            (ert-info ((with-current-buffer child (niwa-engine-test--evidence)))
              (should (file-exists-p (file-name-concat checkout "implementation.cwd"))))
            (should (equal (directory-file-name checkout)
                           (string-trim (test-niwa-plan-draft--read (file-name-concat checkout "implementation.cwd")))))
            (should-not (file-exists-p (file-name-concat draft "implementation.cwd")))
            (let* ((messages (mapcar (lambda (line) (json-parse-string line :object-type 'alist))
                                     (split-string (test-niwa-plan-draft--read trace) "\n" t)))
                   (method (lambda (item) (alist-get 'method item)))
                   (methods (mapcar method messages))
                   (fork (alist-get 'params (cl-find "session/fork" messages :key method :test #'equal)))
                   (resume (alist-get 'params (cl-find "session/resume" messages :key method :test #'equal)))
                   (state (json-parse-string (test-niwa-plan-draft--read (file-name-concat history "fixture-fork.json")))))
              (if foreign
                  (let* ((message (cl-find "session/prompt" messages :key method :test #'equal :from-end t))
                         (prompt (alist-get 'prompt (alist-get 'params message))))
                    (should-not fork)
                    (should-not resume)
                    (should (= 2 (cl-count "session/new" methods :test #'equal)))
                    (should (= 1 (length state)))
                    (should (string-search "Excerpt continuation" (aref state 0)))
                    (should (string-search "Native premise kept only" (aref state 0)))
                    (should (string-search (concat "Accepted plan:\n" plan)
                                           (mapconcat (lambda (block) (alist-get 'text block)) prompt "\n")))
                    (should (niwa-engine-external-history-p session t))
                    (let ((root (cdar (niwa-session-external-conversations
                                       (buffer-local-value 'niwa--session child)))))
                      (should (equal '(:turn 1 :detached t) (car (plist-get root :boundaries))))))
                (should (= 2 (cl-count "session/fork" methods :test #'equal)))
                (should (= 1 (cl-count "session/delete" methods :test #'equal)))
                (should (= 1 (cl-count "session/new" methods :test #'equal)))
                (should (equal (file-name-concat niwa-claude-code-directory "conversations")
                               (alist-get 'cwd fork)))
                (should (equal (alist-get 'cwd fork) (alist-get 'cwd resume)))
                (should (equal "fixture-fork" (alist-get 'sessionId resume)))
                (should (equal "planning-answer"
                               (alist-get 'messageId (alist-get 'fork (alist-get 'air
                                (alist-get 'jetbrains (alist-get '_meta fork)))))))
                (should (= 2 (length state)))
                (should (string-search "Native premise kept only" (aref state 0)))
                (should-not (string-search "Native premise kept only" (aref state 1)))))))
      (dolist (buffer (list source child))
        (when (buffer-live-p buffer) (niwa-chat-discard-buffers buffer)))
      (niwa-workspace-clear-registry)
      (delete-directory parent t))))

(niwa-deftest niwa-plan-draft/native-origin
  (:quiet t :doc "acceptance retries a blocked native fork, then continues the same history at the origin")
  (test-niwa-plan-draft--native-origin nil))

(niwa-deftest niwa-plan-draft/foreign-origin
  (:quiet t :doc "acceptance after takeover implements the accepted Plan with its transcript excerpt")
  (test-niwa-plan-draft--native-origin t))

(provide 'test-niwa-plan-draft)
;;; test-niwa-plan-draft.el ends here
