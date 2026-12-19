;;; niwa-history-search-bench.el --- Saved grep wall time and stalls -*- lexical-binding: t -*-

;;; Commentary:

;; After `eask compile --strict', from the checkout in a fresh Bash subshell:
;;   export TMPDIR=$(mktemp -d)
;;   export HOME=$TMPDIR/home XDG_CONFIG_HOME=$TMPDIR/config XDG_CACHE_HOME=$TMPDIR/cache
;;   export XDG_DATA_HOME=$TMPDIR/data XDG_STATE_HOME=$TMPDIR/state
;;   mkdir "$HOME"; dir=$TMPDIR/fixture
;;   deps=(); for d in .eask/*/elpa/*/; do deps+=(-L "$d"); done
;;   for op in create root workspace; do
;;     "${EMACS:-emacs}" -Q --batch "${deps[@]}" -L . -L test --eval '(setq native-comp-jit-compilation nil)' \
;;       -l benchmark/niwa-history-search-bench.el \
;;       -f niwa-history-bench "$dir" "$op"
;;   done
;; Reuse the same fixture for each build: the digest includes exchange IDs.
;; Compare the first search and repeats separately.  Batch timer gaps include
;; both ends of grep, not redisplay or interactive command handling.

;;; Code:

(require 'niwa-history-test-helpers)
(require 'niwa-tools)
(require 'niwa-execution)
(require 'niwa-resource)
(require 'niwa-chat)
(require 'niwa-pipeline)

(defconst niwa-history-bench--size 83)
(defconst niwa-history-bench--id "long-history")

(defun niwa-history-bench--create (workspace)
  "Save one exchange with 90 tool results per segment in WORKSPACE."
  (pcase-let ((`(,session . ,buffer)
               (test-niwa-history-search--source workspace "long" "" niwa-history-bench--id))
              (result (string-join (make-list 80 (make-string 199 ?x)) "\n")))
    (unwind-protect
        (with-current-buffer buffer
          (dotimes (n niwa-history-bench--size)
            (goto-char (point-max))
            (niwa-request-begin session)
            (insert (format "Please inspect number %d.\n\n" n))
            (dotimes (i 90)
              (insert (propertize "Inspecting this file." 'gptel 'response)
                      "\n\n#+begin_tool (read :file_path \"example.py\")\n"
                      (propertize (concat "(:name \"read\" :args (:file_path \"example.py\"))\n\n" result "\n")
                                  'gptel (cons 'tool (format "tool-%d-%d" n i)))
                      "#+end_tool\n\n"))
            (insert (propertize (format "Saved answer canary-%d.\n\n" n) 'gptel 'response))
            (setf (niwa-session-turn-count session) (1+ n))
            (niwa-session-artifacts-save session buffer t)
            (niwa-request-end)
            (when (< (1+ n) niwa-history-bench--size)
              (niwa-session-artifacts-rotate-segment session buffer "Synthetic summary"))))
      (test-niwa-session-persistence--release-and-kill buffer session))))

(defun niwa-history-bench--grep (session address)
  "Time one grep from SESSION at ADDRESS, checking saved and live hits."
  (let* ((attempt (niwa-resource-prepare 'grep address (list :session session)))
         (niwa-resource-current-attempts (list (cons address attempt)))
         (gap 0.0) timer outcome)
    (garbage-collect)
    (let* ((start (float-time)) (last start))
      (unwind-protect
          (progn
            (setq timer (run-at-time 0 0.01 (lambda ()
                                             (let ((now (float-time)))
                                               (setq gap (max gap (- now last)) last now)))))
            (niwa-tool-fs-search-grep
             (lambda (value) (setq outcome value))
             (list :path address :pattern "canary-" :output_mode "content" :head_limit 200))
            (while (not outcome) (accept-process-output nil 0.01))
            (let ((end (float-time)) (text (plist-get outcome :result)))
              (dotimes (n niwa-history-bench--size)
                (cl-assert (string-search (format "canary-%d." n) text)))
              (cl-assert (eq (not (string-search "canary-live" text))
                             (string-prefix-p "workspace:" address)))
              (message "%s wall=%.3fs gap=%.3fs sha256=%s" address (- end start)
                       (max gap (- end last)) (secure-hash 'sha256 text))))
        (when timer (cancel-timer timer))
        (niwa-resource-discard-attempts (list attempt))))))

(defun niwa-history-bench ()
  "Consume a fixture directory and create, root or workspace from argv."
  (dolist (fn '(niwa-history-search-start niwa-transcript-segments
                niwa-session-artifacts-collect-prompts niwa-tool-fs-search-grep))
    (cl-assert (byte-code-function-p (symbol-function fn))))
  (let ((dir (pop command-line-args-left)) (op (pop command-line-args-left))
        (gc-cons-threshold (* 16 1024 1024)))
    (cl-assert (and noninteractive (member op '("create" "root" "workspace"))))
    (if (equal op "create")
        (progn
          (make-directory dir)
          (niwa-history-bench--create (test-niwa-session-persistence--make-workspace dir)))
      (cl-assert (file-directory-p dir))
      (let* ((workspace (test-niwa-session-persistence--make-workspace dir))
             (id niwa-history-bench--id)
             (session (niwa-session-create "long" workspace nil id))
             (observed (niwa-history-search--observed-root session id))
             (n (plist-get (cadr observed) :current-segment)))
        (cl-assert (= n niwa-history-bench--size))
        (with-temp-buffer
          (niwa-history-search-restore-artifact (car observed) (format "segment-%04d.chat.org" n))
          (setq-local niwa--session session)
          (setf (niwa-session-current-segment session) n
                (niwa-session-save-path session)
                (file-name-concat (niwa-session-artifacts-sessions-dir workspace) id))
          (niwa-session-set-root-buffer session (current-buffer))
          (goto-char (point-max))
          (insert "Unsaved canary-live.\n")
          (dotimes (_ 4)
            (niwa-history-bench--grep
             session (if (equal op "root") "sessions://current/history/root" "workspace://history/"))))))))

(provide 'niwa-history-search-bench)
;;; niwa-history-search-bench.el ends here
