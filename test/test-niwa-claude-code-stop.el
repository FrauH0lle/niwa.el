;;; test-niwa-claude-code-stop.el --- Native history restart stop -*- lexical-binding: t -*-

;;; Commentary:
;; An opt-in staged native edit stops a root at a tool boundary.  Only our own
;; acknowledged stop, a `hook_stopped' result and a successful `end_turn' confirm
;; a restart; everything else leaves the ordinary turn untouched.

;;; Code:

(require 'niwa-agent-exec)
(require 'niwa-goal)
(require 'niwa-pending-inputs)
(require 'niwa-claude-code)
(require 'niwa-claude-code-context)
(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))

(defconst niwa-claude-code-stop-test--batch '(:hook_event_name "PostToolBatch"))

(defun niwa-claude-code-stop-test--sdk (message)
  "Return the SDK notification carrying MESSAGE."
  `((method . "_claude/sdkMessage") (params . ((message . ,message)))))

(defun niwa-claude-code-stop-test--receipt (decision)
  "Return the SDK receipt of the hook reply DECISION."
  (niwa-claude-code-stop-test--sdk
   `((type . "system") (subtype . "hook_response") (hook_event . "PostToolBatch")
     (outcome . "success") (exit_code . 0)
     (stdout . ,(json-serialize decision :false-object :json-false)))))

(defun niwa-claude-code-stop-test--result (&optional reason error)
  "Return the SDK result with terminal REASON, failing when ERROR."
  (niwa-claude-code-stop-test--sdk
   `((type . "result") (subtype . "success") (terminal_reason . ,(or reason "hook_stopped"))
     (is_error . ,(if error t :json-false)))))

(defun niwa-claude-code-stop-test--sample (id input output &optional session)
  "Return SESSION's SDK assistant sample ID with INPUT and OUTPUT tokens."
  (let ((event (niwa-claude-code-stop-test--sdk
                `((type . "assistant")
                  (message . ((id . ,id) (model . "sonnet")
                              (usage . ((input_tokens . ,input) (cache_creation_input_tokens . 0)
                                        (cache_read_input_tokens . 0) (output_tokens . ,output)))))))))
    (setf (alist-get 'sessionId (alist-get 'params event)) session)
    event))

(defun niwa-claude-code-stop-test--usage-update ()
  "Return the adapter's usage update."
  '((method . "session/update")
    (params . ((update . ((sessionUpdate . "usage_update") (size . 1000000) (used . 105)))))))

(defun niwa-claude-code-stop-test--observe (request &rest notifications)
  "Feed NOTIFICATIONS to REQUEST like the admitted observer."
  (dolist (notification notifications)
    (niwa-claude-code--observe request notification)))

