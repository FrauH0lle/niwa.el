;;; test-niwa-claude-code-stranded.el --- Stranded retained agents -*- lexical-binding: t -*-

;;; Commentary:
;; Real ACP agent turns for the ListAgents liveness signal and for ending the
;; descendants of an agent whose parent consumed its final result.

;;; Code:

(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))
(require 'niwa-claude-code)
(require 'niwa-claude-code-session)
(require 'niwa-tool-fs-read)
(require 'niwa-tool-ui)

(defun niwa-stranded-test--row (session path)
  "Return PATH's ListAgents row in SESSION."
  (cl-find path (niwa-agent-control-list-agents session)
           :key (lambda (row) (plist-get row :path)) :test #'equal))

(defmacro niwa-stranded-test--later (seconds &rest body)
  "Run BODY with `float-time' reading SECONDS later than the real clock."
  (declare (indent 1))
  `(let ((real (symbol-function 'float-time)))
     (cl-letf (((symbol-function 'float-time)
                (lambda (&optional time)
                  (if time (funcall real time) (+ ,seconds (funcall real))))))
       ,@body)))

(defun niwa-stranded-test--launch (scripts)
  "Return a Claude launch whose tool batches come from SCRIPTS by origin."
  (niwa-engine-test--claude-launch
   (lambda (_system mcp _model _effort &optional _id hook)
     (ignore mcp)
     (let ((origin (niwa-current-origin)))
       (list :meta `((hookCommand . ,hook) (preToolHook . t)
                     (fixtureSessionId . ,origin)
                     (responseText . ,(format "%s complete" origin))
                     (toolBatches . ,(cdr (assoc origin scripts)))))))))

(defun niwa-stranded-test--read (file &optional id)
  "Return one tool batch reading FILE under tool call ID."
  `[((name . "Read") (id . ,(or id "read")) (args . ((file_path . ,file))))])

(niwa-deftest niwa-agent-control-list-agents/quiet-seconds (:quiet t)
  (niwa-engine-test--with-claude-session
    (let* ((file (file-name-concat root "evidence.txt"))
           (read (symbol-function 'niwa-tool-fs-read))
           held)
      (write-region "EVIDENCE" nil file nil 'silent)
      (setq-local gptel-system-prompt "Liveness fixture"
                  gptel-tools (mapcar (lambda (name) (niwa-tool-gptel-tool (niwa-tool-ensure name)))
                                      '("Agent" "WaitAgent" "Read")))
      (unwind-protect
          (cl-letf (((symbol-function 'niwa-tool-fs-read)
                     (lambda (callback args) (setq held (cons callback args)) nil))
                    ((symbol-function 'niwa-claude-code-launch)
                     (niwa-stranded-test--launch
                      `(("/root"
                         . [[((name . "Agent") (id . "spawn")
                              (args . ((task_name . "reader") (message . "Read twice."))))]
                            [((name . "WaitAgent") (id . "wait") (args . ((timeout_ms . 30000))))]])
                        ("/root/reader"
                         . [,(niwa-stranded-test--read file "read-1") ,(niwa-stranded-test--read file "read-2")])))))
            (niwa--insert-user-turn "Delegate two reads")
            (niwa--send-request "Delegate two reads")
            (niwa-test--await 8 "The child's first Read was not held" held)
            (let ((row (niwa-stranded-test--row session "/root/reader")))
              (should (equal "running" (plist-get row :activity)))
              (should (< (plist-get row :quiet_seconds) 5)))
            ;; The rendered roster shows the quiet time beside the activity.
            (let ((body (plist-get (niwa-tool-ui--render-list-agents
                                    "ListAgents" nil
                                    (plist-get (niwa-tool-ui--list-agents nil) :result) nil)
                                   :body)))
              (should (string-match-p "^/root/reader .* running  quiet [0-9]+s$" body))
              (should (string-match-p "^/root +default +running$" body)))
            (should-not (plist-member (niwa-stranded-test--row session "/root") :quiet_seconds))
            (niwa-stranded-test--later 600
              ;; A held tool call makes no progress: the quiet time keeps growing.
              (should (>= (plist-get (niwa-stranded-test--row session "/root/reader")
                                     :quiet_seconds)
                          600))
              ;; The next tool call is progress although the turn began 600 s ago.
              (let ((first held))
                (setq held nil)
                (funcall read (car first) (cdr first))
                (niwa-test--await 8 "The child's second Read was not held" held))
              (should (< (plist-get (niwa-stranded-test--row session "/root/reader")
                                    :quiet_seconds)
                         5)))
            (niwa-stranded-test--later 1200
              (should (>= (plist-get (niwa-stranded-test--row session "/root/reader")
                                     :quiet_seconds)
                          600))
              ;; Streamed model output alone is progress; ACP runs this hook per chunk.
              (with-current-buffer (niwa-agent-record-conversation-buffer
                                    (cdr (assoc "/root/reader"
                                                (niwa-session-agent-registry session))))
                (run-hooks 'gptel-post-stream-hook))
              (should (< (plist-get (niwa-stranded-test--row session "/root/reader")
                                    :quiet_seconds)
                         5)))
            (funcall read (car held) (cdr held))
            (niwa-test--await 8 "The delegated turn did not settle"
              (not (or (niwa-turn-busy-p buffer) (niwa-agent-control-active-turn-p session))))
            ;; An idle agent has no turn to be quiet in.
            (should-not (plist-member (niwa-stranded-test--row session "/root/reader")
                                      :quiet_seconds)))
        (niwa-agent-control-teardown-session session)))))

