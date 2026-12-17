;;; test-niwa-coordination-revision.el --- Delegated revision acceptance -*- lexical-binding: t -*-

;;; Commentary:
;; A fixture model composes bash and Delegate through live eval on each engine.
;; The named checkout, test output and report are effects of the worker turn.

;;; Code:

(require 'gptel-request)
(require 'json)
(require 'niwa-claude-code)
(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))

(defun niwa-coordination-revision-test--commit (repo message)
  "Commit the tracked test in REPO with MESSAGE and return the new SHA."
  (test-niwa-session-persistence--git repo "add" "check.sh")
  (test-niwa-session-persistence--git
   repo "-c" "user.name=Fixture" "-c" "user.email=fixture@example.invalid"
   "commit" "-qm" message)
  (test-niwa-session-persistence--git repo "rev-parse" "HEAD"))

(defun niwa-coordination-revision-test--script (sha checkout tip-output)
  "Build a worker form to test SHA at CHECKOUT, keeping TIP-OUTPUT as a control."
  (let* ((path (shell-quote-argument checkout))
         (command
          (concat (format "sh check.sh > %s; tip=$?; " (shell-quote-argument tip-output))
                  "test \"$tip\" -eq 23 || exit 1; "
                  (format "git worktree add -q --detach %s %s && cd %s || exit 1; "
                          path (shell-quote-argument sha) path)
                  "sh check.sh > check.out; tested=$?; "
                  "printf 'Tested SHA %s: exit %s; fix check.sh; output %s; tip exit %s.\n' "
                  "\"$(git rev-parse HEAD)\" \"$tested\" \"$(cat check.out)\" \"$tip\"")))
    (prin1-to-string
     `(let ((output (niwa-call-tool "bash" :command ,command
                                    :description "Test assigned Git revision")))
        (unless (string-match "Tested SHA [^\n]+" output)
          (error "Missing revision test output"))
        (niwa-call-tool "Delegate" :action "report" :summary (match-string 0 output))))))

(defun niwa-coordination-revision-test--exercise (engine)
  "Run a named revision task on ENGINE and observe the actual report."
  (niwa-coordination-test--with-workspace
    (let* ((repo (niwa-workspace-root workspace))
           (checkout (file-name-concat root "tested"))
           (tip-output (file-name-concat root "tip.out"))
           (trace (file-name-concat root "worker.jsonl"))
           (process-environment (cons (concat "NIWA_ACP_TEST_TRACE=" trace) process-environment))
           (niwa-claude-code-directory (file-name-concat root "claude"))
           (acp--shutdown-grace-period 0)
           (token (file-name-nondirectory root))
           (acp-p (eq engine 'acp))
           sha tip script dispatched requester owner-payloads)
      (test-niwa-session-persistence--git repo "init" "-q")
      (with-temp-file (file-name-concat repo "check.sh")
        (insert "printf '%s\\n' " (shell-quote-argument token) "\n"))
      (setq sha (niwa-coordination-revision-test--commit repo "fixed revision"))
      (with-temp-file (file-name-concat repo "check.sh")
        (insert "echo regression; exit 23\n"))
      (setq tip (niwa-coordination-revision-test--commit repo "regressed tip")
            script (niwa-coordination-revision-test--script sha checkout tip-output))
      (cl-labels ((transport (fsm)
                    (let* ((info (gptel-fsm-info fsm))
                           (owner-p (eq requester
                                        (niwa-request-session (plist-get info :niwa-request)))))
                      (when owner-p (push (format "%S" (plist-get info :data)) owner-payloads))
                      (if (and (not acp-p) (not dispatched) (not owner-p))
                          (progn
                            (setq dispatched t)
                            (niwa-coordination-test--transport fsm)
                            (run-at-time 0 nil
                                         (lambda ()
                                           (plist-put info :tool-use
                                                      (list (list :name "eval" :id "test-revision"
                                                                  :args (list :expression script))))
                                           (gptel--fsm-transition fsm 'TOOL))))
                        (let ((niwa-coordination-test--answers '("Noted.")))
                          (niwa-coordination-test--transport fsm))))))
        (cl-letf (((symbol-function 'gptel-curl-get-response) #'transport)
                  ((symbol-function 'gptel--url-get-response) #'transport)
                  ((symbol-function 'niwa-claude-code-unavailable-reason) #'ignore)
                  ((symbol-function 'niwa-claude-code-launch)
                   (niwa-engine-test--claude-launch
                    (lambda (&rest _)
                      `(:meta ((toolBatches . [[((name . "eval") (id . "test-revision")
                                                (args . ((expression . ,script))))]])
                               (responseText . "Done.")))))))
          (when acp-p
            (niwa-claude-code-register)
            (setq niwa-launch-menu '((niwa-implement "co-test:co-main" "Claude Code:sonnet"))))
          (setq requester (buffer-local-value 'niwa--session (niwa-coordination-chat workspace)))
          (should-not (equal sha tip))
          (should-not (file-exists-p checkout))
          (let* ((assignment (format "Run check.sh at %s and report the result and fix location." sha))
                 (request (niwa-coordination-delegate requester assignment
                            (and acp-p '(:model "Claude Code:sonnet"))))
                 (id (plist-get request :id))
                 (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
                 (report (format "Tested SHA %s: exit 0; fix check.sh; output %s; tip exit 23." sha token)))
            (niwa-test--await 10 "Requester did not receive the worker's measured report"
              (cl-some (lambda (payload) (string-search "Tested SHA " payload)) owner-payloads))
            (should (if acp-p
                        (cl-loop for line in (split-string (niwa-test--read-file trace) "\n" t)
                                 for frame = (json-parse-string line :object-type 'alist)
                                 thereis (and (equal "session/prompt" (alist-get 'method frame))
                                              (string-search assignment line)))
                      (cl-some (lambda (payload) (string-search assignment payload)) payloads)))
            (should (equal sha (test-niwa-session-persistence--git checkout "rev-parse" "HEAD")))
            (should (equal tip (test-niwa-session-persistence--git repo "rev-parse" "HEAD")))
            (should (equal (concat token "\n") (niwa-test--read-file (file-name-concat checkout "check.out"))))
            (should (equal "regression\n" (niwa-test--read-file tip-output)))
            (niwa-test--await 5 "Worker or report did not settle"
              (and (not (niwa-turn-busy-p task))
                   (eq 'delivered (plist-get (niwa-coordination--get workspace id) :status))))
            (niwa-coordination-replay requester)
            (should (= 1 (length (niwa-coordination-requests workspace))))
            (should (= 1 (niwa-session-turn-count (buffer-local-value 'niwa--session task))))
            (should (= 1 (cl-count-if (lambda (payload) (string-search report payload)) owner-payloads)))))))))

(niwa-deftest niwa-coordination/worker-tests-assigned-revision (:quiet t)
  ,test
  (test)
  :doc "worker runs the assigned revision through gptel"
  (niwa-coordination-revision-test--exercise 'gptel)
  :doc "worker runs the assigned revision through the ACP peer"
  (niwa-coordination-revision-test--exercise 'acp))

(provide 'test-niwa-coordination-revision)
;;; test-niwa-coordination-revision.el ends here
