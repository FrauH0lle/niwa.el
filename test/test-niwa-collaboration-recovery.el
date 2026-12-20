;;; test-niwa-collaboration-recovery.el --- Recovery authority -*- lexical-binding: t -*-
;;; Commentary:
;; Login and repair frames have the same explicit owner boundary.
;;; Code:
(require 'helpers (file-name-concat (file-name-directory (or load-file-name buffer-file-name)) "helpers"))
(require 'niwa-collaboration-recovery)
(require 'niwa-collaboration)
(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name)) "niwa-engine-test-support"))

(niwa-deftest niwa-collaboration-recovery-handle (:quiet t)
  ,test
  (test)
  :doc "ordinary guests cannot change recovery state"
  (let* ((guests (make-hash-table :test #'eql))
	 (room (list :guests guests)))
    (puthash 1 '(:writable t :owner nil) guests)
    (dolist (action '("model" "effort" "preset" "history" "retry" "login" "login-code" "cancel-login" "update" "input-discard"))
      (should-error (niwa-collaboration-recovery-handle room 1 (list :action action)) :type 'user-error)))
  :doc "owner requeue discards failed live preparation and keeps input provenance"
  (niwa-engine-test--with-session
    (niwa-request-end)
    (let* ((submission (niwa-prompt-submission-create :input "fresh" :session session :state 'reserved))
           (entry (list :id 1 :category 'steering :state 'failed-turn :input "fresh"
                        :guest-name "Owner" :request-id "old" :submission submission
                        :request-context '(:old t)))
           (guests (make-hash-table :test #'eql))
           (room (list :session session :data-buffer buffer :guests guests)))
      (puthash 1 (list :owner t :writable t) guests)
      (setf (niwa-session-pending-steering session) (list entry)
            (niwa-session-pending-input-next-id session) 1
            (niwa-session-pending-input-failure-paused session) t)
      (cl-letf (((symbol-function 'niwa-collaboration--publish-status) #'ignore)
                ((symbol-function 'niwa-collaboration--publish-queue) #'ignore)
                ((symbol-function 'niwa-collaboration-recovery-send) #'ignore))
        (niwa-collaboration-recovery-handle room 1 '(:action "input-requeue" :value 1)))
      (let ((queued (car (niwa-session-pending-follow-ups session))))
        (should (equal "fresh" (plist-get queued :input)))
        (should (equal "Owner" (plist-get queued :guest-name)))
        (should-not (plist-get queued :submission))
        (should-not (plist-get queued :request-context))
        (should-not (plist-get queued :request-id))
        (should-not (niwa-session-pending-steering session))
        (should (niwa-session-pending-input-failure-paused session)))))
  :doc "owner model choice uses offered models and resolves model and login gates"
  (test-niwa-collaboration-recovery--with-owner
    (niwa-recovery-report session "model" 'model "Gone:old is unavailable; select a model" t)
    (niwa-recovery-report session "authentication" 'authentication "Expired" t)
    (should-error (niwa-collaboration-recovery-handle
                   room 1 '(:action "model" :value "Recovery:missing"))
                  :type 'user-error)
    (niwa-collaboration-recovery-handle room 1 '(:action "model" :value "Recovery:second"))
    (should (eq 'second gptel-model))
    (should (equal "Recovery:second" (niwa-session-model-provider session)))
    (should-not (niwa-recovery-blocker session)))
  :doc "a stale recovery action cannot detach a healthy local native history"
  (test-niwa-collaboration-recovery--with-owner
    (setf (niwa-session-external-conversations session)
          (list (list "root" :engine 'claude-code :id "healthy" :state 'ready
                      :host (system-name)
                      :directory (expand-file-name niwa-claude-code-directory))))
    (let ((before (copy-tree (niwa-session-external-conversations session))))
      (should-error (niwa-collaboration-recovery-handle room 1 '(:action "history" :value "root"))
                    :type 'user-error)
      (should (equal before (niwa-session-external-conversations session)))))
  :doc "refused login never replaces the owner's selected provider"
  (test-niwa-collaboration-recovery--with-owner
    (let* ((previous (gptel-make-openai-oauth "Previous"))
           (guest (gethash 1 guests)))
      (plist-put guest :recovery-backend previous)
      (should-error (niwa-collaboration-recovery-handle
                     room 1 '(:action "login" :provider "Recovery")) :type 'user-error)
      (should (eq previous (plist-get guest :recovery-backend)))))
  :doc "retry clears the failure pause once retained input is resolved"
  (test-niwa-collaboration-recovery--with-owner
    (niwa-session-set-pending-input-failure-paused session t)
    (niwa-collaboration-recovery-handle room 1 '(:action "retry"))
    (should-not (niwa-session-pending-input-failure-paused session)))
  :doc "runtime updates are refused outside Claude sessions"
  (test-niwa-collaboration-recovery--with-owner
    (should-error (niwa-collaboration-recovery-handle room 1 '(:action "update"))
                  :type 'user-error))
  :doc "a replacement preset resolves a missing-preset blocker"
  (test-niwa-collaboration-recovery--with-owner
    (let ((niwa-preset--registry nil)
          (gptel--known-presets nil))
      (niwa-define-preset test-recovery-preset
        :description "Recovery")
      (setf (niwa-session-preset-name session) 'missing)
      (niwa-recovery-report session "preset" 'configuration "Preset missing is unavailable" t)
      (cl-letf (((symbol-function 'niwa-agents--setup-for-request) #'ignore)
                ((symbol-function 'niwa-preset--setup-catalog) #'ignore)
                ((symbol-function 'niwa-preset--setup-extras) #'ignore))
        (niwa-collaboration-recovery-handle
         room 1 '(:action "preset" :value "test-recovery-preset")))
      (should (eq 'test-recovery-preset (niwa-session-preset-name session)))
      (should-not (niwa-recovery-blocker session)))))

(defmacro test-niwa-collaboration-recovery--with-owner (&rest body)
  "Run BODY with an idle fixture session shared to owner peer 1.
BODY sees ROOM, SESSION, BUFFER and SENT, the frames sent to peers."
  (declare (indent 0) (debug t))
  `(niwa-engine-test--with-session
     (niwa-request-end)
     (let* ((gptel--known-backends nil)
            (backend (gptel-make-openai "Recovery" :key "test" :models '(first second)))
            (guests (make-hash-table :test #'eql))
            (room (list :session session :data-buffer buffer :guests guests :transport 'transport))
            (niwa-collaboration--rooms (niwa-test-room-registry room))
            sent)
       (puthash 1 (list :owner t :writable t) guests)
       (setq-local gptel-backend backend gptel-model 'first)
       (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                  (lambda (_transport peer frame) (push (cons peer frame) sent)))
                 ((symbol-function 'niwa-collaboration--publish-status) #'ignore)
                 ((symbol-function 'niwa-collaboration--publish-queue) #'ignore))
         ,@body))))

(niwa-deftest niwa-collaboration-recovery--ask (:quiet t)
  (test-niwa-collaboration-recovery--with-owner
    (require 'niwa-collaboration-guest)
    (require 'niwa-interaction-prompt)
    (require 'niwa-model-switch)
    (require 'niwa-models)
    (require 'niwa-compact)
    (require 'niwa-working-context)
    (require 'niwa-chat)
    (let ((niwa-interaction-prompt-settled-hook '(niwa-collaboration--on-prompt-settled))
          (niwa-collaboration-remote-interactions t)
          (niwa-compact-estimation--usage-totals '(:context 7000))
          (requests (make-hash-table :test #'eql))
          (schedule (symbol-function 'run-at-time))
          timeout timer trimmed compacted)
      (plist-put room :ui-requests requests)
      (plist-put room :room-id "live")
      (puthash 2 (list :owner t :writable t) guests)
      (cl-letf (((symbol-function 'niwa-model-usable-input-tokens)
                 (lambda (policy) (if (eq (plist-get policy :model) 'second) 5000 20000)))
                ((symbol-function 'niwa-working-context-enabled-p) (lambda (&rest _) t))
                ((symbol-function 'niwa-working-context--live-eval-p) (lambda (_) t))
                ((symbol-function 'niwa--submit-generated-turn)
                 (lambda (prompt &rest _) (push prompt trimmed)))
                ((symbol-function 'niwa-compact) (lambda (&rest _) (setq compacted t)))
                ((symbol-function 'run-at-time)
                 (lambda (delay repeat fn &rest args)
                   (let ((scheduled (apply schedule delay repeat fn args)))
                     (when (equal delay 120)
                       (setq timer scheduled timeout (lambda () (apply fn args))))
                     scheduled))))
        (cl-labels ((choose (peer option)
                      (niwa-collaboration--handle-ui-response
                       room peer (list :reqId (car (hash-table-keys requests)) :option option)))
                    (start () (niwa-collaboration-recovery-handle
                               room 1 '(:action "model" :value "Recovery:second"))))
          (unwind-protect (progn ,test)
            (when timer (cancel-timer timer)))))))
  (test)
  :doc "only the requester sees, answers and retires a model question"
  (progn
    (start)
    (should (eq gptel-model 'first))
    (should-not trimmed)
    (let ((cards (cl-remove-if-not (lambda (row) (equal (plist-get (cdr row) :t) "ui-request")) sent)))
      (should (equal '(1) (mapcar #'car cards)))
      (should (equal '("Trim First" "Compact" "Cancel")
                     (mapcar (lambda (item) (cdr (assoc "label" item))) (plist-get (cdar cards) :options)))))
    (setq sent nil)
    (niwa-collaboration--send-ui-requests room 2)
    (choose 2 0)
    (should-not sent)
    (should (= (hash-table-count requests) 1))
    (choose 1 2)
    (should (equal '(1) (mapcar #'car sent)))
    (should (equal "ui-request-end" (plist-get (cdar sent) :t)))
    (should-not (memq timer timer-list))
    (funcall timeout)
    (should-not (or trimmed compacted))
    (should (eq gptel-model 'first))
    (start)
    (choose 1 1)
    (should compacted)
    (should (eq gptel-model 'second)))
  :doc "an unanswered choice trims exactly once after two minutes even if the tab leaves"
  (progn
    (start)
    (should-not trimmed)
    (remhash 1 guests)
    (funcall timeout)
    (funcall timeout)
    (should (length= trimmed 1))
    (should (zerop (hash-table-count requests))))
  :doc "a newer choice supersedes the older timeout and can trim explicitly"
  (progn
    (start)
    (let ((previous timeout))
      (start)
      (funcall previous)
      (should-not trimmed))
    (choose 1 0)
    (should (length= trimmed 1)))
  :doc "preset changes also wait and revoked grants cannot switch on timeout"
  (let ((gptel--known-presets '((smaller :model second)))
        (niwa-preset--registry '((smaller))))
    (niwa-collaboration-recovery-handle room 1 '(:action "preset" :value "smaller"))
    (should (= (hash-table-count requests) 1))
    (plist-put room :room-id "new")
    (funcall timeout)
    (should-not trimmed)
    (should (eq gptel-model 'first))))

(niwa-deftest niwa-collaboration-recovery-usage (:quiet t)
  (test-niwa-collaboration-recovery--with-owner
    (require 'niwa-collaboration-invitation)
    (require 'niwa-subscription-usage-provider)
    (require 'niwa-claude-code-usage)
    ,test)
  (test)
  :doc "usage is private, even when a peer number is reused"
  (let ((callback nil))
    (setq-local niwa-compact-estimation--usage-totals '(:context 42 :usd 0.25))
    (puthash 2 (list :writable t) guests)
    (should-error (niwa-collaboration-recovery-usage room 2) :type 'user-error)
    (cl-letf (((symbol-function 'niwa-subscription-usage-provider-backends)
               (lambda () (list (cons backend t))))
              ((symbol-function 'niwa-subscription-usage-provider-readings)
               (lambda (_backend fn) (setq callback fn) #'ignore)))
      (niwa-collaboration-recovery-usage room 1)
      (funcall callback '((:quota "Weekly" :used-percent 5)) nil)
      (should (equal 42 (plist-get (cdar sent) :context)))
      (should (equal 0.25 (plist-get (cdar sent) :usd)))
      (should (= 5 (plist-get (aref (plist-get (aref (plist-get (cdar sent) :providers) 0)
                                                :readings) 0) :usedPercent)))
      (niwa-collaboration-recovery-usage room 1)
      (puthash 1 (list :owner t :writable t) guests)
      (funcall callback nil "private diagnostics")
      (should (= (length sent) 1))))
  :doc "a workspace owner sees the meter but does not fetch host quotas"
  (cl-letf (((symbol-function 'niwa-collaboration-host-authority-p) #'ignore)
            ((symbol-function 'niwa-subscription-usage-provider-backends)
             (lambda () (ert-fail "No host authority"))))
    (niwa-collaboration-recovery-usage room 1)
    (should (plist-member (cdar sent) :context))
    (should-not (plist-member (cdar sent) :providers)))
  :doc "a delivered Claude sample remains readable without changing delivery"
  (progn
    (require 'niwa-claude-code-backend)
    (setq-local niwa-claude-code-usage--meter
                '(:turn 3 :delivered 3 :threshold 100 :context 30 :current ("r" :usd 0.5)))
    (cl-letf (((symbol-function 'niwa-engine-external-p) (lambda (_) t)))
      (niwa-collaboration-recovery-usage room 1)
      (should (= 100 (plist-get (cdar sent) :window)))
      (should (= 0.5 (plist-get (cdar sent) :usd)))
      (should (= 3 (plist-get niwa-claude-code-usage--meter :delivered))))))

(niwa-deftest niwa-collaboration-recovery-effort (:quiet t)
  (test-niwa-collaboration-recovery--with-owner
    (cl-letf (((symbol-plist 'first) '(:reasoning-effort (member low high)))
              ((symbol-plist 'second) nil))
      (setq-local gptel-reasoning-effort nil)
      ,test))
  (test)
  :doc "owners receive supported efforts and host-confirmed persisted selections"
  (progn
    (niwa-collaboration-recovery-send room 1)
    (should (equal ["low" "high"] (plist-get (cdar sent) :efforts)))
    (should (plist-member (cdar sent) :effort))
    (should-not (plist-get (cdar sent) :effort))
    (setq sent nil)
    (niwa-collaboration-recovery-handle room 1 '(:action "effort" :value "high"))
    (should (eq 'high gptel-reasoning-effort))
    (should (eq 'high (niwa-session-reasoning-effort session)))
    (should (equal "high" (plist-get (cdar sent) :effort)))
    (niwa-collaboration-recovery-handle room 1 '(:action "effort" :value nil))
    (should-not gptel-reasoning-effort)
    (should-not (niwa-session-reasoning-effort session))
    (should (plist-member (cdar sent) :effort))
    (should-not (plist-get (cdar sent) :effort)))
  :doc "unsupported and malformed effort values cannot silently select default"
  (progn
    (niwa-model-set-session-effort session 'low buffer)
    (dolist (value '("medium" "" "default" "browser-unknown-effort" 42 t high ("high")))
      (should-error (niwa-collaboration-recovery-handle
                     room 1 (list :action "effort" :value value)) :type 'user-error)
      (should (eq 'low gptel-reasoning-effort))
      (should (eq 'low (niwa-session-reasoning-effort session))))
    (should-error (niwa-collaboration-recovery-handle room 1 '(:action "effort"))
                  :type 'user-error)
    (should (eq 'low gptel-reasoning-effort)))
  :doc "model changes refresh choices and refuse stale unsupported efforts"
  (progn
    (niwa-model-set-session-effort session 'high buffer)
    (niwa-collaboration-recovery-handle room 1 '(:action "model" :value "Recovery:second"))
    (should (equal [] (plist-get (cdar sent) :efforts)))
    (should-not (plist-get (cdar sent) :effort))
    (should-not gptel-reasoning-effort)
    (should-error (niwa-collaboration-recovery-handle
                   room 1 '(:action "effort" :value "high")) :type 'user-error))
  :doc "effort changes retain supported effort when switching models"
  (progn
    (put 'second :reasoning-effort '(member high))
    (niwa-collaboration-recovery-handle room 1 '(:action "effort" :value "high"))
    (niwa-collaboration-recovery-handle room 1 '(:action "model" :value "Recovery:second"))
    (should (equal ["high"] (plist-get (cdar sent) :efforts)))
    (should (equal "high" (plist-get (cdar sent) :effort)))
    (should (eq 'high (niwa-session-reasoning-effort session))))
  :doc "root and child turns block effort changes before mutation"
  (dolist (busy-function '(niwa-turn-busy-p niwa-agent-control-active-turn-p))
    (cl-letf (((symbol-function busy-function) (lambda (&rest _) t)))
      (should-error (niwa-collaboration-recovery-handle
                     room 1 '(:action "effort" :value "high")) :type 'user-error)
      (should-not gptel-reasoning-effort)
      (should-not (niwa-session-reasoning-effort session))))
  :doc "effort selection requires current session mutation authority"
  (let (checked)
    (cl-letf (((symbol-function 'niwa-session-artifacts-assert-new-mutation-authority)
               (lambda (_session) (setq checked t) (user-error "Fixture stale authority"))))
      (should-error (niwa-collaboration-recovery-handle
                     room 1 '(:action "effort" :value "high")) :type 'user-error)
      (should checked)
      (should-not gptel-reasoning-effort)
      (should-not (niwa-session-reasoning-effort session)))))

(niwa-deftest niwa-collaboration-recovery-effort-owners
  (:quiet t :doc "effort changes refresh all owners even when public status is unchanged")
  (let ((publish-status (symbol-function 'niwa-collaboration--publish-status)))
    (test-niwa-collaboration-recovery--with-owner
      (cl-letf (((symbol-plist 'first) '(:reasoning-effort (member low high)))
                ((symbol-function 'niwa-collaboration--publish-status) publish-status))
        (setq-local gptel-reasoning-effort nil)
        (puthash 1 (list :owner t :writable t :ready t) guests)
        (puthash 2 (list :owner t :writable t :ready t) guests)
        (puthash 3 (list :owner nil :writable t :ready t) guests)
        (niwa-collaboration--publish-status room)
        (dolist (peer '(1 2))
          (should (plist-member (plist-get (gethash peer guests) :recovery-state) :effort)))
        (let ((status (plist-get room :status)))
          (dolist (value '("high" nil))
            (setq sent nil)
            (niwa-collaboration-recovery-handle
             room 1 (list :action "effort" :value value))
            (should (equal status (plist-get room :status)))
            (should (equal '(1 2) (sort (mapcar #'car sent) #'<)))
            (dolist (entry sent)
              (should (equal "recovery" (plist-get (cdr entry) :t)))
              (should (equal value (plist-get (cdr entry) :effort))))))))))

(niwa-deftest niwa-collaboration-recovery-send (:quiet t)
  ,test
  (test)
  :doc "sends nothing to a peer without an owner link"
  (let ((room (list :guests (make-hash-table :test #'eql))) sent)
    (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
               (lambda (&rest _) (setq sent t))))
      (niwa-collaboration-recovery-send room 1)
      (should-not sent)))
  :doc "gives owners reviewable input, recoverable histories and host details"
  (test-niwa-collaboration-recovery--with-owner
    (setf (niwa-session-pending-steering session)
          (list (list :id 4 :category 'steering :state 'failed-turn :input "lost")
                (list :id 5 :category 'steering :input "pending"))
          (niwa-session-external-conversations session)
          (list (list "root" :engine 'claude-code :id "native" :state 'diverged)
                (list "/root/pruned" :engine 'claude-code :id "child" :state 'diverged)))
    (setq sent nil)
    ;; Reporting the issue refreshes the owner; an unchanged frame is not resent.
    (niwa-recovery-report session "authentication" 'dependency "Searching for program: /opt/claude" t)
    (niwa-collaboration-recovery-send room 1)
    (should (= 1 (length sent)))
    (let ((frame (cdr (assq 1 sent))))
      (should (equal "recovery" (plist-get frame :t)))
      (should (equal [(:id 4 :text "lost")] (plist-get frame :steering)))
      ;; A pruned child's history cannot be recovered, so it is not offered.
      (should (equal ["root"] (plist-get frame :histories)))
      ;; The queue is not paused, and an API-key provider has no browser login.
      (should (eq :json-false (plist-get frame :paused)))
      (should (equal [] (plist-get frame :providers)))
      (should-not (plist-get frame :provider))
      (should (string-search "/opt/claude" (prin1-to-string (plist-get frame :issues))))
      (should (member "Recovery:second" (append (plist-get frame :models) nil)))
      ;; The current model is named as the picker offers it.
      (should (equal "Recovery:first" (plist-get frame :model)))
      ;; Runtime maintenance belongs to Claude sessions only.
      (should-not (plist-get frame :runtime))))

  :doc "live queue and request updates expose new recovery choices only to owners"
  (niwa-engine-test--with-session
    (niwa-request-end)
    (let* ((gptel--known-backends nil)
           (guests (make-hash-table :test #'eql))
           (room (list :session session :data-buffer buffer :guests guests))
           (niwa-collaboration--rooms (make-hash-table :test #'eq))
           (model-candidates (symbol-function 'niwa-model-candidates))
           (model-reads 0)
           (runtime-reads 0)
           sent)
      (puthash buffer room niwa-collaboration--rooms)
      ;; Runtime state belongs to Claude sessions.
      (setq-local gptel-backend (niwa-claude-code-register))
      (puthash 1 (list :owner t :writable t :ready t) guests)
      (puthash 2 (list :owner nil :writable t :ready t) guests)
      (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                 (lambda (_transport peer frame) (push (cons peer frame) sent) t))
                ((symbol-function 'niwa-collaboration--transport-control) #'ignore)
                ((symbol-function 'niwa-model-candidates)
                 (lambda () (cl-incf model-reads) (funcall model-candidates)))
                ((symbol-function 'niwa-claude-code-maintenance-state)
                 (lambda () (cl-incf runtime-reads) nil)))
        (niwa-collaboration-recovery-send room 1)
        (setq sent nil)
        (setf (niwa-session-pending-steering session)
              (list (list :id 1 :category 'steering :state 'failed-turn :input "retained")))
        (niwa-collaboration-notify-queue-changed session)
        (let ((frames (cl-remove-if-not
                       (lambda (entry) (equal "recovery" (plist-get (cdr entry) :t))) sent)))
          (should (= 1 (length frames)))
          (should (= 1 (caar frames)))
          (should (equal "retained" (plist-get (aref (plist-get (cdar frames) :steering) 0) :text))))
        (setq sent nil)
        (niwa-collaboration-notify-queue-changed session)
        (should-not sent)
        (setf (niwa-session-external-conversations session)
              (list (cons "root" (list :engine 'claude-code :id "fixture" :start-failed t))))
        (niwa-recovery-report session "history" 'history "Recover history" t)
        (let ((frames (cl-remove-if-not
                       (lambda (entry) (equal "recovery" (plist-get (cdr entry) :t))) sent)))
          (should (= 1 (length frames)))
          (should (equal ["root"] (plist-get (cdar frames) :histories))))
        (should (= runtime-reads 1))
        (setq sent nil)
        (let ((before model-reads))
          (dotimes (_ 20) (niwa-collaboration--publish-status room))
          (should (= before model-reads))
          (should-not sent))
        (niwa-collaboration-recovery-runtime-changed '(:status "ready" :message "Updated"))
        (should (= runtime-reads 1))
        (should (equal "Updated" (plist-get (plist-get (cdar sent) :runtime) :message)))))))

(niwa-deftest niwa-collaboration-recovery-auth-changed
  (:doc "authentication changes refresh only owners viewing that credential store")
  (let* ((gptel--known-backends nil)
         (codex (gptel-make-openai-oauth "Recovery Codex"))
         (claude (niwa-claude-code-register))
         (first (generate-new-buffer " *recovery-codex*"))
         (second (generate-new-buffer " *recovery-claude*"))
         (niwa-collaboration--rooms (make-hash-table :test #'eq))
         (first-guests (make-hash-table :test #'eql))
         (second-guests (make-hash-table :test #'eql))
         sent)
    (unwind-protect
        (progn
          (with-current-buffer first (setq-local gptel-backend codex))
          (with-current-buffer second (setq-local gptel-backend claude))
          (puthash 1 (list :owner t :writable t) first-guests)
          (puthash 2 (list :owner t :writable t :recovery-backend codex) second-guests)
          (puthash 3 (list :owner t :writable t) second-guests)
          (puthash first (list :data-buffer first :guests first-guests) niwa-collaboration--rooms)
          (puthash second (list :data-buffer second :guests second-guests) niwa-collaboration--rooms)
          (cl-letf (((symbol-function 'niwa-collaboration-recovery-send)
                     (lambda (_room peer) (push peer sent))))
            (niwa-collaboration-recovery-auth-changed claude nil)
            (should (equal '(3) sent))
            (setq sent nil)
            (niwa-collaboration-recovery-auth-changed codex nil)
            (should (equal '(1 2) (sort sent #'<)))
            (should (eq codex (plist-get (gethash 2 second-guests) :recovery-backend)))
            (should-not (plist-get (gethash 1 first-guests) :recovery-backend))))
      (kill-buffer first)
      (kill-buffer second))))

(provide 'test-niwa-collaboration-recovery)
;;; test-niwa-collaboration-recovery.el ends here
