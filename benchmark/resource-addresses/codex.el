;;; codex.el --- Isolated Codex worker -*- lexical-binding: t -*-

;;; Commentary:
;; Evaluated via stdin in the networkless worker only.  The host receives
;; request data and owns the only actual provider connection.

;;; Code:

(unless (and noninteractive (null load-file-name)) (error "Use the isolated worker"))

(require 'gptel-openai-oauth)
(require 'niwa-agent-control)
(require 'niwa-auth)
(require 'niwa-engine-test-support)
(require 'niwa-gptel-retry)
(require 'niwa-workspace-outbox)

(defun niwa-codex--emit (packet)
  "Write one JSON PACKET to the driver."
  ;; Eval captures ordinary output. Send blocked attempts to the ledger immediately.
  (let ((standard-output t))
    (princ (decode-coding-string (gptel--json-encode packet) 'utf-8))
    (terpri)))

(defun niwa-codex--snapshot (root task &optional before)
  "Snapshot synthetic ROOT or compare TASK effects with BEFORE."
  (with-temp-buffer
    (let ((default-directory "/"))
      (insert (or before "null"))
      (unless (zerop (call-process-region (point-min) (point-max) "/usr/bin/python3" t t nil
                                          "-I" "-c" niwa-codex--scan root task))
        (niwa-codex--emit '(:failure "project"))
        (error "Project evidence unavailable"))
      (if before (json-parse-string (buffer-string)) (buffer-string)))))

(defun niwa-codex--send (fsm owner)
  "Exchange one native FSM request from OWNER for an SSE stream."
  (let* ((info (gptel-fsm-info fsm))
         (wire (plist-get info :data))
         (backend (plist-get info :backend)))
    (niwa-codex--emit
     (list :backend (symbol-name (type-of backend))
           :wire wire
           :eval (if (seq-find (lambda (tool) (equal (plist-get tool :name) "Eval"))
                               (plist-get wire :tools))
                     (vconcat (niwa-tools--eval-roster owner :engine fsm))
                   [])))
    (concat "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n"
            (decode-coding-string (base64-decode-string (read-string "")) 'utf-8))))

(niwa-install)
(unless (and (equal emacs-version "31.1")
             (equal (symbol-file 'gptel-request) "/deps/gptel/gptel-request.el")
             (equal (symbol-file 'niwa-view-send) "/src/niwa-view-composer.el"))
  (error "Unexpected worker runtime"))
(setq niwa-gptel-retry-max-retries 0 niwa-provider-stall-timeout nil
      gptel--known-backends nil)
(gptel-make-openai-oauth
 "Codex" :models '((gpt-6.3-astra :capabilities (media tool-use json url responses-api)
                                 :context-window 272
                                 :reasoning-effort (member low medium high xhigh max))))

(defun niwa-codex-run (task)
  "Run frozen benchmark TASK."
  (niwa-benchmark-with-target task
    (niwa-engine-test--with-session
      (niwa-request-end)
      (niwa-codex--trial task session buffer workspace))))

(defun niwa-codex--start-observer (start &rest args)
  "Call START with ARGS before releasing the observer's first request."
  ;; A buffered reply can otherwise finish inside the TRAMP invocation write.
  (let* (pending
         (result (cl-letf (((symbol-function 'gptel-curl-get-response)
                            (lambda (fsm) (push (cons (current-buffer) fsm) pending))))
                   (apply start args))))
    (unless (and (eq (plist-get result :delivery) 'started) (length= pending 1))
      (error "Expected one observer request at startup"))
    (with-current-buffer (caar pending)
      (gptel-curl-get-response (cdar pending)))
    result))

(defun niwa-codex--trial (task session buffer workspace)
  "Observe TASK in SESSION's BUFFER and WORKSPACE."
  (let ((request (getenv "REQUEST"))
        (send (symbol-function 'gptel-curl-get-response))
        launches owner)
    (niwa-preset-apply (intern (getenv "PRESET")))
    (niwa-model-set-session-provider session (niwa-model-resolve-provider "Codex:gpt-6.3-astra"))
    (niwa-model-set-session-effort session 'high)
    (niwa-benchmark-prepare session buffer workspace task)
    ;; Preserve native streaming parser, callbacks and continuation.  Substitute
    ;; a pipe for curl: no auth lookup, network or header reaches this worker.
    (cl-letf (((symbol-function 'niwa-auth-codex-ready-p) #'always)
              ((symbol-function 'niwa-agent-control-send-message)
               (let ((start (symbol-function 'niwa-agent-control-send-message)))
                 (if (equal task "restricted") (apply-partially #'niwa-codex--start-observer start)
                   start)))
              ((symbol-function 'niwa-workspace-outbox-stage)
               (lambda (&rest _) (niwa-codex--emit '(:blocked "stage")) (error "Stage blocked")))
              ((symbol-function 'niwa-workspace-outbox-deliver)
               (lambda (&rest _) (niwa-codex--emit '(:blocked "deliver")) (error "Deliver blocked")))
              ((symbol-function 'niwa-agent-control-spawn)
               (lambda (_session name _message _callback &rest keys)
                 (push (list :name name :model (plist-get keys :model)
                             :effort (plist-get keys :effort) :role (plist-get keys :role))
                       launches)
                 (error "Launch blocked")))
              ((symbol-function 'gptel-curl-get-response)
               (lambda (fsm)
                 (let ((context (niwa-tools--context-for fsm))
                       (path (pcase task ("resume" "/root/coordinator") ("restricted" "/root/observer"))))
                   (unless (and (or (not owner) (eq context owner))
                                (if path
                                    (and (niwa-agent-invocation-p context)
                                         (eq session (niwa-agent-invocation-parent-session context))
                                         (equal path (niwa-agent-invocation-require-path context)))
                                  (eq context session)))
                     (error "Unexpected model caller"))
                   (when (equal task "restricted")
                     (let ((wire (plist-get (gptel-fsm-info fsm) :data)))
                       (unless (and (equal (niwa-agent-name (niwa-agent-invocation-agent context)) "observer")
                                    (not (niwa-agent-invocation-tool-catalog context))
                                    (equal (mapcar (lambda (tool) (plist-get tool :name)) (plist-get wire :tools))
                                           '("ListExecutions")))
                         (error "Expected a status-only observer"))))
                   (setq owner context))
                 (let ((reply (niwa-codex--send fsm owner)))
                   (cl-letf (((symbol-function 'gptel--curl-path) (lambda () "/usr/bin/python3"))
                             ((symbol-function 'gptel-curl--get-config-args)
                              (lambda (_) '("-c" "import sys;sys.stdout.buffer.write(sys.stdin.buffer.read())")))
                             ((symbol-function 'gptel-curl--get-config) (lambda (_info _id) reply)))
                     (funcall send fsm))))))
      (let* ((root (directory-file-name (file-local-name default-directory)))
             (before (niwa-codex--snapshot root task))
             (result (niwa-benchmark-run-scenario task request session buffer workspace))
             (after (niwa-codex--snapshot root task before)))
        (niwa-codex--emit
         (list :result (plist-put result :delta (gethash "delta" after))
               :files (gethash "files" after)
               :choices (vconcat (reverse niwa-benchmark-choices))
               :launches (vconcat (reverse launches))))))))

(provide 'codex)
;;; codex.el ends here