(niwa-deftest niwa-agent-control/finished-agent-ends-descendants (:quiet t)
  (niwa-engine-test--with-claude-session
    (let* ((file (file-name-concat root "evidence.txt"))
           held lead helper)
      (write-region "EVIDENCE" nil file nil 'silent)
      (setq-local gptel-system-prompt "Stranded descendant fixture"
                  gptel-tools (mapcar (lambda (name) (niwa-tool-gptel-tool (niwa-tool-ensure name)))
                                      '("Agent" "WaitAgent" "Read")))
      (unwind-protect
          (cl-letf (((symbol-function 'niwa-tool-fs-read)
                     (lambda (callback args) (setq held (cons callback args)) nil))
                    ((symbol-function 'niwa-claude-code-launch)
                     (niwa-stranded-test--launch
                      `(("/root"
                         . [[((name . "Agent") (id . "spawn")
                              (args . ((task_name . "lead") (message . "Delegate and finish."))))]
                            [((name . "WaitAgent") (id . "wait") (args . ((timeout_ms . 30000))))]])
                        ;; The lead finishes without waiting for its helper.
                        ("/root/lead"
                         . [[((name . "Agent") (id . "spawn")
                              (args . ((task_name . "helper") (message . "Read forever."))))]])
                        ("/root/lead/helper" . [,(niwa-stranded-test--read file)])))))
            (niwa--insert-user-turn "Delegate to a lead")
            (niwa--send-request "Delegate to a lead")
            (niwa-test--await 8 "The helper's Read was not held" held)
            (setq lead (cdr (assoc "/root/lead" (niwa-session-agent-registry session)))
                  helper (cdr (assoc "/root/lead/helper" (niwa-session-agent-registry session))))
            ;; The root consumes the lead's RESULT; the helper then ends.
            (niwa-test--await 8 "The finished lead's helper did not end"
              (not (or (niwa-turn-busy-p buffer) (niwa-agent-control-active-turn-p session))))
            (should (eq 'completed (niwa-agent-record-settled-outcome lead)))
            (should (eq 'interrupted (niwa-agent-record-settled-outcome helper)))
            (accept-process-output nil 0.2)
            ;; The finished lead never ran another turn for its helper's RESULT.
            (with-current-buffer (niwa-agent-record-conversation-buffer lead)
              (should-not (string-search niwa-agent-control--wake-prompt (buffer-string))))
            ;; The helper's RESULT stays unread with the finished lead, not waking it.
            (let ((result (cl-find "/root/lead/helper" (niwa-agent-record-mailbox lead)
                                   :key (lambda (message) (plist-get message :sender))
                                   :test #'equal)))
              (should (eq 'RESULT (plist-get result :type)))
              (should (plist-get result :held))
              (should-not (plist-get result :wake)))
            (should (eq 'idle (niwa-agent-record-activity lead)))
            (should-not (niwa-agent-control-active-turn-p session))
            (should (= 1 (niwa-session-turn-count session))))
        (niwa-agent-control-teardown-session session)))))

(provide 'test-niwa-claude-code-stranded)
;;; test-niwa-claude-code-stranded.el ends here
