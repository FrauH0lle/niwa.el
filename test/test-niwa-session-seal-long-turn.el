;;; test-niwa-session-seal-long-turn.el --- Seals during one long turn -*- lexical-binding: t -*-

;;; Commentary:

;; One retained child's turn is driven twice step by step, uncut and with every
;; save allowed to seal, and every reader must answer alike: the requests
;; the model received, the parent's RESULT, the transcript, the room, a cold
;; reopen, a compaction.
;;
;; The test speaks for the model.  gptel receives it over local HTTP, and
;; Claude Code over the real ACP and MCP transports, so a scenario runs
;; unchanged on both.  `idle' runs the child's debounced save, which is where
;; a turn may be cut; nothing waits for a clock.

;;; Code:

(require 'gptel-retry-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "gptel-retry-helpers"))
(require 'niwa-compact-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-compact-test-support"))
(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))
(require 'niwa-session-seal-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-seal-test-support"))
(require 'niwa-agent-conversation)
(require 'niwa-agent-control)
(require 'niwa-agent-persistence)
(require 'niwa-claude-code)
(require 'niwa-compact)
(require 'niwa-models)
(require 'niwa-compact-run)
(require 'niwa-execution)
(require 'niwa-gptel-retry)
(require 'niwa-gptel-stream-bridge)
(require 'niwa-collaboration-agent)
(require 'niwa-collaboration-projection)
(require 'niwa-journal-capture)
(require 'niwa-prompt-index)
(require 'niwa-session-persistence)
(require 'niwa-session-seal)
(require 'niwa-transport)
(require 'niwa-tool-exec)
(require 'niwa-tool-render-data)
(require 'niwa-view)

(cl-defstruct (test-niwa-long-turn (:conc-name test-niwa-long-turn-))
  "One run of a scripted child."
  engine session root record
  (seal nil :documentation "Non-nil when saves may seal.")
  (client nil :documentation "The HTTP request gptel waits on.")
  (steps nil :documentation "(PREFIX . DONE) of the running Claude process.")
  (held nil :documentation "Alist of a held tool call's name and its callback.")
  (thinking nil :documentation "Non-nil while gptel's reasoning is open.")
  (retry nil :documentation "Function that starts gptel's next due attempt, or returns nil.")
  (interleave nil :documentation "Function to call once, right before a seal commits.")
  (views nil :documentation "Readings taken during the run, newest first.")
  (notes nil :documentation "RESULTs and other answers of the run, newest first.")
  (cut-reads 0 :documentation "Sealed parts read to choose a cut.")
  (eager nil :documentation "Non-nil to try a seal at every wait, not only in idle saves.")
  (parts nil :documentation "Sealed parts after each idle save, newest first."))

(defvar test-niwa-long-turn--run nil "The running `test-niwa-long-turn'.")

(defun test-niwa-long-turn--child ()
  "Return the child's conversation buffer."
  (niwa-agent-record-conversation-buffer (test-niwa-long-turn-record test-niwa-long-turn--run)))

(defun test-niwa-long-turn--invocation ()
  "Return the child's current invocation."
  (buffer-local-value 'niwa--agent-invocation (test-niwa-long-turn--child)))

(defun test-niwa-long-turn--tail-shows-p (text)
  "Return non-nil when the child's live tail holds TEXT."
  (with-current-buffer (test-niwa-long-turn--child)
    (save-excursion (goto-char (point-max)) (search-backward text nil t))))

(defmacro test-niwa-long-turn--await (message condition)
  "Wait until CONDITION holds, else fail with MESSAGE and the live tail's end."
  `(with-timeout (10 (ert-fail (format "%s after: %s" ,message
                                       (with-current-buffer (test-niwa-long-turn--child)
                                         (buffer-substring-no-properties
                                          (max (point-min) (- (point-max) 1500)) (point-max))))))
     (while (not ,condition)
       (accept-process-output nil 0.01)
       (when (test-niwa-long-turn-eager test-niwa-long-turn--run)
         (niwa-session-seal-child (test-niwa-long-turn--invocation))))))

(defun test-niwa-long-turn--gptel-p ()
  "Return non-nil when the run's child uses gptel."
  (eq 'gptel (test-niwa-long-turn-engine test-niwa-long-turn--run)))

(defun test-niwa-long-turn--step-file ()
  "Return the file of the step Claude waits for or will ask for next."
  (pcase-let ((`(,prefix . ,done) (test-niwa-long-turn-steps test-niwa-long-turn--run)))
    (format "%s-%d" prefix (1+ done))))

(defun test-niwa-long-turn--ready-p ()
  "Return non-nil when the model is asked to continue."
  (if (test-niwa-long-turn--gptel-p) (test-niwa-long-turn-client test-niwa-long-turn--run)
    (and (test-niwa-long-turn-steps test-niwa-long-turn--run)
         (file-exists-p (concat (test-niwa-long-turn--step-file) "-ready")))))

(defun test-niwa-long-turn--ready ()
  "Wait until the model is asked to continue."
  (test-niwa-long-turn--await "The model was not asked to continue" (test-niwa-long-turn--ready-p)))