(defun niwa-claude-code-stop-test--stage (request &rest info)
  "Stage REQUEST's buffer and the opt-in edit, plus INFO."
  (setf (niwa-engine-info request)
        (append (list :buffer (current-buffer) :niwa-native-edit '(:staged t)) info)))

(defun niwa-claude-code-stop-test--stopped (decision)
  "Return non-nil when DECISION is our native restart stop."
  (and (eq :json-false (plist-get decision :continue))
       (string-prefix-p "Niwa restarts native history" (plist-get decision :stopReason))))

(defun niwa-claude-code-stop-test--run (request steps)
  "Request the stop on REQUEST, observe STEPS, then complete with a prompt end_turn.
Each step is a notification or a function of the stop decision returning one."
  (let ((decision (niwa-claude-code--control request niwa-claude-code-stop-test--batch)))
    (dolist (step steps)
      (niwa-claude-code--observe request (if (functionp step) (funcall step decision) step)))
    decision))

(defun niwa-claude-code-stop-test--finish (request &optional outcome)
  "Complete REQUEST's prompt with OUTCOME, default a reported end_turn."
  (cl-letf (((symbol-function 'niwa-claude-code-context-next-prompt)
             (lambda (_owner) (error "Restart must not ask for a normal next prompt"))))
    (niwa-claude-code--complete-prompt
     request (or outcome (list :status 'success :stop-reason "end_turn"
                               :tokens '(:input 100 :output 5 :cached 0 :cache 0))))))

(defun niwa-claude-code-stop-test--clean-steps ()
  "Return the receipts of a clean stop, as in the recorded transport."
  (list (niwa-claude-code-stop-test--sdk
         '((type . "system") (subtype . "hook_started") (hook_event . "PostToolBatch")))
        #'niwa-claude-code-stop-test--receipt
        ;; The fixture and real transport may repeat a receipt.
        #'niwa-claude-code-stop-test--receipt
        (niwa-claude-code-stop-test--usage-update)
        (niwa-claude-code-stop-test--result)))

(niwa-deftest niwa-claude-code--control/native-restart-eligibility (:quiet t)
  ,test
  (test)

  :doc "the native default and every other owner of the boundary never stop"
  (dolist (blocker '(edit-absent end-turn cancelled isolated input-pending
                          context-pending restoration-pending compacting declined))
    (niwa-engine-test--with-session
      (niwa-claude-code-stop-test--stage request)
      (pcase blocker
        ('edit-absent (setf (niwa-engine-info request)
                            (plist-put (niwa-engine-info request) :niwa-native-edit nil)))
        ('end-turn (setf (niwa-engine-info request)
                         (plist-put (niwa-engine-info request) :niwa-end-turn 'user-stop)))
        ('cancelled (setf (niwa-request-cancelled-p request) t))
        ('isolated (setf (niwa-engine-info request)
                         (plist-put (niwa-engine-info request) :niwa-native-isolated t)))
        ('input-pending (setf (niwa-engine-info request)
                              (plist-put (niwa-engine-info request) :niwa-claude-input-pending '(:x t))))
        ('context-pending (setf (niwa-engine-info request)
                                (plist-put (niwa-engine-info request) :niwa-claude-context-pending '(:x t))))
        ('restoration-pending (setf (niwa-engine-info request)
                                    (plist-put (niwa-engine-info request)
                                               :niwa-claude-restoration-pending '(:x t))))
        ('compacting (setf (niwa-engine-info request)
                           (plist-put (niwa-engine-info request) :niwa-acp-compactions
                                      (list (cons "c1" (list :terminal nil))))))
        ('declined (setf (niwa-engine-info request)
                         (plist-put (niwa-engine-info request) :niwa-native-restart-declined t))))
      (ert-info ((format "blocker=%S" blocker))
        (let ((decision (cl-letf (((symbol-function 'niwa-claude-code-context-prepare) #'ignore))
                          (niwa-claude-code--control request niwa-claude-code-stop-test--batch))))
          (should-not (niwa-claude-code-stop-test--stopped decision))
          (should-not (plist-get (niwa-engine-info request) :niwa-native-stop))))))

  :doc "an eligible boundary stops before context preparation and keeps pending events"
  (niwa-engine-test--with-session
    (niwa-claude-code-stop-test--stage request)
    (niwa-reminders-queue-turn-event buffer 'goal-budget "BUDGET-EVENT-5521")
    (niwa-session-enqueue-pending-input
     session 'steering
     (list :input "STEER" :model-input "STEER" :transcript-payload "STEER"
           :request-id (niwa-request-id request)))
    (let ((prepared 0) decision)
      (cl-letf (((symbol-function 'niwa-claude-code-context-prepare)
                 (lambda (&rest _) (cl-incf prepared) nil)))
        (setq decision (niwa-claude-code--control request niwa-claude-code-stop-test--batch)))
      (should (niwa-claude-code-stop-test--stopped decision))
      (should (= 0 prepared))
      (should-not (plist-get (niwa-engine-info request) :niwa-claude-context-pending))
      (should (eq 'requested (plist-get (plist-get (niwa-engine-info request) :niwa-native-stop)
                                        :stage)))
      ;; The message and the event still wait for the fresh prompt.
      (should (= 1 (length (niwa-session-pending-steering session))))
      (should (string-search "BUDGET-EVENT-5521"
                             (format "%S" (plist-get (niwa-reminders--stage-turn-events buffer)
                                                     :entries)))))))

(niwa-deftest niwa-claude-code--complete-prompt/native-restart (:quiet t)
  ,test
  (test)

  :doc "our acknowledged stop, hook_stopped and end_turn confirm and retain the edit"
  (niwa-engine-test--with-session
    (niwa-claude-code-stop-test--stage request)
    (niwa-claude-code-stop-test--observe
     request (niwa-claude-code-stop-test--sample "m1" 100 5))
    (niwa-claude-code-stop-test--run request (niwa-claude-code-stop-test--clean-steps))
    (let ((outcome (niwa-claude-code-stop-test--finish request)))
      (should-not (plist-get outcome :next-prompt))
      (should (plist-get (niwa-engine-info request) :niwa-native-restart))
      (should (plist-get (niwa-engine-info request) :niwa-native-edit))
      (should (plist-get (plist-get (niwa-engine-info request) :niwa-native-stop) :confirmed))))

  :doc "unconfirmed termination never authorizes another prompt, even on the old connection"
  (dolist (case '(wrong-reason other-hook no-ack-result completed-result error-result
                               work-after-ack tool-update stop-reason interrupted error))
    (niwa-engine-test--with-session
      (niwa-claude-code-stop-test--stage request)
      (let* ((steps
              (pcase case
                ('wrong-reason
                 (list (lambda (_) (niwa-claude-code-stop-test--receipt
                                    '(:continue :json-false :stopReason "bridge timeout")))
                       (niwa-claude-code-stop-test--result)))
                ('other-hook
                 (list (niwa-claude-code-stop-test--sdk
                        '((type . "system") (subtype . "hook_response") (hook_event . "PreToolUse")
                          (outcome . "success") (exit_code . 0) (stdout . "{}")))
                       #'niwa-claude-code-stop-test--receipt
                       (niwa-claude-code-stop-test--result)))
                ('no-ack-result (list (niwa-claude-code-stop-test--result)))
                ('completed-result (list #'niwa-claude-code-stop-test--receipt
                                         (niwa-claude-code-stop-test--result "completed")))
                ('error-result (list #'niwa-claude-code-stop-test--receipt
                                     (niwa-claude-code-stop-test--result nil t)))
                ('work-after-ack (list #'niwa-claude-code-stop-test--receipt
                                       (niwa-claude-code-stop-test--sample "late" 1 1)
                                       (niwa-claude-code-stop-test--result)))
                ('tool-update (list #'niwa-claude-code-stop-test--receipt
                                    '((method . "session/update")
                                      (params . ((update . ((sessionUpdate . "tool_call")
                                                            (toolCallId . "t1"))))))
                                    (niwa-claude-code-stop-test--result)))
                (_ (niwa-claude-code-stop-test--clean-steps))))
             (outcome (list :status (if (eq case 'interrupted) 'interrupted
                                      (if (eq case 'error) 'error 'success))
                            :stop-reason (if (eq case 'stop-reason) "max_tokens" "end_turn")
                            :tokens '(:input 100 :output 5 :cached 0 :cache 0))))
        (niwa-claude-code-stop-test--run request steps)
        (ert-info ((format "case=%S" case))
          (let ((result (cl-letf (((symbol-function 'niwa-claude-code-context-next-prompt) #'ignore))
                          (niwa-claude-code--complete-prompt request outcome))))
            (should-not (plist-get (niwa-engine-info request) :niwa-native-restart))
            (should-not (plist-get (niwa-engine-info request) :niwa-native-stop))
            (should (plist-get (niwa-engine-info request) :niwa-native-restart-declined))
            (should-not (plist-get result :next-prompt))
            ;; And the stop is never requested again.
            (should-not (niwa-claude-code-stop-test--stopped
                         (cl-letf (((symbol-function 'niwa-claude-code-context-prepare) #'ignore))
                           (niwa-claude-code--control request niwa-claude-code-stop-test--batch)))))))))

  :doc "a user stop or cancellation after our stop wins over the restart"
  (dolist (case '(end-turn cancelled))
    (niwa-engine-test--with-session
      (niwa-claude-code-stop-test--stage request)
      (niwa-claude-code-stop-test--run request (niwa-claude-code-stop-test--clean-steps))
      (if (eq case 'end-turn)
          (setf (niwa-engine-info request)
                (plist-put (niwa-engine-info request) :niwa-end-turn 'user-stop))
        (setf (niwa-request-cancelled-p request) t))
      (ert-info ((format "case=%S" case))
        (let ((outcome (cl-letf (((symbol-function 'niwa-claude-code-context-next-prompt) #'ignore))
                         (niwa-claude-code--complete-prompt
                          request (list :status 'success :stop-reason "end_turn" :tokens '(:input 1 :output 1))))))
          (should-not (plist-get (niwa-engine-info request) :niwa-native-restart))
          (should-not (plist-get outcome :next-prompt))))))

  :doc "the native default is unchanged: next prompt comes from context delivery"
  (niwa-engine-test--with-session
    (setf (niwa-engine-info request) (list :buffer buffer))
    (let ((outcome (cl-letf (((symbol-function 'niwa-claude-code-context-next-prompt)
                              (lambda (_owner) [((type . "text") (text . "Next"))])))
                     (niwa-claude-code--complete-prompt
                      request (list :status 'success :stop-reason "end_turn" :tokens '(:input 1 :output 1))))))
      (should (plist-get outcome :next-prompt))
      (should-not (plist-get (niwa-engine-info request) :niwa-native-restart))
      (should-not (plist-member (niwa-engine-info request) :niwa-native-restart-declined))))

  :doc "hook stops keep the observed usage floor even without a context edit"
  (niwa-engine-test--with-session
    (setq-local niwa-compaction t)
    (setf (niwa-engine-info request) (list :buffer buffer))
    (niwa-claude-code-stop-test--observe
     request (niwa-claude-code-stop-test--sample "m1" 100 5)
     (niwa-claude-code-stop-test--sample "m2" 100 5)
     (niwa-claude-code-stop-test--result))
    (let ((next t))
      (cl-letf (((symbol-function 'niwa-claude-code-context-next-prompt)
                 (lambda (_owner) (when next (setq next nil) [((type . "text") (text . "Continue"))]))))
        (let ((first (niwa-claude-code--complete-prompt
                      request '(:status success :tokens (:input 100 :output 11 :cached 0)))))
          (should (= 200 (plist-get (plist-get first :tokens) :input)))
          (should (= 11 (plist-get (plist-get first :tokens) :output)))
          (should (= 200 (plist-get (cdr (niwa-claude-code-usage-meter-reading request)) :input))))
        (niwa-claude-code-stop-test--observe request (niwa-claude-code-stop-test--sample "m3" 50 5))
        (niwa-claude-code--complete-prompt request '(:status success :tokens (:input 40 :output 4 :cached 0)))
        (should (= 240 (plist-get (plist-get (niwa-engine-info request) :tokens-full) :input)))
        (should (= 15 (plist-get (plist-get (niwa-engine-info request) :tokens-full) :output))))))

  :doc "a failed prompt never confirms and is not retried"
  (niwa-engine-test--with-session
    (niwa-claude-code-stop-test--stage request)
    (niwa-claude-code-stop-test--run request (niwa-claude-code-stop-test--clean-steps))
    (niwa-claude-code--complete-prompt request '(:status error :message "boom"))
    (should-not (plist-get (niwa-engine-info request) :niwa-native-restart))
    (should-error (niwa-claude-code-prepare-restart request))))

(niwa-deftest niwa-claude-code-prepare-restart (:quiet t)
  (let ((niwa-claude-code-usage--windows (make-hash-table :test #'equal)))
    ,test)
  (test)

  :doc "unconfirmed requests are refused"
  (niwa-engine-test--with-session
    (niwa-claude-code-stop-test--stage request)
    (should-error (niwa-claude-code-prepare-restart request)))

  :doc "usage folds once into the base, per-prompt state clears and the meter retires"
  (niwa-engine-test--with-session
    (setq-local niwa-compaction t niwa-user-dir root)
    (niwa-claude-code-stop-test--stage
     request :niwa-claude-observations '(old) :niwa-claude-input-commit #'ignore)
    (niwa-claude-code-stop-test--observe
     request (niwa-claude-code-stop-test--usage-update)
     (niwa-claude-code-stop-test--sample "m1" 100 5 "old")
     (niwa-claude-code-stop-test--sample "m2" 100 5 "old")
     '((method . "_niwa/compactPolicy")
       (params . ((sessionId . "old") (id . "m2") (model . "sonnet")
                  (enabled . t) (sampled . t) (ahead . nil)
                  (buffers . [33000]) (raw . 400000) (threshold . 367000)))))
    (should (= 367000 (plist-get (cdr (niwa-claude-code-usage-meter-reading request)) :window)))
    (niwa-claude-code-stop-test--run request (niwa-claude-code-stop-test--clean-steps))
    ;; The recorded stopped prompt reports one sample's usage for two samples.
    (niwa-claude-code-stop-test--finish request)
    (should (equal '(:input 200 :output 10 :cached 0 :cache 0)
                   (seq-take (plist-get (niwa-engine-info request) :tokens-full) 8)))
    (niwa-claude-code-prepare-restart request)
    (let ((info (niwa-engine-info request)))
      (should (= 200 (plist-get (plist-get info :niwa-claude-usage-base) :input)))
      (should (= 10 (plist-get (plist-get info :niwa-claude-usage-base) :output)))
      (should (equal '(("old" . "m2") ("old" . "m1"))
                     (seq-take (plist-get info :niwa-claude-finished-samples) 2)))
      (should-not (plist-get info :niwa-claude-sample-usage))
      (should-not (plist-get info :niwa-claude-prompt-usage))
      (should (plist-get info :niwa-usage-pending))
      (should-not (plist-get info :niwa-claude-observations))
      (dolist (key '(:niwa-native-stop :niwa-claude-input-pending :niwa-claude-input-commit
                     :niwa-claude-context-pending :niwa-claude-restoration-pending))
        (should-not (plist-get info key)))
      ;; The confirmation and the staged edit stay for the relauncher.
      (should (plist-get info :niwa-native-restart))
      (should (plist-get info :niwa-native-edit)))
    ;; The stale context is retired; totals and the turn count are kept.
    (should-not (niwa-claude-code-usage-meter-reading request))
    ;; The same ID counts again only in the new conversation, with the same model window.
    (niwa-claude-code-stop-test--observe
     request (niwa-claude-code-stop-test--sample "m2" 100 5 "old")
     (niwa-claude-code-stop-test--sample "m2" 40 2 "new")
     (niwa-claude-code-stop-test--sample "m2" 40 2 "new"))
    (should (= 240 (plist-get (plist-get (niwa-engine-info request) :tokens-full) :input)))
    (let ((sum (cdr (niwa-claude-code-usage-meter-reading request))))
      (should (= 3 (plist-get sum :turn)))
      (should (= 40 (plist-get sum :context)))
      (should (= 367000 (plist-get sum :window)))
      (should-not (plist-get sum :capacity))
      (should (= 240 (plist-get sum :input)))
      (should (= 12 (plist-get sum :output)))
      (should (= 0 (plist-get sum :cached))))))

;;; Boundary races

(defun niwa-claude-code-stop-test--queued ()
  "Return the text of the turn events queued in the current buffer."
  (format "%S" (plist-get (niwa-reminders--stage-turn-events (current-buffer)) :entries)))

(niwa-deftest niwa-claude-code--control/native-edit-boundaries (:quiet t)
  ,test
  (test)

  :doc "goal warnings are queued even when the same batch stops"
  (niwa-engine-test--with-session
    (niwa-claude-code-stop-test--stage request)
    (cl-letf (((symbol-function 'niwa-goal-tool-result-budget-warnings)
               (lambda (&rest _) (list (list :key 'goal-budget :body "BUDGET-WARNING-3317")))))
      (should (niwa-claude-code-stop-test--stopped
               (niwa-claude-code--control request niwa-claude-code-stop-test--batch))))
    (should (string-search "BUDGET-WARNING-3317" (niwa-claude-code-stop-test--queued)))
    ;; Once, not again by a second path.
    (should (= 1 (length (seq-filter
                          (lambda (e) (string-search "BUDGET-WARNING-3317" (format "%S" e)))
                          (plist-get (niwa-reminders--stage-turn-events (current-buffer)) :entries))))))

  :doc "an edit ineligible at its first boundary is dropped with the normal notice, once"
  (niwa-engine-test--with-session
    (niwa-claude-code-stop-test--stage
     request :niwa-claude-context-pending '(:route hook))
    (let (seen)
      (cl-letf (((symbol-function 'niwa-claude-code-context-prepare)
                 (lambda (&rest _) (setq seen (niwa-claude-code-stop-test--queued)) nil)))
        (should-not (niwa-claude-code-stop-test--stopped
                     (niwa-claude-code--control request niwa-claude-code-stop-test--batch)))
        ;; Dropped and queued before context preparation ran.
        (should (string-search "did not apply" seen))
        (should-not (plist-get (niwa-engine-info request) :niwa-native-edit))
        ;; Later boundaries never retry it, even once nothing else blocks.
        (setf (niwa-engine-info request)
              (plist-put (niwa-engine-info request) :niwa-claude-context-pending nil))
        (should-not (niwa-claude-code-stop-test--stopped
                     (niwa-claude-code--control request niwa-claude-code-stop-test--batch)))
        (should-not (plist-get (niwa-engine-info request) :niwa-native-stop)))))

  :doc "a declined stop drops the old edit on the next boundary instead of retrying it"
  (niwa-engine-test--with-session
    (niwa-claude-code-stop-test--stage request :niwa-native-restart-declined t)
    (cl-letf (((symbol-function 'niwa-claude-code-context-prepare) #'ignore))
      (should-not (niwa-claude-code-stop-test--stopped
                   (niwa-claude-code--control request niwa-claude-code-stop-test--batch))))
    (should-not (plist-get (niwa-engine-info request) :niwa-native-edit))
    (should (string-search "did not apply" (niwa-claude-code-stop-test--queued))))

  :doc "a stop under way keeps its edit and never stops twice"
  (niwa-engine-test--with-session
    (niwa-claude-code-stop-test--stage request)
    (should (niwa-claude-code-stop-test--stopped
             (niwa-claude-code--control request niwa-claude-code-stop-test--batch)))
    (cl-letf (((symbol-function 'niwa-claude-code-context-prepare) #'ignore))
      (should-not (niwa-claude-code-stop-test--stopped
                   (niwa-claude-code--control request niwa-claude-code-stop-test--batch))))
    (should (plist-get (niwa-engine-info request) :niwa-native-edit))
    (should-not (string-search "did not apply" (niwa-claude-code-stop-test--queued))))

  :doc "a compaction hook or boundary forbids edits even for one already staged"
  (dolist (how '(hook boundary))
    (niwa-engine-test--with-session
      (niwa-claude-code-stop-test--stage request)
      (cl-letf (((symbol-function 'niwa-claude-code-context-restore) #'ignore)
                ((symbol-function 'niwa-claude-code-context-prepare) #'ignore))
        (if (eq how 'hook)
            (niwa-claude-code--control request '(:hook_event_name "SessionStart" :source "compact"))
          (niwa-claude-code--observe
           request (niwa-claude-code-stop-test--sdk
                    '((type . "system") (subtype . "compact_boundary")))))
        (ert-info ((format "how=%S" how))
          (should (plist-get (niwa-engine-info request) :niwa-native-no-edit))
          (should-not (niwa-claude-code-stop-test--stopped
                       (niwa-claude-code--control request niwa-claude-code-stop-test--batch)))
          (should-not (plist-get (niwa-engine-info request) :niwa-native-edit))
          (should (string-search "did not apply" (niwa-claude-code-stop-test--queued)))))))

  :doc "an opted-in root marks each completed boundary with one nonadvancing marker"
  (dolist (mode '(t legacy))
    (niwa-engine-test--with-session
      (setq-local niwa-compaction mode)
      (insert "history\n")
      (setf (niwa-engine-info request) (list :buffer buffer))
      (cl-letf (((symbol-function 'niwa-claude-code-context-prepare) #'ignore))
        (niwa-claude-code--control request niwa-claude-code-stop-test--batch)
        (ert-info ((format "mode=%S" mode))
          (if (not (eq mode t))
              (should-not (plist-get (niwa-engine-info request) :niwa-native-edit-limit))
            (let* ((first (plist-get (niwa-engine-info request) :niwa-native-edit-limit))
                   (end (marker-position first)))
              (should (markerp first))
              (should (= (point-max) (marker-position first)))
              (goto-char (point-max))
              (insert "next batch\n")
              (should (= end (marker-position first)))
              (niwa-claude-code--control request niwa-claude-code-stop-test--batch)
              (let ((second (plist-get (niwa-engine-info request) :niwa-native-edit-limit)))
                (should (= (point-max) (marker-position second)))
                (should-not (marker-position first))))))))
    ;; Isolated workloads and non-requests never gain a limit.
    (niwa-engine-test--with-session
      (setq-local niwa-compaction t)
      (setf (niwa-engine-info request) (list :buffer buffer :niwa-native-isolated t))
      (cl-letf (((symbol-function 'niwa-claude-code-context-prepare) #'ignore))
        (niwa-claude-code--control request niwa-claude-code-stop-test--batch))
      (should-not (plist-get (niwa-engine-info request) :niwa-native-edit-limit)))))

(niwa-deftest niwa-claude-code--observe/edit-boundary (:quiet t)
  (niwa-engine-test--with-session
    (setq-local niwa-compaction t)
    (insert "Input")
    (let* ((content [((type . "text") (text . "Input"))])
           (receipt (niwa-claude-code-stop-test--sdk
                     `((type . "user") (message . ((role . "user") (content . ,content)))))))
      (setf (niwa-engine-info request)
            (list :buffer buffer :niwa-claude-input-pending
                  (list :content content :commit (lambda () (insert " received")))))
      (niwa-claude-code--observe request receipt)
      (let ((end (point)))
        (should (string-suffix-p " received" (buffer-string)))
        (insert "unfinished")
        (niwa-claude-code--observe request receipt)
        (should (= end (plist-get (niwa-engine-info request) :niwa-native-edit-limit)))))))

(niwa-deftest niwa-claude-code--observe/restoration-boundary (:quiet t)
  (niwa-engine-test--with-session
    (setq-local niwa-compaction t)
    (insert "Input")
    (let* ((content [((type . "text") (text . "Input"))])
           (receipt (niwa-claude-code-stop-test--sdk
                     `((type . "user") (message . ((role . "user") (content . ,content)))))))
      (setf (niwa-engine-info request)
            (list :buffer buffer :position (point-max-marker) :niwa-claude-restoration-pending
                  (list :route 'prompt :content content :transcript "Restored")))
      (niwa-claude-code--observe request receipt)
      (should (string-search "Restored" (buffer-string)))
      (should (= (point-max) (plist-get (niwa-engine-info request) :niwa-native-edit-limit))))))

(provide 'test-niwa-claude-code-stop)
;;; test-niwa-claude-code-stop.el ends here
