;;; test-niwa-model-switch.el --- Context fit at model switch -*- lexical-binding: t -*-

;;; Commentary:
;; Both engines: a fitting switch is silent; an oversized one asks once, or
;; trims unattended, and legacy compaction offers no trim.  Real turns check
;; settlement, Goal isolation and a Claude Code to gptel summary.

;;; Code:

(require 'niwa-roster-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-roster-test-support"))
(require 'niwa-compact-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-compact-test-support"))
(require 'niwa-chat)
(require 'niwa-compact)
(require 'niwa-compact-estimation)
(require 'niwa-goal)
(require 'niwa-readiness)
(require 'niwa-turn)
(require 'niwa-model-switch)

(defun niwa-model-switch-test--run (key &optional unattended label admit)
  "Switch to LABEL, answering KEY when asked; return what happened.
UNATTENDED is passed on, except `batch' leaves it nil in batch Emacs.
ADMIT `refuse' fails readiness, `error' fails submission and `drop'
submits without admitting the turn."
  (let (asked switched submitted compacted)
    (cl-letf (((symbol-function 'read-multiple-choice)
               (lambda (_prompt choices &rest _)
                 (setq asked (mapcar #'car choices))
                 (assq key choices)))
              ((symbol-function 'niwa-readiness-assert)
               (lambda (&rest _) (when (eq admit 'refuse) (user-error "Held"))))
              ((symbol-function 'niwa--submit-generated-turn)
               (lambda (prompt &rest _)
                 (when (eq admit 'error) (user-error "Rejected"))
                 (setq submitted prompt)))
              ((symbol-function 'niwa-turn-busy-p)
               (lambda (&rest _) (and submitted (not (eq admit 'drop)))))
              ((symbol-function 'niwa-compact) (lambda (&rest _) (setq compacted t))))
      (let ((noninteractive (eq unattended 'batch)))
        (niwa-model-switch (current-buffer) (niwa-model-resolve-provider (or label "Small:small"))
                           (lambda () (setq switched t)) (eq unattended t))))
    (list :asked asked :switched (lambda () switched) :submitted submitted :compacted compacted)))

(defun niwa-model-switch-test--small ()
  "Register the 12k-window Small:small model."
  (gptel-make-openai "Small" :key "fixture"
                     :models '((small :capabilities (tool-use) :context-window 12))))

(niwa-deftest niwa-model-switch-fit (:quiet t)
  (let ((niwa-compaction t))
    (niwa-roster-test--with-engines
      (niwa-preset-apply 'niwa-standard)
      (niwa-model-switch-test--small)
      (let* ((claude (niwa-claude-code-backend-p gptel-backend))
             ;; The other engine's meter reads 1 so measuring the wrong one fits.
             (meter (lambda (context)
                      (setq-local niwa-claude-code-usage--meter (list :context (if claude context 1))
                                  niwa-compact-estimation--usage-totals (list :context (if claude 1 context)))))
             result newer)
        (should (memq #'niwa-model-switch--turn-settled niwa-turn-settled-functions))
        ;; Fits: no question, no turn.
        (funcall meter 5000)
        (setq result (niwa-model-switch-test--run ?q))
        (should-not (plist-get result :asked))
        (should (funcall (plist-get result :switched)))
        (funcall meter 7000)
        ;; Too large: cancel stays.
        (setq result (niwa-model-switch-test--run ?q))
        (should (equal '(?t ?c ?q) (plist-get result :asked)))
        (should-not (funcall (plist-get result :switched)))
        (let ((gptel-tools nil))
          (should (equal '(?c ?q) (plist-get (niwa-model-switch-test--run ?q) :asked))))
        (setf (niwa-session-plan-mode niwa--session) t)
        (unwind-protect
            (should (equal '(?c ?q) (plist-get (niwa-model-switch-test--run ?q) :asked)))
          (setf (niwa-session-plan-mode niwa--session) nil))
        ;; Compact switches; Niwa summarizes local history at once and leaves
        ;; Claude's native history to the first gptel request.
        (setq result (niwa-model-switch-test--run ?c))
        (should (funcall (plist-get result :switched)))
        (should (eq (not claude) (plist-get result :compacted)))
        ;; Without automatic summaries compact still switches; the user compacts.
        (let ((niwa-compact-auto nil))
          (setq result (niwa-model-switch-test--run ?q))
          (should (equal '(?t ?c ?q) (plist-get result :asked)))
          (setq result (niwa-model-switch-test--run ?c))
          (should (funcall (plist-get result :switched)))
          (should (eq (not claude) (plist-get result :compacted))))
        ;; Trim: one turn on the old model, the switch when it settles.
        (setq result (niwa-model-switch-test--run ?t))
        (should (string-search "(niwa-context-buffer)" (plist-get result :submitted)))
        (should (string-search "below 5400 tokens" (plist-get result :submitted)))
        (should-not (funcall (plist-get result :switched)))
        (niwa-model-switch--turn-settled 'success)
        (should (funcall (plist-get result :switched)))
        ;; Stopping the trim keeps the model; a failed trim still switches.
        (setq result (niwa-model-switch-test--run ?t))
        (niwa-model-switch--turn-settled 'aborted)
        (should-not (funcall (plist-get result :switched)))
        (setq result (niwa-model-switch-test--run ?t))
        (niwa-model-switch--turn-settled 'error)
        (should (funcall (plist-get result :switched)))
        ;; A newer choice during the trim replaces the waiting one.
        (setq result (niwa-model-switch-test--run ?t))
        (niwa-model-switch (current-buffer) nil (lambda () (setq newer t)))
        (should-not newer)
        (niwa-model-switch--turn-settled 'success)
        (should newer)
        (should-not (funcall (plist-get result :switched)))
        ;; Unattended and batch Emacs trim without asking.
        (dolist (mode '(t batch))
          (setq result (niwa-model-switch-test--run nil mode))
          (should-not (plist-get result :asked))
          (should (plist-get result :submitted))
          (niwa-model-switch--turn-settled 'success)
          (should (funcall (plist-get result :switched))))
        ;; A trim that cannot start switches at once and leaves nothing pending;
        ;; a refusal before submission commits no prompt.
        (dolist (admit '(refuse error drop))
          (setq result (niwa-model-switch-test--run ?t nil nil admit))
          (should (funcall (plist-get result :switched)))
          (should (eq (eq admit 'drop) (and (plist-get result :submitted) t)))
          (should-not niwa-model-switch--pending))
        ;; Legacy compaction: no trim; unattended switches at once.
        (let ((niwa-compaction 'legacy))
          (setq result (niwa-model-switch-test--run ?q))
          (should (equal '(?c ?q) (plist-get result :asked)))
          (setq result (niwa-model-switch-test--run nil t))
          (should-not (plist-get result :submitted))
          (should (funcall (plist-get result :switched))))
        (unless claude
          ;; A Claude Code target compacts natively on its next request.
          (let ((niwa-model-context-limit 100000000))
            (funcall meter 50000000)
            (setq result (niwa-model-switch-test--run ?c nil "Claude Code:sonnet"))
            (should (plist-get result :asked))
            (should (funcall (plist-get result :switched)))
            (should-not (plist-get result :compacted))))))))

(niwa-deftest niwa-model-switch-trim-turn (:quiet t)
  ;; Batch Emacs trims unattended; the real settlement switches afterwards.
  ;; The trim is not Goal work, but a Goal retry it held off resumes after it.
  (let ((niwa-compaction t))
    (niwa-roster-test--with-engines
      (niwa-preset-apply 'niwa-standard)
      (niwa-model-switch-test--small)
      (setq-local niwa-claude-code-usage--meter (list :turn 0 :context 7000)
                  niwa-compact-estimation--usage-totals (list :context 7000))
      (let ((provider (niwa-model-resolve-provider "Small:small"))
            continued at-switch gate during)
        (cl-letf (((symbol-function 'niwa-goal-schedule-continuation)
                   (lambda (&rest _) (push gptel-model continued))))
          (niwa-goal-start "Publish the index")
          (setq continued nil)
          (niwa-roster-test--turn
           nil nil nil
           (lambda ()
             (niwa-model-switch
              (current-buffer) provider
              (lambda ()
                (setq at-switch (niwa-session-last-outcome session))
                (niwa-model-set-session-provider session provider (current-buffer))))
             ;; A Goal retry timer firing now finds the trim running.
             (setq gate (niwa-goal-continue-if-idle session (current-buffer))
                   during continued)))
          (should (eq 'success at-switch))
          (should (eq 'small gptel-model))
          (should-not niwa-model-switch--pending)
          (should (eq 'model-switch-trim (niwa-session-last-turn-trigger session)))
          (should (= 0 (niwa-goal-turns-run (niwa-session-goal session))))
          (should (eq 'request gate))
          (should-not during)
          ;; Continued after settlement, on the new model.
          (should (equal '(small) continued)))))))

(niwa-deftest niwa-model-switch-claude-to-gptel-compact (:quiet t)
  ;; Claude's native history becomes local at the first gptel request, whose
  ;; summary then makes it fit before sending.
  (let ((niwa-compaction t))
    (niwa-roster-test--with-engines
      (when (eq engine 'acp)
        (niwa-preset-apply 'niwa-standard)
        (let ((niwa-compact-auto t)
              (niwa-model-context-limit 100000)
              (niwa-compact-run-warn-on-completion nil)
              (body (make-string 30000 ?H))
              (summary (make-symbol "summary"))
              asked seen input)
          (put summary :context-window 100)
          (niwa-roster-test--turn (concat "Record this: " body) nil)
          (niwa-roster-test--turn "Recent marker." nil)
          (niwa-model-switch-test--small)
          (let ((provider (niwa-model-resolve-provider "Small:small")))
            (cl-letf (((symbol-function 'read-multiple-choice)
                       (lambda (_prompt choices &rest _)
                         (setq asked (cadr (assq ?c choices)))
                         (assq ?c choices))))
              (let ((noninteractive nil))
                (niwa-model-switch (current-buffer) provider
                                   (lambda ()
                                     (niwa-model-set-session-provider
                                      session provider (current-buffer))))))
            (should (equal "compact" asked))
            (should (eq 'small gptel-model))
            (let ((request (symbol-function 'gptel-request)))
              (cl-letf (((symbol-function 'niwa-compact-estimation-workload-policy)
                         (lambda () (list :backend (plist-get provider :backend) :model summary)))
                        ((symbol-function 'gptel-request)
                         (lambda (prompt &rest args)
                           (if-let* ((callback (plist-get args :callback)))
                               (progn (setq seen (format "%s" prompt))
                                      (funcall callback test-niwa-compact--valid-summary nil))
                             (apply request prompt args)))))
                (setq input (nth 1 (niwa-roster-test--turn "Pending question." nil)))))
            (should (string-search body seen))
            (should (string-search "Pending question." input))
            (should-not (string-search body input))))))))

(niwa-deftest niwa-model-switch-preset-provider (:quiet t)
  (niwa-roster-test--with-engines
    (gptel-make-openai "Small" :key "fixture" :models '((small :context-window 12)))
    (gptel-make-preset 'niwa-msw-parent :backend "Small" :model 'small)
    (gptel-make-preset 'niwa-msw-child :parents 'niwa-msw-parent)
    (gptel-make-preset 'niwa-msw-plain :description "Keeps the model")
    (should (equal (list :backend (gptel-get-backend "Small") :model 'small)
                   (niwa-model-switch-preset-provider 'niwa-msw-child)))
    (should-not (niwa-model-switch-preset-provider 'niwa-msw-plain))))

(provide 'test-niwa-model-switch)
;;; test-niwa-model-switch.el ends here