(defun test-niwa-long-turn--step (&rest script)
  "Let Claude run SCRIPT, a plist of one step."
  (test-niwa-long-turn--ready)
  (let ((file (test-niwa-long-turn--step-file)) (coding-system-for-write 'utf-8-unix))
    (write-region (json-encode script) nil (concat file ".new") nil 'silent)
    (rename-file (concat file ".new") file)
    (cl-incf (cdr (test-niwa-long-turn-steps test-niwa-long-turn--run)))))

(defun test-niwa-long-turn--event (type &rest data)
  "Stream an event of TYPE with plist DATA to gptel."
  (test-niwa-long-turn--ready)
  (process-send-string (test-niwa-long-turn-client test-niwa-long-turn--run)
                       (format "event: response.%s\ndata: %s\n\n" type (json-encode data))))

(defun test-niwa-long-turn--finish-sample (type &rest response)
  "End gptel's stream with an event of TYPE holding plist RESPONSE."
  (test-niwa-long-turn--event type :response (append response '(:usage (:input_tokens 12 :output_tokens 3))))
  (delete-process (test-niwa-long-turn-client test-niwa-long-turn--run))
  (setf (test-niwa-long-turn-client test-niwa-long-turn--run) nil))

(defun test-niwa-long-turn--say (text)
  "Stream answer TEXT and wait until the transcript shows it."
  (if (test-niwa-long-turn--gptel-p)
      (progn
        (when (test-niwa-long-turn-thinking test-niwa-long-turn--run)
          (setf (test-niwa-long-turn-thinking test-niwa-long-turn--run) nil)
          (test-niwa-long-turn--event "reasoning_summary_text.done"))
        (test-niwa-long-turn--event "output_text.delta" :delta text))
    (test-niwa-long-turn--step :text text))
  (test-niwa-long-turn--await (format "%s did not arrive" text) (test-niwa-long-turn--tail-shows-p text)))

(defun test-niwa-long-turn--think (text)
  "Stream reasoning TEXT and wait until the transcript shows it."
  (if (test-niwa-long-turn--gptel-p)
      (progn (setf (test-niwa-long-turn-thinking test-niwa-long-turn--run) t)
             (test-niwa-long-turn--event "reasoning_summary_text.delta" :delta text))
    (test-niwa-long-turn--step :thought text))
  (test-niwa-long-turn--await (format "%s did not arrive" text) (test-niwa-long-turn--tail-shows-p text)))

(defun test-niwa-long-turn--call (&rest calls)
  "Let the model make parallel CALLS, each (ID TOOL . ARGS)."
  (if (test-niwa-long-turn--gptel-p)
      (progn
        (pcase-dolist (`(,id ,tool . ,args) calls)
          (test-niwa-long-turn--event "output_item.done"
                                      :item (list :type "function_call" :call_id id :name tool
                                                  :arguments (json-encode args))))
        (test-niwa-long-turn--finish-sample "completed" :status "completed"))
    (test-niwa-long-turn--step
     :tools (vconcat (cl-loop for (id tool . args) in calls collect (list :name tool :id id :args args))))))

(defun test-niwa-long-turn--held (name)
  "Wait until the probe holds call NAME."
  (test-niwa-long-turn--await (format "Call %s did not start" name)
    (assoc name (test-niwa-long-turn-held test-niwa-long-turn--run))))

(defun test-niwa-long-turn--answer (name)
  "Answer held call NAME."
  (test-niwa-long-turn--held name)
  (let ((call (assoc name (test-niwa-long-turn-held test-niwa-long-turn--run))))
    (setf (test-niwa-long-turn-held test-niwa-long-turn--run)
          (delq call (test-niwa-long-turn-held test-niwa-long-turn--run)))
    (funcall (cdr call) (list :result (format "Ergebnis %s — 結果" name)))))

(defun test-niwa-long-turn--note (reader value)
  "Keep VALUE as an answer of READER."
  (let ((run test-niwa-long-turn--run))
    (push (cons (intern (format "%s-%d" reader (1+ (length (test-niwa-long-turn-notes run)))))
                (format "%S" value))
          (test-niwa-long-turn-notes run))))

(defun test-niwa-long-turn--settled ()
  "Wait until the child's turn ended, and note its RESULT."
  (let ((record (test-niwa-long-turn-record test-niwa-long-turn--run)))
    (test-niwa-long-turn--await "The child did not settle"
      (not (niwa-agent-control--active-p record)))
    (test-niwa-long-turn--note 'result (niwa-agent-record-settled-result record))))

(defun test-niwa-long-turn--end (&optional text)
  "Answer TEXT, if any, and end the turn."
  (test-niwa-long-turn--finish text)
  (test-niwa-long-turn--settled))

(defun test-niwa-long-turn--finish (&optional text)
  "Answer TEXT, if any, and end the model's part of the turn."
  (when text (test-niwa-long-turn--say text))
  (if (test-niwa-long-turn--gptel-p)
      (test-niwa-long-turn--finish-sample "completed" :status "completed")
    (test-niwa-long-turn--step :end t)))

(defun test-niwa-long-turn--idle (&optional interleave)
  "Run the child's debounced save, or a plain one when none is pending.
Call INTERLEAVE once, between preparing and committing a seal if the save
makes one, else after it."
  (let* ((run test-niwa-long-turn--run)
         (inv (test-niwa-long-turn--invocation))
         (timer (niwa-agent-invocation-transcript-save-timer inv)))
    (setf (test-niwa-long-turn-interleave run) interleave)
    ;; The next idle run may seal again.
    (setq niwa-agent-conversation--idle-run nil)
    (if (not timer) (should (niwa-agent-conversation-save inv))
      (cancel-timer timer)
      (apply (timer--function timer) (timer--args timer)))
    (test-niwa-long-turn--interleave)
    (push (length (with-current-buffer (test-niwa-long-turn--child) (niwa-selection-sealed-parts)))
          (test-niwa-long-turn-parts run))))

(defun test-niwa-long-turn--interleave (&rest _)
  "Call the pending interleaved function, if any."
  (when-let* ((function (test-niwa-long-turn-interleave test-niwa-long-turn--run)))
    (setf (test-niwa-long-turn-interleave test-niwa-long-turn--run) nil)
    (funcall function)))

(defun test-niwa-long-turn--message (text)
  "Send the child TEXT from the root."
  (with-current-buffer (test-niwa-long-turn-root test-niwa-long-turn--run)
    (niwa-agent-control-send-message niwa--session "/root/lang" text)))

(defun test-niwa-long-turn--batch (n &optional during)
  "Play sample N: reasoning, prose and two calls, saving after each batch.
Call DURING while the reasoning is open."
  (test-niwa-long-turn--think (format "Denke %d — 思" n))
  ;; The save finds the reasoning still open.
  (test-niwa-long-turn--idle)
  (when during (funcall during))
  (test-niwa-long-turn--think (format " weiter %d — ü" n))
  (test-niwa-long-turn--say (format "Schritt %d — ä語\n" n))
  (test-niwa-long-turn--call (list (format "call-%da" n) "Probe" :name (format "%da" n))
                             (list (format "call-%db" n) "Probe" :name (format "%db" n)))
  (test-niwa-long-turn--ready)
  (should (niwa-agent-invocation-transcript-save-timer (test-niwa-long-turn--invocation))))

(defun test-niwa-long-turn--room (buffer)
  "Return what a room reads of child BUFFER."
  ;; Unlike `prin1', %s leaves out text properties, which no room receives.
  (format "%s" (niwa-collaboration--agent-fetch-records
                (list :session (test-niwa-long-turn-session test-niwa-long-turn--run)
                      :data-buffer (test-niwa-long-turn-root test-niwa-long-turn--run))
                buffer "/root/lang" nil)))

(defun test-niwa-long-turn--scrub (text root)
  "Return TEXT without what differs between runs below ROOT."
  (thread-last text
    (replace-regexp-in-string (regexp-quote (directory-file-name root)) "ROOT")
    (replace-regexp-in-string "[0-9]\\{4\\}-[0-9][0-9]-[0-9][0-9]T[0-9:-]+[^\" )]*" "TIME")
    (replace-regexp-in-string ":GPTEL_BOUNDS: .*" ":GPTEL_BOUNDS:")
    ;; A receipt names the sources sealed before it by their digest.
    (replace-regexp-in-string "\\(:type working-context\\) .*\\( :selection\\)" "\\1\\2")
    (replace-regexp-in-string "\\(niwa-delivery:\\|exec-\\|forwarded-execution-\\)[[:alnum:]]+" "\\1ID")
    (replace-regexp-in-string "\\_<[0-9a-f]\\{32\\}\\(?:[0-9a-f]\\{32\\}\\)?\\_>" "ID")
    (replace-regexp-in-string ":state-prefix ([0-9 ]+)" ":state-prefix")
    (replace-regexp-in-string "[0-9.]+ min elapsed" "N min elapsed")
    (replace-regexp-in-string "\\[exit \\([0-9]+\\), [0-9.]+s\\]" "[exit \\1]")
    (replace-regexp-in-string "\\(wall.time.seconds\\|group-id\\|original-chars\\)[=\\\" ]+[0-9.]+" "\\1 N")))

(defun test-niwa-long-turn--observe (root requests)
  "Return what readers of the finished child below ROOT answer.
REQUESTS lists what the model received."
  (let* ((run test-niwa-long-turn--run) (child (test-niwa-long-turn--child))
         (session (test-niwa-long-turn-session run)) (parent (test-niwa-long-turn-root run))
         (inv (test-niwa-long-turn--invocation)))
    (cl-flet ((room (buffer) (test-niwa-long-turn--room buffer)))
      (test-niwa-seal-matrix--save session inv)
      (let ((cold (niwa-agent-conversation-hydrate
                   (copy-sequence inv) parent (niwa-agent-invocation-transcript-relative-path inv) t)))
        (cl-loop
         with record = "[[:alnum:]+/]\\{80,\\}=*"
         for (reader . text) in
         (with-current-buffer child
           (append
            (cl-loop for request in requests for i from 1
                     collect (cons (intern (format "request-%d" i)) request))
            (reverse (test-niwa-long-turn-views run))
            (reverse (test-niwa-long-turn-notes run))
            (list (cons 'transcript (niwa-session-seal-transcript-text session child))
                  (cons 'room (room child))
                  (cons 'reopened (unwind-protect
                                      (with-current-buffer cold
                                        (setq default-directory (buffer-local-value 'default-directory child))
                                        (concat (niwa-session-seal-transcript-text session cold) (room cold)))
                                    (kill-buffer cold))))
            (test-niwa-seal-matrix--observe
             inv nil
             ;; Claude's own request is its prompt, above.
             (append (and (test-niwa-long-turn--gptel-p) '(request repeated-request))
                     '(seed evidence whole-evidence previous-summary successor)))))
         ;; Hidden records are base64, and may hold ids and paths too.
         collect (cons reader (test-niwa-long-turn--scrub
                               (replace-regexp-in-string
                                record (lambda (data)
                                         (condition-case nil
                                             (decode-coding-string (base64-decode-string data) 'utf-8)
                                           (error data)))
                                (or text "") t t)
                               root)))))))

(defun test-niwa-long-turn--retry-due-p ()
  "Return non-nil when gptel waits to retry a failed sample."
  (when-let* ((record (test-niwa-long-turn-record test-niwa-long-turn--run))
              ((buffer-live-p (niwa-agent-record-conversation-buffer record)))
              (fsm (niwa-agent-invocation-runtime-fsm (test-niwa-long-turn--invocation))))
    (eq 'MRETRY (gptel-fsm-state fsm))))

(defun test-niwa-long-turn--interrupt ()
  "Interrupt the child's turn on the user's behalf."
  (let ((run test-niwa-long-turn--run))
    (should (niwa-agent-control-interrupt-user (test-niwa-long-turn-session run) "/root/lang"))
    ;; A held call answers too late.
    (while (test-niwa-long-turn-held run)
      (test-niwa-long-turn--answer (caar (test-niwa-long-turn-held run))))
    (test-niwa-long-turn--await "The turn did not stop"
      (or (not (niwa-agent-control--active-p (test-niwa-long-turn-record run)))
          (and (not (test-niwa-long-turn--gptel-p)) (test-niwa-long-turn--ready-p))))
    (when (niwa-agent-control--active-p (test-niwa-long-turn-record run))
      (test-niwa-long-turn--step :cancelled t :end t))
    (test-niwa-long-turn--settled)
    (setf (test-niwa-long-turn-client run) nil)))

(defun test-niwa-long-turn--overflow (function)
  "Call FUNCTION, during which one gptel request is too large."
  (let* ((due t) (usable (symbol-function 'niwa-model-usable-input-tokens))
         (retry (symbol-function 'niwa--compact-overflow-retry))
         (run-at-time (symbol-function 'run-at-time)))
    (cl-letf (((symbol-function 'niwa-model-usable-input-tokens)
               (lambda (&rest args) (if due 0 (apply usable args))))
              ((symbol-function 'niwa--compact-overflow-retry)
               (lambda (fsm) (setq due nil) (funcall retry fsm)))
              ;; A refusal during the send itself is reported again after a second.
              ((symbol-function 'run-at-time)
               (lambda (time &rest args) (apply run-at-time (if (eql time 1) 0 time) args))))
      (funcall function)
      (should-not due))))

(defun test-niwa-long-turn--summarize (summary)
  "Answer gptel's own request for a summary with SUMMARY."
  (test-niwa-long-turn--event
   "output_text.delta"
   :delta (string-replace "## Scope\n- test" (concat "## Scope\n- " summary) test-niwa-compact--valid-summary))
  (test-niwa-long-turn--finish-sample "completed" :status "completed"))

(defun test-niwa-long-turn--compact (n summary)
  "Play sample N and have the turn compacted to SUMMARY after its calls."
  (if (test-niwa-long-turn--gptel-p)
      (progn
        (test-niwa-long-turn--overflow (lambda () (test-niwa-long-turn--batch n)))
        (test-niwa-long-turn--idle)
        (test-niwa-long-turn--summarize summary))
    (test-niwa-long-turn--batch n)
    (cl-flet ((update (status &rest more)
                (append (list :sessionUpdate "compaction_update" :compactionId "compact-1" :status status) more)))
      (test-niwa-long-turn--step
       :updates (vector (update "in_progress")
                        (update "completed" :summary (vector (list :type "text" :text summary)))))))
  (test-niwa-long-turn--ready)
  (test-niwa-long-turn--await "The turn was not compacted" (test-niwa-long-turn--tail-shows-p summary)))

(defmacro test-niwa-long-turn--with-view (&rest body)
  "Run BODY with the child on view; `look' reads its view and its room."
  (declare (indent 0))
  `(let ((view (generate-new-buffer " *long-turn-view*")) (niwa-view-render-page-bytes 160))
     (unwind-protect
         (cl-letf (((symbol-function 'niwa-recovery-save) #'ignore))
           (niwa-view--setup view (test-niwa-long-turn--child) '(:agent-transcript-p t))
           (cl-flet ((look ()
                       (let* ((run test-niwa-long-turn--run) (n (/ (length (test-niwa-long-turn-views run)) 2)))
                         (push (cons (intern (format "view-%d" (1+ n)))
                                     (with-current-buffer view
                                       ;; A cut may change blank lines, as between turns.
                                       (replace-regexp-in-string
                                        "\\(?: *\n\\)+" "\n"
                                        (test-niwa-session-seal-child--render-all
                                         (with-current-buffer (test-niwa-long-turn--child)
                                           (+ (niwa-selection-base) (- (point-max) (point-min))))))))
                               (test-niwa-long-turn-views run))
                         (push (cons (intern (format "room-%d" (1+ n)))
                                     (test-niwa-long-turn--room (test-niwa-long-turn--child)))
                               (test-niwa-long-turn-views run)))))
             ,@body))
       (let ((niwa-view--agent-transcript-data-kill-in-progress t)) (kill-buffer view)))))

(defun test-niwa-long-turn--snapshot ()
  "Keep the session's files as a crash would leave them now."
  (let ((directory (niwa-session-save-path (test-niwa-long-turn-session test-niwa-long-turn--run))))
    (copy-directory directory (concat (directory-file-name directory) ".crash") t t t)))

(defun test-niwa-long-turn--reopen ()
  "Drop the live session and reopen it from its snapshot."
  (let* ((run test-niwa-long-turn--run) (session (test-niwa-long-turn-session run))
         (directory (directory-file-name (niwa-session-save-path session)))
         (workspace (niwa-session-workspace session)))
    (niwa-agent-control-teardown-session session)
    (niwa-execution-teardown-session session)
    (test-niwa-session-persistence--release-and-kill (test-niwa-long-turn-root run) session)
    (delete-directory directory t)
    (rename-file (concat directory ".crash") directory)
    (let ((root (niwa-session-persistence-restore directory nil nil workspace)))
      (setf (test-niwa-long-turn-client run) nil
            (test-niwa-long-turn-root run) root
            (test-niwa-long-turn-session run) (setq session (buffer-local-value 'niwa--session root))
            (test-niwa-long-turn-record run) (cdr (assoc "/root/lang" (niwa-session-agent-registry session))))
      (test-niwa-long-turn--note 'recovered (niwa-agent-record-settled-result (test-niwa-long-turn-record run)))
      (niwa-agent-persistence-ensure-conversation session (test-niwa-long-turn-record run) root))))

(defun test-niwa-long-turn--release (buffer)
  "Tear down the run's agents and its reopened root, unless that is BUFFER."
  (let* ((run test-niwa-long-turn--run) (session (test-niwa-long-turn-session run)))
    (niwa-agent-control-teardown-session session)
    (niwa-gptel-retry-uninstall)
    (niwa-gptel-stream-bridge-uninstall)
    (unless (eq buffer (test-niwa-long-turn-root run))
      (test-niwa-session-persistence--release-and-kill (test-niwa-long-turn-root run) session))))

(defun test-niwa-long-turn--drive (scenario)
  "Spawn the child of `test-niwa-long-turn--run' and run SCENARIO."
  (let ((run test-niwa-long-turn--run))
    (niwa-gptel-stream-bridge-install)
    (niwa-gptel-retry-install)
    (niwa-tool-ensure "eval")
    (niwa-tool-ensure "bash")
    (niwa-define-tool
      :name "Probe" :description "Probe" :read-only-p t :async-p t
      :args ((name string :required "Name") (hold boolean :optional "Hold"))
      :handler (lambda (callback args)
                 (push (cons (plist-get args :name) callback) (test-niwa-long-turn-held run))
                 (unless (eq t (plist-get args :hold))
                   (test-niwa-long-turn--answer (plist-get args :name)))))
    (niwa-agent-control-spawn
     (test-niwa-long-turn-session run) "lang" "Lange Aufgabe — ü語"
     (lambda (value)
       (setf (test-niwa-long-turn-record run) (or (plist-get value :record) value)))
     :agent (niwa-agent--create :name "lang" :description "Lang" :system-prompt "Arbeite"
                                :tools '((:tool ("niwa" "Probe")) (:tool ("niwa" "eval")) (:tool ("niwa" "bash")))))
    (niwa-test--await 10 "The child did not start" (test-niwa-long-turn-record run))
    (unless (niwa-agent-record-p (test-niwa-long-turn-record run))
      (ert-fail (format "Spawn failed: %S" (test-niwa-long-turn-record run))))
    (funcall scenario)))

(defun test-niwa-long-turn--gptel (seal scenario)
  "Run SCENARIO on gptel, sealing when SEAL, and return its readings."
  (let ((run-at-time (symbol-function 'niwa-transport-run-at-time))
        (responses (list (lambda (client)
                           (process-send-string
                            client "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n")
                           (setf (test-niwa-long-turn-client test-niwa-long-turn--run) client)
                           nil))))
    (setcdr responses responses)
    (niwa-retry-test--with-http responses
      (niwa-engine-test--with-session
        (let ((gptel--known-backends (list (cons "Codex test" backend)))
              (gptel--openai-oauth-token-file (file-name-concat root "token.el"))
              (gptel-stream t))
          (with-temp-file gptel--openai-oauth-token-file
            (prin1 (list :access_token "synthetic-local-only" :expires_at (+ (float-time) 3600))
                   (current-buffer)))
          (setq-local gptel-backend backend gptel-model 'test-model)
          (niwa-request-end)
          (let ((test-niwa-long-turn--run
                 (make-test-niwa-long-turn
                  :engine 'gptel :session session :root buffer :seal seal
                  :retry (lambda ()
                           (when-let* ((entry (pop scheduled)))
                             (cancel-timer (car entry))
                             (apply (nth 1 entry) (nth 2 entry))
                             t)))))
            (niwa-tool-render-data-install-provider-adapter)
            (unwind-protect
                ;; Hold the backoff only; commands need their timers.
                (cl-letf* (((default-toplevel-value 'niwa-tool--registry) niwa-tool--registry) ; Eval's thread
                           (hold (symbol-function 'niwa-transport-run-at-time))
                           ((symbol-function 'niwa-transport-run-at-time)
                            (lambda (&rest args)
                              (apply (if (test-niwa-long-turn--retry-due-p) hold run-at-time) args))))
                  (test-niwa-long-turn--drive scenario)
                  (cons test-niwa-long-turn--run
                        (test-niwa-long-turn--observe root (reverse requests))))
              (niwa-tool-render-data-uninstall-provider-adapter)
              (test-niwa-long-turn--release buffer))))))))

(defun test-niwa-long-turn--claude (seal scenario)
  "Run SCENARIO on Claude Code, sealing when SEAL, and return its readings."
  (niwa-engine-test--with-claude-session
    (let* ((trace (file-name-concat root "trace.jsonl")) (launches 0)
           (process-environment (cons (concat "NIWA_ACP_TEST_TRACE=" trace) process-environment))
           (test-niwa-long-turn--run
            (make-test-niwa-long-turn :engine 'claude :session session :root buffer :seal seal)))
      (niwa-request-end)
      (cl-letf (((symbol-function 'niwa-claude-code-launch)
                 (niwa-engine-test--claude-launch
                  (lambda (_system _mcp _model _effort &optional id _hook)
                    (let ((prefix (file-name-concat root (format "launch-%d" (cl-incf launches)))))
                      (setf (test-niwa-long-turn-steps test-niwa-long-turn--run) (cons prefix 0))
                      (list :meta `((liveSteps . ,prefix) (terminalReasons . t)
                                    (fixtureSessionId . ,(or id (format "native-%d" launches))))))))))
        (unwind-protect
            (progn
              (test-niwa-long-turn--drive scenario)
              (cons test-niwa-long-turn--run
                    (test-niwa-long-turn--observe
                     root (with-temp-buffer
                            (insert-file-contents trace)
                            (cl-loop for line in (split-string (buffer-string) "\n" t)
                                     when (string-search "\"session/prompt\"" line) collect line)))))
          (test-niwa-long-turn--release buffer))))))

(defun test-niwa-long-turn--check (engine scenario)
  "Assert that SCENARIO on ENGINE reads alike uncut and with sealing saves."
  (cl-flet ((readings (seal)
              (let ((niwa-session-seal-threshold (if seal 10 most-positive-fixnum))
                    ;; Scenarios fit this to their child's window.
                    (niwa-compact-evidence-tail-budget niwa-compact-evidence-tail-budget)
                    (niwa-journal-enabled nil) (niwa-gptel-stream-bridge-insert-batch-delay 0) (niwa-session-seal--cache nil) (ids 0))
                (cl-letf* (((default-value 'niwa-compaction) t)
                           ((symbol-function 'niwa-meter-pricing-prepare) #'ignore)
                           ((symbol-function 'niwa-prompt-index-new-id)
                            (lambda (&rest _) (format "id-%d" (cl-incf ids))))
                           (cut (symbol-function 'niwa-session-seal--cut))
                           ((symbol-function 'niwa-session-seal--cut)
                            (lambda (&rest args)
                              (let ((niwa-session-seal--cache nil) (before niwa-session-seal-reads))
                                (prog1 (apply cut args)
                                  (cl-incf (test-niwa-long-turn-cut-reads test-niwa-long-turn--run)
                                           (- niwa-session-seal-reads before))))))
                           (commit (symbol-function 'niwa-session-seal--commit))
                           ((symbol-function 'niwa-session-seal--commit)
                            (lambda (&rest args)
                              (test-niwa-long-turn--interleave)
                              (apply commit args))))
                  (funcall (if (eq engine 'gptel) #'test-niwa-long-turn--gptel #'test-niwa-long-turn--claude)
                           seal scenario)))))
    (let* ((control (cdr (readings nil))) (sealed (readings t))
           (differences (test-niwa-seal-matrix--differences control (cdr sealed))))
      (pcase-dolist (`(,reader . ,text) control)
        ;; Refusing to compact is an answer.
        (ert-info ((format "uncut %s" reader))
          (should-not (string-search "ERROR " (string-remove-prefix "ERROR (user-error " text)))))
      ;; Longer readings would hide an extra request.
      (should (equal (mapcar #'car control) (mapcar #'car (cdr sealed))))
      (ert-info ((pp-to-string differences) :prefix "Sealed differs: ") (should-not differences))
      ;; Choosing where to cut reads no part.
      (should (= 0 (test-niwa-long-turn-cut-reads (car sealed))))
      (cons (car sealed) control))))

(defun test-niwa-long-turn--count (text control reader)
  "Return how often TEXT occurs in CONTROL's READER."
  (let ((reading (alist-get reader control)) (from 0) (count 0))
    (while (setq from (string-search text reading from)) (cl-incf count) (cl-incf from))
    count))

(niwa-deftest niwa-agent-conversation-save/long-turn (:quiet t)
  (let* ((reads 0) (wait (symbol-function 'niwa--compact-handle-agent-wait))
         (control (cdr (test-niwa-long-turn--check
                       ',engine
                       (lambda ()
                         (cl-letf (((symbol-function 'niwa--compact-handle-agent-wait)
                                    (lambda (fsm)
                                      (let ((before niwa-session-seal-reads))
                                        (funcall wait fsm)
                                        (cl-incf reads (- niwa-session-seal-reads before))))))
                           (dotimes (n 4) (test-niwa-long-turn--batch n)))
                         (dolist (id '("call-x" "call-y"))
                           (test-niwa-long-turn--call (list id "Probe" :name id))
                           (test-niwa-long-turn--ready))
                         (test-niwa-long-turn--idle)
                         (when (test-niwa-long-turn-seal test-niwa-long-turn--run)
                           (should (<= 3 (car (test-niwa-long-turn-parts test-niwa-long-turn--run)))))
                         ;; Only sealed batches came with prose.
                         (should (equal "Schritt 3 — ä語"
                                        (niwa-agent-conversation-final-response (test-niwa-long-turn--invocation))))
                         (test-niwa-long-turn--end "Fertig 1 — 完")
                         (test-niwa-long-turn--message "Folgeauftrag — ü")
                         (test-niwa-long-turn--batch 4)
                         (test-niwa-long-turn--idle)
                         (test-niwa-long-turn--end "Fertig 2 — 完"))))))
    ;; Going on without a compaction reads no part.
    (should (= 0 reads))
    (dotimes (n 5)
      (should (= 1 (test-niwa-long-turn--count (format "Ergebnis %db — 結果\n" n) control 'transcript))))
    ;; A compaction right after the turn sees its latest batch.
    (should (string-search "Ergebnis 4b — 結果" (alist-get 'whole-evidence control))))
  (engine)
  gptel
  claude)

;; A save while one of two parallel calls still runs.
(niwa-deftest niwa-agent-conversation-save/long-turn-parallel (:quiet t)
  (test-niwa-long-turn--check
   ',engine
   (lambda ()
     (test-niwa-long-turn--batch 0)
     (test-niwa-long-turn--batch 1)
     (test-niwa-long-turn--call (list "call-1" "Probe" :name "eins" :hold t)
                                (list "call-2" "Probe" :name "zwei" :hold t))
     ;; gptel runs both at once and settles the later one first; Claude asks in turn.
     (dolist (name (if (test-niwa-long-turn--gptel-p) '("zwei" "eins") '("eins" "zwei")))
       (test-niwa-long-turn--held name)
       (test-niwa-long-turn--idle)
       (test-niwa-long-turn--answer name))
     (test-niwa-long-turn--batch 2)
     (test-niwa-long-turn--idle)
     (test-niwa-long-turn--end "Fertig — 完")))
  (engine)
  gptel
  claude)

(defconst test-niwa-long-turn--select
  (prin1-to-string
   '(progn
      (niwa-context-buffer)
      (niwa-call-tool "Probe" :name "vorher" :hold t)
      (with-current-buffer (niwa-context-buffer)
        (goto-char (point-min))
        (search-forward (concat "Ergebnis " "0a"))
        (delete-region (or (previous-single-property-change (point) 'niwa-source) (point-min))
                       (or (next-single-property-change (point) 'niwa-source) (point-max)))
        (goto-char (point-max))
        (insert "\n" "NOTIZ " "— ü語\n")
        "selected")))
  "The model's Eval: open the context, wait, drop an exchange, leave a note.")

;; Saves while an Eval is pending, while its edit is staged, and after the
;; edit took effect; a seal is due the whole time.
(niwa-deftest niwa-agent-conversation-save/long-turn-edit (:quiet t)
  (let ((control (cdr (test-niwa-long-turn--check
                       ',engine
                       (lambda ()
                         (setf (test-niwa-long-turn-eager test-niwa-long-turn--run) t)
                         (test-niwa-long-turn--batch 0)
                         (test-niwa-long-turn--batch 1)
                         ;; Leave a batch that a seal could take from the Eval.
                         (setf (test-niwa-long-turn-eager test-niwa-long-turn--run) nil)
                         (test-niwa-long-turn--batch 2)
                         ;; gptel starts the calls of a batch last to first.
                         (apply #'test-niwa-long-turn--call
                                (funcall (if (test-niwa-long-turn--gptel-p) #'reverse #'identity)
                                         (list (list "call-s" "eval" :expression test-niwa-long-turn--select)
                                               (list "call-h" "Probe" :name "nachher" :hold t))))
                         (test-niwa-long-turn--held "vorher")
                         (setf (test-niwa-long-turn-eager test-niwa-long-turn--run) t)
                         (test-niwa-long-turn--idle)
                         (test-niwa-long-turn--answer "vorher")
                         (test-niwa-long-turn--held "nachher")
                         (test-niwa-long-turn--await "The edit was not staged"
                           (plist-get (niwa-engine-info (if (test-niwa-long-turn--gptel-p)
                                                            (niwa-agent-invocation-runtime-fsm (test-niwa-long-turn--invocation))
                                                          (test-niwa-long-turn--invocation)))
                                       (if (test-niwa-long-turn--gptel-p) :niwa-edit :niwa-native-edit)))
                         (test-niwa-long-turn--idle)
                         (test-niwa-long-turn--answer "nachher")
                         (test-niwa-long-turn--batch 3)
                         (test-niwa-long-turn--batch 4)
                         (test-niwa-long-turn--idle)
                         ;; A compaction may keep turns after the edit, sealed or not.
                         (dotimes (n 2)
                           (test-niwa-long-turn--end "Fertig — 完")
                           (test-niwa-long-turn--message (format "Auftrag %d — ü" n))
                           (test-niwa-long-turn--batch (+ 5 n))
                           (test-niwa-long-turn--idle))
                         (test-niwa-long-turn--end "Fertig — 完"))))))
    (should (= 1 (test-niwa-long-turn--count "NOTIZ — ü語" control 'seed)))
    (should (= 0 (test-niwa-long-turn--count "Ergebnis 0a — 結果" control 'seed)))
    (should (= 1 (test-niwa-long-turn--count "Ergebnis 0a — 結果\n" control 'transcript))))
  (engine)
  gptel
  claude)

;; A command started in the turn ends after later batches.  The compaction that
;; keeps this turn must not archive the command's row as well.
(niwa-deftest niwa-agent-conversation-save/long-turn-late-result (:quiet t)
  (let* (ended
         (niwa-execution-mailbox-delivery-function
          (lambda (&rest args) (setq ended t) (apply #'niwa-tool-exec-handle-execution-event args))))
    (test-niwa-long-turn--check
     ',engine
     (lambda ()
       (setq ended nil)
       (test-niwa-long-turn--batch 3)
       (test-niwa-long-turn--idle)
       (test-niwa-long-turn--end "Fertig 0 — 完")
       (test-niwa-long-turn--message "Folgeauftrag — ü")
       (with-current-buffer (test-niwa-long-turn--child)
         (setq niwa-compact-evidence-tail-budget
               (/ (if (test-niwa-long-turn--gptel-p) 9600 2950) 4.0 (niwa-compact-estimation-usable-tokens))))
       (let ((go (file-name-concat default-directory "release")))
         (test-niwa-long-turn--call
          (list "call-x" "bash" :description "Spät" :yield_time_ms 250
                :command "while [ ! -f release ]; do sleep .01; done; printf 'SPAET-%s' 893"))
         (test-niwa-long-turn--batch 0)
         (test-niwa-long-turn--batch 1)
         (test-niwa-long-turn--idle)
         (write-region "" nil go nil 'silent)
         (test-niwa-long-turn--await "The command did not end"
           ended)
         (test-niwa-long-turn--batch 2)
         (test-niwa-long-turn--idle)
         (test-niwa-long-turn--end "Fertig — 完")))))
  (engine)
  gptel
  claude)

;; A sample fails after a save.  gptel retries it by itself, or gives up and
;; the parent asks again.
(niwa-deftest niwa-agent-conversation-save/long-turn-retry (:quiet t)
  (let ((control
         (cdr (test-niwa-long-turn--check
               'gptel
               (lambda ()
                 (cl-flet ((fail ()
                             (test-niwa-long-turn--say "Verloren — 失")
                             (test-niwa-long-turn--finish-sample
                              "failed" :status "failed" :error '(:code "server_error" :message "Überlast"))
                             (test-niwa-long-turn--await "The failure was not handled"
                               (or (test-niwa-long-turn--retry-due-p)
                                   (not (niwa-agent-control--active-p
                                         (test-niwa-long-turn-record test-niwa-long-turn--run)))))))
                   (test-niwa-long-turn--batch 0)
                   (test-niwa-long-turn--batch 1)
                   (fail)
                   (cl-loop while (test-niwa-long-turn--retry-due-p) do
                     (test-niwa-long-turn--idle)
                     (funcall (test-niwa-long-turn-retry test-niwa-long-turn--run))
                     (test-niwa-long-turn--ready)
                     (if ,exhaust (fail) (cl-return)))
                   (when ,exhaust
                     (test-niwa-long-turn--message "Noch einmal — ü"))
                   (test-niwa-long-turn--batch 2)
                   (test-niwa-long-turn--idle)
                   (test-niwa-long-turn--end "Fertig — 完")))))))
    (should (= 0 (test-niwa-long-turn--count "Verloren" control 'transcript)))
    (should (= 1 (test-niwa-long-turn--count "Ergebnis 1b — 結果\n" control 'transcript))))
  (exhaust)
  nil
  t)

(defun test-niwa-long-turn--tool (name)
  "Let the model call the probe as NAME, without prose."
  (test-niwa-long-turn--call (list (concat "call-" name) "Probe" :name name))
  (test-niwa-long-turn--ready))

;; A turn ends without prose of its own after a seal took its last answer.
(niwa-deftest niwa-agent-conversation-save/long-turn-answer (:quiet t)
  (let ((control
         (cdr (test-niwa-long-turn--check
               ',engine
               (lambda ()
                 (cl-flet ((seal ()
                             (test-niwa-long-turn--idle)
                             (when (test-niwa-long-turn-seal test-niwa-long-turn--run)
                               (should-not (test-niwa-long-turn--tail-shows-p "Schritt 0")))))
                   (test-niwa-long-turn--batch 0)
                   (test-niwa-long-turn--tool "t1")
                   (test-niwa-long-turn--tool "t2")
                   (unless (eq ',then 'retry) (seal))
                   (pcase ',then
                     ('retry
                      (test-niwa-long-turn--say "Verloren — 失")
                      (test-niwa-long-turn--finish-sample
                       "failed" :status "failed" :error '(:code "server_error" :message "Überlast"))
                      (test-niwa-long-turn--await "The failure was not handled" (test-niwa-long-turn--retry-due-p))
                      ;; The failed sample is still live.
                      (seal)
                      (funcall (test-niwa-long-turn-retry test-niwa-long-turn--run))
                      (test-niwa-long-turn--ready))
                     ('mail
                      (test-niwa-long-turn--say "Zwischenstand — 間")
                      (test-niwa-long-turn--message "Hinweis — ü")
                      (test-niwa-long-turn--finish))
                     ('quote
                      (test-niwa-long-turn--message "Schau hier:\n* Agent Task: Beispiel\nText — ü")
                      (test-niwa-long-turn--tool "t3")
                      ;; Claude goes on before Emacs has read its receipt for the mail.
                      (test-niwa-long-turn--await "The mail did not arrive"
                        (test-niwa-long-turn--tail-shows-p "Schau hier:"))
                      (test-niwa-long-turn--note
                       'answer (niwa-agent-conversation-final-response (test-niwa-long-turn--invocation)))
                      (test-niwa-long-turn--idle)
                      (test-niwa-long-turn--snapshot)
                      (test-niwa-long-turn--reopen)
                      (test-niwa-long-turn--message "Weiter — ü"))
                     ('compaction (test-niwa-long-turn--compact 3 "Zwischenstand — 要約"))
                     ('crash
                      (test-niwa-long-turn--snapshot)
                      (test-niwa-long-turn--reopen)
                      (test-niwa-long-turn--message "Weiter — ü")))
                   ;; The crash itself reported a RESULT.
                   (test-niwa-long-turn--end (and (memq ',then '(crash quote)) "Fertig — 完"))
                   ;; A summary alone leaves no history to compact.
                   (when (eq ',then 'compaction)
                     (test-niwa-long-turn--message "Weiter — ü")
                     (test-niwa-long-turn--end "Fertig — 完"))))))))
    ;; The answer belongs to its own prompt, and a crash reports it.
    (when (eq ',then 'quote)
      (should (string-search "* Agent Task: Beispiel" (alist-get 'transcript control)))
      (should (string-search "Schritt 0 — ä語" (alist-get 'answer-1 control))))
    (when-let* ((result (cdr (or (assq 'recovered-1 control) (assq 'recovered-2 control)
                                 (assq 'result-1 control))))
                ((not (eq ',then 'compaction))))
      (should (eq (null (string-search "Schritt 0 — ä語" result)) ,(eq then 'mail)))))
  (engine then)
  gptel nil
  gptel retry
  gptel mail
  gptel compaction
  gptel crash
  gptel quote
  claude nil
  claude mail
  claude compaction
  claude crash
  claude quote)

;; The provider refuses the turn's context.  Mail must not send it again.
(niwa-deftest niwa-agent-conversation-save/long-turn-overflow (:quiet t)
  (let ((control
         (cdr (test-niwa-long-turn--check
               'gptel
               (lambda ()
                 (test-niwa-long-turn--batch 0)
                 (test-niwa-long-turn--batch 1)
                 (cl-letf (((symbol-function 'niwa--compact-overflow-retry) #'ignore))
                   (test-niwa-long-turn--finish-sample
                    "failed" :status "failed"
                    :error '(:type "context_length_exceeded" :message "Zu lang"))
                   (test-niwa-long-turn--settled))
                 (test-niwa-long-turn--idle)
                 (test-niwa-long-turn--note
                  'startable (niwa-agent-control--startable-p
                              (test-niwa-long-turn-session test-niwa-long-turn--run)
                              (test-niwa-long-turn-record test-niwa-long-turn--run))))))))
    (should (equal "nil" (alist-get 'startable-2 control)))))

;; A follow-up's request is too large.  Only a transcript with an answer can be
;; summarized, and what came after that answer stays verbatim.
(niwa-deftest niwa-agent-conversation-save/long-turn-too-large (:quiet t)
  (let ((control
         (cdr (test-niwa-long-turn--check
               'gptel
               (lambda ()
                 (when ,prose (test-niwa-long-turn--batch 0))
                 (dolist (name '("x1" "x2" "x3")) (test-niwa-long-turn--tool name))
                 (test-niwa-long-turn--idle)
                 (when (test-niwa-long-turn-seal test-niwa-long-turn--run)
                   (should-not (test-niwa-long-turn--tail-shows-p "Ergebnis x1")))
                 (test-niwa-long-turn--end)
                 (test-niwa-long-turn--overflow
                  (lambda ()
                    (test-niwa-long-turn--message "Folgeauftrag — ü")
                    (if ,prose (test-niwa-long-turn--ready) (test-niwa-long-turn--settled))))
                 (when ,prose
                   (test-niwa-long-turn--summarize "Zwischenstand — 要約")
                   (test-niwa-long-turn--end "Fertig — 完"))
                 (test-niwa-long-turn--idle))))))
    (should (eq ,prose (and (string-search "Fertig — 完" (alist-get 'result-2 control)) t)))
    (should (= 1 (test-niwa-long-turn--count "Ergebnis x1 — 結果\n" control 'transcript)))
    (should (eq ,prose (and (string-search "Zwischenstand — 要約" (alist-get 'transcript control)) t))))
  (prose)
  nil
  t)

;; Emacs ends in a follow-up that has no answer yet.  The recovered RESULT is
;; not the previous turn's.
(niwa-deftest niwa-agent-conversation-save/long-turn-unanswered (:quiet t)
  (let ((control
         (cdr (test-niwa-long-turn--check
               ',engine
               (lambda ()
                 (test-niwa-long-turn--batch 0)
                 (dolist (name '("t1" "t2")) (test-niwa-long-turn--tool name))
                 (test-niwa-long-turn--idle)
                 (when (test-niwa-long-turn-seal test-niwa-long-turn--run)
                   (should-not (test-niwa-long-turn--tail-shows-p "Schritt 0")))
                 (test-niwa-long-turn--end)
                 (test-niwa-long-turn--message "Folgeauftrag — ü")
                 (dolist (name '("t3" "t4")) (test-niwa-long-turn--tool name))
                 (test-niwa-long-turn--idle)
                 (test-niwa-long-turn--snapshot)
                 (test-niwa-long-turn--reopen))))))
    (should (string-search "Schritt 0 — ä語" (alist-get 'result-1 control)))
    (should-not (string-search "Schritt 0 — ä語" (alist-get 'recovered-2 control))))
  (engine)
  gptel
  claude)

;; A compaction after turns of BATCHES each keeps the recent ones it has room for.
(niwa-deftest niwa-agent-conversation-save/long-turn-recent (:quiet t)
  (let* ((batches ',batches)
         (run (car (test-niwa-long-turn--check
                    ',engine
                    (lambda ()
                      (with-current-buffer (test-niwa-long-turn--child)
                        (setq niwa-compact-evidence-tail-budget
                              (/ (if (test-niwa-long-turn--gptel-p) 8500 1500) 4.0 (niwa-compact-estimation-usable-tokens))))
                      (cl-loop with n = -1 for (count . more) on batches do
                               ;; A command's row is archived only when it is summarized.
                               (test-niwa-long-turn--call
                                (list (format "call-x%d" n) "bash" :description "Zählt"
                                      :command (format "printf 'LAUF-%%s' %d" n)))
                               (test-niwa-long-turn--ready)
                               (dotimes (_ count)
                                 (test-niwa-long-turn--batch (cl-incf n))
                                 (test-niwa-long-turn--idle))
                               (test-niwa-long-turn--end (format "Fertig %d — 完" n))
                               (when more (test-niwa-long-turn--message (format "Auftrag %d — ü" n)))))))))
    (should (< 0 (car (test-niwa-long-turn-parts run)))))
  (engine batches)
  gptel (2 1)
  gptel (6 2)
  gptel (1 6 2)
  gptel (6 1 1)
  claude (1 6 2)
  claude (6 1 1))

;; The turn is interrupted while text streams or while a tool runs.
(niwa-deftest niwa-agent-conversation-save/long-turn-cancel (:quiet t)
  (test-niwa-long-turn--check
   ',engine
   (lambda ()
     (test-niwa-long-turn--batch 0)
     (test-niwa-long-turn--batch 1)
     (test-niwa-long-turn--idle)
     (when (test-niwa-long-turn-seal test-niwa-long-turn--run)
       (should (< 0 (car (test-niwa-long-turn-parts test-niwa-long-turn--run)))))
     (if ,tool (progn (test-niwa-long-turn--call (list "call-h" "Probe" :name "bricht ab" :hold t))
                      (test-niwa-long-turn--held "bricht ab"))
       (test-niwa-long-turn--say "Halber Satz — 半"))
     (test-niwa-long-turn--idle)
     (test-niwa-long-turn--interrupt)
     (test-niwa-long-turn--message "Weiter — ü")
     (test-niwa-long-turn--batch 2)
     (test-niwa-long-turn--idle)
     (test-niwa-long-turn--end "Fertig — 完")))
  (engine tool)
  gptel nil
  gptel t
  claude nil
  claude t)

;; Emacs ends in the middle of the turn, before or after a save's seal is
;; committed, and the reopened child goes on.
(niwa-deftest niwa-agent-conversation-save/long-turn-crash (:quiet t)
  (test-niwa-long-turn--check
   ',engine
   (lambda ()
     (test-niwa-long-turn--batch 0)
     (test-niwa-long-turn--batch 1)
     (when ,command
       (test-niwa-long-turn--call
        (list "call-x" "bash" :description "Läuft" :yield_time_ms 250 :command "sleep 60"))
       (test-niwa-long-turn--ready))
     (if ,before (test-niwa-long-turn--idle #'test-niwa-long-turn--snapshot)
       (test-niwa-long-turn--idle)
       (test-niwa-long-turn--snapshot))
     (test-niwa-long-turn--reopen)
     (test-niwa-long-turn--message "Weiter nach dem Absturz — ü")
     (test-niwa-long-turn--batch 2)
     (test-niwa-long-turn--idle)
     (test-niwa-long-turn--end "Fertig — 完")))
  (engine before command)
  gptel t nil
  gptel nil nil
  gptel nil t
  claude t nil
  claude nil nil
  claude nil t)

;; Mail arrives twice within one turn, with a save between.
(niwa-deftest niwa-agent-conversation-save/long-turn-mail (:quiet t)
  (let ((control (cdr (test-niwa-long-turn--check
                       ',engine
                       (lambda ()
                         (test-niwa-long-turn--batch 0)
                         (test-niwa-long-turn--message "Hinweis eins — ü")
                         (test-niwa-long-turn--batch 1)
                         (test-niwa-long-turn--message "Hinweis zwei — ü")
                         (test-niwa-long-turn--batch 2)
                         (test-niwa-long-turn--idle)
                         (test-niwa-long-turn--end "Fertig — 完"))))))
    (dolist (text '("Hinweis eins — ü" "Hinweis zwei — ü"))
      (should (= 1 (test-niwa-long-turn--count text control 'seed)))))
  (engine)
  gptel
  claude)

;; Compaction counts a prompt after a turn without prose to that turn, although
;; the part holding the prompt does not show it.
(niwa-deftest niwa-agent-conversation-save/long-turn-silent-turn (:quiet t)
  ,test
  (test)
  (let ((control
         (cdr (test-niwa-long-turn--check
               'gptel
               (lambda ()
                 (with-current-buffer (test-niwa-long-turn--child)
                   (setq niwa-compact-evidence-tail-budget
                         (/ 3400 4.0 (niwa-compact-estimation-usable-tokens))))
                 (test-niwa-long-turn--batch 0)
                 (test-niwa-long-turn--end "Fertig 0 — 完")
                 (test-niwa-long-turn--message "Folgeauftrag — ü")
                 (dolist (name '("t1" "t2" "t3")) (test-niwa-long-turn--tool name))
                 (test-niwa-long-turn--idle)
                 (test-niwa-long-turn--end)
                 (test-niwa-long-turn--message "Hinweis — ü")
                 (dolist (name '("t4" "t5")) (test-niwa-long-turn--tool name))
                 (test-niwa-long-turn--idle)
                 (test-niwa-long-turn--end "Fertig 1 — 完"))))))
    (should (string-search "Hinweis — ü" (alist-get 'evidence control)))))

;; The context is summarized in the middle of the turn, by niwa or by Claude.
(niwa-deftest niwa-agent-conversation-save/long-turn-compaction (:quiet t)
  (let ((control (cdr (test-niwa-long-turn--check
                       ',engine
                       (lambda ()
                         (test-niwa-long-turn--batch 0)
                         (test-niwa-long-turn--batch 1)
                         (test-niwa-long-turn--idle)
                         ;; The last follow-up's first batch has only sealed ones before it.
                         (when ,follow-up
                           (dotimes (n 4)
                             (test-niwa-long-turn--end (format "Fertig %d — 完" n))
                             (test-niwa-long-turn--message (format "Auftrag %d — ü" n))))
                         (test-niwa-long-turn--compact 2 "Zwischenstand — 要約")
                         (test-niwa-long-turn--batch 3)
                         (test-niwa-long-turn--idle)
                         (test-niwa-long-turn--end "Fertig — 完"))))))
    (should (string-search "Zwischenstand — 要約" (alist-get 'transcript control)))
    (should-not (string-search "Ergebnis 0a — 結果" (alist-get 'transcript control))))
  (engine follow-up)
  gptel nil
  gptel t
  claude nil
  claude t)

;; Text arrives, or an edit is staged, after a seal was prepared.
(niwa-deftest niwa-agent-conversation-save/long-turn-stale (:quiet t)
  (test-niwa-long-turn--check
   ',engine
   (lambda ()
     (test-niwa-long-turn--batch 0)
     (test-niwa-long-turn--batch 1)
     (test-niwa-long-turn--think "Denke — 思")
     (cl-flet ((save (interleave)
                 (niwa-agent-conversation-save (test-niwa-long-turn--invocation) t)
                 (test-niwa-long-turn--idle interleave)))
       (save (lambda () (test-niwa-long-turn--think " dazwischen — 間")))
       ;; Staging an edit changes no text.
       (if (test-niwa-long-turn--gptel-p)
           (let* ((fsm (niwa-agent-invocation-runtime-fsm (test-niwa-long-turn--invocation)))
                  (state (gptel-fsm-state fsm)))
             (save (lambda () (setf (gptel-fsm-state fsm) 'TOOL)))
             (setf (gptel-fsm-state fsm) state))
         (let ((info (niwa-engine-info (test-niwa-long-turn--invocation))))
           (save (lambda () (plist-put info :niwa-native-edit t)))
           (plist-put info :niwa-native-edit nil)))
       (save nil))
     (when (test-niwa-long-turn-seal test-niwa-long-turn--run)
       (pcase-let ((`(,after ,edited ,grown ,before)
                    (seq-take (test-niwa-long-turn-parts test-niwa-long-turn--run) 4)))
         (should (= before grown edited (1- after)))))
     (test-niwa-long-turn--say "Dann — 後")
     (test-niwa-long-turn--call (list "call-2" "Probe" :name "zwei"))
     (test-niwa-long-turn--end "Fertig — 完")))
  (engine)
  gptel
  claude)

;; An open view and a room follow the turn.
(niwa-deftest niwa-agent-conversation-save/long-turn-view (:quiet t)
  (let ((control (cdr (test-niwa-long-turn--check
                       ',engine
                       (lambda ()
                         (test-niwa-long-turn--with-view
                           (dotimes (n 3)
                             (test-niwa-long-turn--batch n #'look))
                           (test-niwa-long-turn--idle)
                           ;; A call runs while the turn's start is sealed.  A run of calls
                           ;; folds on each side of a cut by itself, so prose precedes it.
                           (test-niwa-long-turn--say "Ich warte — 待\n")
                           (test-niwa-long-turn--call (list "call-h" "Probe" :name "hält" :hold t))
                           (test-niwa-long-turn--held "hält")
                           (look)
                           (test-niwa-long-turn--answer "hält")
                           (test-niwa-long-turn--end "Fertig — 完")
                           (look)))))))
    (should (string-search "Fertig — 完" (alist-get 'view-5 control)))
    (should (string-search "Schritt 0 — ä語" (alist-get 'view-5 control))))
  (engine)
  gptel
  claude)

(provide 'test-niwa-session-seal-long-turn)
;;; test-niwa-session-seal-long-turn.el ends here
