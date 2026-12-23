;;; test-niwa-claude-code-usage.el --- Native usage completeness -*- lexical-binding: t -*-

;;; Commentary:
;; Missing prompt/sample counters must stay unknown across continuations.

;;; Code:

(require 'niwa-claude-code)
(require 'niwa-claude-code-context)
(require 'niwa-claude-code-usage)
(require 'niwa-meter-pricing)
(require 'niwa-reminders)
(require 'niwa-utilities)
(require 'niwa-engine-test-support
         (file-name-concat
          (file-name-directory (or load-file-name buffer-file-name)) "niwa-engine-test-support"))

(niwa-deftest niwa--send-request/claude-continuation-unknown-usage (:quiet t)
  (niwa-engine-test--with-claude-session
    (let* ((niwa-goal-token-budget 100)
           (goal (niwa-goal-create "Complete both prompts" :session session))
           (next t) outcomes)
      (setq-local gptel-system-prompt "Continuation usage fixture" gptel-tools nil)
      (cl-letf (((symbol-function 'niwa-claude-code-launch)
                 (niwa-engine-test--claude-launch
                  (lambda (_system mcp _model _effort &optional id _hook)
                    (list :complete-prompt (lambda (owner outcome)
                                             (push (copy-tree outcome) outcomes)
                                             (niwa-claude-code--complete-prompt owner outcome))
                          :meta '((promptResponse . ((stopReason . "end_turn")
                                                     (usage . ((inputTokens . 10) (cachedWriteTokens . 0) (outputTokens . 5)))))
                                  (continuationPrompts . [((promptResponse . ((stopReason . "end_turn"))))]))))))
                ((symbol-function 'niwa-claude-code-context-next-prompt)
                 (lambda (_owner) (when next (setq next nil) [((type . "text") (text . "Continue"))])))
                ((symbol-function 'niwa-goal--schedule-continuation) #'ignore))
        (niwa--insert-user-turn "Do both prompts")
        (niwa--send-request "Do both prompts")
        (niwa-test--await 5 "Continuation usage fixture did not settle"
          (not (niwa-turn-busy-p buffer))))
      (should (eq 'success (plist-get (niwa-engine-info request) :niwa-acp-outcome)))
      (should (= 15 (niwa-goal-tokens-used goal)))
      (ert-info ((format "outcomes=%S, next=%S" outcomes next))
        (should (plist-get (niwa-engine-info request) :niwa-usage-incomplete)))
      (should (plist-get (niwa-engine-info request) :niwa-acp-prompted))
      (should (niwa-goal-tokens-incomplete-p goal))
      (should (eq 'budget-limited (niwa-goal-status goal)))
      (should (niwa-goal-tokens-incomplete-p
               (niwa-session-codec--goal-from-plist
                (plist-get (niwa-session-codec-read
                            (niwa-session-artifacts-sidecar-path (niwa-session-save-path session))) :goal)))))))

(niwa-deftest niwa-claude-code--complete-prompt/usage ()
  ,test
  (test)

  :doc "a later unknown prompt cannot inherit completeness from a prior prompt"
  (let ((owner (gptel-make-fsm :info nil)) (next t))
    (cl-letf (((symbol-function 'niwa-claude-code-context-next-prompt)
               (lambda (_owner) (when next (setq next nil) [((type . "text") (text . "Continue"))]))))
      (niwa-claude-code--complete-prompt owner '(:status success :tokens (:input 10 :output 5)))
      (should-not (plist-get (niwa-engine-info owner) :niwa-usage-incomplete))
      (should (equal '(:input 10 :output 5)
                     (plist-get (niwa-engine-info owner) :niwa-claude-usage-base)))
      (should (plist-get (niwa-engine-info owner) :niwa-usage-pending))
      (niwa-claude-code--complete-prompt owner '(:status success))
      (should (plist-get (niwa-engine-info owner) :niwa-usage-incomplete))
      (should (equal '(:input 10 :output 5) (plist-get (niwa-engine-info owner) :tokens-full)))))

  :doc "later complete counters add to known lower bounds without repairing an unknown earlier prompt"
  (let ((owner (gptel-make-fsm :info nil)) (next t))
    (cl-letf (((symbol-function 'niwa-claude-code-context-next-prompt)
               (lambda (_owner) (when next (setq next nil) [((type . "text") (text . "Continue"))]))))
      (niwa-claude-code--complete-prompt owner '(:status success :tokens (:input 12)))
      (niwa-claude-code--complete-prompt owner '(:status success :tokens (:input 20 :output 5)))
      (should (plist-get (niwa-engine-info owner) :niwa-usage-incomplete))
      (should-not (plist-get (niwa-engine-info owner) :niwa-usage-pending))
      (should (equal '(:input 32 :output 5) (plist-get (niwa-engine-info owner) :tokens-full)))))

  :doc "SDK and terminal fields jointly establish current prompt completeness"
  (dolist (terminal '((:output 15) (:input 20 :output 15)))
    (let ((owner (gptel-make-fsm :info nil)))
      (niwa-claude-code-usage-observe
       owner '((method . "_claude/sdkMessage")
               (params . ((message . ((type . "assistant")
                                     (message . ((id . "sample") (model . "sonnet")
                                                 (usage . ((input_tokens . 10) (cache_creation_input_tokens . 2)))))))))))
      (cl-letf (((symbol-function 'niwa-claude-code-context-next-prompt) (lambda (_owner) nil)))
        (niwa-claude-code--complete-prompt owner (list :status 'success :tokens terminal)))
      (should-not (plist-get (niwa-engine-info owner) :niwa-usage-incomplete))
      (should (= (if (plist-member terminal :input) 20 12)
                 (plist-get (plist-get (niwa-engine-info owner) :tokens-full) :input)))
      (should (= 15 (plist-get (plist-get (niwa-engine-info owner) :tokens-full) :output)))))

  :doc "partial SDK counters add without dropping absent known base fields"
  (let ((owner (gptel-make-fsm :info '(:tokens-full (:input 7 :output 8)
                                     :niwa-claude-usage-base (:input 7 :output 8)))))
    (niwa-claude-code-usage-observe
     owner '((method . "_claude/sdkMessage")
             (params . ((message . ((type . "assistant")
                                   (message . ((id . "partial") (model . "sonnet")
                                               (usage . ((output_tokens . 10)))))))))))
    (cl-letf (((symbol-function 'niwa-claude-code-context-next-prompt) (lambda (_owner) nil)))
      (niwa-claude-code--complete-prompt owner '(:status success)))
    (should (plist-get (niwa-engine-info owner) :niwa-usage-incomplete))
    (should (equal '(:input 7 :output 18) (plist-get (niwa-engine-info owner) :tokens-full))))

  :doc "a measured input field contributes its lower bound without inventing cache creation"
  (let ((owner (gptel-make-fsm :info nil)))
    (niwa-claude-code-usage-observe
     owner '((method . "_claude/sdkMessage")
             (params . ((message . ((type . "assistant")
                                   (message . ((id . "partial-input") (model . "sonnet")
                                               (usage . ((input_tokens . 7) (output_tokens . 5)))))))))))
    (should (= 7 (plist-get (plist-get (niwa-engine-info owner) :tokens-full) :input)))
    (should-not (plist-member (plist-get (niwa-engine-info owner) :niwa-claude-prompt-usage) :input))
    (should (plist-get (niwa-engine-info owner) :niwa-usage-pending)))

  :doc "a sample without usage preserves known lower bounds but prevents complete totals"
  (let ((owner (gptel-make-fsm :info nil)))
    (dolist (sample '(((id . "known") (model . "sonnet")
                      (usage . ((input_tokens . 10) (cache_creation_input_tokens . 0) (output_tokens . 5))))
                     ((id . "unknown") (model . "sonnet"))))
      (niwa-claude-code-usage-observe
       owner `((method . "_claude/sdkMessage")
               (params . ((message . ((type . "assistant") (message . ,sample))))))))
    (cl-letf (((symbol-function 'niwa-claude-code-context-next-prompt) (lambda (_owner) nil)))
      (niwa-claude-code--complete-prompt owner '(:status success)))
    (should (plist-get (niwa-engine-info owner) :niwa-usage-incomplete))
    (should (= 10 (plist-get (plist-get (niwa-engine-info owner) :tokens-full) :input)))
    (should (= 5 (plist-get (plist-get (niwa-engine-info owner) :tokens-full) :output)))))

;;; Model-directed meter

(defun niwa-claude-code-usage-test--sample (id input write read output &optional model)
  "Return SDK sample ID with INPUT, cache WRITE, READ and OUTPUT for MODEL."
  `((method . "_claude/sdkMessage")
    (params . ((message . ((type . "assistant")
                          (message . ((id . ,id) (model . ,(or model "sonnet"))
                                      (usage . ((input_tokens . ,input)
                                                (cache_creation_input_tokens . ,write)
                                                (cache_read_input_tokens . ,read)
                                                (output_tokens . ,output)))))))))))

(defun niwa-claude-code-usage-test--window (size used)
  "Return the adapter's `usage_update' for SIZE and USED."
  `((method . "session/update")
    (params . ((update . ((sessionUpdate . "usage_update") (size . ,size) (used . ,used)))))))

(defun niwa-claude-code-usage-test--observe (request &rest notifications)
  "Feed NOTIFICATIONS to REQUEST like the ACP observer."
  (dolist (notification notifications)
    (niwa-claude-code-usage-observe request notification)))

(defun niwa-claude-code-usage-test--finish (request tokens)
  "Complete REQUEST's prompt with adapter TOKENS."
  (cl-letf (((symbol-function 'niwa-claude-code-context-next-prompt) #'ignore))
    (niwa-claude-code--complete-prompt request (list :status 'success :tokens tokens))))

(niwa-deftest niwa-claude-code-usage-request-cost (:quiet t)
  (niwa-engine-test--with-claude-session
    (setq-local niwa-compaction t)
    (setf (niwa-engine-info request) (list :buffer buffer))
    (let ((niwa-meter-pricing--table (make-hash-table :test #'equal))
          (first (niwa-claude-code-usage-test--sample
                  "a" 10000 4000 10000 5000 "claude-sonnet-4-6"))
          (second (niwa-claude-code-usage-test--sample
                   "b" 20000 0 0 10000 "claude-opus-4-6")))
      (puthash '("anthropic" . "claude-sonnet-4-6")
               '(:input 3 :cache_write 3.75 :cache_read 0.3 :output 15) niwa-meter-pricing--table)
      (puthash '("anthropic" . "claude-opus-4-6") '(:input 5 :output 25) niwa-meter-pricing--table)
      (niwa-claude-code-usage-test--observe request first first)
      (should (= 0.123 (plist-get (cdr (niwa-claude-code-usage-meter-reading request)) :usd)))
      ,test))
  (test)

  :doc "model-less deltas update, not duplicate, an SDK call; each model has its own rate"
  (progn
    (niwa-claude-code-usage-test--observe
     request
     `((method . "_claude/sdkMessage")
       (params . ((message . ((type . "stream_event")
                             (event . ((type . "message_start")
                                       (message . ((id . "b") (model . "claude-opus-4-6")
                                                   (usage . ((input_tokens . 20000)
                                                             (cache_creation_input_tokens . 0)
                                                             (cache_read_input_tokens . 0))))))))))))
     '((method . "_claude/sdkMessage")
       (params . ((message . ((type . "stream_event")
                             (event . ((type . "message_delta")
                                       (usage . ((output_tokens . 10000)))))))))))
    (let ((sum (cdr (niwa-claude-code-usage-meter-reading request))))
      (should (string-search " | $0.47 | " (niwa-reminders-context-meter-format sum))))
    (niwa-claude-code-usage-test--observe request second)
    (niwa-claude-code-usage-test--finish request nil)
    (should (= 0.473 (plist-get (cdr (niwa-claude-code-usage-meter-reading request)) :usd))))

  :doc "terminal corrections keep the reported counts but invalidate the price across continuations"
  (progn
    (niwa-claude-code-usage-test--finish request '(:input 14000 :cache 4000 :cached 10000 :output 5000))
    (niwa-claude-code--freeze-prompt-usage request)
    (niwa-claude-code-usage-test--observe request second)
    (should (= 0.473 (niwa-claude-code-usage-request-cost (niwa-engine-info request))))
    (niwa-claude-code-usage-test--finish request '(:output 20000))
    (let ((sum (cdr (niwa-claude-code-usage-meter-reading request))))
      (should (= 25000 (plist-get sum :output)))
      (should-not (plist-get sum :usd)))
    (niwa-claude-code--freeze-prompt-usage request)
    (niwa-claude-code-usage-test--observe
     request (niwa-claude-code-usage-test--sample "c" 20000 0 0 10000 "claude-opus-4-6"))
    (should-not (plist-get (cdr (niwa-claude-code-usage-meter-reading request)) :usd)))

  :doc "an adapter correction to the write share alone also invalidates the price"
  (progn
    (niwa-claude-code-usage-test--finish request '(:input 14000 :cache 5000))
    (let ((sum (cdr (niwa-claude-code-usage-meter-reading request))))
      (should (= 14000 (plist-get sum :input)))
      (should-not (plist-get sum :usd))))

  :doc "native continuations freeze priced samples but a later unresolved alias hides the total"
  (progn
    (niwa-claude-code-usage-test--finish request nil)
    (niwa-claude-code--freeze-prompt-usage request)
    (niwa-claude-code-usage-test--observe request second)
    (should (= 0.473 (plist-get (cdr (niwa-claude-code-usage-meter-reading request)) :usd)))
    (let ((next (niwa-request--create :id "next" :session session :started-at (current-time))))
      (setf (niwa-engine-info next) (list :buffer buffer))
      (niwa-claude-code-usage-test--observe next first)
      (should (= 0.596 (plist-get (cdr (niwa-claude-code-usage-meter-reading next)) :usd)))
      (niwa-claude-code-usage-test--observe
       next (niwa-claude-code-usage-test--sample "unknown" 10 0 30 5 "opus") second)
      (let ((line (niwa-reminders-context-meter-format (cdr (niwa-claude-code-usage-meter-reading next)))))
        (should (string-search "total in" line))
        (should-not (string-search "$" line))))))

(niwa-deftest niwa-claude-code-usage-meter-reading (:quiet t)
  ,test
  (test)

  :doc "only an opted-in root request measures; everything else keeps no state"
  (niwa-engine-test--with-session
    (dolist (mode '(legacy nil t isolated))
      (setq niwa-claude-code-usage--meter nil)
      (setq-local niwa-compaction (if (eq mode 'isolated) t mode))
      (setf (niwa-engine-info request)
            (list :buffer buffer :niwa-native-isolated (eq mode 'isolated)))
      (niwa-claude-code-usage-test--observe
       request (niwa-claude-code-usage-test--sample "m1" 10 2 30 5))
      (ert-info ((format "mode=%S" mode))
        (should (eq (and (eq mode t) t) (and (niwa-claude-code-usage-meter-reading request) t)))
        (should (eq (and (eq mode t) t) (and niwa-claude-code-usage--meter t)))))
    ;; A retained child has no request owner.
    (setq niwa-claude-code-usage--meter nil)
    (let ((child (gptel-make-fsm :info (list :buffer buffer))))
      (niwa-claude-code-usage-test--observe
       child (niwa-claude-code-usage-test--sample "c1" 1 1 1 1))
      (should-not niwa-claude-code-usage--meter)))

  :doc "context is the latest input; usage_update supplies capacity, never policy"
  (niwa-engine-test--with-session
    (setq-local niwa-compaction t)
    (setf (niwa-engine-info request) (list :buffer buffer))
    (niwa-claude-code-usage-test--observe
     request
     (niwa-claude-code-usage-test--window 200000 123456789)
     (niwa-claude-code-usage-test--sample "m1" 10 2 30 5)
     (niwa-claude-code-usage-test--sample "m2" 20 0 50 7 "unlisted"))
    (let ((sum (cdr (niwa-claude-code-usage-meter-reading request))))
      (should (= 2 (plist-get sum :turn)))
      (should (= 70 (plist-get sum :context)))
      (should (= 200000 (plist-get sum :capacity)))
      (should-not (plist-get sum :window))
      ;; Cache writes join input, as on gptel; reads stay separate.
      (should (= (+ 10 2 20) (plist-get sum :input)))
      (should (= 80 (plist-get sum :cached)))
      (should (= 12 (plist-get sum :output)))
      (should-not (plist-get sum :usd)))
    ;; A bad window is dropped, never replaced by a guess.
    (niwa-claude-code-usage-test--observe
     request (niwa-claude-code-usage-test--window 0 0))
    (should-not (plist-get (cdr (niwa-claude-code-usage-meter-reading request)) :capacity)))

  :doc "an unlisted model without any usage_update still measures"
  (niwa-engine-test--with-session
    (setq-local niwa-compaction t)
    (setf (niwa-engine-info request) (list :buffer buffer))
    (niwa-claude-code-usage-test--observe
     request (niwa-claude-code-usage-test--sample "m1" 10 0 30 5 "unlisted"))
    (let ((sum (cdr (niwa-claude-code-usage-meter-reading request))))
      (should (= 40 (plist-get sum :context)))
      (should-not (plist-get sum :window))))

  :doc "the latest sample includes writes; terminal totals never replace its cache reading"
  (niwa-engine-test--with-session
    (setq-local niwa-compaction t)
    (setf (niwa-engine-info request) (list :buffer buffer))
    (niwa-claude-code-usage-test--observe
     request (niwa-claude-code-usage-test--sample "m1" 100 0 0 5)
     (niwa-claude-code-usage-test--sample "m2" 4 6 20 5))
    (niwa-claude-code-usage-test--finish request '(:input 110 :cached 20 :output 10 :cache 6))
    (let ((line (niwa-reminders-context-meter-format (niwa-claude-code-usage-meter-snapshot))))
      (should (string-search "tokens (67% cached) | total in 130 (cached 20)" line))))

  :doc "unknown cached reads stay nil instead of becoming 0"
  (niwa-engine-test--with-session
    (setq-local niwa-compaction t)
    (setf (niwa-engine-info request) (list :buffer buffer))
    (niwa-claude-code-usage-test--observe
     request (niwa-claude-code-usage-test--sample "m1" 2 0 8 1)
     '((method . "_claude/sdkMessage")
       (params . ((message . ((type . "assistant")
                             (message . ((id . "no-read") (model . "sonnet")
                                         (usage . ((input_tokens . 7)
                                                   (cache_creation_input_tokens . 1)
                                                   (output_tokens . 5)))))))))))
    (niwa-claude-code-usage-test--finish request '(:input 10 :output 6))
    (should-not (niwa-claude-code-usage-meter-reading request))
    (should-not (plist-get niwa-claude-code-usage--meter :context-cached))
    (niwa-claude-code-usage-test--observe
     request (niwa-claude-code-usage-test--sample "m2" 3 0 4 1))
    (let ((sum (cdr (niwa-claude-code-usage-meter-reading request))))
      (should (= 7 (plist-get sum :context)))
      (should (string-search "tokens (57% cached) |" (niwa-reminders-context-meter-format sum)))
      (should (= 13 (plist-get sum :input)))
      (should (= 7 (plist-get sum :output)))
      (should-not (plist-get sum :cached))))

  :doc "replays do not add turns or totals, delivery is once per new sample"
  (niwa-engine-test--with-session
    (setq-local niwa-compaction t)
    (setf (niwa-engine-info request) (list :buffer buffer))
    (let ((first (niwa-claude-code-usage-test--sample "m1" 10 0 30 5)))
      (niwa-claude-code-usage-test--observe request first first)
      (niwa-claude-code-usage-test--finish request '(:input 10 :cached 30 :output 5 :cache 0))
      (let ((reading (niwa-claude-code-usage-meter-reading request)))
        (should (= 1 (plist-get (cdr reading) :turn)))
        (should (= 10 (plist-get (cdr reading) :input)))
        (niwa-claude-code-usage-meter-delivered request (car reading))
        (should-not (niwa-claude-code-usage-meter-reading request))
        ;; A late duplicate of the delivered sample is not a new reading.
        (niwa-claude-code-usage-test--observe request first)
        (niwa-claude-code-usage-test--finish request '(:input 10 :cached 30 :output 5 :cache 0))
        (should-not (niwa-claude-code-usage-meter-reading request)))))

  :doc "a long request cannot revive an earlier reading after compaction"
  (niwa-engine-test--with-session
    (setq-local niwa-compaction t)
    (setf (niwa-engine-info request) (list :buffer buffer))
    (dotimes (i 65)
      (niwa-claude-code-usage-observe
       request (niwa-claude-code-usage-test--sample (number-to-string i) 10 0 2 1)))
    (niwa-claude-code-usage-meter-compacted request)
    (should-not (plist-get niwa-claude-code-usage--meter :context-cached))
    (niwa-claude-code-usage-observe request (niwa-claude-code-usage-test--sample "0" 10 0 2 1))
    (should-not (niwa-claude-code-usage-meter-reading request))
    (niwa-claude-code-usage-observe request (niwa-claude-code-usage-test--sample "new" 30 1 0 2))
    (let ((sum (cdr (niwa-claude-code-usage-meter-reading request))))
      (should (= 66 (plist-get sum :turn)))
      (should (= 31 (plist-get sum :context)))
      (should (string-search "tokens (0% cached) |" (niwa-reminders-context-meter-format sum)))
      (should (= 681 (plist-get sum :input))))
    (niwa-claude-code-usage-observe request (niwa-claude-code-usage-test--sample "empty" 0 0 0 1))
    (should (string-search "tokens |" (niwa-reminders-context-meter-format
                                      (niwa-claude-code-usage-meter-snapshot)))))

  :doc "totals accumulate over requests without reset, compaction or double count"
  (niwa-engine-test--with-session
    (setq-local niwa-compaction t)
    (setf (niwa-engine-info request) (list :buffer buffer))
    (niwa-claude-code-usage-test--observe
     request (niwa-claude-code-usage-test--sample "m1" 10 0 30 5))
    (niwa-claude-code-usage-test--finish request '(:input 10 :cached 30 :output 5 :cache 0))
    (let ((second (niwa-request--create :id "second" :session session
                                        :started-at (current-time))))
      (setf (niwa-engine-info second) (list :buffer buffer))
      (niwa-claude-code-usage-test--observe
       second (niwa-claude-code-usage-test--sample "m2" 4 0 40 6))
      (niwa-claude-code-usage-meter-compacted second)
      (should-not (niwa-claude-code-usage-meter-reading second))
      ;; A replay of the retired pre-compaction sample cannot revive its context.
      (niwa-claude-code-usage-test--observe
       second (niwa-claude-code-usage-test--sample "m2" 4 0 40 6))
      (should-not (niwa-claude-code-usage-meter-reading second))
      (niwa-claude-code-usage-test--observe
       second (niwa-claude-code-usage-test--sample "m3" 3 0 8 2))
      (niwa-claude-code-usage-test--finish second '(:input 7 :cached 48 :output 8 :cache 0))
      (let ((sum (cdr (niwa-claude-code-usage-meter-reading second))))
        (should (= 3 (plist-get sum :turn)))
        (should (= 11 (plist-get sum :context)))
        (should (= 17 (plist-get sum :input)))
        (should (= 78 (plist-get sum :cached)))
        (should (= 13 (plist-get sum :output))))))

  :doc "resumed SDK samples cannot revive context or enter another request's usage"
  (niwa-engine-test--with-session
    (setq-local niwa-compaction t)
    (let ((old (niwa-claude-code-usage-test--sample "a" 10 0 1 5))
          (fresh (niwa-claude-code-usage-test--sample "b" 20 0 1 10))
          (second (niwa-request--create :id "second" :session session :started-at (current-time))))
      (dolist (sample (list old fresh))
        (setf (alist-get 'sessionId (alist-get 'params sample)) "native"))
      (setf (niwa-engine-info request) (list :buffer buffer)
            (niwa-engine-info second) (list :buffer buffer))
      (niwa-claude-code-usage-test--observe request old)
      (niwa-claude-code-usage-test--finish request nil)
      (niwa-claude-code-usage-meter-compacted request)
      (niwa-claude-code-usage-test--observe second old)
      (should-not (niwa-claude-code-usage-meter-reading second))
      (niwa-claude-code-usage-test--observe second fresh fresh old)
      (niwa-claude-code-usage-test--finish second nil)
      (let ((sum (cdr (niwa-claude-code-usage-meter-reading second))))
        (should (= 2 (plist-get sum :turn)))
        (should (= 21 (plist-get sum :context)))
        (should (= 30 (plist-get sum :input)))
        (should (= 2 (plist-get sum :cached)))
        (should (= 15 (plist-get sum :output))))
      (setf (alist-get 'sessionId (alist-get 'params old)) "other")
      (niwa-claude-code-usage-test--observe second old)
      (should (= 3 (car (niwa-claude-code-usage-meter-reading second))))))

  :doc "missing counters leave context unknown and incomplete totals omitted"
  (niwa-engine-test--with-session
    (setq-local niwa-compaction t)
    (setf (niwa-engine-info request) (list :buffer buffer))
    ;; Cache counters absent: neither a context nor complete totals.
    (niwa-claude-code-usage-test--observe
     request '((method . "_claude/sdkMessage")
               (params . ((message . ((type . "assistant")
                                     (message . ((id . "partial") (model . "sonnet")
                                                 (usage . ((input_tokens . 7) (output_tokens . 5)))))))))))
    (should-not (niwa-claude-code-usage-meter-reading request))
    (niwa-claude-code-usage-test--observe
     request (niwa-claude-code-usage-test--sample "m2" 5 0 6 1))
    (let ((sum (cdr (niwa-claude-code-usage-meter-reading request))))
      (should (= 11 (plist-get sum :context)))
      (should-not (plist-get sum :input))
      (should-not (plist-get sum :cached))
      (should-not (plist-get sum :output)))))

(niwa-deftest niwa-claude-code-usage--threshold ()
  (let ((policy '((enabled . t) (sampled . t) (ahead . nil) (buffers . [33000])
                  (raw . 400000) (threshold . 367000))))
    ,test)
  (test)

  :doc "resolved automatic and explicit settings use the sampled threshold"
  (dolist (raw '(400000 600000 1000000))
    (should (= (- raw 33000)
               (niwa-claude-code-usage--threshold
                (append `((raw . ,raw) (threshold . ,(- raw 33000))) policy)))))

  :doc "provisional, disabled, ambiguous and inconsistent policies stay unknown"
  (dolist (bad '(((enabled . nil)) ((enabled . 1)) ((sampled . nil)) ((ahead . t))
                 ((buffers . [])) ((buffers . [33000 33000])) ((buffers . "x"))
                 ((raw . 400001)) ((raw . 1000001) (threshold . 967001))
                 ((threshold . 367000.0)) ((threshold . 0) (raw . 33000))
                 ((buffers . [-1]) (raw . 366999))))
    (ert-info ((format "invalid=%S" bad))
      (should-not (niwa-claude-code-usage--threshold (append bad policy)))))

  :doc "every policy field is required"
  (dolist (field policy)
    (should-not (niwa-claude-code-usage--threshold (remq field policy)))))

(niwa-deftest niwa-claude-code-usage-meter-launch (:quiet t)
  (niwa-engine-test--with-session
    (setq-local niwa-compaction t niwa-user-dir root
                process-environment (copy-sequence process-environment))
    (dolist (key '("CLAUDE_CODE_DISABLE_1M_CONTEXT" "ANTHROPIC_DEFAULT_SONNET_MODEL" "ANTHROPIC_DEFAULT_OPUS_MODEL"))
      (setenv key nil))
    (setf (niwa-engine-info request) (list :buffer buffer))
    (cl-labels ((sample (id model &optional input owner)
                  (let* ((event (niwa-claude-code-usage-test--sample id (or input 10) 2 30 5))
                         (params (alist-get 'params event)))
                    (setf (alist-get 'sessionId (alist-get 'params event)) "native"
                          (alist-get 'model (alist-get 'message (alist-get 'message params))) model)
                    (niwa-claude-code-usage-observe (or owner request) event)))
                (policy (session id model &optional raw ahead owner)
                  (niwa-claude-code-usage-observe
                   (or owner request) `((method . "_niwa/compactPolicy")
                             (params . ((sessionId . ,session) (id . ,id) (model . ,model)
                                        (enabled . t) (sampled . t) (ahead . ,ahead)
                                        (buffers . [33000]) (raw . ,(or raw 400000))
                                        (threshold . ,(- (or raw 400000) 33000)))))))
                (switch (model)
                  (niwa-claude-code-usage-observe
                   request `((method . "session/update")
                             (params . ((sessionId . "native")
                                        (update . ((sessionUpdate . "config_option_update")
                                                   (configOptions . [((category . "model")
                                                                      (currentValue . ,model))]))))))))
                (path () (niwa-claude-code-usage--window-file "sonnet"))
                (cold-window ()
                  (let ((niwa-claude-code-usage--windows (make-hash-table :test #'equal)))
                    (niwa-claude-code-usage--window "sonnet")))
                (window (&optional owner)
                  (plist-get (cdr (niwa-claude-code-usage-meter-reading (or owner request))) :window)))
      (let ((niwa-claude-code-usage--windows (make-hash-table :test #'equal))
            (niwa-meter-pricing--table (niwa-test-model-windows))
            (niwa--warn-once-table (make-hash-table :test #'equal)))
        (sample "one" "sonnet")
        ,test)))
  (test)

  :doc "the latest validation wins across buffers and subsequent cold starts"
  (progn
    (policy "native" "one" "sonnet")
    (with-temp-buffer
      (setq-local niwa-compaction t niwa-user-dir root)
      (let ((other (niwa-request--create :id "other" :started-at (current-time))))
        (setf (niwa-engine-info other) (list :buffer (current-buffer)))
        (sample "other" "sonnet" nil other)
        (should (= 367000 (window other)))
        (policy "native" "other" "sonnet" 600000 nil other)
        (should (= 567000 (window)))
        (sample "two" "sonnet")
        (should (= 567000 (window)))
        (policy "native" "two" "sonnet")
        (should (= 367000 (window other)))))
    (setq niwa-claude-code-usage--meter nil)
    (sample "cold" "sonnet")
    (should (= 367000 (window))))

  :doc "only a query whose samples stay unread warns that the limit is unavailable"
  (let (warnings)
    (cl-letf (((symbol-function 'display-warning) (lambda (_category text &rest _) (push text warnings))))
      (niwa-test--with-captured-messages nil
        (dotimes (i 3) (sample (format "a%d" i) "sonnet"))
        (policy "native" "a2" "sonnet")
        (dotimes (i 4) (sample (format "b%d" i) "sonnet"))
        (niwa-claude-code-usage-meter-launch request)
        (dotimes (i 4) (sample (format "c%d" i) "sonnet"))
        (should-not warnings)
        (dotimes (i 3) (sample (format "d%d" i) "sonnet"))
        (should (= 1 (length warnings)))
        (should (string-search "compaction limit" (car warnings))))))

  :doc "SDK policy for a selected [1m] model never overwrites the ordinary window"
  (progn
    (setenv "ANTHROPIC_DEFAULT_SONNET_MODEL" "claude-sonnet-4-6")
    (setf (niwa-engine-info request) (plist-put (niwa-engine-info request) :model "sonnet"))
    (sample "normal" "claude-sonnet-4-6")
    (policy "native" "normal" "claude-sonnet-4-6")
    (setf (niwa-engine-info request) (plist-put (niwa-engine-info request) :model "sonnet[1m]"))
    (sample "extended" "claude-sonnet-4-6")
    (should (= 967000 (window)))
    (policy "native" "extended" "claude-sonnet-4-6" 600000)
    (should (= 567000 (window)))
    (setf (niwa-engine-info request) (plist-put (niwa-engine-info request) :model "sonnet"))
    (should (= 367000 (plist-get (cdr (niwa-claude-code-usage-meter-reading request t)) :window))))

  :doc "another Emacs's validation seeds cold starts but cannot replace a live reading"
  (progn
    (policy "native" "one" "sonnet")
    (let ((niwa-claude-code-usage--windows (make-hash-table :test #'equal)))
      (should (= 367000 (window)))
      (niwa-claude-code-usage--window "sonnet" 567000))
    (should (= 367000 (window)))
    (should (= 567000 (cold-window)))
    (policy "native" "one" "sonnet" 500000)
    (should (= 467000 (window)))
    (should (= 467000 (cold-window))))

  :doc "the file seeds the table once, even when the first read fails"
  (let ((read-file (symbol-function 'niwa-claude-code-usage--read-window)))
    (policy "native" "one" "sonnet")
    (dolist (fail '(nil t))
      (let ((niwa-claude-code-usage--windows (make-hash-table :test #'equal))
            (reads 0))
        (cl-letf (((symbol-function 'niwa-claude-code-usage--read-window)
                   (lambda (file)
                     (cl-incf reads)
                     (when fail (signal 'file-error '("Transient failure")))
                     (funcall read-file file))))
          (dotimes (_ 2) (should (= (if fail 967000 367000) (window))))
          (policy "native" "one" "sonnet" 600000)
          (should (= 567000 (window)))
          (should (= 1 reads))))))

  :doc "equal thresholds still record the latest validation time in a single file"
  (progn
    (policy "native" "one" "sonnet")
    (let ((first (niwa--read-data-file (path))))
      (policy "native" "one" "sonnet")
      (should (> (car (niwa--read-data-file (path))) (car first))))
    (should (= 367000 (cold-window))))

  :doc "older validations cannot displace a newer live reading"
  (let ((niwa-claude-code-usage--windows (make-hash-table :test #'equal)))
    (niwa--write-private-data-file (path) '(9999999999999999999 . 567000))
    (should (= 567000 (window)))
    (policy "native" "one" "sonnet")
    (should (= 567000 (window))))

  :doc "malformed cold records fall back to the catalog without disturbing a live window"
  (progn
    (policy "native" "one" "sonnet")
    (dolist (text '("123000" "123000 garbage" "(1 . 123000) garbage"
                    "(1 . 1000000)" "(1 . 0)" "(0 . 567000)"))
      (write-region text nil (path) nil 'silent)
      (should-not (niwa-claude-code-usage--read-window (path)))
      (should (= 967000 (cold-window)))
      (should (= 367000 (window)))))

  :doc "restoring access to an older file keeps the failed write's live value"
  (let ((directory (file-name-concat root "meter-windows"))
        (hidden (file-name-concat root "hidden")))
    (policy "native" "one" "sonnet")
    (rename-file directory hidden)
    (write-region "blocked" nil directory nil 'silent)
    (policy "native" "one" "sonnet" 600000)
    (should (= 567000 (window)))
    (delete-file directory)
    (rename-file hidden directory)
    (should (= 367000 (cold-window)))
    (should (= 567000 (window)))
    (policy "native" "one" "sonnet" 600000)
    (should (= 567000 (cold-window))))

  :doc "a failed write keeps the reading visible and the next validation retries it"
  (let ((blocker (file-name-concat root "meter-windows")))
    (write-region "blocked" nil blocker nil 'silent)
    (policy "native" "one" "sonnet")
    (should (= 367000 (window)))
    (should-not (file-exists-p (path)))
    (delete-file blocker)
    (setq niwa-claude-code-usage--meter nil)
    (sample "again" "sonnet")
    (should (= 367000 (window)))
    (policy "native" "again" "sonnet")
    (should (= 367000 (cold-window))))

  :doc "a model-less sample cannot inherit a window; later identification arms policy"
  (progn
    (policy "native" "one" "sonnet")
    (sample "two" nil)
    (should-not (window))
    (sample "two" "claude-sonnet-4-6")
    (should (= 167000 (window)))
    (policy "native" "two" "claude-sonnet-4-6" 600000)
    (should (= 567000 (window))))

  :doc "cold starts prefer a persisted threshold over the catalog minus reserve"
  (progn
    (sample "catalog" "claude-sonnet-4-6")
    (should (= 167000 (window)))
    (policy "native" "catalog" "claude-sonnet-4-6")
    (setq niwa-claude-code-usage--meter nil)
    (let ((niwa-claude-code-usage--windows (make-hash-table :test #'equal)))
      (sample "cold" "claude-sonnet-4-6")
      (should (= 367000 (window))))
    (sample "custom" "unlisted")
    (should-not (window)))

  :doc "a changed validated policy replaces the cached value; a provisional one never does"
  (progn
    (policy "native" "one" "sonnet")
    (sample "two" "sonnet")
    (policy "native" "two" "sonnet" 1000000 t)
    (should (= 367000 (window)))
    (sample "three" "sonnet")
    (policy "native" "three" "sonnet" 600000)
    (should (= 567000 (window)))
    (setq niwa-claude-code-usage--meter nil)
    (sample "cold" "sonnet")
    (should (= 567000 (window))))

  :doc "only the current session, message ID and exact model qualify"
  (progn
    (policy "other" "one" "sonnet")
    (policy "native" "old" "sonnet")
    (policy "native" "one" "opus")
    (should (= 967000 (window)))
    (policy "native" "one" "sonnet")
    (niwa-claude-code-usage-observe request (niwa-claude-code-usage-test--window 1000000 0))
    (should (= 367000 (window)))
    (sample "two" "opus")
    (policy "native" "one" "sonnet")
    (should (= 967000 (window)))
    (policy "native" "two" "opus")
    (should (= 367000 (window))))

  :doc "resumption retains the resolved window and measured input"
  (progn
    (policy "native" "one" "sonnet")
    (should (= 367000 (window)))
    (should (niwa-claude-code-usage-meter-launch request))
    (policy "native" "one" "sonnet" 600000)
    (should (= 367000 (window)))
    (should (= 42 (plist-get (cdr (niwa-claude-code-usage-meter-reading request)) :context))))

  :doc "the adapter can announce a model switch before another SDK sample"
  (progn
    (policy "native" "one" "sonnet")
    (should (= 367000 (window)))
    (switch "opus")
    (sample "one" "sonnet" 12)
    (policy "native" "one" "sonnet" 600000)
    (should (= 367000 (window)))
    (let ((reading (niwa-claude-code-usage-meter-reading request)))
      (should (= 1 (car reading)))
      (should (= 44 (plist-get (cdr reading) :context))))
    (sample "two" "opus")
    (policy "native" "two" "opus")
    (should (= 367000 (window))))

  :doc "an in-query [1m] switch keys subsequent bare SDK IDs without relabeling the old sample"
  (let ((id "claude-sonnet-4-6") (extended "claude-sonnet-4-6[1m]"))
    (setf (niwa-engine-info request) (plist-put (niwa-engine-info request) :niwa-acknowledged-model id))
    (sample "normal" id)
    (policy "native" "normal" id 200000)
    (switch extended)
    (policy "native" "normal" id 600000)
    (should (= 167000 (window)))
    (sample "extended" id)
    (policy "native" "extended" id 800000)
    (sample "again" id)
    (should (= 767000 (window)))
    (niwa-claude-code-usage-meter-launch request)
    (setf (niwa-engine-info request) (plist-put (niwa-engine-info request) :niwa-acknowledged-model extended))
    (let ((niwa-claude-code-usage--windows (make-hash-table :test #'equal)))
      (should (= 767000 (plist-get (cdr (niwa-claude-code-usage-meter-reading request t)) :window)))
      (setf (niwa-engine-info request) (plist-put (niwa-engine-info request) :niwa-acknowledged-model id))
      (sample "ordinary-again" id)
      (should (= 167000 (window)))))

  :doc "native compaction retires input but not the model window"
  (progn
    (policy "native" "one" "sonnet")
    (should (= 367000 (window)))
    (niwa-claude-code-usage-observe
     request '((method . "_claude/sdkMessage")
               (params . ((sessionId . "native")
                          (message . ((type . "system") (subtype . "compact_boundary")))))))
    (should-not (niwa-claude-code-usage-meter-reading request))
    (sample "two" "sonnet")
    (policy "native" "one" "sonnet" 600000)
    (should (= 367000 (window)))
    (policy "native" "two" "sonnet")
    (should (= 367000 (window)))))

(provide 'test-niwa-claude-code-usage)
;;; test-niwa-claude-code-usage.el ends here
