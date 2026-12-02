;;; test-niwa-tool-schedule.el --- Schedule tool through the pipeline -*- lexical-binding: t -*-

;;; Commentary:
;; One-shot wake-ups created, listed and cancelled through ToolCall, with the
;; clock injected and persistence read back through the session codec.

;;; Code:

(require 'niwa)
(require 'gptel-anthropic)
(require 'gptel-gemini)
(require 'gptel-openai-oauth)
(require 'niwa-claude-code)
(require 'niwa-claude-code-backend)
(require 'niwa-claude-code-isolation)
(require 'niwa-claude-code-self-test)
(require 'niwa-dispatcher)
(require 'niwa-dispatcher-support)
(require 'niwa-propose-checks)
(require 'niwa-gptel-broker)
(require 'niwa-model-grant)
(require 'niwa-notice-store)
(require 'niwa-sandbox)
(require 'niwa-schedule)
(require 'niwa-tool-schedule)
(require 'niwa-tools)
(require 'niwa-tool-ptc)
(require 'niwa-pipeline)
(require 'niwa-session-codec)
(require 'niwa-session-control-fs)
(require 'niwa-web-guard)
(require 'niwa-workspace-identity)
(require 'niwa-workspace-schedule)
(require 'niwa-permission-mode)
(require 'niwa-permission-review)
(require 'niwa-presets)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-permission-queue-test-support
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-permission-queue-test-support"))

(defconst niwa-tool-schedule-test--now 1795176000
  "2026-11-20 13:00:00 in Europe/Zurich (12:00 UTC).")

(defmacro niwa-tool-schedule-test--with-request (&rest body)
  "Run BODY in a persisted root session with a root FSM and a fixed clock.
`now' holds the clock's current seconds; set it to advance time."
  (declare (indent 0) (debug t))
  `(let* ((gptel--known-backends nil)
          (niwa-workspace-identity--cache (make-hash-table :test #'equal))
          (root (make-temp-file "niwa-schedule-tool-" t))
          (niwa-user-dir (file-name-as-directory (file-name-concat root "user")))
          (session (niwa-skills-test--make-session "schedules" root))
          (now niwa-tool-schedule-test--now)
          (niwa-schedule-clock (lambda () now))
          ;; An ordinary buffer: temporary buffers skip the kill hook that
          ;; unregisters a closed root.
          (buffer (generate-new-buffer " *schedule-root*"))
          (zone (getenv "TZ")))
     (set-time-zone-rule "Europe/Zurich")
     (unwind-protect
         (with-current-buffer buffer
           (org-mode)
           (setq-local default-directory (file-name-as-directory root)
                       niwa--session session)
           (niwa-workspace-identity-ensure root)
           (setf (niwa-session-save-path session) root
                 (niwa-session-root-buffer session) (current-buffer))
           (let* ((fsm (gptel-make-fsm
                        :info (list :buffer (current-buffer)
                                    :backend (gptel-make-openai "schedule-test"
                                               :key "test" :models '(test))
                                    :data (list :messages []))))
                  (niwa-tools--current-engine fsm))
             (setq-local niwa--current-request
                         (niwa-request--create :session session :fsm fsm))
             (niwa-tool-schedule--register)
             (setf (niwa-session-tool-catalog session)
                   '((("niwa" "Schedule") . "Schedule wake-ups")))
             ,@body))
       (kill-buffer buffer)
       ;; A closed session's pending wake-ups stay scheduled; forget them.
       (setq niwa-schedule--closed nil)
       (niwa-schedule--rearm)
       (should-not niwa-schedule--timer)
       (set-time-zone-rule zone)
       (delete-directory root t))))

(defun niwa-tool-schedule-test--call (expression)
  "Run ToolCall EXPRESSION through the pipeline and return its outcome."
  (let (outcome)
    (niwa-tool-ptc--handler (lambda (value) (setq outcome value))
                               (list :expression expression))
    ;; Nested calls run from timers after the dispatch binding unwinds.
    (let ((niwa-tools--current-engine nil))
      (niwa-test--await 5 "Schedule did not answer" outcome))
    outcome))

(defun niwa-tool-schedule-test--persisted (root session)
  "Return the schedules SESSION's sidecar under ROOT restores."
  (niwa-session-schedules
   (plist-get (niwa-session-codec-deserialize
               (niwa-session-codec-read (file-name-concat root "session.meta.eld"))
               (niwa-session-workspace session))
              :session)))

(niwa-deftest niwa-tool-schedule--handle ()
  ,test
  (test)
  :doc "creates a relative one-shot wake-up and persists it with the session"
  (niwa-tool-schedule-test--with-request
    (let* ((outcome (niwa-tool-schedule-test--call
                     "(Schedule :action \"create\" :when \"20m\" :note \"Check CI; tell the user only if it failed\")"))
           (entry (car (niwa-session-schedules session))))
      (should (eq 'success (plist-get outcome :status)))
      (should (= 1 (length (niwa-session-schedules session))))
      (should (equal "Check CI; tell the user only if it failed"
                     (plist-get entry :note)))
      (should (= (+ niwa-tool-schedule-test--now 1200) (plist-get entry :due)))
      (should (string-search "2026-11-20T13:20:00+01:00" (plist-get outcome :result)))
      (should (string-search (plist-get entry :id) (plist-get outcome :result)))
      (should (equal (list entry)
                     (niwa-tool-schedule-test--persisted root session)))))

  :doc "stores a wake-up's model and effort, lists them only when they differ from the session's, and rejects bad ones"
  (niwa-tool-schedule-test--with-request
    (put 'schedule-test-cheap :reasoning-effort '(member low high))
    (gptel-make-openai "schedule-models" :key "test"
                       :models '(schedule-test-cheap schedule-test-main))
    (setq-local gptel-backend (gptel-get-backend "schedule-models")
                gptel-model 'schedule-test-main)
    (let ((outcome (niwa-tool-schedule-test--call
                    "(Schedule :action \"create\" :when \"20m\" :note \"poll\" :model \"schedule-models:schedule-test-cheap\" :effort \"low\")"))
          (entry (car (niwa-session-schedules session))))
      (ert-info ((format "%S" outcome))
        (should (eq 'success (plist-get outcome :status))))
      (should (string-search "schedule-test-cheap" (plist-get outcome :result)))
      (should (equal '("schedule-models:schedule-test-cheap" "low")
                     (list (plist-get entry :model) (plist-get entry :effort))))
      (should (equal (niwa-session-schedules session)
                     (niwa-tool-schedule-test--persisted root session))))
    ;; The session's own model is not worth listing.
    (niwa-tool-schedule-test--call
     "(Schedule :action \"create\" :when \"1h\" :note \"same\" :model \"schedule-models:schedule-test-main\")")
    (let ((listed (plist-get (niwa-tool-schedule-test--call "(Schedule :action \"list\")")
                             :result)))
      (should (string-match-p "\"model\":\"schedule-models:schedule-test-cheap\"" listed))
      (should (string-match-p "\"effort\":\"low\"" listed))
      (should (= 2 (length (split-string listed "\"model\":")))))
    (dolist (case '(("(Schedule :action \"create\" :when \"5m\" :note \"x\" :model \"schedule-models:missing\")" . "not registered")
                    ("(Schedule :action \"create\" :when \"5m\" :note \"x\" :model \"schedule-models:schedule-test-cheap\" :effort \"extreme\")" . "unsupported")
                    ("(Schedule :action \"create\" :when \"5m\" :note \"x\" :effort \"low\")" . "does not support")))
      (ert-info ((car case))
        (let ((outcome (niwa-tool-schedule-test--call (car case))))
          (should-not (eq 'success (plist-get outcome :status)))
          (should (string-search (cdr case) (plist-get outcome :result))))))
    (should (= 2 (length (niwa-session-schedules session)))))

  :doc "list shows a tier wake-up's resolved model and effort, only where they differ from the session's"
  (niwa-tool-schedule-test--with-request
    (put 'schedule-test-cheap :reasoning-effort '(member low high))
    (gptel-make-openai "schedule-models" :key "test"
                       :models '(schedule-test-cheap schedule-test-main))
    (setq-local gptel-backend (gptel-get-backend "schedule-models")
                gptel-model 'schedule-test-main
                gptel-reasoning-effort nil)
    (let ((niwa-model-tiers '((fast :provider "schedule-models:schedule-test-cheap" :effort low)
                                 (strong))))
      (niwa-tool-schedule-test--call "(Schedule :action \"create\" :when \"20m\" :note \"cheap\" :model \"fast\")")
      (niwa-tool-schedule-test--call "(Schedule :action \"create\" :when \"1h\" :note \"same\" :model \"strong\")")
      (let ((listed (plist-get (json-parse-string
                                (plist-get (niwa-tool-schedule-test--call "(Schedule :action \"list\")")
                                           :result)
                                :object-type 'plist :array-type 'list)
                               :schedules)))
        (should (equal '(("schedule-models:schedule-test-cheap" "low") (nil nil))
                       (mapcar (lambda (entry) (list (plist-get entry :model) (plist-get entry :effort)))
                               listed))))))

  :doc "accepts an absolute local time and an expiry after it"
  (niwa-tool-schedule-test--with-request
    (let ((outcome (niwa-tool-schedule-test--call
                    "(Schedule :action \"create\" :when \"2026-11-21 10:00\" :note \"Push the release branch\" :expires \"2026-11-21 12:00\")"))
          (entry (car (niwa-session-schedules session))))
      (should (eq 'success (plist-get outcome :status)))
      ;; 2026-11-21T09:00:00Z and 11:00:00Z.
      (should (= 1795251600 (plist-get entry :due)))
      (should (= 1795258800 (plist-get entry :expires-at)))))

  :doc "a recurring wake-up persists its timing and expires after 7 days by default"
  (niwa-tool-schedule-test--with-request
    (let* ((outcome (niwa-tool-schedule-test--call
                     "(Schedule :action \"create\" :when \"every 20m\" :note \"Babysit PR 412\")"))
           (cron (niwa-tool-schedule-test--call
                  "(Schedule :action \"create\" :when \"0 9 * * 1-5\" :note \"Morning summary\" :expires \"30d\")"))
           (entries (niwa-session-schedules session)))
      (should (eq 'success (plist-get outcome :status)))
      (should (string-search "\"repeat\":\"every 20m 00s\"" (plist-get outcome :result)))
      (should (string-search "\"repeat\":\"0 9 * * 1-5\"" (plist-get cron :result)))
      (should (equal '((:kind interval :seconds 1200) (:kind cron :expression "0 9 * * 1-5"))
                     (mapcar (lambda (entry) (plist-get entry :timing)) entries)))
      ;; 7 and 30 days after 2026-11-20 13:00.
      (should (equal '(1795780800 1797768000)
                     (mapcar (lambda (entry) (plist-get entry :expires-at)) entries)))
      (should (equal entries (niwa-tool-schedule-test--persisted root session)))))

  :doc "short intervals, cron names, a recurring expiry past 30 days and a recurring expiry are tool errors"
  (niwa-tool-schedule-test--with-request
    (dolist (case '(("(Schedule :action \"create\" :when \"every 30s\" :note \"x\")" . "at least one minute")
                    ("(Schedule :action \"create\" :when \"0 9 * * MON\" :note \"x\")" . "names")
                    ("(Schedule :action \"create\" :when \"every 1h\" :note \"x\" :expires \"31d\")" . "30 days")
                    ("(Schedule :action \"create\" :when \"20m\" :note \"x\" :expires \"every 1h\")" . "expiry")))
      (ert-info ((car case))
        (let ((outcome (niwa-tool-schedule-test--call (car case))))
          (should-not (eq 'success (plist-get outcome :status)))
          (should (string-search (cdr case) (plist-get outcome :result))))))
    (should-not (niwa-session-schedules session)))

  :doc "invalid timing, a past time, a blank note, a late expiry and a 51st wake-up are tool errors"
  (niwa-tool-schedule-test--with-request
    (dolist (case '(("(Schedule :action \"create\" :when \"soon\" :note \"x\")" . "Unrecognized")
                    ("(Schedule :action \"create\" :when \"0m\" :note \"x\")" . "positive")
                    ("(Schedule :action \"create\" :when \"2026-11-20 12:59\" :note \"x\")" . "not in the future")
                    ("(Schedule :action \"create\" :when \"20m\" :note \"  \")" . "blank")
                    ("(Schedule :action \"create\" :when \"20m\" :note \"x\" :expires \"10m\")" . "expiry")
                    ("(Schedule :action \"cancel\" :id \"w-missing\")" . "No schedule")))
      (ert-info ((car case))
        (let ((outcome (niwa-tool-schedule-test--call (car case))))
          (should-not (eq 'success (plist-get outcome :status)))
          (should (string-search (cdr case) (plist-get outcome :result))))))
    (should-not (niwa-session-schedules session))
    (setf (niwa-session-schedules session)
          (cl-loop for index below 50
                   collect (list :id (format "w-%d" index) :note "x"
                                 :timing (list :kind 'once :at (+ now 600))
                                 :created-at now :due (+ now 600)
                                 :expires-at nil :status 'pending)))
    (let ((outcome (niwa-tool-schedule-test--call
                    "(Schedule :action \"create\" :when \"20m\" :note \"one too many\")")))
      (should (string-search "50 pending" (plist-get outcome :result)))
      (should (= 50 (length (niwa-session-schedules session))))))

  :doc "lists and cancels wake-ups, persisting the cancellation"
  (niwa-tool-schedule-test--with-request
    (niwa-tool-schedule-test--call
     "(Schedule :action \"create\" :when \"20m\" :note \"first\")")
    (niwa-tool-schedule-test--call
     "(Schedule :action \"create\" :when \"1h\" :note \"second\")")
    (let* ((listed (json-parse-string
                    (plist-get (niwa-tool-schedule-test--call
                                "(Schedule :action \"list\")")
                               :result)
                    :object-type 'plist :array-type 'list))
           (first (car (plist-get listed :schedules))))
      (should (equal "2026-11-20T13:00:00+01:00" (plist-get listed :now)))
      (should (equal '("first" "second")
                     (mapcar (lambda (entry) (plist-get entry :note))
                             (plist-get listed :schedules))))
      (should (eq 'success
                  (plist-get (niwa-tool-schedule-test--call
                              (format "(Schedule :action \"cancel\" :id %S)"
                                      (plist-get first :id)))
                             :status)))
      (should (equal '("second")
                     (mapcar (lambda (entry) (plist-get entry :note))
                             (niwa-tool-schedule-test--persisted root session)))))))

(niwa-deftest niwa-schedule-change ()
  ,test
  (test)
  :doc "change rewrites a pending wake-up's timing, note, expiry, model and effort, and persists it"
  (niwa-tool-schedule-test--with-request
    (put 'schedule-test-cheap :reasoning-effort '(member low high))
    (gptel-make-openai "schedule-models" :key "test"
                       :models '(schedule-test-cheap schedule-test-main))
    (setq-local gptel-backend (gptel-get-backend "schedule-models")
                gptel-model 'schedule-test-main)
    (niwa-tool-schedule-test--call
     "(Schedule :action \"create\" :when \"20m\" :note \"first\" :expires \"1h\")")
    (let* ((id (plist-get (car (niwa-session-schedules session)) :id))
           (outcome (niwa-tool-schedule-test--call
                     (format "(Schedule :action \"change\" :id %S :when \"1h\" :note \"second\" :expires \"2h\" :model \"schedule-models:schedule-test-cheap\" :effort \"low\")" id)))
           (entry (car (niwa-session-schedules session))))
      (ert-info ((format "%S" outcome))
        (should (eq 'success (plist-get outcome :status))))
      (should (string-search "\"changed\"" (plist-get outcome :result)))
      (should (equal (list id "second" (+ now 3600) (+ now 7200)
                           "schedule-models:schedule-test-cheap" "low")
                     (mapcar (lambda (key) (plist-get entry key))
                             '(:id :note :due :expires-at :model :effort))))
      (should (equal (list entry) (niwa-tool-schedule-test--persisted root session)))
      ;; Omitted fields stay; never removes a one-shot's expiry.
      (niwa-tool-schedule-test--call
       (format "(Schedule :action \"change\" :id %S :expires \"never\")" id))
      (let ((changed (car (niwa-session-schedules session))))
        (should (equal '("second" nil "low")
                       (list (plist-get changed :note) (plist-get changed :expires-at)
                             (plist-get changed :effort))))
        (should (= (+ now 3600) (plist-get changed :due))))
      ;; Turning it into a repeat applies the default recurring expiry.
      (niwa-tool-schedule-test--call
       (format "(Schedule :action \"change\" :id %S :when \"every 20m\")" id))
      (should (= (+ now (* 7 86400))
                 (plist-get (car (niwa-session-schedules session)) :expires-at)))))

  :doc "a change is validated like a creation and leaves the wake-up as it was when refused"
  (niwa-tool-schedule-test--with-request
    (niwa-tool-schedule-test--call
     "(Schedule :action \"create\" :when \"every 20m\" :note \"poll\")")
    (let* ((before (niwa-session-schedules session))
           (id (plist-get (car before) :id)))
      (dolist (case `((,(format "(Schedule :action \"change\" :id %S :when \"every 30s\")" id) . "at least one minute")
                      (,(format "(Schedule :action \"change\" :id %S :note \" \")" id) . "blank")
                      (,(format "(Schedule :action \"change\" :id %S :expires \"31d\")" id) . "30 days")
                      (,(format "(Schedule :action \"change\" :id %S :expires \"never\")" id) . "30 days")
                      (,(format "(Schedule :action \"change\" :id %S :model \"nobody:none\")" id) . "not known")
                      ("(Schedule :action \"change\" :id \"w-missing\" :note \"x\")" . "No pending wake-up")
                      ("(Schedule :action \"change\" :note \"x\")" . "requires an id")))
        (ert-info ((car case))
          (let ((outcome (niwa-tool-schedule-test--call (car case))))
            (should-not (eq 'success (plist-get outcome :status)))
            (should (string-search (cdr case) (plist-get outcome :result))))))
      (should (equal before (niwa-session-schedules session)))
      (should (equal before (niwa-tool-schedule-test--persisted root session)))))

  :doc "the 30-day cap counts from creation, so changes cannot extend a recurring wake-up"
  (niwa-tool-schedule-test--with-request
    (niwa-tool-schedule-test--call
     "(Schedule :action \"create\" :when \"every 5d\" :note \"poll\" :expires \"30d\")")
    (let* ((before (niwa-session-schedules session))
           (id (plist-get (car before) :id)))
      (setq now (+ now 86400))
      (let ((outcome (niwa-tool-schedule-test--call
                      (format "(Schedule :action \"change\" :id %S :expires \"30d\")" id))))
        (should-not (eq 'success (plist-get outcome :status)))
        (should (string-search "30 days" (plist-get outcome :result))))
      (should (equal before (niwa-session-schedules session)))
      ;; A new timing without an expiry keeps the default within the cap.
      (niwa-tool-schedule-test--call
       (format "(Schedule :action \"change\" :id %S :when \"every 1d\" :expires \"29d\")" id))
      (should (= (+ now (* 29 86400))
                 (plist-get (car (niwa-session-schedules session)) :expires-at))))))

(niwa-deftest niwa-tools-visibility/schedule ()
  ,test
  (test)
  :doc "Schedule is offered to the root and refused to a child agent"
  (niwa-tool-schedule-test--with-request
    (should (funcall (niwa-tools-visibility fsm) "Schedule"))
    (let ((niwa--agent-invocation
           (niwa-agent-invocation--create :path "/root/worker"
                                             :parent-session session)))
      (setq-local niwa--current-request nil)
      (should-not (funcall (niwa-tools-visibility niwa--agent-invocation)
                           "Schedule"))
      (should-error (niwa-tool-schedule--handle
                     #'ignore '(:action "create" :when "20m" :note "x")))
      (should-not (niwa-session-schedules session)))))

(defmacro niwa-tool-schedule-test--with-workspace-card (steps &rest body)
  "Run BODY in a root request whose cards a person answers with STEPS.
The session runs on `ws-models:ws-main' at effort `low'; the standard
presets are registered.  `workspace' is the session's workspace."
  (declare (indent 1) (debug t))
  `(niwa-tool-schedule-test--with-request
     (let ((niwa-preset--registry niwa-preset--registry)
           (gptel--known-presets gptel--known-presets)
           (niwa-dispatcher-backend "ws-models")
           (workspace (niwa-session-workspace session)))
       (niwa-tools-register)
       (niwa--define-presets)
       (niwa-define-preset ws-report :tools ((:tool "Read")))
       (put 'ws-main :reasoning-effort '(member low high))
       (gptel-make-openai "ws-models" :key "test" :models '(ws-main ws-cheap))
       (niwa-define-preset niwa-implement :tools ((:tool "Read") (:tool "Notify")))
       (setq-local gptel-backend (gptel-get-backend "ws-models")
                   gptel-model 'ws-main
                   gptel-reasoning-effort 'low)
       (unwind-protect
           (cl-letf (((symbol-function 'niwa-gptel-broker-require-backend)
                      (lambda (backend)
                        (unless (gptel-backend-key backend)
                          (user-error "Gateway model route is down"))))
                     ((symbol-function 'niwa-sandbox-read-restriction-probe)
                      (lambda (_workdir) '(:available t))))
             (niwa-pq-test--answering (,steps :here t)
               ,@body))
         (setq niwa-schedule--workspaces nil)))))

(ert-deftest niwa-tool-schedule-timed-acp-card-names-new-billing ()
  (niwa-tool-schedule-test--with-workspace-card '(allow-once)
    (niwa-claude-code-register)
    (let* ((passed nil)
           (create (concat "(Schedule :action \"create\" :target \"workspace\" :name \"ACP report\" "
                           ":model \"Claude Code:sonnet\" :effort \"low\" :when \"every 1h\" :note \"Report.\")")))
      (cl-letf (((symbol-function 'niwa-claude-code-self-test-never-passed-p)
                 (lambda () (not passed)))
                ((symbol-function 'niwa-dispatcher-require-acp-support)
                 (lambda (&rest _) "claude-sonnet-4-6")))
        (let ((result (niwa-tool-schedule-test--call create)))
          (should (eq 'error (plist-get result :status)))
          (should (string-search "needs the self-test" (plist-get result :result))))
        (should-not niwa-pq-test--driven)
        (let* ((legacy (niwa-workspace-schedule-create
                        workspace (niwa-workspace-schedule-propose
                                   (list :name "Legacy" :prompt "Report." :when "every 1h"
                                         :policy '(:model-provider "Claude Code:sonnet" :reasoning-effort nil
                                                   :permission-mode ask)))))
               (id (plist-get legacy :id)))
          (setq passed t)
          (run-hooks 'niwa-claude-code-self-test-passed-hook)
          (should (eq 'paused (plist-get (niwa-workspace-schedule-get workspace id) :status)))
          (let ((result (niwa-tool-schedule-test--call
                         (format "(Schedule :action \"change\" :id %S :paused :json-false)" id))))
            (should (eq 'success (plist-get result :status))))
          (let ((card (car (niwa-tool-schedule-test--card-texts)))
                (job (niwa-workspace-schedule-get workspace id)))
            (should (string-search "scoped API key" card))
            (should (string-search "not the Claude subscription" card))
            (should (eq 'active (plist-get job :status)))
            (should (plist-get job :timed-acp-approved))))))))

(defun niwa-tool-schedule-test--card-texts ()
  "Return the texts of the cards answered so far, oldest first."
  (mapcar (lambda (card) (plist-get card :text)) (reverse niwa-pq-test--driven)))

(defun niwa-tool-schedule-test--create-event (&optional preset model guarded-web ceiling)
  "Propose an assignment with PRESET, MODEL, GUARDED-WEB and optional CEILING."
  (niwa-tool-schedule-test--call
   (format "(Schedule :action \"create\" :target \"workspace\" :preset %S%s :name \"Triage\" :note \"Report.\" :event '(:source \"github\" :repositories [\"octo/project\"] :kinds [\"pr_opened\"] :senders [\"dependabot\"]%s%s))"
           (or preset "ws-report") (if model (format " :model %S" model) "")
           (if guarded-web (format " :guarded-web %S" guarded-web) "")
           (if ceiling (format " :ceiling %S" ceiling) ""))))

(ert-deftest niwa-tool-schedule-dispatcher-backend-setting ()
  (let ((gptel--known-backends nil)
        (niwa-dispatcher-backend nil))
    (gptel-make-gemini "unsupported-provider" :key "fixture")
    (gptel-make-anthropic "direct" :key "fixture")
    (gptel-make-anthropic "keyed" :host "niwa-broker.invalid" :protocol "http"
                         :key (lambda () (error "Key-source-secret")))
    (gptel-make-anthropic "broker" :host "niwa-broker.invalid" :protocol "http"
                         :key "niwa-broker-placeholder")
    (gptel-make-openai-oauth "login")
    (dolist (case '(("unknown" . "registered broker backend")
                    ("unsupported-provider" . "only gptel Anthropic Messages")
                    ("direct" . "Point the backend")
                    ("keyed" . "Use the literal niwa-broker-placeholder")
                    ("login" . "subscription login")))
      (let ((reason (error-message-string
                     (should-error (setopt niwa-dispatcher-backend (car case))
                                   :type 'user-error))))
        (should (string-search (cdr case) reason))
        (should-not (string-search "Key-source-secret" reason)))
      (should-not niwa-dispatcher-backend))
    (let ((socket (make-temp-file "broker-socket-")))
      (delete-file socket)
      (let ((server (make-network-process :name "test-model-broker" :server t
                                          :family 'local :service socket :noquery t)))
        (unwind-protect
            (cl-letf (((symbol-function 'niwa-model-grant-require-ready)
                       (lambda (_route) (list socket "container"))))
              (setopt niwa-dispatcher-backend "broker")
              (should (equal "broker" niwa-dispatcher-backend)))
          (delete-process server))))
    (setopt niwa-dispatcher-backend nil)
    (should-not niwa-dispatcher-backend)))

(niwa-deftest niwa-tool-schedule--handle/workspace ()
  ,test
  (test)
  :doc "a new event card defaults to owner-reviewed propose for verified repositories"
  (niwa-tool-schedule-test--with-workspace-card '(allow-once)
    (let ((niwa-dispatcher-dedicated-execution-host t)
          checked)
      (cl-letf (((symbol-function 'niwa-propose-check)
                 (lambda (repo)
                   (push repo checked)
                   '(:ok t :account "review-agent" :account-id 42))))
        (let* ((created (niwa-tool-schedule-test--call
                         "(Schedule :action \"create\" :target \"workspace\" :preset \"ws-report\" :name \"Triage\" :note \"Prepare fixes.\" :event '(:source \"github\" :repositories [\"octo/project\" \"octo/other\"] :kinds [\"pr_opened\"] :senders [\"dependabot\"]))"))
               (entry (car (niwa-workspace-schedule-list workspace)))
               (card (car (niwa-tool-schedule-test--card-texts))))
          (should (eq 'success (plist-get created :status)))
          (should (equal "propose" (plist-get (plist-get entry :event) :ceiling)))
          (should (equal '("octo/other" "octo/project" "octo/other" "octo/project") checked))
          (dolist (text '("propose" "review-agent" "Publication waits for owner approval"))
            (should (string-search text card)))))))

  :doc "a host with only an owner credential refuses unattended propose without reading that credential"
  (niwa-tool-schedule-test--with-workspace-card '(allow-once)
    (let ((niwa-dispatcher-dedicated-execution-host t)
          (niwa-forge-instances '(("github" :owner-credential (:user "owner"))))
          (niwa-propose-author-name "An Owner")
          (niwa-propose-author-email "owner@example.org")
          searched)
      (cl-letf (((symbol-function 'auth-source-search)
                 (lambda (&rest spec) (push spec searched) nil)))
        (let ((explicit (niwa-tool-schedule-test--call
                         "(Schedule :action \"create\" :target \"workspace\" :preset \"ws-report\" :name \"Triage\" :note \"Triage.\" :event '(:source \"github\" :repositories [\"octo/project\"] :kinds [\"pr_opened\"] :senders [\"dependabot\"] :ceiling \"propose\"))")))
          (should (eq 'error (plist-get explicit :status)))
          (should (string-search "Set :agent-login for github" (plist-get explicit :result)))
          (should-not searched)
          (should-not (niwa-workspace-schedule-list workspace))))))

  :doc "a private personal repository makes default report with the reason and explicit propose a refusal"
  (niwa-tool-schedule-test--with-workspace-card '(allow-once)
    (let ((niwa-dispatcher-dedicated-execution-host t)
          (reason "GitHub did not confirm a forkable upstream.")
          (fix "Use a public repository or a readable organization repository with forking enabled."))
      (cl-letf (((symbol-function 'niwa-propose-check)
                 (lambda (repository)
                   (if (equal repository "octo/private")
                       (list :reason 'fork-policy :message reason :fix fix)
                     '(:ok t :account "review-agent" :account-id 42)))))
        (let* ((call "(Schedule :action \"create\" :target \"workspace\" :preset \"ws-report\" :name \"Triage\" :note \"Triage.\" :event '(:source \"github\" :repositories [\"octo/project\" \"octo/private\"] :kinds [\"pr_opened\"] :senders [\"dependabot\"]%s))")
               (explicit (niwa-tool-schedule-test--call (format call " :ceiling \"propose\""))))
          (should (eq 'error (plist-get explicit :status)))
          (dolist (text (list "octo/private" reason fix))
            (should (string-search text (plist-get explicit :result))))
          (should-not niwa-pq-test--driven)
          (should-not (niwa-workspace-schedule-list workspace))
          (should (eq 'success (plist-get (niwa-tool-schedule-test--call (format call "")) :status)))
          (let ((entry (car (niwa-workspace-schedule-list workspace)))
                (card (car (niwa-tool-schedule-test--card-texts))))
            (should (equal "report" (plist-get (plist-get entry :event) :ceiling)))
            (dolist (text (list "Why report" "octo/private" reason fix))
              (should (string-search text card))))))))

  :doc "desktop event approval stays at report and never checks GitHub for explicit propose"
  (niwa-tool-schedule-test--with-workspace-card '(allow-once)
    (let ((niwa-dispatcher-dedicated-execution-host nil))
      (cl-letf (((symbol-function 'niwa-propose-check)
                 (lambda (_) (ert-fail "Desktop must check its execution target first"))))
        (let ((explicit (niwa-tool-schedule-test--create-event nil nil nil "propose")))
          (should (eq 'error (plist-get explicit :status)))
          (should (string-search "requires a dedicated execution target" (plist-get explicit :result))))
        (should-not niwa-pq-test--driven)
        (should (eq 'success (plist-get (niwa-tool-schedule-test--create-event) :status)))
        (let ((entry (car (niwa-workspace-schedule-list workspace)))
              (card (car (niwa-tool-schedule-test--card-texts))))
          (should (equal "report" (plist-get (plist-get entry :event) :ceiling)))
          (should (string-search "requires a dedicated execution target" card))))))

  :doc "an explicit report and a later change without a ceiling remain report on a propose-ready host"
  (niwa-tool-schedule-test--with-workspace-card '(allow-once)
    (let ((niwa-dispatcher-dedicated-execution-host t))
      (cl-letf (((symbol-function 'niwa-propose-check)
                 (lambda (_) (ert-fail "Report mandates must not check proposal readiness"))))
        (should (eq 'success (plist-get (niwa-tool-schedule-test--create-event nil nil nil "report") :status)))
        (let* ((entry (car (niwa-workspace-schedule-list workspace)))
               (id (plist-get entry :id))
               (result (niwa-tool-schedule-test--call
                        (format "(Schedule :action \"change\" :id %S :event '(:source \"github\" :repositories [\"octo/other\"] :kinds [\"pr_opened\"] :senders [\"dependabot\"]))" id)))
               (event (plist-get (niwa-workspace-schedule-get workspace id) :event)))
          (should (equal "report" (plist-get (plist-get entry :event) :ceiling)))
          (should (eq 'success (plist-get result :status)))
          (should (equal "report" (plist-get event :ceiling)))
          (should (equal ["octo/other"] (plist-get event :repositories)))))))

  :doc "a card for one agent cannot approve a different agent after the setting changes"
  (let ((niwa-dispatcher-dedicated-execution-host t)
        (identity '(:ok t :account "first-agent" :account-id 42)))
    (niwa-tool-schedule-test--with-workspace-card
        (lambda (_number _card)
          (setq identity '(:ok t :account "other-agent" :account-id 43))
          '(allow-once))
      (cl-letf (((symbol-function 'niwa-propose-check) (lambda (_) identity)))
        (let ((result (niwa-tool-schedule-test--create-event nil nil nil "propose")))
          (should (eq 'error (plist-get result :status)))
          (should (string-search "agent changed while awaiting approval" (plist-get result :result)))
          (should-not (niwa-workspace-schedule-list workspace))))))

  :doc "the owner sees the event mandate on the approval card and the stored assignment in the list"
  (niwa-tool-schedule-test--with-workspace-card '(allow-once)
    (let* ((created (niwa-tool-schedule-test--call
                     "(Schedule :action \"create\" :target \"workspace\" :preset \"ws-report\" :name \"Triage\" :note \"Report blockers.\" :expires \"2h\" :event '(:source \"github\" :repositories [\"octo/project\"] :kinds [\"pr_opened\" \"pr_updated\" \"check_failed\" \"comment\"] :senders [\"dependabot\" \"1234\"] :handle \"@agent\"))"))
           (entry (car (niwa-workspace-schedule-list workspace)))
           (card (car (niwa-tool-schedule-test--card-texts))))
      (ert-info ((format "%S" created)) (should (eq 'success (plist-get created :status))))
      (should-not (plist-member entry :due))
      (should (equal '(:source "github" :repositories ["octo/project"]
                               :kinds ["pr_opened" "pr_updated" "check_failed" "comment"]
                               :senders ["dependabot" "1234"] :handle "@agent"
                               :ceiling "report")
                     (plist-get entry :event)))
      (dolist (text '("Event" "github" "octo/project" "PR opened" "PR updated"
                      "Check failed" "Conversation comment" "dependabot" "1234"
                      "@agent" "report" "Report blockers." "ws-report"
                      "ws-models:ws-main" "low" "ask" "Expires"))
        (ert-info (text) (should (string-search text card))))
      (should-not (string-search "Next run" card))
      (should (equal t (and (string-search "CI recovery" card)
                            (string-search "becoming behind the base branch" card) t)))
      (should (equal t (and (string-search "stores the assignment only" card)
                            (string-search "does not start monitoring" card) t)))
      (let* ((response (niwa-tool-schedule-test--call "(Schedule :action \"list\")"))
             (listed (aref (plist-get (json-parse-string (plist-get response :result)
                                                        :object-type 'plist)
                                      :schedules) 0)))
        (should (equal "event" (plist-get listed :trigger)))
        (should (equal "report" (plist-get (plist-get listed :event) :ceiling)))
        (should-not (plist-member listed :time)))))

  :doc "invalid event mandates fail before showing a card or storing a schedule"
  (niwa-tool-schedule-test--with-workspace-card nil
    (let ((niwa-workspace-schedule-owner-author-ids nil)
          (base '(:source "github" :repositories ["octo/project"] :kinds ["pr_opened"]
                          :senders ["dependabot"]))
          (create "(Schedule :action \"create\" :target \"workspace\" :name \"Event\" :note \"Report.\" :event '%S)"))
      (dolist (case '((:source "elsewhere" "forge instance")
                      (:repositories [] "repositories")
                      (:kinds ["pr_closed"] "Unknown event kind")
                      (:kinds ["comment"] "required for conversation comments")
                      (:senders ["some-login"] "stable author IDs")
                      (:senders ["owner"] "niwa-workspace-schedule-owner-author-ids")
                      (:ceiling "apply" "Emacs approval stops at propose")))
        (pcase-let* ((`(,field ,value ,reason) case)
                     (result (niwa-tool-schedule-test--call
                              (format create (plist-put (copy-sequence base) field value)))))
          (ert-info ((format "%S => %S" case result))
            (should (eq 'error (plist-get result :status)))
            (should (string-search reason (plist-get result :result))))))
      (should-not niwa-pq-test--driven)
      (should-not (niwa-workspace-schedule-list workspace))))

  :doc "a GitLab card names the bot and accepts exact group mentions, but not GitHub-only or device-only authority"
  (niwa-tool-schedule-test--with-workspace-card '(allow-once)
    (require 'niwa-dispatcher)
    (let* ((niwa-forge-instances '(("lab" :kind gitlab :base-url "https://lab.example/gitlab")))
           (niwa-dispatcher--source-users (make-hash-table :test #'equal))
           (binding '("lab" "gitlab" "https://lab.example/gitlab"))
           (command (concat "(Schedule :action \"create\" :target \"workspace\" :name \"GitLab\""
                            " :note \"Report.\" :event '(:source \"lab\" :repositories [\"team/nested/project\"]"
                            " :kinds [\"comment\"] :handle \"@team/agents\" :senders [%S] :ceiling %S))")))
      (puthash (cons binding "42") "renovate-bot" niwa-dispatcher--source-users)
      (dolist (case '(("dependabot" "report" "numeric user ID")
                      ;; Apply and operate exist on GitLab, but only an enrolled device signs them.
                      ("42" "apply" "Emacs approval stops at propose")
                      ("42" "operate" "Emacs approval stops at propose")))
        (let ((result (niwa-tool-schedule-test--call (format command (nth 0 case) (nth 1 case)))))
          (should (eq (plist-get result :status) 'error))
          (should (string-search (nth 2 case) (plist-get result :result)))))
      (should-not niwa-pq-test--driven)
      (should-not (eq (plist-get (niwa-tool-schedule-test--call (format command "42" "report")) :status) 'error))
      (let ((entry (car (niwa-workspace-schedule-list workspace))))
        (should (equal (plist-get entry :event-binding) binding))
        (should (equal (plist-get (plist-get entry :event) :handle) "@team/agents")))
      (should (string-search "42 (renovate-bot)" (prin1-to-string niwa-pq-test--driven)))))

  :doc "the owner alone approves the visible guarded-web mandate even with automatic review on"
  (let ((niwa-permission-reviewer 'auto))
    (niwa-tool-schedule-test--with-workspace-card
        (lambda (number _) (list (if (= number 1) 'deny-once 'allow-once)))
      (niwa-define-preset ws-web :tools ((:tool ("niwa-web" "WebFetch"))
                                       (:tool ("niwa-web" "WebSearch"))))
      (cl-letf (((symbol-function 'niwa-web-guard-available-p) #'always)
                ((symbol-function 'niwa-permission-review-start)
                 (lambda (&rest _) (ert-fail "Automatic review must not settle this grant"))))
        (let ((result (niwa-tool-schedule-test--create-event "ws-web" nil t)))
          (should (eq 'error (plist-get result :status)))
          (should (string-search "user declined" (plist-get result :result))))
        (should-not (niwa-workspace-schedule-list workspace))
        (let ((result (niwa-tool-schedule-test--create-event "ws-web" nil t)))
          (ert-info ((format "%S" result)) (should (eq 'success (plist-get result :status)))))
        (should (= 2 (length niwa-pq-test--driven)))
        (dolist (card (niwa-tool-schedule-test--card-texts))
          (should (string-search "WebFetch and WebSearch: public addresses only" card)))
        (should (eq t (plist-get (plist-get (car (niwa-workspace-schedule-list workspace)) :event)
                                 :guarded-web))))))

  :doc "granting guarded web neither admits MCP nor works without the guard"
  (niwa-tool-schedule-test--with-workspace-card nil
    (niwa-tool--register-wrap
     :source (gptel-make-tool :function #'ignore :name "Probe"
                              :category "mcp-test" :description "Unsupported probe")
     :category-override "mcp-test")
    (niwa-define-preset ws-mcp :tools ((:tool ("niwa-web" "WebFetch"))
                                     (:tool ("mcp-test" "Probe"))))
    (cl-letf (((symbol-function 'niwa-web-guard-available-p) #'always))
      (let ((result (niwa-tool-schedule-test--create-event "ws-mcp" nil t)))
        (should (eq 'error (plist-get result :status)))
        (should (string-search "mcp-test/Probe without a read-policy mapping" (plist-get result :result)))))
    (cl-letf (((symbol-function 'niwa-web-guard-available-p) #'ignore))
      (let ((result (niwa-tool-schedule-test--create-event nil nil t)))
        (should (eq 'error (plist-get result :status)))
        (should (string-search "needs a working public-address connection guard" (plist-get result :result)))))
    (should-not niwa-pq-test--driven)
    (should-not (niwa-workspace-schedule-list workspace)))

  :doc "a discoverable WebFetch blocks approval for both event and timed schedules"
  (niwa-tool-schedule-test--with-workspace-card '(allow-once)
    (niwa-define-preset ws-web-base :tools ((:discoverable (:tool "WebFetch"))))
    (niwa-define-preset ws-web :parents (ws-web-base))
    (let ((result (niwa-tool-schedule-test--create-event "ws-web")))
      (should (eq 'error (plist-get result :status)))
      (should (string-search "WebFetch" (plist-get result :result)))
      (should-not niwa-pq-test--driven)
      (should-not (niwa-workspace-schedule-list workspace)))
    (let ((result (niwa-tool-schedule-test--call
                   "(Schedule :action \"create\" :target \"workspace\" :preset \"ws-web\" :name \"Timed\" :note \"Report.\" :when \"every 1d\")")))
      (should (eq 'error (plist-get result :status)))
      (should (string-search "WebFetch" (plist-get result :result)))
      (should-not niwa-pq-test--driven)))

  :doc "Emacs schedule approval cannot grant either signed ceiling"
  (niwa-tool-schedule-test--with-workspace-card '(allow-once)
    (dolist (ceiling '("apply" "operate"))
      (let ((result (niwa-tool-schedule-test--create-event nil nil nil ceiling)))
        (should (eq 'error (plist-get result :status)))
        (should (string-search "Emacs approval stops at propose" (plist-get result :result))))
      (let ((err (should-error
                  (niwa-workspace-schedule-check-event-approval (list :event (list :ceiling ceiling)))
                  :type 'user-error)))
        (should (string-search "enrolled device must sign" (error-message-string err)))))
    (should-not niwa-pq-test--driven)
    (should-not (niwa-workspace-schedule-list workspace)))

  :doc "event cards distinguish the engine, sandbox, preset and dispatcher backend failures"
  (niwa-tool-schedule-test--with-workspace-card nil
    (niwa-claude-code-register)
    (gptel-make-openai-oauth "login" :models '(ws-login))
    (gptel-make-openai "other" :key "test" :models '(ws-other))
    (let ((check (lambda (result reason)
                   (should (eq 'error (plist-get result :status)))
                   (should (string-search reason (plist-get result :result))))))
      ;; Inject the runtime verdict; the broker harness checks the real pair.
      (cl-letf (((symbol-function 'niwa-claude-code-self-test-runtime-commands)
                 (lambda () '("fixture-cli" "fixture-adapter")))
                ((symbol-function 'niwa-claude-code-require-tested-runtime)
                 (lambda (_) (user-error "Stale Claude Code self-test"))))
        (funcall check (niwa-tool-schedule-test--create-event nil "Claude Code:sonnet")
                 "Stale Claude Code self-test"))
      (funcall check (niwa-tool-schedule-test--create-event nil "other:ws-other") "not on the dispatcher backend")
      (let ((niwa-dispatcher-backend "login"))
        (funcall check (niwa-tool-schedule-test--create-event nil "login:ws-login") "subscription login"))
      (let ((niwa-dispatcher-backend nil))
        (funcall check (niwa-tool-schedule-test--create-event) "set niwa-dispatcher-backend"))
      (let ((niwa-preset-extra-tool-specs '((ws-report (:tool ("niwa-web" "WebSearch"))))))
        (funcall check (niwa-tool-schedule-test--create-event) "niwa-web/WebSearch without a read-policy mapping"))
      (niwa-tool--register-wrap
       :source (gptel-make-tool :function #'ignore :name "Probe"
                                :category "mcp-test" :description "Unsupported probe")
       :category-override "mcp-test")
      (let ((niwa-preset-extra-tool-specs '((ws-report (:tool ("mcp-test" "Probe"))))))
        (funcall check (niwa-tool-schedule-test--create-event) "mcp-test/Probe without a read-policy mapping"))
      (cl-letf (((symbol-function 'niwa-sandbox-read-restriction-probe)
                 (lambda (workdir)
                   (should (equal (directory-file-name workdir) root))
                   '(:available nil :reason "bubblewrap missing"))))
        (funcall check (niwa-tool-schedule-test--create-event) "bubblewrap missing"))
      (should-not niwa-pq-test--driven)
      (should-not (niwa-workspace-schedule-list workspace))))

  :doc "a launch rechecks the approved backend and pauses once across threads"
  (niwa-tool-schedule-test--with-workspace-card '(allow-once)
    (let* ((state (make-temp-file "niwa-schedule-notice-state-" t))
           (niwa-dispatcher-inbox-directory (file-name-concat state "inbox"))
           (process-environment (copy-sequence process-environment))
           (thread "github:octo/project:1"))
      (unwind-protect
          (progn
            (setenv "XDG_STATE_HOME" state)
            (should (eq 'success (plist-get (niwa-tool-schedule-test--create-event) :status)))
            (let* ((entry (car (niwa-workspace-schedule-list workspace)))
                   (id (plist-get entry :id))
                   (backend (gptel-get-backend "ws-models")))
              (niwa-dispatcher-update-record thread
                                             (lambda (_) (list :version 1 :thread thread :state 'open)))
              (should (niwa-dispatcher-check-launch workspace thread entry))
              (setf (gptel-backend-key backend) nil)
              (should-not (niwa-dispatcher-check-launch workspace thread entry))
              (should (eq 'paused (plist-get (niwa-workspace-schedule-get workspace id) :status)))
              (let* ((notices (niwa-notice-store-list root))
                     (notice (car notices))
                     (causes (plist-get notice :causes))
                     (key (plist-get (car causes) :key)))
                (should (= 1 (length notices) (length causes)))
                (should (string-search "Gateway model route is down" (plist-get (car causes) :text)))
                (should (equal key (cdr (assoc (cons root id)
                                               (plist-get (niwa-dispatcher-read-record thread)
                                                          :support-pauses)))))
                (niwa-notice-store-mark-seen root (plist-get notice :id))
                (should-not (niwa-dispatcher-check-launch workspace "github:octo/project:2" entry))
                (should (= 1 (length (niwa-notice-store-list root)))))))
        (delete-directory state t))))

  :doc "an approved Claude Code assignment pauses once when its self-test becomes stale"
  (niwa-tool-schedule-test--with-workspace-card '(allow-once)
    (niwa-claude-code-register)
    (let* ((state (make-temp-file "niwa-schedule-acp-state-" t))
           (niwa-dispatcher-inbox-directory (file-name-concat state "inbox"))
           (process-environment (copy-sequence process-environment))
           (thread "github:octo/project:1")
           stale)
      (unwind-protect
          (progn
            (setenv "XDG_STATE_HOME" state)
            ;; Change the runtime verdict, not the card, preset or launch check.
            (cl-letf (((symbol-function 'niwa-claude-code-self-test-runtime-commands)
                       (lambda () '("fixture-cli" "fixture-adapter")))
                      ((symbol-function 'niwa-claude-code-require-tested-runtime)
                       (lambda (_)
                         (when stale (user-error "Stale Claude Code self-test"))
                         '("fixture-socket")))
                      ((symbol-function 'niwa-claude-code-isolation-check-socket) #'ignore))
              (should (eq 'success (plist-get (niwa-tool-schedule-test--create-event nil "Claude Code:sonnet") :status)))
              (should (= 1 (length niwa-pq-test--driven)))
              (let* ((entry (car (niwa-workspace-schedule-list workspace)))
                     (id (plist-get entry :id)))
                (niwa-dispatcher-update-record thread
                                               (lambda (_) (list :version 1 :thread thread :state 'open)))
                (should (niwa-dispatcher-check-launch workspace thread entry))
                (setq stale t)
                (should-not (niwa-dispatcher-check-launch workspace thread entry))
                (should-not (niwa-dispatcher-check-launch workspace thread entry))
                (should (eq 'paused (plist-get (niwa-workspace-schedule-get workspace id) :status)))
                (let* ((notices (niwa-notice-store-list root))
                       (causes (plist-get (car notices) :causes)))
                  (should (= 1 (length notices) (length causes)))
                  (should (string-search "Stale Claude Code self-test" (plist-get (car causes) :text)))))))
        (delete-directory state t))))

  :doc "a scan recovers one support notice across all durable write boundaries"
  (dolist (stage '(intent pause notice ack edit resume delete))
    (ert-info ((format "Interrupted at %s" stage))
      (niwa-tool-schedule-test--with-workspace-card '(allow-once allow-once)
        (let* ((state (make-temp-file "niwa-pause-outbox-" t))
               (process-environment (copy-sequence process-environment))
               (niwa-dispatcher-inbox-directory (file-name-concat state "inbox"))
               (niwa-dispatcher--started nil)
               (niwa-dispatcher-unattended nil)
               (thread "github:octo/project:1")
               (commit (symbol-function 'niwa-dispatcher--commit-record))
               (run (symbol-function 'niwa-session-control-fs-run-program))
               (add (symbol-function 'niwa-notice-store-add)))
          (unwind-protect
              (progn
                (setenv "XDG_STATE_HOME" state)
                (should (eq 'success (plist-get (niwa-tool-schedule-test--create-event) :status)))
                (let* ((entry (car (niwa-workspace-schedule-list workspace)))
                       (id (plist-get entry :id))
                       (backend (gptel-get-backend "ws-models")))
                  (niwa-dispatcher-update-record thread
                                                 (lambda (_) (list :version 1 :thread thread :state 'open)))
                  (setf (gptel-backend-key backend) nil)
                  (cl-letf (((symbol-function 'niwa-dispatcher--commit-record)
                             (lambda (&rest args)
                               (let ((saved (apply commit args)))
                                 (when (if (plist-get saved :support-pause-outbox)
                                           (memq stage '(intent edit)) (eq stage 'ack))
                                   (error "Injected interruption"))
                                 saved)))
                            ((symbol-function 'niwa-session-control-fs-run-program)
                             (lambda (operations &rest args)
                               (prog1 (apply run operations args)
                                 (when (and (memq stage '(pause resume delete))
                                            (seq-some (lambda (op)
                                                        (and (eq 'write (plist-get op :op))
                                                             (string-suffix-p "/schedule.eld" (plist-get op :path))))
                                                      operations))
                                   (error "Injected interruption")))))
                            ((symbol-function 'niwa-notice-store-add)
                             (lambda (&rest args)
                               (prog1 (apply add args)
                                 (when (eq stage 'notice) (error "Injected interruption"))))))
                    (should (equal '(error "Injected interruption")
                                   (should-error (niwa-dispatcher-check-launch workspace thread entry)))))
                  (should (eq (if (memq stage '(intent edit)) 'active 'paused)
                              (plist-get (niwa-workspace-schedule-get workspace id) :status)))
                  (should (eq (and (memq stage '(notice ack)) t) (and (niwa-notice-store-list root) t)))
                  (setf (gptel-backend-key backend) "test")
                  (pcase stage
                    ('edit (niwa-workspace-schedule-update workspace id
                                                          (lambda (current) (plist-put current :name "Changed"))))
                    ('resume
                     (should (eq 'success (plist-get (niwa-tool-schedule-test--call
                                                     (format "(Schedule :action \"change\" :id %S :paused :json-false)" id))
                                                     :status))))
                    ('delete (niwa-workspace-schedule-delete workspace id)))
                  (let ((before (niwa-workspace-schedule-get workspace id)))
                    (dotimes (_ 2) (niwa-dispatcher-scan))
                    (if (memq stage '(edit resume delete))
                        (should (equal before (niwa-workspace-schedule-get workspace id)))
                      (should (eq 'paused (plist-get (niwa-workspace-schedule-get workspace id) :status)))))
                  (let* ((notices (niwa-notice-store-list root))
                         (causes (plist-get (car notices) :causes)))
                    (should (= 1 (length notices) (length causes)))
                    (should (string-search "Gateway model route is down" (plist-get (car causes) :text))))
                  (should-not (plist-get (niwa-dispatcher-read-record thread) :support-pause-outbox))))
            (delete-directory state t))))))

  :doc "a launch pauses once when the approved web guard is no longer available"
  (niwa-tool-schedule-test--with-workspace-card '(allow-once)
    (let* ((state (make-temp-file "niwa-schedule-web-guard-state-" t))
           (niwa-dispatcher-inbox-directory (file-name-concat state "inbox"))
           (process-environment (copy-sequence process-environment))
           (thread "github:octo/project:1"))
      (unwind-protect
          (progn
            (setenv "XDG_STATE_HOME" state)
            (cl-letf (((symbol-function 'niwa-web-guard-available-p) #'always))
              (should (eq 'success (plist-get (niwa-tool-schedule-test--create-event nil nil t) :status))))
            (let* ((entry (car (niwa-workspace-schedule-list workspace)))
                   (id (plist-get entry :id)))
              (niwa-dispatcher-update-record thread
                                             (lambda (_) (list :version 1 :thread thread :state 'open)))
              (cl-letf (((symbol-function 'niwa-web-guard-available-p) #'ignore))
                (should-not (niwa-dispatcher-check-launch workspace thread entry))
                (should-not (niwa-dispatcher-check-launch workspace thread entry)))
              (should (eq 'paused (plist-get (niwa-workspace-schedule-get workspace id) :status)))
              (let* ((notices (niwa-notice-store-list root))
                     (causes (plist-get (car notices) :causes)))
                (should (= 1 (length notices) (length causes)))
                (should (string-search "public-address connection guard" (plist-get (car causes) :text))))))
        (delete-directory state t))))

  :doc "a launch pauses propose once when the agent's approved fork disappears"
  (niwa-tool-schedule-test--with-workspace-card '(allow-once)
    (let* ((niwa-dispatcher-dedicated-execution-host t)
           (state (make-temp-file "niwa-schedule-fork-state-" t))
           (niwa-dispatcher-inbox-directory (file-name-concat state "inbox"))
           (process-environment (copy-sequence process-environment))
           (thread "github:octo/project:1")
           (ready t))
      (unwind-protect
          (cl-letf (((symbol-function 'niwa-propose-check)
                     (lambda (_)
                       (if ready '(:ok t :account "review-agent" :account-id 42)
                         '(:reason fork-missing :message "The agent's fork is missing."
                           :fix "Provision a same-named fork in the agent account.")))))
            (setenv "XDG_STATE_HOME" state)
            (should (eq 'success (plist-get (niwa-tool-schedule-test--create-event nil nil nil "propose") :status)))
            (let* ((entry (car (niwa-workspace-schedule-list workspace)))
                   (id (plist-get entry :id)))
              (niwa-dispatcher-update-record thread
                                             (lambda (_) (list :version 1 :thread thread :state 'open)))
              (should (niwa-dispatcher-check-launch workspace thread entry))
              (setq ready nil)
              (should-not (niwa-dispatcher-check-launch workspace thread entry))
              (should-not (niwa-dispatcher-check-launch workspace "github:octo/project:2" entry))
              (let ((current (niwa-workspace-schedule-get workspace id))
                    (notices (niwa-notice-store-list root)))
                (should (eq 'paused (plist-get current :status)))
                (should (equal "propose" (plist-get (plist-get current :event) :ceiling)))
                (should (= 1 (length notices)))
                (let ((causes (plist-get (car notices) :causes)))
                  (should (= 1 (length causes)))
                  (should (string-search "The agent's fork is missing" (plist-get (car causes) :text)))))))
        (delete-directory state t))))

  :doc "event changes need current owner approval and refuse to overwrite a concurrent change"
  (let ((niwa-permission-reviewer 'auto)
        (niwa-workspace-schedule-owner-author-ids '(("github" . "1234")))
        concurrent-change)
    (niwa-tool-schedule-test--with-workspace-card
        (lambda (number _card)
          (when (= number 3) (funcall concurrent-change))
          '(allow-once))
      (let* ((created (niwa-tool-schedule-test--call
                       "(Schedule :action \"create\" :target \"workspace\" :preset \"ws-report\" :name \"Triage\" :note \"Report.\" :event '(:source \"github\" :repositories [\"octo/project\"] :kinds [\"pr_opened\"] :senders [\"owner\"]))"))
             (entry (car (niwa-workspace-schedule-list workspace)))
             (id (plist-get entry :id))
             (change (format "(Schedule :action \"change\" :id %S :paused :json-false :event '(:source \"github\" :repositories [\"octo/other\"] :kinds [\"pr_updated\"] :senders [\"owner\"]))" id)))
        (should (eq 'success (plist-get created :status)))
        (let ((paused (niwa-tool-schedule-test--call
                       (format "(Schedule :action \"change\" :id %S :paused t)" id))))
          (should (eq 'success (plist-get paused :status)))
          (should (string-search "paused" (nth 1 (niwa-tool-schedule-test--card-texts))))
          (should (eq 'paused (plist-get (niwa-workspace-schedule-get workspace id) :status))))
        (setq concurrent-change
              (lambda ()
                (niwa-workspace-schedule-update
                 workspace id (lambda (current) (plist-put current :name "Already changed")))))
        (let* ((result (niwa-tool-schedule-test--call change))
               (current (niwa-workspace-schedule-get workspace id)))
          (should (= 3 (length niwa-pq-test--driven)))
          (should (string-search "octo/other" (nth 2 (niwa-tool-schedule-test--card-texts))))
          (should (eq 'error (plist-get result :status)))
          (should (string-search "changed while awaiting approval" (plist-get result :result)))
          (should (equal "Already changed" (plist-get current :name)))
          (should (equal (plist-get entry :event) (plist-get current :event))))
        (should (eq 'success (plist-get (niwa-tool-schedule-test--call change) :status)))
        (let ((current (niwa-workspace-schedule-get workspace id)))
          (should (eq 'active (plist-get current :status)))
          (should (equal ["octo/other"] (plist-get (plist-get current :event) :repositories)))
          (should-not (plist-member current :due))))))

  :doc "creating a workspace schedule in Full Access still shows the card, and approving stores it"
  (niwa-tool-schedule-test--with-workspace-card '(allow-once)
    (setf (niwa-session-permission-mode session) 'full-auto)
    (let* ((outcome (niwa-tool-schedule-test--call
                     "(Schedule :action \"create\" :target \"workspace\" :name \"Triage\" :when \"0 7 * * 1-5\" :note \"Triage new issues; Notify only release blockers.\")"))
           (stored (car (niwa-workspace-schedule-list workspace)))
           (card (car (niwa-tool-schedule-test--card-texts))))
      (should (eq 'success (plist-get outcome :status)))
      (should (= 1 (length niwa-pq-test--driven)))
      (dolist (text '("Triage" "Weekdays at 07:00 Europe/Berlin" "2026-11-23T07:00:00+01:00" "niwa-implement"
                      "ws-models:ws-main" "low" "full-auto"
                      "Triage new issues; Notify only release blockers."
                      "previous run" "never"))
        (ert-info (text) (should (string-search text card))))
      (should-not (string-search "Escalation" card))
      (should (equal '(:model-provider "ws-models:ws-main" :reasoning-effort low
                                       :permission-mode full-auto)
                     (plist-get stored :policy)))
      (should (eq 'niwa-implement (plist-get stored :preset)))
      (should-not (plist-get stored :expires-at))
      (let ((result (json-parse-string (plist-get outcome :result) :object-type 'plist)))
        (should (equal (plist-get stored :id) (plist-get (plist-get result :created) :id)))
        (should (equal "Europe/Berlin" (plist-get result :time_zone)))
        (should (equal "2026-11-20T13:00:00+01:00" (plist-get result :now))))))

  :doc "a mode above the creating session's is flagged, and denying creates nothing"
  (niwa-tool-schedule-test--with-workspace-card '(deny-once)
    (let ((outcome (niwa-tool-schedule-test--call
                    "(Schedule :action \"create\" :target \"workspace\" :name \"Nightly\" :when \"every 1d\" :note \"Run the slow suite.\" :permission_mode \"full-auto\" :model \"ws-models:ws-cheap\")")))
      (should-not (eq 'success (plist-get outcome :status)))
      (should (string-search "declined" (plist-get outcome :result)))
      (should (string-search "Escalation: ask -> full-auto"
                             (car (niwa-tool-schedule-test--card-texts))))
      (should-not (niwa-workspace-schedule-list workspace))
      (should-not niwa-schedule--workspaces)))

  :doc "every change shows a new card that flags an escalation; denial leaves the schedule unchanged"
  (niwa-tool-schedule-test--with-workspace-card
      (lambda (number _card) (if (= number 2) '(deny-once) '(allow-once)))
    (let* ((created (niwa-tool-schedule-test--call
                     "(Schedule :action \"create\" :target \"workspace\" :name \"Triage\" :when \"0 7 * * 1-5\" :note \"Triage.\")"))
           (id (plist-get (car (niwa-workspace-schedule-list workspace)) :id))
           (before (niwa-workspace-schedule-get workspace id)))
      (should (eq 'success (plist-get created :status)))
      (let ((denied (niwa-tool-schedule-test--call
                     (format "(Schedule :action \"change\" :id %S :permission_mode \"full-auto\")" id))))
        (should-not (eq 'success (plist-get denied :status)))
        (should (string-search "Escalation: ask -> full-auto"
                               (nth 1 (niwa-tool-schedule-test--card-texts))))
        (should (equal before (niwa-workspace-schedule-get workspace id))))
      (let ((changed (niwa-tool-schedule-test--call
                      (format "(Schedule :action \"change\" :id %S :note \"Triage and label.\" :when \"0 8 * * 1-5\")" id)))
            (after (niwa-workspace-schedule-get workspace id)))
        (should (eq 'success (plist-get changed :status)))
        (should (= 3 (length niwa-pq-test--driven)))
        (should (string-search "Triage and label." (nth 2 (niwa-tool-schedule-test--card-texts))))
        (should (equal "Triage and label." (plist-get after :prompt)))
        (should (equal "2026-11-23T08:00:00+01:00"
                       (niwa-schedule-format-time (plist-get after :due))))
        (should (equal (plist-get before :policy) (plist-get after :policy))))))

  :doc "at capacity, a creation or a change reactivating a finished schedule fails before any card"
  (niwa-tool-schedule-test--with-workspace-card (lambda (_number _card) '(allow-once))
    (let ((niwa-workspace-schedule-max 1))
      (niwa-tool-schedule-test--call
       "(Schedule :action \"create\" :target \"workspace\" :name \"Once\" :when \"30m\" :note \"Once.\")")
      (let ((id (plist-get (car (niwa-workspace-schedule-list workspace)) :id)))
        (niwa-workspace-schedule-update
         workspace id (lambda (entry) (plist-put (plist-put entry :status 'finished) :due nil)))
        (niwa-tool-schedule-test--call
         "(Schedule :action \"create\" :target \"workspace\" :name \"Triage\" :when \"0 7 * * 1-5\" :note \"Triage.\")")
        (should (= 2 (length niwa-pq-test--driven)))
        (dolist (expression (list (format "(Schedule :action \"change\" :id %S :when \"1h\")" id)
                                  "(Schedule :action \"create\" :target \"workspace\" :name \"More\" :when \"1h\" :note \"More.\")"))
          (ert-info (expression)
            (let ((outcome (niwa-tool-schedule-test--call expression)))
              (should-not (eq 'success (plist-get outcome :status)))
              (should (string-search "already has 1" (plist-get outcome :result))))))
        (should (= 2 (length niwa-pq-test--driven)))
        (should (eq 'finished (plist-get (niwa-workspace-schedule-get workspace id) :status))))))

  :doc "a change can remove an expiry, and the card shows it"
  (niwa-tool-schedule-test--with-workspace-card (lambda (_number _card) '(allow-once))
    (niwa-tool-schedule-test--call
     "(Schedule :action \"create\" :target \"workspace\" :name \"Triage\" :when \"0 7 * * 1-5\" :note \"Triage.\" :expires \"30d\")")
    (let ((id (plist-get (car (niwa-workspace-schedule-list workspace)) :id)))
      (should (plist-get (niwa-workspace-schedule-get workspace id) :expires-at))
      (should (eq 'success (plist-get (niwa-tool-schedule-test--call
                                       (format "(Schedule :action \"change\" :id %S :expires \"never\")" id))
                                      :status)))
      (let ((card (nth 1 (niwa-tool-schedule-test--card-texts))))
        (should (string-search "expires-at" card))
        (should (string-search "never" card)))
      (should-not (plist-get (niwa-workspace-schedule-get workspace id) :expires-at))))

  :doc "list shows workspace schedules beside wake-ups, and cancel deletes one without a card"
  (niwa-tool-schedule-test--with-workspace-card '(allow-once)
    (niwa-tool-schedule-test--call
     "(Schedule :action \"create\" :when \"20m\" :note \"wake-up\")")
    (niwa-tool-schedule-test--call
     "(Schedule :action \"create\" :target \"workspace\" :name \"Triage\" :when \"0 7 * * 1-5\" :note \"Triage.\")")
    (let* ((listed (json-parse-string
                    (plist-get (niwa-tool-schedule-test--call "(Schedule :action \"list\")")
                               :result)
                    :object-type 'plist :array-type 'list))
           (entries (plist-get listed :schedules))
           (workspace-entry (cadr entries)))
      (should (equal '("session" "workspace")
                     (mapcar (lambda (entry) (plist-get entry :target)) entries)))
      (should (equal "Triage" (plist-get workspace-entry :name)))
      (should (equal "ask" (plist-get workspace-entry :permission_mode)))
      (should (eq 'success
                  (plist-get (niwa-tool-schedule-test--call
                              (format "(Schedule :action \"cancel\" :id %S)"
                                      (plist-get workspace-entry :id)))
                             :status)))
      (should (= 1 (length niwa-pq-test--driven)))
      (should-not (niwa-workspace-schedule-list workspace))))

  :doc "an id that is not a canonical workspace schedule key never reaches the store"
  (niwa-tool-schedule-test--with-workspace-card '(allow-once)
    (niwa-tool-schedule-test--call
     "(Schedule :action \"create\" :target \"workspace\" :name \"Triage\" :when \"0 7 * * 1-5\" :note \"Triage.\")")
    (let* ((stored (car (niwa-workspace-schedule-list workspace)))
           (store (niwa-workspace-schedule--path workspace))
           (decoy (file-name-concat (niwa-workspace-state-dir workspace) "decoy"))
           (alias (file-name-concat store "s-aaaaaa")))
      ;; A schedule record outside the store, and one filed under another id.
      (copy-directory (file-name-concat store (plist-get stored :id)) decoy)
      (copy-directory (file-name-concat store (plist-get stored :id)) alias)
      (dolist (id (list "s-123456/../../decoy" "../decoy" "s-ABCDEF"))
        (ert-info (id)
          (dolist (action '("cancel" "change"))
            (let ((outcome (niwa-tool-schedule-test--call
                            (format "(Schedule :action %S :id %S :note \"x\")" action id))))
              (should-not (eq 'success (plist-get outcome :status)))))))
      (should (file-directory-p decoy))
      (should-not (niwa-workspace-schedule-get workspace "s-aaaaaa"))
      (should (equal (list stored) (niwa-workspace-schedule-list workspace)))
      (should (= 1 (length niwa-pq-test--driven))))))

(provide 'test-niwa-tool-schedule)
;;; test-niwa-tool-schedule.el ends here
