;;; test-niwa-claude-code-stranded.el --- Stranded retained agents -*- lexical-binding: t -*-

;;; Commentary:
;; Real ACP agent turns for the agent liveness signal and for ending the
;; descendants of an agent whose parent consumed its final result.

;;; Code:

(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))
(require 'niwa-agent-control)
(require 'niwa-agents)
(require 'niwa-claude-code)
(require 'niwa-claude-code-session)
(require 'niwa-resource)
(require 'niwa-tool-fs-read)
(require 'niwa-tool-ui)

(defun niwa-stranded-test--row (session path)
  "Return PATH's activity row in SESSION."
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
  `[((name . "read") (id . ,(or id "read")) (args . ((file_path . ,file))))])

(niwa-deftest niwa-agent-control-list-agents/quiet-seconds (:quiet t)
  (niwa-engine-test--with-claude-session
    (let* ((file (file-name-concat root "evidence.txt"))
           (read (symbol-function 'niwa-tool-fs-read))
           held)
      (write-region "EVIDENCE" nil file nil 'silent)
      (setq-local gptel-system-prompt "Liveness fixture"
                  gptel-tools (mapcar (lambda (name) (niwa-tool-gptel-tool (niwa-tool-ensure name)))
                                      '("agent-start" "wait-for-mail" "read")))
      (unwind-protect
          (cl-letf (((symbol-function 'niwa-tool-fs-read)
                     (lambda (callback args) (setq held (cons callback args)) nil))
                    ((symbol-function 'niwa-claude-code-launch)
                     (niwa-stranded-test--launch
                      `(("/root"
                         . [[((name . "agent-start") (id . "spawn")
                              (args . ((task_name . "reader") (message . "Read twice."))))]
                            [((name . "wait-for-mail") (id . "wait") (args . ((timeout_ms . 30000))))]])
                        ("/root/reader"
                         . [,(niwa-stranded-test--read file "read-1") ,(niwa-stranded-test--read file "read-2")])))))
            (niwa--insert-user-turn "Delegate two reads")
            (niwa--send-request "Delegate two reads")
            (niwa-test--await 8 "The child's first read was not held" held)
            (let ((row (niwa-stranded-test--row session "/root/reader")))
              (should (equal "running" (plist-get row :activity)))
              (should (< (plist-get row :quiet_seconds) 5)))
            (let* ((attempt (niwa-resource-prepare 'read "sessions://current/agents/" (list :session session)))
                   (body (plist-get (niwa-resource-execute attempt) :result)))
              (should (string-match-p "^/root/reader .* running +quiet_seconds=[0-9]+" body))
              (should (string-match-p "^/root +default +running +cwd=" body)))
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
                (niwa-test--await 8 "The child's second read was not held" held))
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

(defun niwa-stranded-test--watch-timers (session)
  "Return SESSION's live stall-watch timers."
  (cl-remove-if-not (lambda (timer)
                      (and (eq (timer--function timer) #'niwa-agent-control--stall-tick)
                           (eq session (car (timer--args timer)))))
                    timer-list))

(niwa-deftest niwa-agent-control-stall-scan/reports-once-per-quiet-period (:quiet t)
  (niwa-engine-test--with-claude-session
    (let* ((file (file-name-concat root "evidence.txt"))
           (read (symbol-function 'niwa-tool-fs-read))
           (enqueue (symbol-function 'niwa-agent-control--enqueue))
           held notices)
      (write-region "EVIDENCE" nil file nil 'silent)
      (setq-local gptel-system-prompt "Stall fixture"
                  gptel-tools (mapcar (lambda (name) (niwa-tool-gptel-tool (niwa-tool-ensure name)))
                                      '("agent-start" "wait-for-mail" "read")))
      (unwind-protect
          (cl-letf (((symbol-function 'niwa-tool-fs-read)
                     (lambda (callback args) (setq held (cons callback args)) nil))
                    ((symbol-function 'niwa-agent-control--enqueue)
                     (lambda (session recipient record &rest more)
                       (push (cons recipient (plist-get record :payload)) notices)
                       (apply enqueue session recipient record more)))
                    ((symbol-function 'niwa-claude-code-launch)
                     (niwa-stranded-test--launch
                      `(("/root"
                         . [[((name . "agent-start") (id . "spawn")
                              (args . ((task_name . "reader") (message . "read."))))]
                            [((name . "wait-for-mail") (id . "wait") (args . ((timeout_ms . 30000))))]])
                        ("/root/reader" . [,(niwa-stranded-test--read file)])))))
            (niwa--insert-user-turn "Delegate a read")
            (niwa--send-request "Delegate a read")
            (niwa-test--await 8 "The child's Read was not held" held)
            ;; One timer serves the tree while a non-root turn is active.
            (should (assq session niwa-agent-control--stall-timers))
            (should (= 1 (length (niwa-stranded-test--watch-timers session))))
            (let* ((invocation (niwa-agent-record-invocation
                                (cdr (assoc "/root/reader" (niwa-session-agent-registry session)))))
                   (niwa-agent-stall-report-minutes 20))
              ;; Before its first progress a turn is measured from START, an
              ;; Emacs time value rather than a float.
              (should-not (floatp (niwa-agent-invocation-started-at invocation)))
              (setf (niwa-agent-invocation-progress-at invocation) nil)
              (niwa-stranded-test--later 1300
                (niwa-agent-control--stall-scan session))
              (should (= 1 (length notices)))
              (let ((text (cdr (car notices))))
                (should (string-match-p "Automated notice" text))
                (should (string-match-p "no tool call or streamed output for 22 min" text))
                (should (string-search "sessions://current/agents/" text))
                (should (string-match-p "address /root/reader" text)))
              (setq notices nil))
            ;; Direct scans never touch the timer; a stale callback cannot either.
            (let ((entry (assq session niwa-agent-control--stall-timers)))
              (dotimes (_ 3) (niwa-agent-control--stall-scan session))
              (niwa-agent-control--stall-tick session (list 'stale))
              (should (eq entry (assq session niwa-agent-control--stall-timers)))
              (should (= 1 (length (niwa-stranded-test--watch-timers session)))))
            (with-current-buffer (niwa-agent-record-conversation-buffer
                                  (cdr (assoc "/root/reader" (niwa-session-agent-registry session))))
              (run-hooks 'gptel-post-stream-hook))
            (let ((niwa-agent-stall-report-minutes 20))
              ;; Negative control: a fresh stamp is not quiet.
              (niwa-agent-control--stall-scan session)
              (should-not notices)
              (niwa-stranded-test--later 1300
                ;; Waits that await the user or that the agent chose are not stalls.
                (dolist (activity '(interaction-blocked waiting))
                  (let ((release (niwa-agent-control-block-turn session "/root/reader" activity)))
                    (niwa-agent-control--stall-scan session)
                    (funcall release)))
                (should-not notices)
                (niwa-agent-control--stall-scan session)
                (niwa-agent-control--stall-scan session)
                (should (= 1 (length notices)))
                (should (equal "/root" (car (car notices))))
                (should (string-match-p "/root/reader .*Last tool: read (still running)"
                                        (cdr (car notices))))
                ;; Fresh activity re-arms the report for the next quiet period.
                (with-current-buffer (niwa-agent-record-conversation-buffer
                                      (cdr (assoc "/root/reader" (niwa-session-agent-registry session))))
                  (run-hooks 'gptel-post-stream-hook))
                (niwa-agent-control--stall-scan session)
                (should (= 1 (length notices))))
              (niwa-stranded-test--later 2700
                (niwa-agent-control--stall-scan session)
                (should (= 2 (length notices))))
              ;; Disabled: no report, and the watch stops re-arming.
              (setq notices nil)
              (let ((niwa-agent-stall-report-minutes nil))
                (niwa-stranded-test--later 5000
                  (niwa-agent-control--stall-scan session)))
              (should-not notices))
            ;; The watch ends when the last non-root turn settles, not a tick later.
            (funcall read (car held) (cdr held))
            (niwa-test--await 8 "The delegated turn did not settle"
              (not (or (niwa-turn-busy-p buffer) (niwa-agent-control-active-turn-p session))))
            (should-not (assq session niwa-agent-control--stall-timers))
            (should-not (niwa-stranded-test--watch-timers session)))
        (niwa-agent-control-teardown-session session)))))

(niwa-deftest niwa-agent-control/finished-agent-ends-descendants (:quiet t)
  (niwa-engine-test--with-claude-session
    (let* ((file (file-name-concat root "evidence.txt"))
           (agent (symbol-function 'niwa-tool-ui--agent))
           (niwa-agent--default (copy-niwa-agent (niwa-agent-default)))
           held spawn-reply lead helper)
      ;; The lead spends its two samples on spawning and answering.  Without
      ;; the cap its answer would park until the helper finishes.
      (setf (niwa-agent-max-turns niwa-agent--default) 2)
      (write-region "EVIDENCE" nil file nil 'silent)
      (setq-local gptel-system-prompt "Stranded descendant fixture"
                  gptel-tools (mapcar (lambda (name) (niwa-tool-gptel-tool (niwa-tool-ensure name)))
                                      '("agent-start" "wait-for-mail" "read")))
      (unwind-protect
          (cl-letf (((symbol-function 'niwa-tool-fs-read)
                     (lambda (callback args) (setq held (cons callback args)) nil))
                    ((symbol-function 'niwa-tool-ui--agent)
                     (lambda (callback args)
                       (funcall agent
                                (if (equal (niwa-current-origin) "/root/lead")
                                    (lambda (&rest reply)
                                      (let ((data (plist-get (car reply) :render-data)))
                                        (if (equal (plist-get data :path) "/root/lead/helper")
                                            (setq spawn-reply (lambda () (apply callback reply)))
                                          (apply callback reply))))
                                  callback)
                                args)))
                    ((symbol-function 'niwa-claude-code-launch)
                     (niwa-stranded-test--launch
                      `(("/root"
                         . [[((name . "agent-start") (id . "spawn")
                              (args . ((task_name . "lead") (message . "Delegate and finish."))))]
                            [((name . "wait-for-mail") (id . "wait") (args . ((timeout_ms . 30000))))]])
                        ("/root/lead"
                         . [[((name . "agent-start") (id . "spawn")
                              (args . ((task_name . "helper") (message . "Read forever."))))]])
                        ("/root/lead/helper" . [,(niwa-stranded-test--read file)])))))
            (niwa--insert-user-turn "Delegate to a lead")
            (niwa--send-request "Delegate to a lead")
            ;; The lead must not finish before its helper is blocked in read.
            (niwa-test--await 8 "The helper's Read or spawn reply was not held"
              (and held spawn-reply))
            (setq lead (cdr (assoc "/root/lead" (niwa-session-agent-registry session)))
                  helper (cdr (assoc "/root/lead/helper" (niwa-session-agent-registry session))))
            (funcall (prog1 spawn-reply (setq spawn-reply nil)))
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
