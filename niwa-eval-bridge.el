;;; niwa-eval-bridge.el --- Niwa tool calls from live eval -*- lexical-binding: t -*-

;;; Commentary:
;; Live Lisp runs in the editor process.  A bridge call parks its Lisp thread
;; while the ordinary event loop dispatches and settles the child pipeline.

;;; Code:

(require 'cl-lib)
(require 'macroexp)
(require 'niwa-structs)
(require 'niwa-working-context)

(autoload 'niwa-pipeline-active-tool-use-id "niwa-pipeline")
(autoload 'niwa-pipeline--copy-display-value "niwa-pipeline")
(autoload 'niwa-pipeline--head-tail-preview "niwa-pipeline")
(autoload 'niwa-pipeline-run-tool-outcome "niwa-pipeline")
(autoload 'niwa-request-owner-p "niwa-turn")
(autoload 'niwa-skills-activate-inline "niwa-skills-invoke")
(autoload 'niwa-tool-for-call "niwa-tool-registry")
(autoload 'niwa-tool-media-reference-items "niwa-tool-media")
(autoload 'niwa-tools--current-context "niwa-tools")
(autoload 'niwa-tools--eval-roster "niwa-tools")
(autoload 'niwa-tools-route-hint "niwa-tools")
(autoload 'niwa-transport-prepare-main-thread-wake "niwa-transport")
(autoload 'niwa-transport-run-on-main-thread "niwa-transport")
(autoload 'niwa-view-capture-window-configuration "niwa-view-viewport")
(declare-function niwa-view-stream-handle-tool-progress "niwa-view-stream" (event))
(defvar epg-pinentry-mode)
(defvar niwa-tools--current-engine)
(defvar niwa-transport-relay-to-main-thread)
(defvar read-eval)

(defvar niwa-eval-bridge--call nil
  "Bridge entry bound only while evaluating a live eval expression.")

(defun niwa-eval-bridge--refuse-question ()
  "Refuse a minibuffer question asked in a live eval thread.
This runs from `minibuffer-setup-hook'.  The question would wait in that
worker thread, which runs the editor's timers and process callbacks for as
long as it stays open.  Signal `inhibited-interaction' with the prompt
instead, so the form fails visibly.  `sit-for' and other event reads are
untouched."
  (when niwa-eval-bridge--call
    (signal 'inhibited-interaction
            (list (string-trim (substring-no-properties
                                (or (minibuffer-prompt) "")))))))

(add-hook 'minibuffer-setup-hook #'niwa-eval-bridge--refuse-question)

(define-error 'niwa-tool-error "Niwa tool failed")

(defun niwa-call-tool (name &rest args)
  "Call Niwa tool NAME with keyword ARGS during live eval.
Return the tool's Lisp result, or signal `niwa-tool-error' on failure.
Pending calls are cancellable."
  (unless niwa-eval-bridge--call
    (error "Call niwa-call-tool from live eval only"))
  (unless (and (stringp name) (cl-evenp (length args))
               (cl-loop for key in args by #'cddr always (keywordp key)))
    (signal 'niwa-tool-error '("Expected (niwa-call-tool \"Name\" :keyword value ...)")))
  (funcall niwa-eval-bridge--call name args))

(defun niwa-eval-bridge--result-text (value)
  "Represent Lisp VALUE as tool result text."
  (let ((print-circle t))
    (if (stringp value) value (prin1-to-string value))))

(defun niwa-eval-bridge-literal-call (expression)
  "Return (NAME . ARGS) for one literal `niwa-call-tool' EXPRESSION, or nil."
  (condition-case nil
      (let* ((read-eval nil)
             (parsed (read-from-string expression))
             (form (car parsed)))
        (and (eq (car-safe form) 'niwa-call-tool)
             (stringp (cadr form))
             (proper-list-p form)
             (cl-loop for (key value) on (cddr form) by #'cddr
                      always (and (keywordp key) (macroexp-const-p value)
                                  (or (atom value) (length= value 2))))
             ;; Reading a second form also signals EOF for incomplete input.
             (string-match-p (rx string-start (* (or space (seq ";" (* nonl)))) string-end)
                             (substring expression (cdr parsed)))
             (cl-evenp (length (cddr form)))
             (cons (cadr form)
                   (mapcar (lambda (arg)
                             (if (consp arg) (cadr arg) arg))
                           (cddr form)))))
    (error nil)))

(defun niwa-eval-bridge-run (callback evaluate preserve-ui &optional expression)
  "Run EVALUATE in this Emacs and deliver its result to CALLBACK.
EVALUATE receives a predicate indicating whether any child was dispatched.
When PRESERVE-UI is non-nil, restore the layout before each bridge wait
and at the end of evaluation, unless the user gave input since it was
captured.  EXPRESSION, when given, lets the row render as
its tool when it is one direct call.  Return the pipeline cancellation
registration."
  (let* ((buffer (current-buffer))
         (directory default-directory)
         (request niwa--current-request)
         (invocation niwa--agent-invocation)
         (engine (bound-and-true-p niwa-tools--current-engine))
         (parent (or (niwa-pipeline-active-tool-use-id)
                     (format "eval-%s" (gensym))))
         (owner (niwa-tools--current-context))
         (roster (niwa-tools--eval-roster owner :engine engine))
         (mutex (make-mutex "Niwa eval"))
         (ready (make-condition-variable mutex))
         (direct (and expression (car (niwa-eval-bridge-literal-call expression))))
         (order 0) calls side-channel pending-cancel cancelled settled worker layout)
    ;; Loads the transport before the worker binds its relay variable.
    (niwa-transport-prepare-main-thread-wake)
    (cl-labels
        ((facts ()
           (append (list :kind 'eval
                         :calls (niwa-pipeline--copy-display-value (reverse calls)))
                   (and direct (list :direct-tool direct))))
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
              ;; Input read while the form waited moved the user's own point,
              ;; window or draft; restoring the capture would undo it.
              (when (eql (car restore) num-nonmacro-input-events)
                (funcall (cdr restore))))))
         (dispatch (name args done)
           (let* ((id (format "%s/%d" parent (cl-incf order)))
                  (row (list :id id :order order :tool (copy-sequence name)
                             :args (niwa-pipeline--copy-display-value args)
                             :status 'running :result nil :render-data nil :media nil))
                  (finish
                   (lambda (outcome)
                     (when (and (plist-get outcome :skill-context)
                                (not (niwa-request-owner-p buffer request invocation)))
                       (setq outcome '(:status error :reason cancelled :result "Skill request is no longer active")))
                     (let ((result (plist-get outcome :result))
                           (reason (plist-get outcome :reason)))
                       (setf (plist-get row :status)
                             (cond ((eq reason 'permission-denied) 'denied)
                                   ((eq reason 'cancelled) 'cancelled)
                                   (t (plist-get outcome :status)))
                             (plist-get row :result)
                             (copy-sequence (niwa-pipeline--head-tail-preview
                                             (niwa-eval-bridge--result-text result)))
                             (plist-get row :render-data)
                             (niwa-pipeline--copy-display-value (plist-get outcome :render-data))
                             (plist-get row :media)
                             (niwa-pipeline--copy-display-value
                              (niwa-tool-media-reference-items (plist-get outcome :media))))
                       (when (and (equal name "skill") (eq (plist-get outcome :status) 'success))
                         ;; Lisp may discard or destructively edit the value it gets.
                         (setq side-channel
                               (plist-put side-channel :skill-results
                                          (append (plist-get side-channel :skill-results)
                                                  (list (copy-sequence (niwa-eval-bridge--result-text result))))))
                         (when-let* ((context (plist-get outcome :skill-context)))
                           (with-current-buffer buffer
                             (niwa-skills-activate-inline 'model context))))
                       (dolist (key '(:media :hook-additional-context :hook-audit-records
                                     :input-repairs))
                         (setq side-channel
                               (plist-put side-channel key
                                          (append (plist-get side-channel key)
                                                  (niwa-pipeline--copy-display-value
                                                   (plist-get outcome key))))))
                       (setq pending-cancel nil)
                       (funcall done outcome)
                       (unless cancelled (progress 'progress))))))
             (push row calls)
             (progress 'progress)
             (condition-case err
                 (let ((cancel
                        (progn
                          (unless (niwa-request-owner-p buffer request invocation)
                            (error "Eval request is no longer active"))
                          (with-current-buffer buffer
                            ;; A previous child or a wait can revoke an admitted route.
                            (unless (member name (niwa-tools--eval-roster owner :engine engine))
                              (error "Tool %s is no longer available.%s" name
                                     (or (niwa-tools-route-hint owner engine) "")))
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
         (call (name args &aux place shown)
           (unless (member name roster)
             (signal 'niwa-tool-error
                     (list (format "Tool %s is not available in this eval" name))))
           ;; Restoring the layout also switches the current buffer, where the
           ;; form's next edit or its cleanup would then land, and moves point
           ;; in displayed buffers.
           (setq place (point-marker))
           (save-current-buffer (restore-layout))
           (setq shown (point-marker))
           ;; Emacs locks a process to the thread that created it.  The form
           ;; may have started some; this wait cannot serve them.
           (dolist (process (process-list))
             (when (eq (process-thread process) (current-thread))
               (set-process-thread process nil)))
           (let (outcome)
             (unwind-protect
                 (with-mutex mutex
                   (niwa-transport-run-on-main-thread
                    (lambda ()
                      (unless cancelled
                        (dispatch name args
                                  (lambda (result)
                                    (with-mutex mutex
                                      (setq outcome result)
                                      (condition-notify ready)))))))
                   (while (not (or outcome cancelled)) (condition-wait ready)))
               ;; Also when interrupted: the form's cleanup may still edit.
               (when preserve-ui
                 ;; A configuration omits the current buffer's point, so capture
                 ;; from the session's buffer, not from one the form displays.
                 (save-current-buffer
                   (when (buffer-live-p buffer) (set-buffer buffer))
                   (setq layout (cons num-nonmacro-input-events
                                      (niwa-view-capture-window-configuration)))))
               ;; Point that moved during the wait is where the user put it.
               (when (and (eq (current-buffer) (marker-buffer place))
                          (= (point) shown))
                 (goto-char place))
               (set-marker place nil)
               (set-marker shown nil))
             (when cancelled (signal 'quit nil))
             (let ((value (plist-get outcome :result)))
               (if (eq (plist-get outcome :status) 'success)
                   value
                 (signal 'niwa-tool-error (list (niwa-eval-bridge--result-text value))))))))
      (setq worker
            (make-thread
             (lambda ()
               (unless cancelled
                 (let ((envelope
                        (unwind-protect
                            (condition-case err
                                (with-current-buffer buffer
                                  ;; A loopback pinentry asks in the minibuffer,
                                  ;; which this thread refuses, and epg leaves
                                  ;; gpg waiting when that question fails.
                                  ;; Make gpg refuse an uncached passphrase
                                  ;; itself.
                                  (cl-progv (and (eq (bound-and-true-p epg-pinentry-mode)
                                                     'loopback)
                                                 '(epg-pinentry-mode))
                                      '(error)
                                    (let ((default-directory directory)
                                          ;; TRAMP is not thread-safe: the main
                                          ;; thread runs this form's remote file
                                          ;; operations.
                                          (niwa-transport-relay-to-main-thread t)
                                          (niwa-eval-bridge--call #'call))
                                      (when preserve-ui
                                        (setq layout (cons num-nonmacro-input-events
                                                           (niwa-view-capture-window-configuration))))
                                      (niwa-working-context-evaluate
                                       engine request invocation
                                       (lambda () (funcall evaluate (lambda () calls)))))))
                              (quit (list :status 'error :result "Error: eval interrupted"))
                              (error (list :status 'error :result (error-message-string err))))
                          (restore-layout))))
                   (niwa-transport-run-on-main-thread
                    (lambda ()
                      (unless cancelled
                        (setq settled t)
                        (when calls (progress 'terminal))
                        (funcall callback (receipt (niwa-working-context-stage envelope)))))))))
             "Niwa live eval"))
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
                (receipt (list :status 'error :result "eval interrupted"
                               :message "eval interrupted; completed child effects were not undone."))))))))

(provide 'niwa-eval-bridge)
;;; niwa-eval-bridge.el ends here
