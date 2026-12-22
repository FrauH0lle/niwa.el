;;; test-niwa-claude-code-rollover.el --- Same-turn fresh native conversation -*- lexical-binding: t -*-

;;; Commentary:
;; An opted-in root or child edits its native evidence with live Eval, Claude stops
;; at the tool boundary, and the same admission continues in a fresh native
;; conversation built from the selected Org transcript.  The real send path,
;; Eval, working-context editor and hook bridge run against the inert fixture
;; peer, whose trace of received ACP messages is the ground truth for native
;; identities and prompts.

;;; Code:

(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))
(require 'niwa-agent-control)
(require 'niwa-claude-code)
(require 'niwa-claude-code-btw)
(require 'niwa-claude-code-context)
(require 'niwa-claude-code-session)
(require 'niwa-compact-run)
(require 'niwa-compact-target)
(require 'niwa-file-state)
(require 'niwa-gptel-retry)
(require 'niwa-meter-pricing)
(require 'niwa-selection)
(require 'niwa-session-artifacts)
(require 'niwa-session-codec)
(require 'niwa-session-persistence)
(require 'niwa-session-publication)
(require 'niwa-transcript-restore)
(require 'niwa-working-context)

(defconst niwa-claude-code-rollover-test--select
  (prin1-to-string
   '(with-current-buffer (niwa-context-buffer)
      (goto-char (point-min))
      (search-forward (concat "SENTINEL-" "DROPPED"))
      (delete-region (or (previous-single-property-change (point) 'niwa-source) (point-min))
                     (or (next-single-property-change (point) 'niwa-source) (point-max)))
      (goto-char (point-max))
      (insert "\n" "MODEL-" "NOTE kept for the fresh conversation\n")
      "selected"))
  "The model's Eval: drop one exchange from its Org copy and leave a note.")

(defun niwa-claude-code-rollover-test--effect (id phase)
  "Return a batch entry ID whose Eval records one PHASE effect."
  `((name . "eval") (id . ,id)
    (args . ((expression . ,(format "(niwa-call-tool \"EffectFixture\" :phase %S)" phase))))))

(defconst niwa-claude-code-rollover-test--batches
  (vector (vector (niwa-claude-code-rollover-test--effect "call-a" "kept")
                  (niwa-claude-code-rollover-test--effect "call-b" "dropped"))
          (vector `((name . "eval") (id . "call-s")
                    (args . ((expression . ,niwa-claude-code-rollover-test--select)))))
          ;; Claude never reaches this batch after its stop.
          (vector (niwa-claude-code-rollover-test--effect "call-l" "late")))
  "Two effects, the selection, then work that a stopped turn must not run.")

(defun niwa-claude-code-rollover-test--trace (file)
  "Return the fixture's received session methods in FILE as (METHOD ID TEXT)."
  (when (file-exists-p file)
    (with-temp-buffer
      (insert-file-contents file)
      (cl-loop for line in (split-string (buffer-string) "\n" t)
               for message = (json-parse-string line :object-type 'alist)
               for method = (alist-get 'method message)
               for params = (alist-get 'params message)
               when (member method '("session/new" "session/load" "session/resume" "session/prompt"))
               collect (list method
                             (or (alist-get 'sessionId params)
                                 (alist-get 'fixtureSessionId (alist-get '_meta params)))
                             (mapconcat (lambda (block) (or (alist-get 'text block) ""))
                                        (alist-get 'prompt params) "\n"))))))

(defun niwa-claude-code-rollover-test--opens (file)
  "Return (METHOD ID) for each native conversation opened in trace FILE."
  (cl-loop for (method id _) in (niwa-claude-code-rollover-test--trace file)
           unless (equal method "session/prompt") collect (list method id)))

(defun niwa-claude-code-rollover-test--prompts (file id)
  "Return the prompt texts native conversation ID received in trace FILE."
  (cl-loop for (method sid text) in (niwa-claude-code-rollover-test--trace file)
           when (and (equal method "session/prompt") (equal sid id)) collect text))

(defun niwa-claude-code-rollover-test--count (needle haystack)
  "Count NEEDLE in HAYSTACK."
  (let ((count 0) (at 0))
    (while (setq at (string-search needle haystack at))
      (cl-incf count)
      (cl-incf at))
    count))

(defun niwa-claude-code-rollover-test--lines (file)
  "Return FILE's lines, or nil when it does not exist."
  (when (file-exists-p file)
    (split-string (with-temp-buffer (insert-file-contents file) (buffer-string)) "\n" t)))

(defun niwa-claude-code-rollover-test--root (session)
  "Return SESSION's root native history record."
  (alist-get "root" (niwa-session-external-conversations session) nil nil #'equal))

(defun niwa-claude-code-rollover-test--selection-start ()
  "Return the start of the latest native selection record, if any."
  (plist-get (car (last (niwa-transcript-audit-buffer-spans 'working-context))) :start))

(defun niwa-claude-code-rollover-test--saved-root (session)
  "Read SESSION's authoritative native record and check the matching Org selection."
  (let* ((published (niwa-session-publication-read (niwa-session-save-path session)))
         (data (niwa-session-codec-read (plist-get published :sidecar)))
         (org (cdr (assoc "segment-0001.chat.org" (plist-get published :artifacts)))))
    (with-temp-buffer
      (insert-file-contents (plist-get org :published))
      (delay-mode-hooks (org-mode))
      (niwa-transcript-restore-properties)
      (should (niwa-claude-code-rollover-test--selection-start))
      (should (string-search "SENTINEL-DROPPED" (buffer-string))))
    (cdr (assoc "root" (plist-get data :external-conversations)))))

(defmacro niwa-claude-code-rollover-test--with (scripts &rest body)
  "Run BODY in an opted-in Claude fixture session.
SCRIPTS lists (FIXTURE-ID . META) for each launch in order.  BODY sees
`effects', `trace', `systems', `hooks' and `send', which submits text and waits."
  (declare (indent 1))
  `(niwa-engine-test--with-claude-session
     (let* ((effects (file-name-concat root "effects.log"))
            (trace (file-name-concat root "acp-trace.jsonl"))
            (process-environment (cons (concat "NIWA_ACP_TEST_TRACE=" trace) process-environment))
            (scripts ,scripts) systems
            (hooks 0))
       (niwa-tool-register
        (niwa-tool--create
         :name "EffectFixture" :category "niwa" :args '((phase string :required "Phase"))
         :async-p t
         :handler (lambda (callback args)
                    (write-region (concat (plist-get args :phase) "\n") nil effects t 'silent)
                    (funcall callback (list :result (format "SENTINEL-%s recorded"
                                                            (upcase (plist-get args :phase))))))))
       (setf (niwa-session-tool-catalog session) '((("niwa" "EffectFixture") . "Fixture")))
       (setq-local niwa-compaction t
                   gptel-system-prompt "Rollover fixture"
                   gptel-tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "eval"))))
       (add-hook 'gptel-post-response-functions (lambda (&rest _) (cl-incf hooks)) nil t)
       (cl-letf (((symbol-function 'niwa-meter-pricing-prepare) #'ignore)
                 ((symbol-function 'niwa-claude-code-launch)
                  (niwa-engine-test--claude-launch
                   (lambda (system _mcp _model _effort &optional _id hook)
                     (push system systems)
                     (let ((script (or (pop scripts) (error "Unscripted launch"))))
                       (list :meta (append `((hookCommand . ,hook) (fixtureSessionId . ,(car script)))
                                           (cdr script))))))))
         (cl-flet ((send (text)
                     (goto-char (point-max))
                     (niwa--insert-user-turn text)
                     (prog1 (setq request (niwa--send-request text))
                       (niwa-test--await 15 (format "%s did not settle" text)
                         (not (niwa-turn-busy-p buffer))))))
           ,@body)))))

(defconst niwa-claude-code-rollover-test--stopping
  `((toolBatches . ,niwa-claude-code-rollover-test--batches)
    (suppressResponseOnStop . t) (terminalReasons . t))
  "A first conversation that honours the stop like the recorded CLI.")

(defun niwa-claude-code-rollover-test--image (root)
  "Return a prompt referencing a temporary PNG under ROOT."
  (let ((file (file-name-concat root "input.png")) (coding-system-for-write 'no-conversion))
    (write-region (base64-decode-string "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aS1sAAAAASUVORK5CYII=") nil file nil 'silent)
    (format "Q1 test @file:{%s}" file)))

(defun niwa-claude-code-rollover-test--images (trace id)
  "Count submitted images in TRACE for ID."
  (cl-loop for line in (niwa-claude-code-rollover-test--lines trace)
           for frame = (json-parse-string line :object-type 'alist)
           for params = (alist-get 'params frame)
           when (and (equal "session/prompt" (alist-get 'method frame)) (equal id (alist-get 'sessionId params)))
           sum (cl-count "image" (alist-get 'prompt params) :key (lambda (item) (alist-get 'type item)) :test #'equal)))

(niwa-deftest niwa-claude-code-send/verified-seed (:quiet t)
  ,test
  (test)

  :doc "a lost receipt after publication cannot fall back to an excerpt"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping) '("replacement") '("followup"))
    (let ((release (symbol-function 'niwa-claude-code-release-history)) removed)
      (cl-letf (((symbol-function 'niwa-claude-code-release-history)
                 (lambda (&rest args)
                   (prog1 (apply release args)
                     (let ((inhibit-read-only t))
                       (delete-region (niwa-claude-code-rollover-test--selection-start) (point-max))
                       (setq removed t))))))
        (send "QUESTION-Q1 work"))
      (should removed)
      (send "NEXT")
      (should-not (niwa-claude-code-rollover-test--prompts trace "followup"))
      (should-not (niwa-claude-code-rollover-test--prompts trace "replacement"))
      (should (eq 'error (plist-get (niwa-engine-info request) :niwa-acp-outcome)))))

  :doc "a role mutation while reading a selected image invalidates dispatch"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping) '("replacement"))
    (let ((read-image (symbol-function 'niwa-selection-image)) edited)
      (cl-letf (((symbol-function 'niwa-selection-image)
                 (lambda (&rest args)
                   (prog1 (apply read-image args)
                     (with-current-buffer buffer
                       (save-excursion
                         (goto-char (point-min)) (search-forward "Q1 test")
                         (put-text-property (1- (point)) (point) 'gptel 'response) (setq edited t)))))))
        (send (niwa-claude-code-rollover-test--image root)))
      (should edited)
      (should-not (niwa-claude-code-rollover-test--prompts trace "replacement"))
      (should (eq 'error (plist-get (niwa-engine-info request) :niwa-acp-outcome)))))

  :doc "cosmetic changes while reading a selected image still allow dispatch"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping) '("replacement"))
    (let ((read-image (symbol-function 'niwa-selection-image)) edited)
      (cl-letf (((symbol-function 'niwa-selection-image)
                 (lambda (&rest args)
                   (prog1 (apply read-image args)
                     (with-current-buffer buffer
                       (save-excursion
                         (goto-char (point-min)) (search-forward "Q1 test")
                         (put-text-property (1- (point)) (point) 'face 'bold) (setq edited t)))))))
        (send (niwa-claude-code-rollover-test--image root)))
      (should edited)
      (should (niwa-claude-code-rollover-test--prompts trace "replacement"))))

  :doc "a foreign /btw mutation while reading a selected image invalidates dispatch"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping) '("replacement"))
    (send (niwa-claude-code-rollover-test--image root))
    (plist-put (niwa-claude-code-rollover-test--root session) :host "foreign-host")
    (let ((read-image (symbol-function 'niwa-selection-image)) edited)
      (cl-letf (((symbol-function 'niwa-selection-image)
                 (lambda (&rest args)
                   (prog1 (apply read-image args)
                     (with-current-buffer buffer
                       (save-excursion
                         (goto-char (point-min)) (search-forward "Q1 test")
                         (put-text-property (1- (point)) (point) 'gptel 'response) (setq edited t)))))))
        (should-error (niwa-claude-code-btw-parent-history)))
      (should edited)))

  :doc "recovery cannot lose the required receipt"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping) '("replacement") '("fresh"))
    (send "QUESTION-Q1 work")
    (niwa-claude-code-recover-history)
    (let ((inhibit-read-only t))
      (delete-region (niwa-claude-code-rollover-test--selection-start) (point-max)))
    (send "NEXT")
    (should-not (niwa-claude-code-rollover-test--prompts trace "fresh"))
    (should (eq 'error (plist-get (niwa-engine-info request) :niwa-acp-outcome))))

  :doc "unacknowledged or cancelled steering publishes no media"
  (dolist (reason '("max_tokens" "cancelled"))
    (niwa-claude-code-rollover-test--with
        `(("original" (promptAcknowledgement . :false) (promptResponse . ((stopReason . ,reason)))))
      (let ((text (niwa-claude-code-rollover-test--image root)))
        (niwa-session-enqueue-pending-input
         session 'steering (list :input text :model-input text :transcript-payload text :request-id (niwa-request-id request))))
      (send "QUESTION START")
      (should (= 1 (niwa-claude-code-rollover-test--images trace "original")))
      (should-not (file-expand-wildcards (file-name-concat (niwa-session-tool-results-directory session) "media/*.eld")))))

  :doc "a source mutation while reading a selected image invalidates dispatch"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping) '("replacement"))
    (let ((read-image (symbol-function 'niwa-selection-image)) edited)
      (cl-letf (((symbol-function 'niwa-selection-image)
                 (lambda (&rest args)
                   (prog1 (apply read-image args)
                     (with-current-buffer buffer
                       (save-excursion
                         (goto-char (point-min)) (search-forward "Q1 test")
                         (replace-match "EDITED test") (setq edited t)))))))
        (send (niwa-claude-code-rollover-test--image root)))
      (should edited)
      (should-not (niwa-claude-code-rollover-test--prompts trace "replacement"))
      (should (eq 'error (plist-get (niwa-engine-info request) :niwa-acp-outcome)))))

  :doc "the detached send holds admission during image reads"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping) '("replacement") '("fresh"))
    (send (niwa-claude-code-rollover-test--image root))
    (niwa-claude-code-recover-history)
    (let ((read-image (symbol-function 'niwa-selection-image)) busy)
      (cl-letf (((symbol-function 'niwa-selection-image)
                 (lambda (&rest args) (push (niwa-turn-busy-p buffer) busy) (apply read-image args))))
        (send "OUTER-Q2"))
      (should busy)
      (should (cl-every #'identity busy))
      (should (= 1 (niwa-claude-code-rollover-test--images trace "fresh")))))

  :doc "the image belongs to the entire user dispatch, not quoted wrappers"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping) '("replacement"))
    (send (concat (niwa-claude-code-rollover-test--image root) "\n<hook-context>\nexample\n</hook-context>\nQ2 test"))
    (should (= 1 (niwa-claude-code-rollover-test--images trace "original")))
    (should (= 1 (niwa-claude-code-rollover-test--images trace "replacement")))
    (should-not (string-search "\"role\":\"hook-context\"" (car (niwa-claude-code-rollover-test--prompts trace "replacement")))))

  :doc "acknowledged steering retains its expanded input and image once"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping) '("replacement"))
    (let ((text (niwa-claude-code-rollover-test--image root)))
      (niwa-session-enqueue-pending-input
       session 'steering (list :input text :model-input text :transcript-payload text :request-id (niwa-request-id request))))
    (niwa-session-enqueue-pending-input
     session 'steering (list :input "AFTER-IMAGE" :model-input "AFTER-IMAGE" :transcript-payload "AFTER-IMAGE"
                             :request-id (niwa-request-id request)))
    (send "QUESTION START")
    (dolist (id '("original" "replacement"))
      (let ((line (seq-find (lambda (item) (and (string-search id item) (string-search "session/prompt" item)))
                            (niwa-claude-code-rollover-test--lines trace))))
        (should (< (string-search "AFTER-IMAGE" line) (string-search "image/png" line)))))
    (should (= 1 (niwa-claude-code-rollover-test--images trace "original")))
    (should (= 1 (niwa-claude-code-rollover-test--images trace "replacement")))
    (should-not (string-search "@file:" (car (niwa-claude-code-rollover-test--prompts trace "replacement")))))

  :doc "the first acknowledgement on Retry records the transformed input"
  (niwa-claude-code-rollover-test--with
      '(("original" (promptAcknowledgement . :false) (promptResponse . ((stopReason . "max_tokens"))))
        ("retried" (responseText . "OK")))
    (send (niwa-claude-code-rollover-test--image root))
    (should-not (niwa-transcript-audit-buffer-spans 'transformed-dispatch))
    (niwa-gptel-retry-failed-turn buffer (niwa-gptel-retry-available-p buffer))
    (niwa-test--await 15 "Retry did not settle" (not (niwa-turn-busy-p buffer)))
    (should (= 1 (niwa-claude-code-rollover-test--images trace "retried")))
    (should (= 1 (length (niwa-transcript-audit-buffer-spans 'transformed-dispatch)))))

  :doc "selected Retry refuses unverified media instead of sending cached bytes"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping)
            '("replacement" (promptResponse . ((stopReason . "max_tokens")))) '("retried"))
    (send (niwa-claude-code-rollover-test--image root))
    (should (= 1 (niwa-claude-code-rollover-test--images trace "replacement")))
    (let (checked)
      (cl-letf (((symbol-function 'niwa-selection-image)
                 (lambda (&rest _) (setq checked t) (user-error "Cannot verify a selected user image"))))
        (niwa-gptel-retry-failed-turn buffer (niwa-gptel-retry-available-p buffer))
        (niwa-test--await 15 "Retry did not settle" (not (niwa-turn-busy-p buffer))))
      (should checked)
      (should-not (niwa-claude-code-rollover-test--prompts trace "retried"))))

  :doc "retained tool arguments are not excerpts"
  (let* ((batches (copy-tree niwa-claude-code-rollover-test--batches t))
         (args (alist-get 'args (aref (aref batches 0) 0))))
    (setf (alist-get 'expression args) (concat (alist-get 'expression args) " ;" (make-string 820 ?x) "TAIL-ARG"))
    (niwa-claude-code-rollover-test--with
        (list (cons "original" `((toolBatches . ,batches) ,@niwa-claude-code-rollover-test--stopping)) '("replacement"))
      (send "QUESTION-Q1 work")
      (should (string-search "TAIL-ARG" (buffer-string)))
      (should (string-search "TAIL-ARG" (car (niwa-claude-code-rollover-test--prompts trace "replacement")))))))

(niwa-deftest niwa-claude-code-release-history/strict (:quiet t)
  (niwa-engine-test--with-claude-session
    (let* ((native (niwa-claude-code-history-open request "original"))
           (refs (list (cons "root" native)))
           (mentions (niwa-session-mentions-shown session))
           (pending (list nil)))
      (setf (niwa-session-external-conversations session) refs)
      (niwa-session-artifacts-save session buffer)
      (let ((head (plist-get (niwa-session-publication session) :head)))
        (unwind-protect
            (progn
              (setf (niwa-session-allocation-in-progress session) pending)
              (should-error (niwa-claude-code-release-history session) :type 'user-error)
              (should-not (cdr pending))
              (setf (niwa-session-allocation-in-progress session) nil
                    (niwa-session-publication-active-p session) t)
              (should-error (niwa-claude-code-release-history session) :type 'user-error)
              (should-not (niwa-session-publication-queue session))
              (should (equal head (plist-get (niwa-session-publication session) :head)))
              (should (eq refs (niwa-session-external-conversations session)))
              (should (eq mentions (niwa-session-mentions-shown session))))
          (setf (niwa-session-allocation-in-progress session) nil
                (niwa-session-publication-active-p session) nil))
        (let ((prepare (symbol-function 'niwa-session-artifacts-prepare-save)) nested)
          (cl-letf (((symbol-function 'niwa-session-artifacts-prepare-save)
                     (lambda (&rest args)
                       (prog1 (apply prepare args)
                         (setq nested (condition-case nil
                                          (niwa-session-artifacts-publish-sidecar-state session buffer)
                                        (user-error 'refused)))
                         (error "Fixture interrupted before publication")))))
            (should-error (niwa-claude-code-release-history session)))
          (should (eq nested 'refused))
          (should (equal head (plist-get (niwa-session-publication session) :head)))
          (should (eq refs (niwa-session-external-conversations session)))
          (should (eq mentions (niwa-session-mentions-shown session))))
        ;; An earlier failed sidecar is not evidence that detachment is pending.
        (cl-letf (((symbol-function 'niwa-session-publication--commit-marker-publication)
                   (lambda (&rest _) (error "Fixture sidecar unavailable"))))
          (should-error (niwa-session-artifacts-publish-sidecar-state session buffer))
          (should (niwa-session-pending-publication session))
          (should-error (niwa-claude-code-release-history session)))
        (niwa-session-publication-retry session)
        (should (eq refs (niwa-session-external-conversations session)))
        (should (eq mentions (niwa-session-mentions-shown session)))))))

(niwa-deftest niwa--dispatch-request/after-native-edit (:quiet t)
  ,test
  (test)

  :doc "a real rotation retires the receipt on attached, detached and recovered roots"
  (dolist (mode '(detached recovered attached))
    (niwa-claude-code-rollover-test--with
        (list (cons "original" niwa-claude-code-rollover-test--stopping)
              '("replacement") (list (if (eq mode 'attached) "replacement" "returned")))
      (send "QUESTION-Q1 work")
      (should (niwa-working-context-record))
      (unless (eq mode 'attached)
        (niwa-model-set-session-provider
         session (list :backend (gptel-make-openai "fixture-api" :key "fixture" :models '(gpt-4o))
                       :model 'gpt-4o) buffer)
        (niwa--dispatch-request nil (lambda () (goto-char (point-max)) (insert "Local turn.\n"))))
      (let (outcome)
        (niwa-compact-run-start :aggressive t :prepared-summary "Retired selection."
                                :callback (lambda (err) (setq outcome (or err 'success))))
        (niwa-test--await 10 "Compaction did not settle" outcome)
        (should (eq outcome 'success)))
      (should-not (niwa-working-context-record))
      (unless (eq mode 'attached)
        (niwa-model-set-session-provider session (niwa-model-resolve-provider "Claude Code:sonnet") buffer))
      (when (eq mode 'recovered) (niwa-claude-code-recover-history))
      (send "QUESTION-Q3")
      (let ((text (car (last (niwa-claude-code-rollover-test--prompts
                              trace (if (eq mode 'attached) "replacement" "returned"))))))
        (should text)
        (should (string-search "QUESTION-Q3" text))
        (unless (eq mode 'attached) (should (string-search "Retired selection." text))))))

  :doc "a gptel edit supersedes the acknowledged native receipt, even on recovery"
  (dolist (lost '(nil t))
    (niwa-claude-code-rollover-test--with
        (list (cons "original" niwa-claude-code-rollover-test--stopping)
              '("replacement") '("returned") '("recovered"))
      (send "QUESTION-Q1 work")
      (niwa-model-set-session-provider
       session (list :backend (gptel-make-openai "fixture-api" :key "fixture" :models '(gpt-4o))
                     :model 'gpt-4o) buffer)
      (niwa--dispatch-request
       nil
       (lambda ()
         (goto-char (point-max))
         (let* ((niwa--current-request (niwa-request--create :session session :turn 2))
                (info (list :niwa-request niwa--current-request :niwa-history-start (point-marker)
                            :data '(:messages [])))
                (receipt (copy-tree (niwa-working-context-record))))
           (should receipt)
           (plist-put receipt :selection nil)
           (setq niwa-working-context--pending
                 (list niwa--current-request (point-marker) receipt '(:type working-context-edit)))
           (niwa-working-context-settle (gptel-make-fsm :state 'DONE :info info) info)
           (should (equal receipt (niwa-working-context-record))))))
      (niwa-model-set-session-provider session (niwa-model-resolve-provider "Claude Code:sonnet") buffer)
      (if lost
          (progn
            (let ((inhibit-read-only t)
                  (last (car (last (niwa-transcript-audit-buffer-spans 'working-context)))))
              (delete-region (plist-get last :start) (plist-get last :end)))
            (should (plist-get (niwa-working-context-record) :selection))
            (send "QUESTION-Q3")
            (should-not (niwa-claude-code-rollover-test--prompts trace "returned"))
            (should (eq 'error (plist-get (niwa-engine-info request) :niwa-acp-outcome))))
        (dolist (id '("returned" "recovered"))
          (when (equal id "recovered") (niwa-claude-code-recover-history))
          (send "QUESTION-Q3")
          (let ((text (car (niwa-claude-code-rollover-test--prompts trace id))))
            (should text)
            (should (string-search "Selected conversation" text))
            (should-not (string-search "SENTINEL-KEPT" text)))))))

  :doc "every forward rotation retires the receipt on attached and recovered sends"
  (dolist (producer '(handoff clear native))
    (dolist (recover '(nil t))
      (ert-info ((format "%s recover=%s" producer recover))
        (niwa-claude-code-rollover-test--with
            (delq nil
                  (list (cons "original" niwa-claude-code-rollover-test--stopping)
                        '("replacement")
                        (when (eq producer 'native)
                          '("replacement"
                            (compactionEvents . [((sessionUpdate . "compaction_update") (compactionId . "c1")
                                                  (status . "completed")
                                                  (summary . [((type . "text") (text . "NATIVE-SUMMARY"))]))])))
                        (list (if recover "returned" "replacement"))))
          (send "QUESTION-Q1 work")
          (should (niwa-working-context-record))
          (if (eq producer 'native)
              (send "Compact.")
            (should (niwa-session-artifacts-start-fresh-segment session buffer :clear (eq producer 'clear)))
            (should-not (niwa-session-artifacts-segment-summary-bounds)))
          (should (= 2 (niwa-session-current-segment session)))
          (should-not (niwa-working-context-record))
          (when recover (niwa-claude-code-recover-history))
          (send "QUESTION-Q3")
          (let ((text (car (last (niwa-claude-code-rollover-test--prompts
                                  trace (if recover "returned" "replacement"))))))
            (should text)
            (should (string-search "QUESTION-Q3" text))
            (should-not (string-search "SENTINEL-KEPT" text)))))))

  :doc "interruption after detachment preserves the new engine's later receipts"
  (dolist (cleanup '(niwa-session-artifacts-save-instructions
                     niwa-session-persistence-flush-diagnostic-logs))
    (niwa-claude-code-rollover-test--with
        (list (cons "original" niwa-claude-code-rollover-test--stopping)
              (cons "replacement" '((responseText . "FRESH-ANSWER"))))
      (send "QUESTION-Q1 work")
      (niwa-model-set-session-provider
       session (list :backend (gptel-make-openai "fixture-api" :key "fixture" :models '(gpt-4o))
                     :model 'gpt-4o) buffer)
      (let ((real (symbol-function cleanup)) interrupted (calls 0))
        (cl-flet ((local-send () (cl-incf calls)))
          (cl-letf (((symbol-function cleanup)
                     (lambda (target)
                       (if (and (eq target session) (not interrupted)
                                (eq 'unstarted (plist-get (niwa-claude-code-rollover-test--root session) :state)))
                           (progn (setq interrupted t) (signal 'quit nil))
                         (funcall real target)))))
            (should (eq 'interrupted (condition-case nil
                                         (niwa--dispatch-request nil #'local-send)
                                       (quit 'interrupted)))))
          (should interrupted)
          (should (zerop calls))
          (let ((saved (niwa-claude-code-rollover-test--saved-root session)))
            (should (eq 'unstarted (plist-get saved :state)))
            (should (equal saved (niwa-claude-code-rollover-test--root session))))
          (niwa--dispatch-request nil #'local-send)
          ;; Subsequent gptel turns must not invalidate their own deliveries.
          (puthash "received.png" t (niwa-session-mentions-shown session))
          (niwa--dispatch-request nil #'local-send)
          (should (= 2 calls))
          (should (gethash "received.png" (niwa-session-mentions-shown session)))))))

  :doc "an uncommitted detachment blocks gptel; switching back includes intervening work"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping)
            (cons "replacement" '((responseText . "FRESH-ANSWER")))
            (cons "returned" '((responseText . "AFTER-SWITCH"))))
    (send "QUESTION-Q1 work")
    (niwa-model-set-session-provider
     session (list :backend (gptel-make-openai "fixture-api" :key "fixture" :models '(gpt-4o))
                   :model 'gpt-4o) buffer)
    (let ((calls 0))
      (cl-flet ((local-send ()
                  (cl-incf calls)
                  (goto-char (point-max))
                  (niwa--insert-user-turn "LOCAL-QUESTION")
                  (insert (propertize "\nLOCAL-ANSWER\n" 'gptel 'response))))
        (cl-letf (((symbol-function 'niwa-session-publication--commit-marker-publication)
                   (lambda (&rest _) (error "Fixture interrupted before detachment"))))
          (should-error (niwa--dispatch-request nil #'local-send)))
        (should (niwa-session-pending-publication session))
        (should (eq 'unstarted (plist-get (niwa-claude-code-rollover-test--root session) :state)))
        (should (equal "replacement" (plist-get (niwa-claude-code-rollover-test--saved-root session) :id)))
        (should-error (niwa--dispatch-request nil #'local-send) :type 'niwa-session-publication-pending)
        (should (zerop calls))
        (niwa-session-publication-retry session)
        (should (eq 'unstarted (plist-get (niwa-claude-code-rollover-test--saved-root session) :state)))
        (niwa--dispatch-request nil #'local-send)
        (should (= 1 calls))))
    (niwa-model-set-session-provider session (niwa-model-resolve-provider "Claude Code:sonnet") buffer)
    (send "QUESTION-Q3")
    (should (equal '("session/new" "returned") (car (last (niwa-claude-code-rollover-test--opens trace)))))
    (let ((text (car (niwa-claude-code-rollover-test--prompts trace "returned"))))
      (dolist (needle '("Selected conversation" "SENTINEL-KEPT" "MODEL-NOTE kept" "FRESH-ANSWER"
                        "LOCAL-QUESTION" "LOCAL-ANSWER" "QUESTION-Q3"))
        (ert-info (needle) (should (= 1 (niwa-claude-code-rollover-test--count needle text)))))
      (should-not (string-search "SENTINEL-DROPPED" text)))
    (should (equal '("kept" "dropped") (niwa-claude-code-rollover-test--lines effects)))))

(niwa-deftest niwa-claude-code-send/native-restart (:quiet t)
  ,test
  (test)

  :doc "a confirmed stop continues the same admission in a fresh conversation"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" '((responseText . "ANSWER-Q0") (responseMessageId . "msg-q0")
                               (terminalReasons . t)))
            (cons "original" niwa-claude-code-rollover-test--stopping)
            (cons "replacement" '((responseText . "FRESH-ANSWER") (responseMessageId . "msg-fresh")
                                  (terminalReasons . t)))
            (cons "replacement" '((responseText . "ANSWER-Q2") (responseMessageId . "msg-q2")
                                  (terminalReasons . t))))
    (setq-local gptel-system-prompt (niwa-system-build-prompt 'standard :retained t :refresh-buffer buffer))
    (write-region "EDIT-GUIDANCE-1492" nil (file-name-concat root "AGENTS.md") nil 'silent)
    (send "QUESTION-Q0 first")
    (niwa-session-record-interaction session effects 'read 1 1 20)
    (setq hooks 0)
    (send "QUESTION-Q1 work")
    (should (eq 'success (plist-get (niwa-engine-info request) :niwa-acp-outcome)))
    (should (eq 'compacted (niwa-file-interaction-read-offset
                            (gethash effects (niwa-session-touched-files session)))))
    (should (= 2 (niwa-session-turn-count session)))
    (should (= 1 hooks))
    ;; The stop ended Claude's work: nothing after the selection ran, and
    ;; the fresh conversation repeated nothing.
    (should (equal '("kept" "dropped") (niwa-claude-code-rollover-test--lines effects)))
    (should (equal '(("session/new" "original") ("session/resume" "original")
                     ("session/new" "replacement"))
                   (niwa-claude-code-rollover-test--opens trace)))
    (let ((old (niwa-claude-code-rollover-test--prompts trace "original"))
          (fresh (niwa-claude-code-rollover-test--prompts trace "replacement"))
          (text (buffer-substring-no-properties (point-min) (point-max))))
      ;; Every launch carries the editor contract, never a root reminder.
      (should (= 3 (length systems)))
      (dolist (system systems)
        (should (string-search "(niwa-context-buffer)" system)))
      (dolist (prompt (append old fresh))
        (should-not (string-search "Your working context is yours to manage" prompt)))
      (should (= 2 (length old)))
      (should (= 1 (length fresh)))
      (setq fresh (car fresh))
      (should (< (string-search "EDIT-GUIDANCE-1492" fresh) (string-search "Selected conversation" fresh)))
      (dolist (needle '("EDIT-GUIDANCE-1492" "QUESTION-Q0" "ANSWER-Q0" "QUESTION-Q1" "Selected conversation"
                        "Continue from the selected conversation"))
        (ert-info ((format "once: %s" needle))
          (should (= 1 (niwa-claude-code-rollover-test--count needle fresh)))))
      (should-not (string-search "Excerpt continuation" fresh))
      (should (string-search "\"role\":\"tool-result\"" fresh))
      (should (string-search "SENTINEL-KEPT" fresh))
      (should (string-search "MODEL-NOTE kept" fresh))
      (should-not (string-search "SENTINEL-DROPPED" fresh))
      ;; Earlier history, then the request, then this turn's work.
      (should (< (string-search "ANSWER-Q0" fresh) (string-search "\"role\":\"user\"" fresh (string-search "ANSWER-Q0" fresh))
                 (string-search "QUESTION-Q1" fresh) (string-search "SENTINEL-KEPT" fresh)
                 (string-search "Continue from the selected conversation" fresh)))
      ;; The transcript keeps the dropped evidence; the fresh reply follows the record.
      (should (string-search "SENTINEL-DROPPED" text))
      (let ((selection (niwa-claude-code-rollover-test--selection-start))
            (answer (save-excursion (goto-char (point-min)) (search-forward "FRESH-ANSWER")))
            (record (niwa-claude-code-rollover-test--root session)))
        (should selection)
        (should (< selection answer))
        (should (equal "replacement" (plist-get record :id)))
        (should (eq 'ready (plist-get record :state)))
        ;; The re-anchored output marker became the fresh input boundary.
        (let ((boundary (+ (niwa-session-artifacts-content-start buffer)
                           (cdr (plist-get record :input-boundary)))))
          (should (< selection boundary answer)))
        ;; Earlier turns stay pinned to their own conversation.
        (should (equal '("original" "replacement")
                       (mapcar (lambda (entry) (plist-get entry :id))
                               (plist-get record :boundaries))))))
    (send "QUESTION-Q2 follow up")
    (should (equal '("session/resume" "replacement")
                   (car (last (niwa-claude-code-rollover-test--opens trace)))))
    (let ((follow (car (last (niwa-claude-code-rollover-test--prompts trace "replacement")))))
      (should (= 1 (niwa-claude-code-rollover-test--count "QUESTION-Q2" follow)))
      (should-not (string-search "QUESTION-Q1" follow)))
    (should (equal '("kept" "dropped") (niwa-claude-code-rollover-test--lines effects))))

  :doc "committed detachment and identity survive cleanup errors, cold resume and recovery"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping)
            (cons "replacement" '((responseText . "FRESH-ANSWER") (responseMessageId . "msg-fresh")))
            (cons "replacement" '((responseText . "RESUMED-ANSWER") (responseMessageId . "msg-resumed")))
            (cons "recovered" '((responseText . "AFTER-RECOVERY"))))
    (let ((publish (symbol-function 'niwa-session-publication--publish-critical-batches))
          (path (niwa-session-save-path session)) committed restored)
      (cl-letf (((symbol-function 'niwa-session-publication--publish-critical-batches)
                 (lambda (target &rest args)
                   (prog1 (apply publish target args)
                     (let ((record (niwa-claude-code-rollover-test--root target)))
                       (when (and (eq target session) (niwa-claude-code-rollover-test--selection-start)
                                  (or (eq 'unstarted (plist-get record :state))
                                      (and (eq 'in-flight (plist-get record :state))
                                           (equal "replacement" (plist-get record :id)))))
                         (push (plist-get record :state) committed)
                         (error "Fixture cleanup after commit")))))))
        (let ((file (file-name-concat root "input.png"))
              (coding-system-for-write 'no-conversion))
          (write-region (base64-decode-string "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aS1sAAAAASUVORK5CYII=") nil file nil 'silent)
          (send (format "QUESTION-Q1 work @file:{%s}" file))
          (delete-file file)))
      (should-not (string-search "iVBORw0KGgoAAAANSUhEUgAAAAE" (buffer-string)))
      (should (equal '(in-flight unstarted) committed))
      (should (eq 'success (plist-get (niwa-engine-info request) :niwa-acp-outcome)))
      (test-niwa-session-persistence--release-and-kill buffer session)
      (unwind-protect
          (with-current-buffer (setq restored (niwa-session-persistence-restore path nil nil workspace))
            (setq-local niwa-compaction t gptel-tools nil gptel-system-prompt "Rollover fixture")
            (let ((record (niwa-claude-code-rollover-test--root niwa--session)))
              (should (equal "replacement" (plist-get record :id)))
              (should (eq 'ready (plist-get record :state))))
            (should (string-search "SENTINEL-DROPPED" (buffer-string)))
            (should (niwa-claude-code-rollover-test--selection-start))
            (goto-char (point-max))
            (niwa--insert-user-turn "RESUME-QUESTION")
            (niwa--send-request "RESUME-QUESTION")
            (niwa-test--await 15 "Resumed send did not settle" (not (niwa-turn-busy-p restored)))
            (should (equal '("session/resume" "replacement")
                           (car (last (niwa-claude-code-rollover-test--opens trace)))))
            (let ((prompts (niwa-claude-code-rollover-test--prompts trace "replacement")))
              (should (= 2 (length prompts)))
              (should (string-search "RESUME-QUESTION" (cadr prompts)))
              (should-not (string-search "QUESTION-Q1" (cadr prompts))))
            (niwa-claude-code-recover-history)
            (goto-char (point-max))
            (niwa--insert-user-turn "QUESTION-Q2 follow up")
            (niwa--send-request "QUESTION-Q2 follow up")
            (niwa-test--await 15 "Recovered send did not settle" (not (niwa-turn-busy-p restored)))
            (let ((text (car (niwa-claude-code-rollover-test--prompts trace "recovered"))))
              (dolist (needle '("SENTINEL-KEPT" "MODEL-NOTE kept" "FRESH-ANSWER" "RESUMED-ANSWER" "QUESTION-Q2"))
                (should (= 1 (niwa-claude-code-rollover-test--count needle text))))
              (should-not (string-search "SENTINEL-DROPPED" text)))
            (let* ((frame (cl-find-if (lambda (line) (and (string-search "recovered" line)
                                                           (string-search "session/prompt" line)))
                                      (niwa-claude-code-rollover-test--lines trace)))
                   (parts (alist-get 'prompt (alist-get 'params (json-parse-string frame :object-type 'alist)))))
              (should (= 1 (cl-count "image" parts :key (lambda (item) (alist-get 'type item)) :test #'equal)))
              (should (string-search "iVBORw0KGgoAAAANSUhEUgAAAAE" frame)))
            (should (equal '("kept" "dropped") (niwa-claude-code-rollover-test--lines effects))))
        (when (buffer-live-p restored)
          (test-niwa-session-persistence--release-and-kill restored (buffer-local-value 'niwa--session restored))))))

  :doc "a quit after either commit preserves the selection without dispatching"
  (dolist (phase '(unstarted in-flight))
    (niwa-claude-code-rollover-test--with
        (list (cons "original" niwa-claude-code-rollover-test--stopping)
              (cons "replacement" '((responseText . "MUST-NOT-RUN"))))
      (let ((publish (symbol-function 'niwa-session-publication--publish-critical-batches)) landed)
        (cl-letf (((symbol-function 'niwa-session-publication--publish-critical-batches)
                   (lambda (target &rest args)
                     (prog1 (apply publish target args)
                       (when (and (eq target session) (not landed)
                                  (eq phase (plist-get (niwa-claude-code-rollover-test--root target) :state))
                                  (niwa-claude-code-rollover-test--selection-start))
                         (setq landed t)
                         (signal 'quit nil))))))
          (send "QUESTION-Q1 work"))
        (should landed))
      (should (eq 'aborted (plist-get (niwa-engine-info request) :niwa-acp-outcome)))
      (should (= 1 hooks))
      (should (equal (if (eq phase 'unstarted) '(("session/new" "original"))
                       '(("session/new" "original") ("session/new" "replacement")))
                     (niwa-claude-code-rollover-test--opens trace)))
      (should-not (niwa-claude-code-rollover-test--prompts trace "replacement"))
      (should (niwa-claude-code-rollover-test--selection-start))
      (should (eq 'unstarted (plist-get (niwa-claude-code-rollover-test--root session) :state)))
      (niwa-session-publication-barrier session)
      (should (equal (niwa-claude-code-rollover-test--saved-root session)
                     (niwa-claude-code-rollover-test--root session)))))

  :doc "a landed selection can be adopted after interruption without sending a prompt"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping))
    (let ((adopt (symbol-function 'niwa-session-publication--adopt)) landed recovered)
      (cl-letf (((symbol-function 'niwa-session-publication--adopt)
                 (lambda (target captured &rest args)
                   (when (and (eq target session) (not landed)
                              (niwa-claude-code-rollover-test--selection-start))
                     (setq landed (plist-get captured :head))
                     (signal 'quit nil))
                   (prog1 (apply adopt target captured args)
                     (when (equal landed (plist-get captured :head)) (setq recovered t))))))
        (send "QUESTION-Q1 work")
        (when (niwa-session-pending-publication session) (niwa-session-publication-retry session)))
      (should landed)
      (should recovered))
    (should (eq 'aborted (plist-get (niwa-engine-info request) :niwa-acp-outcome)))
    (should (= hooks 1))
    (should (equal '(("session/new" "original")) (niwa-claude-code-rollover-test--opens trace)))
    (should (eq 'unstarted (plist-get (niwa-claude-code-rollover-test--saved-root session) :state)))
    (should (equal '("kept" "dropped") (niwa-claude-code-rollover-test--lines effects))))

  :doc "a retained batch can recover detachment but never dispatches the replacement"
  (dolist (failure '(error quit))
    (niwa-claude-code-rollover-test--with
        (list (cons "original" niwa-claude-code-rollover-test--stopping)
              (cons "forbidden" '((responseText . "MUST-NOT-RUN"))))
      (let ((commit (symbol-function 'niwa-session-publication--commit-marker-publication))
            failed recovered)
        (cl-letf (((symbol-function 'niwa-session-publication--commit-marker-publication)
                   (lambda (target batches marker)
                     (when (and (eq target session) (not failed)
                                (eq 'unstarted (plist-get (niwa-claude-code-rollover-test--root session) :state))
                                (niwa-claude-code-rollover-test--selection-start))
                       (setq failed marker)
                       (signal failure '("Fixture interruption before commit")))
                     (prog1 (funcall commit target batches marker)
                       (when (and failed (equal failed marker)) (setq recovered t))))))
          (send "QUESTION-Q1 work")
          (when (niwa-session-pending-publication session)
            (niwa-session-publication-retry session)))
        (should failed)
        (should recovered))
      (should (eq (if (eq failure 'quit) 'aborted 'error) (plist-get (niwa-engine-info request) :niwa-acp-outcome)))
      (should (equal '(("session/new" "original")) (niwa-claude-code-rollover-test--opens trace)))
      (should (niwa-claude-code-rollover-test--selection-start))
      (should (eq 'unstarted (plist-get (niwa-claude-code-rollover-test--root session) :state)))
      (should-not (niwa-gptel-retry-available-p buffer))
      (should (equal '("kept" "dropped") (niwa-claude-code-rollover-test--lines effects)))))

  :doc "an unconfirmed stop never prompts again and leaves native history"
  (dolist (case '(no-ack unknown-terminal reply-after-stop))
    (ert-info ((format "case=%S" case))
      (niwa-claude-code-rollover-test--with
          (list (cons "original"
                      (pcase case
                        ('no-ack `((hookAcknowledgement . :false)
                                   ,@niwa-claude-code-rollover-test--stopping))
                        ('unknown-terminal `((toolBatches . ,niwa-claude-code-rollover-test--batches)
                                             (suppressResponseOnStop . t)))
                        ('reply-after-stop `((toolBatches . ,niwa-claude-code-rollover-test--batches)
                                             (terminalReasons . t)))))
                (cons "original" '((responseText . "ANSWER-Q2") (terminalReasons . t))))
        (send "QUESTION-Q1 work")
        (should (= 1 hooks))
        (if (eq case 'unknown-terminal)
            (should (eq 'success (niwa-session-last-outcome session)))
          (should (eq 'error (niwa-session-last-outcome session)))
          (should (string-search "Turn incomplete" (plist-get (niwa-engine-info request) :error))))
        (should (equal '(("session/new" "original")) (niwa-claude-code-rollover-test--opens trace)))
        (should (= 1 (length (niwa-claude-code-rollover-test--prompts trace "original"))))
        (should (equal '("kept" "dropped") (niwa-claude-code-rollover-test--lines effects)))
        (should-not (niwa-claude-code-rollover-test--selection-start))
        (should-not (plist-get (niwa-engine-info request) :niwa-native-edit))
        (should (equal "original" (plist-get (niwa-claude-code-rollover-test--root session) :id)))
        ;; The next user turn continues natively and learns the edit was dropped.
        (send "QUESTION-Q2 next")
        (should (equal '("session/resume" "original")
                       (car (last (niwa-claude-code-rollover-test--opens trace)))))
        (let ((next (car (last (niwa-claude-code-rollover-test--prompts trace "original")))))
          (should (= 1 (niwa-claude-code-rollover-test--count "edit did not apply" next)))
          (should (= 1 (niwa-claude-code-rollover-test--count "QUESTION-Q2" next)))
          (should-not (string-search "QUESTION-Q1" next))))))

  :doc "cancellation at the restart sends no fresh prompt; the selection waits"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping)
            (cons "recovered" '((responseText . "ANSWER-Q2") (terminalReasons . t))))
    (let ((prepare (symbol-function 'niwa-claude-code-prepare-restart)))
      (cl-letf (((symbol-function 'niwa-claude-code-prepare-restart)
                 (lambda (owner)
                   (prog1 (funcall prepare owner)
                     (niwa-request-cancel owner)))))
        (send "QUESTION-Q1 work")))
    (should-not (niwa-turn-busy-p buffer))
    (should (equal '(("session/new" "original")) (niwa-claude-code-rollover-test--opens trace)))
    (should (= 1 (length (niwa-claude-code-rollover-test--prompts trace "original"))))
    (should (niwa-claude-code-rollover-test--selection-start))
    (let ((record (niwa-claude-code-rollover-test--root session)))
      (should (eq 'unstarted (plist-get record :state)))
      (should-not (plist-get record :id)))
    (send "QUESTION-Q2 after abort")
    (let ((fresh (car (niwa-claude-code-rollover-test--prompts trace "recovered"))))
      (should (string-search "SENTINEL-KEPT" fresh))
      (should-not (string-search "SENTINEL-DROPPED" fresh))
      (should (= 1 (niwa-claude-code-rollover-test--count "QUESTION-Q2" fresh))))
    (should (equal '("kept" "dropped") (niwa-claude-code-rollover-test--lines effects))))

  :doc "cancellation while draining prior writes must not install a new native ID"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping)
            (cons "replacement" '((responseText . "MUST-NOT-RUN"))))
    (let ((barrier (symbol-function 'niwa-claude-code-history-barrier)) cancelled)
      (cl-letf (((symbol-function 'niwa-claude-code-history-barrier)
                 (lambda (target)
                   (prog1 (funcall barrier target)
                     (when (and (not cancelled) (niwa-claude-code-rollover-test--selection-start)
                                (eq 'unstarted (plist-get (niwa-claude-code-rollover-test--root target) :state)))
                       (setq cancelled t)
                       (niwa-request-cancel niwa--current-request))))))
        (send "QUESTION-Q1 work"))
      (should cancelled))
    (should (eq 'aborted (plist-get (niwa-engine-info request) :niwa-acp-outcome)))
    (should-not (niwa-claude-code-rollover-test--prompts trace "replacement"))
    (should (eq 'unstarted (plist-get (niwa-claude-code-rollover-test--root session) :state)))
    (niwa-session-publication-barrier session)
    (should (equal (niwa-claude-code-rollover-test--saved-root session)
                   (niwa-claude-code-rollover-test--root session))))

  :doc "cancellation inside the replacement prompt thunk never marks it dispatched"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping)
            (cons "replacement" '((responseText . "MUST-NOT-RUN"))))
    (let ((prompt (symbol-function 'niwa-claude-code-context-prompt)) cancelled)
      (cl-letf (((symbol-function 'niwa-claude-code-context-prompt)
                 (lambda (owner content &optional history)
                   (prog1 (funcall prompt owner content history)
                     (when (niwa-claude-code-rollover-test--selection-start)
                       (setq cancelled t)
                       (niwa-request-cancel owner))))))
        (send "QUESTION-Q1 work"))
      (should cancelled))
    (should (eq 'aborted (plist-get (niwa-engine-info request) :niwa-acp-outcome)))
    (should-not (niwa-claude-code-rollover-test--prompts trace "replacement"))
    (should-not (plist-get (niwa-engine-info request) :niwa-acp-prompted))
    (should (eq 'unstarted (plist-get (niwa-claude-code-rollover-test--root session) :state))))

  :doc "a publication failure keeps native history and withdraws the record"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping))
    (let ((release (symbol-function 'niwa-claude-code-release-history)))
      (cl-letf (((symbol-function 'niwa-claude-code-release-history)
                 (lambda (&rest args)
                   (cl-letf (((symbol-function 'niwa-session-artifacts-save)
                              (lambda (&rest _) (error "Fixture publication failed"))))
                     (apply release args)))))
        (send "QUESTION-Q1 work")))
    (should (eq 'error (plist-get (niwa-engine-info request) :niwa-acp-outcome)))
    (should (= 1 hooks))
    (should (equal '(("session/new" "original")) (niwa-claude-code-rollover-test--opens trace)))
    (should (= 1 (length (niwa-claude-code-rollover-test--prompts trace "original"))))
    (should-not (niwa-claude-code-rollover-test--selection-start))
    (should (equal "original" (plist-get (niwa-claude-code-rollover-test--root session) :id)))
    (should (equal '("kept" "dropped") (niwa-claude-code-rollover-test--lines effects))))

  :doc "Retry of the replacement uses its selected input, not the pre-edit prompt"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping)
            (cons "replacement" '((responseText . "PARTIAL-REPLACEMENT")
                                  (promptResponse . ((stopReason . "max_tokens")))))
            (cons "retried" '((responseText . "AFTER-RETRY"))))
    (send "QUESTION-Q1 work")
    (let ((id (niwa-gptel-retry-available-p buffer)))
      (should id)
      (niwa-gptel-retry-failed-turn buffer id))
    (niwa-test--await 15 "Native Retry did not settle" (not (niwa-turn-busy-p buffer)))
    (let ((text (car (niwa-claude-code-rollover-test--prompts trace "retried"))))
      (should (string-search "MODEL-NOTE kept" text))
      (should (string-search "SENTINEL-KEPT" text))
      (should-not (string-search "SENTINEL-DROPPED" text))
      (should (= 1 (niwa-claude-code-rollover-test--count "QUESTION-Q1" text))))
    (should (string-search "Continuing to the next batch" (buffer-string)))
    (should-not (string-search "PARTIAL-REPLACEMENT" (buffer-string)))
    (should (equal '("kept" "dropped") (niwa-claude-code-rollover-test--lines effects))))

  :doc "a retained Retry fork survives interrupted publication without retaining admission"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping)
            (cons "replacement" '((responseText . "FRESH-ANSWER") (responseMessageId . "msg-fresh")))
            (cons "replacement" '((responseText . "PARTIAL") (promptResponse . ((stopReason . "max_tokens")))))
            (cons "fork" nil))
    (setenv "NIWA_ACP_TEST_HISTORY" root)
    (dolist (name '("original.json" "replacement.json"))
      (write-region "[]" nil (file-name-concat root name) nil 'silent))
    (send "QUESTION-Q1 work")
    (send "QUESTION-Q2 follow up")
    (let ((id (niwa-gptel-retry-available-p buffer))
          (commit (symbol-function 'niwa-session-publication--commit-marker-publication)) failed)
      (should id)
      (cl-letf (((symbol-function 'niwa-session-publication--commit-marker-publication)
                 (lambda (target &rest args)
                   (when (and (eq target session) (not failed)
                              (equal "fixture-fork" (plist-get (niwa-claude-code-rollover-test--root session) :id)))
                     (setq failed t)
                     (error "Fixture interrupted Retry publication"))
                   (apply commit target args))))
        (niwa-gptel-retry-failed-turn buffer id)
        (niwa-test--await 15 "Native Retry held admission" (not (niwa-turn-busy-p buffer))))
      (should failed))
    (when (niwa-session-pending-publication session) (niwa-session-publication-retry session))
    (should-not niwa--current-request)
    (should-not (niwa-gptel-retry-available-p buffer))
    (should (file-exists-p (file-name-concat root "fixture-fork.json")))
    (should-not (niwa-claude-code-rollover-test--prompts trace "fixture-fork"))
    (let ((saved (niwa-claude-code-rollover-test--saved-root session)))
      (should (equal "fixture-fork" (plist-get saved :id)))
      (should (equal saved (niwa-claude-code-rollover-test--root session))))
    (should (equal '("kept" "dropped") (niwa-claude-code-rollover-test--lines effects))))

  :doc "a deferred save is not proof of detachment"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping)
            (cons "forbidden" '((responseText . "MUST-NOT-RUN"))))
    (let ((release (symbol-function 'niwa-claude-code-release-history)))
      (cl-letf (((symbol-function 'niwa-claude-code-release-history)
                 (lambda (&rest args)
                   (cl-letf (((symbol-function 'niwa-session-artifacts-save) #'ignore))
                     (apply release args)))))
        (send "QUESTION-Q1 work")))
    (should (equal '(("session/new" "original")) (niwa-claude-code-rollover-test--opens trace)))
    (should-not (niwa-claude-code-rollover-test--selection-start))
    (should (equal "original" (plist-get (niwa-claude-code-rollover-test--root session) :id))))

  :doc "a replacement without a published identity never receives the prompt"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping)
            (cons "replacement" '((responseText . "MUST-NOT-RUN"))))
    (let ((save (symbol-function 'niwa-session-artifacts-save)))
      (cl-letf (((symbol-function 'niwa-session-artifacts-save)
                 (lambda (&rest args)
                   (unless (equal "replacement" (plist-get (niwa-claude-code-rollover-test--root session) :id))
                     (apply save args)))))
        (send "QUESTION-Q1 work")))
    (should (equal '(("session/new" "original") ("session/new" "replacement"))
                   (niwa-claude-code-rollover-test--opens trace)))
    (should-not (niwa-claude-code-rollover-test--prompts trace "replacement"))
    (should (eq 'error (plist-get (niwa-engine-info request) :niwa-acp-outcome)))
    (should (eq 'unstarted (plist-get (niwa-claude-code-rollover-test--root session) :state)))
    (should (niwa-claude-code-rollover-test--selection-start)))

  :doc "two replacements keep the original image, question and selected work once"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping)
            (cons "middle" `((toolBatches . ,(vector
                                              (vector (niwa-claude-code-rollover-test--effect "call-c" "third"))
                                              (vector '((name . "eval") (id . "call-second")
                                                        (args . ((expression . "(with-current-buffer (niwa-context-buffer) (goto-char (point-max)) (insert \"SECOND-\" \"NOTE\"))")))))))
                             (suppressResponseOnStop . t) (terminalReasons . t)))
            (cons "last" '((responseText . "FINAL-ANSWER"))))
    (let ((file (file-name-concat root "input.png"))
          (data "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aS1sAAAAASUVORK5CYII="))
      (let ((coding-system-for-write 'no-conversion))
        (write-region (base64-decode-string data) nil file nil 'silent))
      (send (format "QUESTION-Q1 describe @file:{%s}" file))
      (should (equal '(("session/new" "original") ("session/new" "middle") ("session/new" "last"))
                     (niwa-claude-code-rollover-test--opens trace)))
      (dolist (line (niwa-claude-code-rollover-test--lines trace))
        (let ((frame (json-parse-string line :object-type 'alist)))
          (when (equal "session/prompt" (alist-get 'method frame))
            (let ((parts (alist-get 'prompt (alist-get 'params frame))))
              (should (equal (list data) (cl-loop for part across parts
                                                  when (equal "image" (alist-get 'type part))
                                                  collect (alist-get 'data part))))))))
      (let ((fresh (car (niwa-claude-code-rollover-test--prompts trace "last"))))
        (dolist (needle '("QUESTION-Q1" "MODEL-NOTE kept" "SECOND-NOTE" "SENTINEL-THIRD"
                          "SENTINEL-KEPT" "Continue from the selected conversation"))
          (ert-info ((format "once: %s" needle))
            (should (= 1 (niwa-claude-code-rollover-test--count needle fresh)))))
        (should-not (string-search "SENTINEL-DROPPED" fresh)))
      (should (equal '("kept" "dropped" "third") (niwa-claude-code-rollover-test--lines effects)))
      (should (= 1 hooks))
      (should (eq 'success (niwa-session-last-outcome session)))))

  :doc "a replacement can compact natively and the next turn can edit again"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" niwa-claude-code-rollover-test--stopping)
            (cons "middle" `((compactionBeforeBatch . 0)
                             (compactionEvents
                              . [((sessionUpdate . "compaction_update") (compactionId . "c1")
                                  (status . "completed")
                                  (summary . [((type . "text") (text . "NATIVE-SUMMARY"))]))])
                             (toolBatches . ,(vector (vector (niwa-claude-code-rollover-test--effect
                                                              "call-c" "after"))))
                             (responseText . "AFTER-COMPACT")))
            (cons "middle" `((toolBatches . ,(vector
                                              (vector '((name . "eval") (id . "call-second")
                                                        (args . ((expression . "(with-current-buffer (niwa-context-buffer) (goto-char (point-max)) (insert \"SECOND-\" \"NOTE\"))")))))))
                             (suppressResponseOnStop . t) (terminalReasons . t)))
            (cons "last" '((responseText . "FINAL-ANSWER"))))
    (send "QUESTION-Q1 work")
    (should (eq 'ready (plist-get (niwa-claude-code-rollover-test--root session) :state)))
    (should (eq 'success (niwa-session-last-outcome session)))
    (should (= 2 (niwa-session-current-segment session)))
    (should (string-search "MODEL-NOTE kept" (car (niwa-claude-code-rollover-test--prompts trace "middle"))))
    (send "QUESTION-Q2 follow up")
    (should (equal '(("session/new" "original") ("session/new" "middle")
                     ("session/resume" "middle") ("session/new" "last"))
                   (niwa-claude-code-rollover-test--opens trace)))
    (let ((fresh (car (niwa-claude-code-rollover-test--prompts trace "last"))))
      (dolist (needle '("NATIVE-SUMMARY" "SENTINEL-AFTER" "AFTER-COMPACT" "QUESTION-Q2" "SECOND-NOTE"))
        (ert-info ((format "once: %s" needle))
          (should (= 1 (niwa-claude-code-rollover-test--count needle fresh)))))
      (dolist (archived '("SENTINEL-KEPT" "SENTINEL-DROPPED" "QUESTION-Q1" "MODEL-NOTE kept"))
        (should-not (string-search archived fresh))))
    (should (equal '("kept" "dropped" "after") (niwa-claude-code-rollover-test--lines effects)))
    (should (= 2 hooks))
    (should (eq 'success (niwa-session-last-outcome session))))

  :doc "after native compaction the turn cannot edit and answers natively"
  (niwa-claude-code-rollover-test--with
      (list (cons "original" `((compactionBeforeBatch . 0)
                               (compactionEvents
                                . [((sessionUpdate . "compaction_update") (compactionId . "c1")
                                    (status . "completed")
                                    (summary . [((type . "text") (text . "NATIVE-SUMMARY"))]))])
                               ,@niwa-claude-code-rollover-test--stopping)))
    (send "QUESTION-Q1 work")
    (should (= 2 (niwa-session-current-segment session)))
    (should (plist-get (niwa-engine-info request) :niwa-native-no-edit))
    (should (eq 'success (plist-get (niwa-engine-info request) :niwa-acp-outcome)))
    (should (equal '("kept" "dropped" "late") (niwa-claude-code-rollover-test--lines effects)))
    (should (eq 'ready (plist-get (niwa-claude-code-rollover-test--root session) :state)))
    (should (equal '(("session/new" "original")) (niwa-claude-code-rollover-test--opens trace)))
    (should (= 1 (length (niwa-claude-code-rollover-test--prompts trace "original"))))
    (should-not (niwa-claude-code-rollover-test--selection-start))
    (should (equal "original" (plist-get (niwa-claude-code-rollover-test--root session) :id)))))

(defconst niwa-claude-code-rollover-test--child-stop
  `((toolBatches . [[((name . "eval") (id . "first")
                      (args . ((expression . "(concat \"SENTINEL-\" \"DROPPED\")"))))]
                    [((name . "eval") (id . "select")
                      (args . ((expression . ,niwa-claude-code-rollover-test--select))))]])
    (suppressResponseOnStop . t) (terminalReasons . t))
  "A child selects a note instead of its first tool result.")

(defun niwa-claude-code-rollover-test--child (session &optional restricted)
  "Start an agent in SESSION and return its record.  RESTRICTED omits Eval."
  (let (record)
    (niwa-agent-control-spawn
     session "edit" "CHILD-TASK"
     (lambda (value) (setq record (plist-get value :record)))
     :context "all"
     :agent (niwa-agent--create :name "edit" :description "Edit"
                                :tools (unless restricted '((:tool ("niwa" "eval"))))
                                :system-prompt "Edit"))
    (niwa-test--await 5 "Child did not start" record)
    record))

(niwa-deftest niwa-agent-control-spawn/claude-context-restart (:quiet t)
  (niwa-claude-code-rollover-test--with
      (list '("parent" (toolBatches . [[((name . "eval") (id . "parent-call")
                                        (args . ((expression . "(concat \"PARENT-\" \"EVIDENCE\")"))))]]))
            (cons "child-old" niwa-claude-code-rollover-test--child-stop)
            (cons "child-new" '((responseText . "CHILD-DONE"))))
    (send (concat (niwa-claude-code-rollover-test--image root) "\nParent task\n* Agent Task: example\n:PROPERTIES:\n:NIWA_AGENT_PATH: /root/edit\n:END:\n"))
    (let ((restart (symbol-function 'niwa-claude-code--native-restart))
          (parent (niwa-claude-code-rollover-test--root session))
          (parent-meter (copy-tree niwa-claude-code-usage--meter))
          (path "/root/edit") record invocation mailed reading)
      (unwind-protect
          (cl-letf (((default-value 'niwa-compaction) t)
                    ((symbol-function 'niwa-claude-code--native-restart)
                     (lambda (&rest args)
                       (when (plist-get (niwa-engine-info invocation) :niwa-native-restart)
                         (niwa-claude-code-usage--meter-request
                          invocation "child-sample" '((input_tokens . 100) (cache_creation_input_tokens . 2)
                                                      (cache_read_input_tokens . 5)) t)
                         (setq reading (cdr (niwa-claude-code-usage-meter-reading invocation)))
                         (with-current-buffer buffer
                           (niwa-agent-control-send-message session path "PENDING-MAIL"))
                         (setq mailed t))
                       (apply restart args))))
            (setq record (niwa-claude-code-rollover-test--child session)
                  invocation (niwa-agent-record-invocation record))
            (niwa-test--await 15 "Child did not settle"
              (niwa-agent-invocation-runtime-settled-p invocation))
            (with-current-buffer (niwa-agent-record-conversation-buffer record)
              (should mailed)
              (should (= 107 (plist-get reading :context)))
              (should-not (plist-get niwa-claude-code-usage--meter :context))
              (should (equal '("first" "select")
                             (mapcar (lambda (group) (plist-get (car group) :id))
                                     (niwa-selection-groups (niwa-working-context--begin) (point-max)))))
              (should (niwa-claude-code-rollover-test--selection-start))
              (should (string-search "SENTINEL-DROPPED" (buffer-string))))
            (should-not (niwa-claude-code-rollover-test--selection-start))
            (should (eq parent (niwa-claude-code-rollover-test--root session)))
            (should (equal parent-meter niwa-claude-code-usage--meter))
            (should (= 3 (niwa-agent-invocation-turn-count invocation)))
            (should (equal (niwa-claude-code-rollover-test--opens trace)
                           '(("session/new" "parent") ("session/new" "child-old") ("session/new" "child-new"))))
            (should (= 3 (length systems)))
            (dolist (system (seq-take systems 2))
              (should (string-search "(niwa-context-buffer)" system))
              (should (string-search "fresh Claude conversation" system))
              (should (string-search "Native auto-compaction can still occur" system)))
            (dolist (id '("child-old" "child-new"))
              (let ((prompt (car (niwa-claude-code-rollover-test--prompts trace id))))
                (should-not (string-search "Your working context is yours to manage" prompt))))
            (let ((prompt (car (niwa-claude-code-rollover-test--prompts trace "child-new"))))
              (dolist (text '("PARENT-EVIDENCE" "CHILD-TASK" "MODEL-NOTE" "PENDING-MAIL"))
                (should (= 1 (niwa-claude-code-rollover-test--count text prompt))))
              (should-not (string-search "SENTINEL-DROPPED" prompt)))
            (should-not (niwa-agent-record-mailbox record))
            (should (= 1 (niwa-claude-code-rollover-test--images trace "parent")))
            (should (= (niwa-claude-code-rollover-test--images trace "child-old")
                       (niwa-claude-code-rollover-test--images trace "child-new")))
            (should (eq 'completed (niwa-agent-record-settled-outcome record)))
            (should (string-suffix-p "CHILD-DONE" (niwa-agent-record-settled-result record)))
            (should (= 1 (cl-count-if (lambda (message)
                                        (string-search "CHILD-DONE" (plist-get message :payload)))
                                      (niwa-session-messages session)))))
        (niwa-agent-control-teardown-session session)))))

(niwa-deftest niwa-agent-control-spawn/claude-context-unconfirmed (:quiet t)
  (dolist (receipt '(:false "malformed"))
    (ert-info ((format "receipt=%S" receipt))
      (niwa-claude-code-rollover-test--with
          (list (cons "child-old" `((hookAcknowledgement . ,receipt)
                                    ,@niwa-claude-code-rollover-test--child-stop))
                '("child-new" (responseText . "WRONG")))
        (niwa-request-end)
        (cl-letf (((default-value 'niwa-compaction) t))
          (unwind-protect
              (let* ((record (niwa-claude-code-rollover-test--child session))
                     (invocation (niwa-agent-record-invocation record)))
                (niwa-test--await 15 "Child did not settle"
                  (niwa-agent-invocation-runtime-settled-p invocation))
                (should (equal '(("session/new" "child-old")) (niwa-claude-code-rollover-test--opens trace)))
                (should (= 1 (length (niwa-claude-code-rollover-test--prompts trace "child-old"))))
                (should (eq 'errored (niwa-agent-record-settled-outcome record)))
                (let ((results (cl-loop for message in (niwa-session-messages session)
                                        when (eq 'RESULT (plist-get message :type))
                                        collect (plist-get message :payload))))
                  (should (= 1 (length results)))
                  (should (string-search "Turn incomplete" (car results)))
                  (should-not (string-search "Continuing to the next batch" (car results)))))
            (niwa-agent-control-teardown-session session)))))))

(niwa-deftest niwa-agent-control-spawn/claude-context-restricted (:quiet t)
  (niwa-claude-code-rollover-test--with '(("restricted" (responseText . "OK")))
    (niwa-request-end)
    (cl-letf (((default-value 'niwa-compaction) t))
      (unwind-protect
          (let* ((record (niwa-claude-code-rollover-test--child session t))
                 (invocation (niwa-agent-record-invocation record)))
            (niwa-test--await 10 "Restricted agent did not settle"
              (niwa-agent-invocation-runtime-settled-p invocation))
            (should (eq 'completed (niwa-agent-record-settled-outcome record)))
            (should-not (plist-get (niwa-engine-info invocation) :niwa-native-eval))
            (should-not (string-search "niwa-context-buffer"
                                       (car (niwa-claude-code-rollover-test--prompts trace "restricted")))))
        (niwa-agent-control-teardown-session session)))))

(niwa-deftest niwa-agent-control-send-message/after-child-compaction (:quiet t)
  (niwa-claude-code-rollover-test--with
      (list '("parent") (cons "child-old" niwa-claude-code-rollover-test--child-stop)
            '("cancelled") '("fresh" (responseText . "RECOVERED")))
    (send "Parent task")
    (let ((path "/root/edit") (prompt (symbol-function 'niwa-claude-code-context-prompt))
          record interrupted outcome)
      (unwind-protect
          (cl-letf (((default-value 'niwa-compaction) t)
                    ((symbol-function 'niwa-claude-code-context-prompt)
                     (lambda (owner content history)
                       (prog1 (funcall prompt owner content history)
                         (when (and (not interrupted) (eq 'unstarted (plist-get history :state)))
                           (with-current-buffer buffer
                             (setq interrupted (niwa-agent-control-interrupt session path))))))))
            (setq record (niwa-claude-code-rollover-test--child session))
            (niwa-test--await 15 "Interrupted agent did not settle"
              (not (niwa-agent-control-active-turn-p session)))
            (should interrupted)
            (with-current-buffer (niwa-agent-record-conversation-buffer record)
              (should (niwa-working-context-record))
              (let ((target (niwa-compact-target-agent-target niwa--agent-invocation)))
                (should target)
                (niwa-compact-run-start :target target :aggressive t :prepared-summary "CHILD-SUMMARY"
                                        :callback (lambda (err) (setq outcome (or err 'success))))
                (niwa-test--await 10 "Compaction did not settle" outcome)
                (should (eq outcome 'success))
                (should-not (niwa-working-context-record))))
            (niwa-agent-control-send-message session path "CONTINUE")
            (niwa-test--await 10 "Agent did not settle"
              (not (niwa-agent-control-active-turn-p session)))
            (let ((text (car (niwa-claude-code-rollover-test--prompts trace "fresh"))))
              (should text)
              (should (string-search "CHILD-SUMMARY" text))
              (should (string-search "CONTINUE" text))
              (should-not (string-search "SENTINEL-DROPPED" text)))
            (should (string-suffix-p "RECOVERED" (niwa-agent-record-settled-result record))))
        (niwa-agent-control-teardown-session session)))))

(niwa-deftest niwa-agent-control-interrupt/claude-context-recovery (:quiet t)
  (niwa-claude-code-rollover-test--with
      (list '("parent" (responseText . "OK"))
            (cons "child-old" niwa-claude-code-rollover-test--child-stop)
            (cons "cancelled" '((responseText . "WRONG")))
            (cons "recovered" '((responseText . "RECOVERED"))))
    (send (concat (niwa-claude-code-rollover-test--image root) "\nParent task"))
    (let ((path "/root/edit") (prompt (symbol-function 'niwa-claude-code-context-prompt))
          record restored interrupted)
      (unwind-protect
          (cl-letf (((default-value 'niwa-compaction) t)
                    ((symbol-function 'niwa-claude-code-context-prompt)
                     (lambda (owner content history)
                       (prog1 (funcall prompt owner content history)
                         (when (and (not interrupted) (eq 'unstarted (plist-get history :state)))
                           (with-current-buffer buffer
                             (setq interrupted (niwa-agent-control-interrupt session path))))))))
            (setq record (niwa-claude-code-rollover-test--child session))
            (niwa-test--await 15 "Interrupted agent did not settle"
              (not (niwa-agent-control-active-turn-p session)))
            (should interrupted)
            (should (eq 'interrupted (niwa-agent-record-settled-outcome record)))
            (should-not (niwa-claude-code-rollover-test--prompts trace "cancelled"))
            (let ((save (niwa-session-save-path session)))
              (niwa-agent-control-teardown-session session)
              (test-niwa-session-persistence--release-and-kill buffer session)
              (setq restored (niwa-session-persistence-restore save nil nil workspace)
                    session (buffer-local-value 'niwa--session restored)
                    record (niwa-agent-control--record-at-path session path)))
            (should (eq 'unstarted (plist-get (cdr (assoc path (niwa-session-external-conversations session))) :state)))
            (with-current-buffer restored
              (niwa-agent-control-send-message session path "CONTINUE"))
            (niwa-test--await 10 "Recovered agent did not settle"
              (not (niwa-agent-control-active-turn-p session)))
            (should (= 1 (niwa-claude-code-rollover-test--images trace "parent")))
            (should (= (niwa-claude-code-rollover-test--images trace "child-old")
                       (niwa-claude-code-rollover-test--images trace "recovered")))
            (let ((text (car (niwa-claude-code-rollover-test--prompts trace "recovered"))))
              (should (string-search "CHILD-TASK" text))
              (should (string-search "MODEL-NOTE" text))
              (should-not (string-search "SENTINEL-DROPPED" text)))
            (should (string-suffix-p "RECOVERED" (niwa-agent-record-settled-result record))))
        (niwa-agent-control-teardown-session session)
        (when (buffer-live-p restored)
          (test-niwa-session-persistence--release-and-kill restored session))))))

(niwa-deftest niwa-agent-control-settle/claude-context-publication (:quiet t)
  (dolist (stage '(detach replacement detach-hook))
    (ert-info ((symbol-name stage))
      (niwa-claude-code-rollover-test--with
          (list (cons "child-old" niwa-claude-code-rollover-test--child-stop)
                '("child-new" (responseText . "WRONG")))
        (niwa-request-end)
        (let ((path "/root/edit") record invocation failed retried restored recovering queued
              (defer (symbol-function 'niwa-agent-control-defer-until-gate))
              (commit (symbol-function 'niwa-session-publication--commit-marker-publication))
              (settle (symbol-function 'niwa-agent-control-settle)))
          (unwind-protect
              (cl-letf (((default-value 'niwa-compaction) t)
                        ;; An accepted, queued settlement has no provider retry timer.
                        ((symbol-function 'niwa-agent-control-defer-until-gate)
                         (lambda (owner what function &rest args)
                           (if (and failed (equal what "settlement") (not queued))
                               (setq queued function)
                             (apply defer owner what function args))))
                        ((symbol-function 'niwa-agent-control-settle)
                         (lambda (owner &rest args)
                           (when (and failed (eq owner invocation) (= 2 (length args)))
                             (setq retried t))
                           (apply settle owner args)))
                        ((symbol-function 'niwa-session-publication--commit-marker-publication)
                         (lambda (&rest args)
                           (let ((ref (cdr (assoc path (niwa-session-external-conversations session)))))
                             (when (and (not recovering)
                                        (or failed
                                            (if (eq stage 'replacement) (equal "child-new" (plist-get ref :id))
                                              (eq 'unstarted (plist-get ref :state)))))
                               (setq failed t)
                               (error "Fixture blocked %s" stage)))
                           (apply commit args))))
                (setq record (niwa-claude-code-rollover-test--child session)
                      invocation (niwa-agent-record-invocation record))
                (niwa-test--await 10 "No queued settlement" queued)
                (with-current-buffer (niwa-agent-invocation-buffer invocation)
                  (should-error (funcall queued nil) :type 'niwa-session-publication-pending))
                (niwa-test--await 10 "Settlement did not exhaust its retry"
                  (or retried (niwa-agent-invocation-runtime-settled-p invocation)))
                (should failed)
                (should retried)
                (should (niwa-session-pending-publication session))
                (should-not (niwa-agent-invocation-runtime-settled-p invocation))
                (setq recovering t)
                (when (eq stage 'detach-hook)
                  (with-current-buffer (niwa-agent-invocation-buffer invocation)
                    (let* (ran (hook (lambda () (setq ran t) (error "Fixture terminal save"))))
                      (add-hook 'before-save-hook hook nil t)
                      (unwind-protect
                          (progn
                            (niwa-session-publication-retry session)
                            (niwa-test--await 5 "Terminal hook did not run" ran))
                        (remove-hook 'before-save-hook hook t))))
                  (should-not (niwa-session-pending-publication session))
                  (should (niwa-agent-control-active-turn-p session))
                  (should-not (cl-find 'RESULT (niwa-session-messages session)
                                       :key (lambda (message) (plist-get message :type)))))
                (niwa-session-publication-retry session)
                (niwa-test--await 5 "Publication recovery stranded the child"
                  (niwa-agent-invocation-runtime-settled-p invocation))
                (should-not (niwa-agent-control-active-turn-p session))
                (should-error (niwa-session-publication-retry session) :type 'user-error)
                (should (eq 'errored (niwa-agent-record-settled-outcome record)))
                (should (= 1 (cl-count 'RESULT (niwa-session-messages session)
                                       :key (lambda (message) (plist-get message :type)))))
                (should-not (niwa-claude-code-rollover-test--prompts trace "child-new"))
                (let ((live (cdr (assoc path (niwa-session-external-conversations session))))
                      (save (niwa-session-save-path session)))
                  (should (eq 'unstarted (plist-get live :state)))
                  (should-not (plist-get live :id))
                  (let ((sidecar (niwa-session-codec-read (plist-get (niwa-session-publication-read save) :sidecar))))
                    (should (equal live (cdr (assoc path (plist-get sidecar :external-conversations))))))
                  (niwa-agent-control-teardown-session session)
                  (test-niwa-session-persistence--release-and-kill buffer session)
                  (setq restored (niwa-session-persistence-restore save nil nil workspace)
                        session (buffer-local-value 'niwa--session restored))
                  (should (equal live (cdr (assoc path (niwa-session-external-conversations session)))))
                  (should (= 1 (cl-count 'RESULT (niwa-session-messages session)
                                         :key (lambda (message) (plist-get message :type)))))))
            (niwa-agent-control-teardown-session session)
            (when (buffer-live-p restored)
              (test-niwa-session-persistence--release-and-kill restored session))))))))

(niwa-deftest niwa-claude-code-send/first-edit (:quiet t)
  (niwa-claude-code-rollover-test--with
      (list (cons "original" '((toolBatches . [[((name . "eval") (id . "first")
                                                (args . ((expression . "(with-current-buffer (niwa-context-buffer) (erase-buffer) (insert \"MODEL NOTE\"))"))))]])
                               (suppressResponseOnStop . t) (terminalReasons . t)))
            (cons "fresh" '((responseText . "FINAL-ANSWER"))))
    (send "QUESTION-TO-DROP")
    (let ((fresh (car (niwa-claude-code-rollover-test--prompts trace "fresh"))))
      (should fresh)
      (should (string-search "MODEL NOTE" fresh))
      (should-not (string-search "QUESTION-TO-DROP" fresh))
      (should (string-search "QUESTION-TO-DROP" (buffer-string))))))

(provide 'test-niwa-claude-code-rollover)
;;; test-niwa-claude-code-rollover.el ends here
