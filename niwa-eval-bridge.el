;;; niwa-eval-bridge.el --- Niwa tool calls from live Eval -*- lexical-binding: t -*-

;;; Commentary:
;; Live Lisp runs in the editor process.  A bridge call parks its Lisp thread
;; while the ordinary event loop dispatches and settles the child pipeline.

;;; Code:

(require 'cl-lib)
(require 'niwa-structs)

(autoload 'niwa-pipeline-active-tool-use-id "niwa-pipeline")
(autoload 'niwa-pipeline-run-tool-outcome "niwa-pipeline")
(autoload 'niwa-tool-for-call "niwa-tool-registry")
(autoload 'niwa-tool-media-reference-items "niwa-tool-media")
(autoload 'niwa-tools--current-context "niwa-tools")
(autoload 'niwa-tools--eval-roster "niwa-tools")
(autoload 'niwa-transport-run-at-time "niwa-transport")
(autoload 'niwa-view-capture-window-configuration "niwa-view-viewport")
(declare-function niwa-view-stream-handle-tool-progress "niwa-view-stream" (event))
(defvar niwa-tools--current-engine)

(defvar niwa-eval-bridge--call nil
  "Bridge entry bound only while evaluating a live Eval expression.")

(defun niwa-call-tool (name &rest args)
  "Call Niwa tool NAME with keyword ARGS during live Eval.
Return the tool's Lisp result, or (:error RESULT) on tool failure.
An authorization denial stops the Eval.  Pending calls are cancellable."
  (unless niwa-eval-bridge--call
    (error "Call niwa-call-tool from live Eval only"))
  (unless (and (stringp name) (cl-evenp (length args))
               (cl-loop for key in args by #'cddr always (keywordp key)))
    (error "Expected (niwa-call-tool \"Name\" :keyword value ...)"))
  (funcall niwa-eval-bridge--call name args))

(defun niwa-eval-bridge-run (callback evaluate preserve-ui)
  "Run EVALUATE in this Emacs and deliver its result to CALLBACK.
EVALUATE receives a predicate indicating whether any child was dispatched.
When PRESERVE-UI is non-nil, restore the layout before each bridge wait
and at the end of evaluation.  Return the pipeline cancellation registration."
  (let* ((buffer (current-buffer))
         (directory default-directory)
         (request niwa--current-request)
         (invocation niwa--agent-invocation)
         (engine (bound-and-true-p niwa-tools--current-engine))
         (parent (or (niwa-pipeline-active-tool-use-id)
                     (format "eval-%s" (gensym))))
         (roster (niwa-tools--eval-roster (niwa-tools--current-context) :engine engine))
         (mutex (make-mutex "Niwa Eval"))
         (ready (make-condition-variable mutex))
         (abort (make-symbol "niwa-eval-abort"))
         (order 0) calls side-channel pending-cancel cancelled settled worker layout)
    (cl-labels
        ((facts () (list :kind 'eval :calls (copy-tree (reverse calls) t)))
         (progress (event)
           (when (fboundp 'niwa-view-stream-handle-tool-progress)
             (ignore-errors
               (niwa-view-stream-handle-tool-progress
                (list :type event :data-buffer buffer :tool-use-id parent
                      :facts (and (eq event 'progress) (facts)))))))
         (receipt (envelope)
           (when calls (setq envelope (plist-put envelope :render-data (facts))))
           (append envelope side-channel))
         (restore-layout ()
           (when layout
             (let ((restore layout))
               (setq layout nil)
               (funcall restore))))
         (dispatch (name args done)
           (let* ((id (format "%s/%d" parent (cl-incf order)))
                  (row (list :id id :order order :tool name :args (copy-tree args t)
                             :status 'running :result nil :render-data nil :media nil))
                  (finish
                   (lambda (outcome)
                     (let ((result (plist-get outcome :result))
                           (reason (plist-get outcome :reason)))
                       (setf (plist-get row :status)
                             (cond ((eq reason 'permission-denied) 'denied)
                                   ((eq reason 'cancelled) 'cancelled)
                                   (t (plist-get outcome :status)))
                             (plist-get row :result) result
                             (plist-get row :render-data) (plist-get outcome :render-data)
                             (plist-get row :media) (niwa-tool-media-reference-items
                                                     (plist-get outcome :media)))
                       (dolist (key '(:media :hook-additional-context :hook-audit-records
                                     :input-repairs))
                         (setq side-channel
                               (plist-put side-channel key
                                          (append (plist-get side-channel key)
                                                  (plist-get outcome key)))))
                       (setq pending-cancel nil)
                       (funcall done outcome)
                       (unless cancelled (progress 'progress))))))
             (push row calls)
             (progress 'progress)
             (condition-case err
                 (let ((cancel
                        (with-current-buffer buffer
                          (let ((niwa--current-request request)
                                (niwa--agent-invocation invocation))
                            (niwa-pipeline-run-tool-outcome
                             (niwa-tool-for-call name) finish args
                             (list :tool-use-id id :engine engine :source 'eval
                                   :parent-tool-use-id parent
                                   :progress
                                   (lambda (event)
                                     (when (and (consp event)
                                                (eq (plist-get event :type) 'permission-approved))
                                       (setf (plist-get row :render-data)
                                             (list :permission-approvals
                                                   (plist-get event :permission-approvals)))
                                       (progress 'progress)))))))))
                   (if cancelled (funcall cancel)
                     (when (eq (plist-get row :status) 'running)
                       (setq pending-cancel cancel))))
               (error (funcall finish (list :status 'error :result (error-message-string err)))))))
         (call (name args)
           (unless (member name roster)
             (error "Tool %s is not available in this Eval; use ToolSearch" name))
           (restore-layout)
           (let (outcome)
             (with-mutex mutex
               (niwa-transport-run-at-time
                0 (lambda ()
                    (unless cancelled
                      (dispatch name args
                                (lambda (result)
                                  (with-mutex mutex
                                    (setq outcome result)
                                    (condition-notify ready)))))))
               (while (not (or outcome cancelled)) (condition-wait ready)))
             (when cancelled (signal 'quit nil))
             (when preserve-ui (setq layout (niwa-view-capture-window-configuration)))
             (let ((value (plist-get outcome :result)))
               (cond ((eq (plist-get outcome :reason) 'permission-denied)
                      (throw abort (list :status 'error :result value)))
                     ((eq (plist-get outcome :status) 'error) (list :error value))
                     (t value))))))
      (setq worker
            (make-thread
             (lambda ()
               (unless cancelled
                 (let ((envelope
                        (unwind-protect
                            (condition-case err
                                (with-current-buffer buffer
                                  (let ((default-directory directory)
                                        (niwa-eval-bridge--call #'call))
                                    (when preserve-ui
                                      (setq layout (niwa-view-capture-window-configuration)))
                                    (catch abort (funcall evaluate (lambda () calls)))))
                              (quit (list :status 'error :result "Error: Eval interrupted"))
                              (error (list :status 'error :result (error-message-string err))))
                          (restore-layout))))
                   (niwa-transport-run-at-time
                    0 (lambda ()
                        (unless cancelled
                          (setq settled t)
                          (when calls (progress 'terminal))
                          (funcall callback (receipt envelope))))))))
             "Niwa live Eval"))
      (list :cancel
            (lambda ()
              (unless (or cancelled settled)
                (with-mutex mutex
                  (setq cancelled t)
                  (condition-notify ready))
                (when pending-cancel (funcall pending-cancel))
                (when (thread-live-p worker) (thread-signal worker 'quit nil))
                (when (eq (plist-get (car calls) :status) 'running)
                  (setf (plist-get (car calls) :status) 'cancelled))
                (when calls (progress 'terminal))
                (receipt (list :status 'error :result "Eval interrupted"
                               :message "Eval interrupted; completed child effects were not undone."))))))))

(provide 'niwa-eval-bridge)
;;; niwa-eval-bridge.el ends here
