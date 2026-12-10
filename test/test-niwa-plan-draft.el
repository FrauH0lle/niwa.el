;;; test-niwa-plan-draft.el --- Private Plan execution and handoff -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the shared draft through the Plan launch, tool and handoff entries.

;;; Code:

(require 'niwa-chat)
(require 'niwa-note-draft)
(require 'niwa-pipeline)
(require 'niwa-plan-handoff)
(require 'niwa-plan-mode)
(require 'niwa-prompt-index)
(require 'niwa-reminders)
(require 'niwa-sandbox)
(require 'niwa-session-persistence)
(require 'niwa-tool-exec)
(require 'niwa-tools)
(require 'niwa-workspace)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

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
            (setf (niwa-session-permission-mode niwa--session) 'full-auto
                  (niwa-session-sandbox-mode niwa--session) 'off)
            (let ((result (test-niwa-plan-draft--tool
                           "Bash" :command "cat fixture.cfg >> input.txt && make check && pwd"
                           :description "Build with saved fixture")))
              (ert-info ((format "Bash result: %S" result))
                (should (eq (plist-get result :status) 'success))
                (should (string-search (directory-file-name draft) (plist-get result :result)))))
            (when (plist-get (niwa-sandbox-probe draft) :available)
              (setf (niwa-session-permission-mode niwa--session) 'edits
                    (niwa-session-sandbox-mode niwa--session) 'required)
              (unwind-protect
                  (let ((result (test-niwa-plan-draft--tool
                                 "Bash" :command "make check > confined.log"
                                 :description "Build with required confinement")))
                    (ert-info ((format "Confined Bash result: %S" result))
                      (should (eq (plist-get result :status) 'success))
                      (should (file-exists-p (file-name-concat draft "confined.log")))))
                (setf (niwa-session-permission-mode niwa--session) 'full-auto
                      (niwa-session-sandbox-mode niwa--session) 'off)))
            (let ((result (test-niwa-plan-draft--tool
                           "ApplyPatch" :patch (concat "*** Begin Patch\n*** Add File: experiment.txt\n"
                                                        "+Draft only\n*** End Patch"))))
              (ert-info ((format "Patch result: %S" result))
                (should (eq (plist-get result :status) 'success))))
            (let ((original (file-name-concat checkout "input.txt")))
              (should-not (eq (plist-get (test-niwa-plan-draft--tool
                                          "Read" :file_path original) :status) 'success))
              (should-not (eq (plist-get
                               (test-niwa-plan-draft--tool
                                "ApplyPatch" :patch
                                (format (concat "*** Begin Patch\n*** Add File: not-applied.txt\n"
                                                "+Draft only\n*** Update File: %s\n@@\n-dirty seed\n+Unexpected\n"
                                                "*** End Patch") original))
                               :status) 'success))
              (should-not (file-exists-p (file-name-concat draft "not-applied.txt")))
              (should (equal "dirty seed\n" (test-niwa-plan-draft--read original))))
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
                  (selection '(:location here :context current :execution direct
                               :mode edits :model-provider "fixture:model")))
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
            (should (eq (default-toplevel-value 'niwa-permission-mode)
                        (niwa-session-permission-mode session)))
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

(provide 'test-niwa-plan-draft)
;;; test-niwa-plan-draft.el ends here
