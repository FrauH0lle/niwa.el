;;; test-niwa-queue.el --- Composer delivery across compaction -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the ordinary pending-input queue through both composer send keys.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-chat)
(require 'niwa-compact-run)
(require 'niwa-hooks)
(require 'niwa-pending-inputs)
(require 'niwa-recovery)
(require 'niwa-view)
(require 'niwa-view-composer)

(niwa-deftest niwa-view-send/compaction (:quiet t)
  (niwa-view-test--with-buffers
    (let* ((workspace (niwa-workspace--create :type 'file :id "queue" :name "queue"
                                              :root (niwa-test--placeholder-root)))
           (session (niwa-session-create "main" workspace))
           (state (niwa-compact-run--state-create :session session :chat-buffer data-buf))
           (fsm (gptel-make-fsm :info (list :buffer data-buf)))
           callbacks sent)
      (with-current-buffer data-buf
        (setq-local niwa--session session niwa--workspace workspace
                    niwa-compact-run-in-flight t))
      (with-current-buffer view-buf
        (setq-local niwa--session session niwa--workspace workspace)
        (cl-letf* ((schedule (symbol-function 'run-at-time))
                   ((symbol-function 'run-at-time)
                    (lambda (time repeat function &rest args)
                      (if (memq function '(niwa-pending-inputs--offer-idle-work-now
                                           niwa-view--run-follow-up-drain))
                          (push (cons function args) callbacks)
                        (apply schedule time repeat function args))))
                   ((symbol-function 'niwa--dispatch-request)
                    (lambda (_model _send input &rest _)
                      (push input sent)
                      (setq-local niwa--current-request (niwa-request--create :session session)))))
          (cl-flet ((submit (text &optional send)
                      (niwa-view-test--insert-composer-draft text)
                      (with-current-buffer (niwa-view-composer-buffer)
                        (funcall (or send #'niwa-view-send))))
                    (pending () (mapcar (lambda (entry) (plist-get entry :input))
                                        (niwa-session-pending-follow-ups session)))
                    (run-offers ()
                      (while callbacks
                        (let ((call (pop callbacks))) (apply (car call) (cdr call)))))
                    (end-turn ()
                      (with-current-buffer data-buf (setq niwa--current-request nil))
                      (niwa-view--schedule-follow-up-drain fsm)))
            ,test)))))
  (test)
  :doc "manual success releases FIFO once, waiting for a newer draft to clear"
  (let ((draft "> new draft\nkeep this"))
    (submit "first")
    (submit "second" #'niwa-view-send-follow-up)
    (should (equal '("first" "second") (pending)))
    (should-not callbacks)
    (should (string-empty-p (niwa-view-composer-draft-text nil t)))
    (niwa-view-test--insert-composer-draft draft 3)
    (niwa-compact-run--finish state nil)
    (niwa-compact-run--finish state nil)
    (should (= 1 (length callbacks)))
    (run-offers)
    (should-not sent)
    (should (equal draft (niwa-view-composer-draft-text nil t)))
    (should (= 3 (niwa-view-test--composer-point-offset)))
    (niwa-view--clear-input)
    (run-offers)
    (should (equal '("first") sent))
    (should (equal '("second") (pending)))
    (end-turn)
    (run-offers)
    (should (equal '("second" "first") sent))
    (should-not (pending)))

  :doc "automatic compaction keeps the original turn ahead of a follow-up"
  (progn
    (setf (niwa-compact-run--state-auto state) t)
    (with-current-buffer data-buf
      (setq-local niwa--current-request (niwa-request--create :session session :fsm fsm)))
    (submit "later")
    (should-not (niwa-session-pending-steering session))
    (niwa-compact-run--finish state nil)
    (run-offers)
    (should-not sent)
    (should (equal '("later") (pending)))
    (end-turn)
    (run-offers)
    (should (equal '("later") sent))
    (should-not (pending)))

  :doc "failure and cancellation leave input retractable despite a late success"
  (dolist (aborted '(nil t))
    (with-current-buffer data-buf (setq niwa-compact-run-in-flight t))
    (let ((run (niwa-compact-run--state-create :chat-buffer data-buf)))
      (submit "recover")
      (niwa-compact-run--finish run "failed" aborted)
      (niwa-compact-run--finish run nil)
      (run-offers)
      (should-not sent)
      (should (equal '("recover") (pending)))
      (niwa-view-retract-pending)
      (should-not (pending))
      (should (equal "recover" (niwa-view-composer-draft-text nil t)))
      (niwa-view--clear-input)))

  :doc "a compaction starting in the submit hook defers rather than losing the draft"
  (progn
    (with-current-buffer data-buf (setq niwa-compact-run-in-flight nil))
    (cl-letf (((symbol-function 'niwa-hooks-run-event)
               (lambda (_event _payload callback &rest _)
                 (with-current-buffer data-buf (setq niwa-compact-run-in-flight t))
                 (funcall callback nil))))
      (submit "hook race"))
    (should-not sent)
    (should (equal '("hook race") (pending)))
    (niwa-compact-run--finish state nil)
    (run-offers)
    (should (equal '("hook race") sent))
    (should-not (pending)))

  :doc "a second drain during durable intent publication cannot claim the same entry"
  (let ((claims 0))
    (submit "once")
    (niwa-compact-run--finish state nil)
    (cl-letf (((symbol-function 'niwa-recovery-save-now)
               (lambda (_session)
                 (when (= 1 (cl-incf claims))
                   (niwa-view--drain-follow-up data-buf)))))
      (run-offers))
    (should (= 1 claims))
    (should (equal '("once") sent))
    (should-not (pending)))

  :doc "failed intent publication releases the unsent entry for explicit resume"
  (progn
    (submit "retry")
    (niwa-compact-run--finish state nil)
    (cl-letf (((symbol-function 'niwa-recovery-save-now)
               (lambda (_session) (error "Cannot publish"))))
      (should-error (run-offers)))
    (should-not sent)
    (should (equal '("retry") (pending)))
    (niwa-view-resume-pending)
    (should (equal '("retry") sent))
    (should-not (pending)))

  :doc "compaction never converts commands or explicit steering into follow-ups"
  (progn
    (with-current-buffer data-buf
      (setq-local niwa--current-request (niwa-request--create :session session :fsm fsm)))
    (should-error (submit "/compact") :type 'user-error)
    (should-error (niwa-view--send-root "steer") :type 'user-error)
    (should (equal "/compact" (niwa-view-composer-draft-text nil t)))
    (should-not (pending))
    (should-not (niwa-session-pending-steering session))
    (should-not sent)))

(provide 'test-niwa-queue)
;;; test-niwa-queue.el ends here
