;;; niwa-session-replay-fixture.el --- Offline replay smoke fixture -*- lexical-binding: t; -*-

;;; Commentary:

;; Run only in the disposable batch process of scripts/test_session_replay.py.

;;; Code:

(require 'ert)
(require 'niwa-session-replay)
(require 'niwa-session-test-support)

(defun niwa-session-replay-fixture--controls ()
  "Check replay guards and detection of history and sidecar drift."
  (cl-letf (((symbol-function 'niwa-session-replay--run)
             (lambda (_dir _output) (read-directory-name "Resume in: "))))
    (should (equal (should-error (niwa-session-replay nil nil 0))
                   '(error "Unexpected interactive prompt"))))
  (cl-letf (((symbol-function 'niwa-session-replay--run)
             (lambda (_dir _output) (niwa-native--build))))
    (should (equal (should-error (niwa-session-replay nil nil 0))
                   '(error "Unexpected native build"))))
  (with-temp-buffer
    (insert (propertize "answer" 'gptel 'response))
    (let ((answer (niwa-session-replay--history (current-buffer))))
      (remove-text-properties (point-min) (point-max) '(gptel nil))
      (should-not (equal answer (niwa-session-replay--history (current-buffer)))))
    (put-text-property (point-min) (point-max) 'gptel '(tool . "one"))
    (let ((tool (niwa-session-replay--history (current-buffer))))
      (put-text-property (point-min) (point-max) 'gptel '(tool . "two"))
      (should-not (equal tool (niwa-session-replay--history (current-buffer))))))
  (let ((expected '(:reasoning-effort low :recovery-issues nil)))
    (niwa-session-replay--check-sidecar expected (copy-tree expected))
    (should-error (niwa-session-replay--check-sidecar
                   expected '(:reasoning-effort high :recovery-issues nil)))
    (should-error (niwa-session-replay--check-sidecar
                   expected '(:reasoning-effort low :recovery-issues
                              ((:id "model" :category "model" :message "Unavailable")))))))

(defun niwa-session-replay-fixture ()
  "Publish a released project session under the next command-line argument."
  (niwa-tools-register)
  (let* ((default-directory (file-name-as-directory (pop command-line-args-left)))
         (workspace (test-niwa-session-persistence--make-workspace default-directory))
         (source (expand-file-name "src/" default-directory))
         (session (niwa-session-create "main" workspace source))
         (child (niwa-agent-record--create
                 :id "worker" :path "/root/worker" :parent-path "/root"
                 :role "default" :activity 'idle
                 :configuration (test-niwa-session-persistence--agent-configuration)
                 :conversation-location "agents/team/worker.chat.org")))
    (make-directory source)
    (setf (niwa-session-preset-name session) 'niwa-standard)
    (with-temp-buffer
      (org-mode)
      (gptel-mode 1)
      ;; The replay scrolls both ways around the expanded tool row.
      (insert "* Inspect fixture\n"
              (propertize (apply #'concat (make-list 40 "Inspecting input.\n"))
                          'gptel 'response)
              "#+begin_tool (read :file_path \"fixture\")"
              (propertize (concat "\n(:name \"read\" :args (:file_path \"fixture\"))\n\n"
                                  (apply #'concat (make-list 80 "Fixture line.\n")))
                          'gptel '(tool . "fixture-read"))
              "\n#+end_tool\n" (propertize "Done.\n" 'gptel 'response))
      (niwa-session-artifacts-save session (current-buffer))
      (niwa-session-publication-publish
       session '((:path "agents/review.compact-test.chat.org"
                  :content "* Agent Task: review.compact-test\nAnswer before the fork.\n")
                 (:path "agents/team/worker.chat.org"
                  :content "* Agent Task: worker\nLatest answer.\n")
                 (:path "agents/team/worker.compact-0001.chat.org"
                  :content "* Agent Task: worker\nPrevious answer.\n")))
      ;; A fork retains historical transcripts without their registry entries.
      (setf (niwa-session-agent-registry session) (list (cons "/root/worker" child))
            (niwa-session-agent-transcripts session)
            '(("review.compact-test" :agent-path "/root/review.compact-test" :status completed
               :path "agents/review.compact-test.chat.org")
              ("worker" :agent-path "/root/worker" :status completed
               :path "agents/team/worker.chat.org")))
      (niwa-session-artifacts-save session (current-buffer) t)
      (niwa-session-persistence-lock-release (niwa-session-save-path session) session)))
  (niwa-session-replay-fixture--controls))

(provide 'niwa-session-replay-fixture)
;;; niwa-session-replay-fixture.el ends here
