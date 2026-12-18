;;; session.el --- Offline repository benchmark session -*- lexical-binding: t; -*-

;;; Commentary:

;; Run once in the benchmark sandbox with Emacs -Q --batch.  Read a JSON
;; object (arm, model, turns, preset) on stdin.  Stop at the gptel transport, check
;; each serialized request, and drive the real request FSM with scripted SSE.
;; No model decisions, credentials or provider traffic are involved.

;;; Code:

(unless (and noninteractive (equal (getenv "HOME") "/tmp/home")
             (equal load-file-name "/bench/session.el")
             (file-directory-p "/task") (not (file-exists-p "/task/.git")))
  (error "Run only in the repository benchmark sandbox"))

(setq default-directory "/task/" debug-on-error nil inhibit-message t
      message-log-max nil create-lockfiles nil
      load-path (append '("/bench/frozen" "/bench/src") load-path
                        (file-expand-wildcards "/bench/elpa/*/")))
(require 'cl-lib)
(require 'json)
(require 'gptel-openai-oauth)
(require 'gptel-openai-extras)

(defvar niwa-repo--pending nil)
(defvar niwa-repo--failure nil)
(defvar niwa-repo--stage 'input)

(defun niwa-repo--capture (fsm)
  "Suspend FSM until the driver inspects and answers the request."
  (if niwa-repo--pending
      (setq niwa-repo--failure 'concurrent-request)
    (setq niwa-repo--pending fsm))
  nil)

;; Keep both transports sealed even during setup, timers and shutdown.
(defalias 'gptel-curl-get-response #'niwa-repo--capture)
(defalias 'gptel--url-get-response #'niwa-repo--capture)
(defvar niwa-journal-enabled nil)
(require 'niwa)
(require 'niwa-compact)
(require 'niwa-reminders)
(require 'niwa-working-context)

(defun niwa-repo--backend (model)
  "Register the concrete offline backend for MODEL."
  (pcase model
    ("gpt-6.3-astra"
     ;; Admission reloads this file even with headers disabled.  Empty,
     ;; unrefreshable test metadata keeps the real readiness check offline.
     (setq gptel--openai-oauth-token-file (make-temp-file "wp0-" nil ".eld"))
     (with-temp-file gptel--openai-oauth-token-file
       (prin1 (list :access_token "" :expires_at (+ (float-time) 3600)) (current-buffer)))
     (gptel-make-openai-oauth "Codex" :stream t :header #'ignore
       :models '((gpt-6.3-astra :context-window 100
                  :capabilities (media tool-use json url responses-api)
                  :reasoning-effort (member low medium high xhigh max)))))
    ("deepseek-flash"
     (prog1 (gptel-make-deepseek "DeepSeek" :stream t :header #'ignore)
       (put 'deepseek-flash :context-window 100)))
    (_ (error "Invalid model"))))

(defun niwa-repo--body (info)
  "Decode the JSON body of gptel's native curl configuration for INFO."
  (let* ((config (gptel-curl--get-config info "offline"))
         (start (+ 2 (string-search "\n\n" config))))
    (json-parse-string (decode-coding-string (substring config start) 'utf-8)
                       :object-type 'plist)))

(defconst niwa-repo--patch
  "*** Begin Patch\n*** Add File: offline.txt\n+offline-marker\n*** End Patch")

(defun niwa-repo--script (edit)
  "Return the offline tool calls, including a real context edit if EDIT."
  `(("call_read" "read" (:file_path "README.md" :limit 5))
    ("call_patch" "apply-patch" (:patch ,niwa-repo--patch))
    ("call_eval" "eval" (:expression "(niwa-call-tool \"read\" :file_path \"offline.txt\")"))
    ,@(when edit
        '(("call_edit" "eval"
           (:expression "(with-current-buffer (niwa-context-buffer)
  (delete-region (point-min) (next-single-property-change (point-min) 'niwa-source))
  (insert (concat \"Edited \" \"selection.\")))"))))
    ("call_catalog" "read" (:file_path "tools://execution-io"))))

(defun niwa-repo--reply (fsm codex step)
  "Feed FSM a scripted CODEX or DeepSeek stream for tool or text STEP."
  (let* ((info (gptel-fsm-info fsm))
         (callback (plist-get info :callback))
         (answer (and (stringp step) step))
         (id (unless answer (car step)))
         (call (unless answer (list :name (cadr step) :arguments (json-serialize (nth 2 step)))))
         (usage '(:input_tokens 1234 :output_tokens 12)))
    (plist-put info :http-status "200")
    (plist-put info :status "HTTP/1.1 200 OK")
    (gptel--fsm-transition fsm)
    (with-temp-buffer
      (if codex
          (progn
            (insert (if answer "event: response.output_text.delta\n"
                      "event: response.output_item.done\n")
                    "data: " (json-serialize
                              (if answer (list :delta answer)
                                `(:item (:type "function_call" :call_id ,id ,@call))))
                    "\n\nevent: response.completed\ndata: "
                    (json-serialize `(:response (:status "completed" :usage ,usage))) "\n\n"))
        (let ((delta (if answer (list :content answer)
                       `(:tool_calls [(:type "function" :id ,id :function ,call)]))))
          (insert "data: " (json-serialize `(:choices [(:delta ,delta)]))
                  "\n\ndata: {\"choices\":[],\"usage\":{\"prompt_tokens\":1234,\"completion_tokens\":12}}"
                  "\n\ndata: [DONE]\n\n")))
      (goto-char (point-min))
      (let ((text (gptel-curl--parse-stream (plist-get info :backend) info)))
        (cl-assert (and (plist-get info :tokens) (not (plist-get info :error))))
        (if answer
            (progn (cl-assert (equal text answer)) (funcall callback text info))
          (cl-assert (equal (cadr step) (plist-get (car (plist-get info :tool-use)) :name))))))
    (funcall callback t info)
    (gptel--fsm-transition fsm)))

(defun niwa-repo--result (messages codex id)
  "Return the native tool result for ID in MESSAGES for CODEX or DeepSeek."
  (cl-loop for item across messages
           when (and (equal id (plist-get item (if codex :call_id :tool_call_id)))
                     (if codex (equal "function_call_output" (plist-get item :type))
                       (equal "tool" (plist-get item :role))))
           return (plist-get item (if codex :output :content))))

(defun niwa-repo--check-body (data model arm preset prompt index)
  "Check DATA for MODEL, ARM, PRESET and PROMPT at request INDEX (one-based)."
  (let* ((codex (equal model "gpt-6.3-astra"))
         (full-control (equal arm "A"))
         (edit (equal arm "C"))
         (messages (plist-get data (if codex :input :messages)))
         (system (map-nested-elt messages '(0 :content)))
         (schemas (mapcar (lambda (item) (if codex item (plist-get item :function)))
                          (plist-get data :tools)))
         (tools (mapcar (lambda (schema) (plist-get schema :name)) schemas))
         (expected '("read" "bash" "eval" "apply-patch"))
         (input (json-serialize messages)))
    (setq niwa-repo--stage 'model)
    (cl-assert (and (equal model (plist-get data :model)) (eq t (plist-get data :stream))))
    (if codex
        (cl-assert (and (equal "high" (map-nested-elt data '(:reasoning :effort)))
                        (not (plist-member data :max_output_tokens))))
      (cl-assert (and (equal "high" (plist-get data :reasoning_effort))
                      (equal "enabled" (map-nested-elt data '(:thinking :type))))))
    (setq niwa-repo--stage 'tools)
    (when full-control
      (setq expected (append expected '("glob" "grep" "execution-io" "monitor" "notify"
                                        "skill" "schedule"))))
    (cl-assert (equal (sort (copy-sequence tools) #'string<) (sort (copy-sequence expected) #'string<)))
    (setq niwa-repo--stage 'prompt)
    (cl-assert (equal (if codex "developer" "system") (map-nested-elt messages '(0 :role))))
    (if (not full-control)
        ;; Pin the current Standard prompt and both historical Lean treatments.
        (cl-assert (equal (secure-hash 'sha256 system)
                          (cond
                           ((eq preset 'niwa-standard)
                            "90736eaf670700f00481507258f0729fe445c642c66be9589e9b0eeed034fd9c")
                           ((file-exists-p "/bench/src/prompts/system/interactive-role.md")
                            "032252bf0bf6488ca1527e36418c2c18fe2267057f65a0d8480ece84a4e7b9fe")
                           (t "9b0674b00913336cd71d487a4aa9b92acb48a9bb69baf2c8d725b40635558131"))))
      (cl-assert (string-search "You are an AI collaborator living in Emacs" system)))
    (cl-assert (seq-some (lambda (message)
                           (when-let* ((text (niwa-context-delivery--message-text message)))
                             (string-search prompt text)))
                         messages))
    (setq niwa-repo--stage 'working-context)
    (cl-assert (eq edit (not (null (string-search "In live eval, (niwa-context-buffer)" input)))))
    (setq niwa-repo--stage 'meter)
    (if (and edit (> index 1))
        (cl-assert (string-search (format "[harness] turn %d | context 1,234 / 100,000 tokens" (1- index))
                                  (json-serialize (aref messages (1- (length messages))))))
      (cl-assert (not (string-search "[harness] turn " input))))
    (when (= index 2)
      (setq niwa-repo--stage 'read-result)
      (let ((line (with-temp-buffer
                    (insert-file-contents "README.md" nil 0 2048)
                    (goto-char (point-min))
                    (re-search-forward "^.*[^[:space:]].*$") (match-string 0))))
        (cl-assert (string-search line (niwa-repo--result messages codex "call_read")))))
    (when (>= index 3)
      (setq niwa-repo--stage 'patch)
      (let ((calls (if codex messages
                     (cl-loop for m across messages append (append (plist-get m :tool_calls) nil)))))
        (cl-assert (and (file-exists-p "/task/offline.txt")
                        (niwa-repo--result messages codex "call_patch")
                        (seq-some (lambda (call)
                                    (and (equal "call_patch" (plist-get call (if codex :call_id :id)))
                                         (equal (plist-get (if codex call (plist-get call :function)) :arguments)
                                                (json-serialize (list :patch niwa-repo--patch)))))
                                  calls)))))
    (when (>= index 4)
      (setq niwa-repo--stage 'eval)
      (cl-assert (string-search "offline-marker" (niwa-repo--result messages codex "call_eval"))))
    (when (and edit (>= index 5))
      (setq niwa-repo--stage 'projection)
      (cl-assert (and (not (string-search "call_read" input))
                      (seq-some (lambda (item)
                                  (and (equal "assistant" (plist-get item :role))
                                       (string-search "Edited selection." (json-serialize item))))
                                messages))))
    (when (>= index (if edit 6 5))
      (setq niwa-repo--stage 'catalog)
      (cl-assert (string-search "execution_id" (niwa-repo--result messages codex "call_catalog")))
      (when edit
        (setq niwa-repo--stage 'receipt)
        (cl-assert (and (not niwa-working-context--pending) (niwa-working-context-record)))))
    (when (= index 1)
      (setq niwa-repo--stage 'workspace-config)
      (let ((agents (when (file-exists-p "/task/AGENTS.md")
                      (with-temp-buffer
                        (insert-file-contents "/task/AGENTS.md")
                        (concat "### /task/AGENTS.md\n\n" (string-trim-right (buffer-string))))))
            (sizes (mapcar (lambda (schema)
                             (let ((description (plist-get schema :description)))
                               (cl-assert (and (stringp description) (not (string-blank-p description))))
                               (cons (intern (plist-get schema :name)) (length description))))
                           schemas)))
        (when agents
          (cl-assert (seq-some (lambda (message)
                                 (when-let* ((text (niwa-context-delivery--message-text message)))
                                   (and (string-search "Current workspace-config context" text)
                                        (string-search agents text))))
                               messages)))
        (list :tools (vconcat tools) :system_chars (length system)
              :tool_description_chars (apply #'+ (mapcar #'cdr sizes)) :tool_sizes sizes
              :agents_delivered (if agents t :false))))))

(defun niwa-repo--run (input)
  "Run all turns of INPUT through one persisted root session."
  (let* ((arm (plist-get input :arm)) (model (plist-get input :model))
         (turns (plist-get input :turns))
         (preset (intern (plist-get input :preset)))
         (edit (equal arm "C")) (codex (equal model "gpt-6.3-astra"))
         (script (niwa-repo--script edit)) (steps (length script))
         (backend (niwa-repo--backend model))
         (inhibit-interaction t) (requests 0) (completed 0) first-request hashes)
    (cl-assert (pcase arm
                 ("A" (eq preset 'niwa-implement))
                 ((or "B" "C") (memq preset '(niwa-standard niwa-lean)))))
    (cl-assert (and (vectorp turns) (> (length turns) 0)
                    (seq-every-p (lambda (s) (and (stringp s) (not (string-blank-p s)))) turns)))
    (setq niwa-repo--stage 'setup)
    (cl-assert (file-in-directory-p (symbol-file 'gptel-request) "/bench/frozen"))
    (cl-assert (file-in-directory-p (symbol-file 'niwa-install) "/bench/src"))
    (setq gptel-log-level nil gptel-use-curl t gptel-stream t gptel-confirm-tool-calls nil
          niwa-model-reserve-tokens 20000 niwa-compact-estimation-token-threshold 0.8
          niwa-compaction (if edit t 'legacy) niwa-compact-auto t)
    (niwa-install)
    (let* ((workspace (niwa-workspace-get-or-create 'project "/task/" "/task/" "repository"))
           (buffer (niwa--chat-buffer "Offline repository trial" t workspace "/task/")))
      (with-current-buffer buffer
        (niwa-preset-apply preset buffer)
        (niwa-model-set-session-provider
         niwa--session (niwa-model-resolve-provider (cons (gptel-backend-name backend) model)) buffer)
        (niwa-model-set-session-effort niwa--session 'high buffer)
        (niwa-session-artifacts-save niwa--session buffer nil t)
        (let ((budget (niwa-compact-estimation-context-diagnostics)) settled)
          (setq niwa-repo--stage 'budget)
          (cl-assert (and (eq preset (niwa-session-preset-name niwa--session))
                          (eq edit (niwa-working-context-enabled-p))
                          (eq edit (and (cl-find 'context-meter (niwa-session-reminders niwa--session)
                                                :key #'niwa-reminder-type) t))
                          (eq (not edit) (and (niwa--compact-auto-eligible-p) t))
                          (eq (intern model) (plist-get budget :target-model))
                          (eq (intern model) (plist-get budget :summary-model))
                          (= 100000 (plist-get budget :model-context-window)
                             (plist-get budget :summary-context-window))
                          (= 64000 (plist-get budget :target-threshold)
                             (plist-get budget :summary-threshold))))
          (add-hook 'niwa-turn-settled-functions (lambda (outcome) (push outcome settled)) nil t)
          (cl-loop for prompt across turns for n from 1
                   for answer = (format "Offline reply %d." n) do
                   (setq niwa-repo--stage 'submit settled nil)
                   (niwa--submit-generated-turn prompt)
                   (let ((deadline (+ (float-time) 20)))
                     (while (or (not settled) (niwa-turn-busy-p buffer))
                       (cl-assert (and (not niwa-repo--failure) (< (float-time) deadline)))
                       (if-let* ((fsm niwa-repo--pending))
                           (let ((info (gptel-fsm-info fsm)))
                             (setq niwa-repo--pending nil niwa-repo--stage 'request)
                             (cl-assert (and (<= (cl-incf requests) (+ steps n))
                                             (eq fsm (niwa-request-fsm niwa--current-request))
                                             (eq buffer (plist-get info :buffer))
                                             (eq backend (plist-get info :backend))
                                             (eq (type-of backend) (if codex 'gptel-openai-oauth 'gptel-deepseek))))
                             (let ((data (niwa-repo--body info)))
                               (setq first-request
                                     (or (niwa-repo--check-body data model arm preset prompt requests)
                                         first-request))
                               ;; Compare sessions without exporting requests or their unique routing keys.
                               (when codex
                                 (cl-assert (equal (niwa-session-session-id niwa--session)
                                                   (plist-get data :prompt_cache_key)))
                                 (cl-remf data :prompt_cache_key))
                               (push (secure-hash 'sha256 (json-serialize data)) hashes))
                             (setq niwa-repo--stage 'reply)
                             (niwa-repo--reply fsm codex (or (pop script) answer)))
                         (accept-process-output nil 0.02))))
                   (setq niwa-repo--stage 'settlement)
                   (cl-assert (and (equal settled '(success)) (= requests (+ steps n))
                                   (or (not edit) (and (not niwa-working-context--pending)
                                                       (niwa-working-context-record)))
                                   (not niwa-repo--pending) (not niwa-repo--failure)
                                   (= n (niwa-session-turn-count niwa--session))))
                   (when edit
                     (setq niwa-repo--stage 'accounting)
                     (let ((usage niwa-compact-estimation--usage-totals))
                       (cl-assert (and (= requests (plist-get usage :turn))
                                       (= (* requests 1234) (plist-get usage :input))
                                       (= (* requests 12) (plist-get usage :output))))))
                   (setq niwa-repo--stage 'publication)
                   (cl-assert (string-search answer (niwa-session-artifacts-read-artifact
                                                     niwa--session "segment-0001.chat.org" t)))
                   (cl-incf completed))
          (append
           (list :arm arm :model model :turns completed :requests requests
                :preset (symbol-name preset) :backend_type (symbol-name (type-of backend))
                :effort "high" :context_window (plist-get budget :model-context-window)
                :threshold (plist-get budget :threshold)
                :auto_summary (if (niwa--compact-auto-eligible-p) t :false)
                :working_context (or (niwa-working-context-enabled-p) :false)
                :meter (if niwa-compact-estimation--usage-totals t :false)
                 :gptel_source (symbol-file 'gptel-request) :niwa_source (symbol-file 'niwa-install)
                 :persisted t :read_verified t :body_hashes (vconcat (nreverse hashes)))
           first-request))))))

(condition-case err
    (let* ((input (json-parse-string (read-string "") :object-type 'plist))
           (result (niwa-repo--run input)))
      (princ (concat "NIWA_RESULT=" (json-serialize result) "\n"))
      (kill-emacs 0))
  (error
   (princ (format "NIWA_RESULT={\"error\":\"%s\",\"stage\":\"%s\"}\n"
                  (car err) (or niwa-repo--failure niwa-repo--stage)))
   (kill-emacs 1)))

(provide 'niwa-repo-session)
;;; session.el ends here
