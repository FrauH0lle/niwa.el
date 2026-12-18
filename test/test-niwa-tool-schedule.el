;;; test-niwa-tool-schedule.el --- schedule tool through the pipeline -*- lexical-binding: t -*-

;;; Commentary:
;; One-shot wake-ups created, changed and cancelled through the pipeline, with the
;; clock injected and persistence read back through the session codec.

;;; Code:

(require 'niwa)
(require 'niwa-schedule)
(require 'niwa-tool-schedule)
(require 'niwa-tools)
(require 'niwa-pipeline)
(require 'niwa-session-codec)
(require 'niwa-workspace-identity)
(require 'niwa-workspace-schedule)

(require 'niwa-presets)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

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
                   '((("niwa" "schedule") . "schedule wake-ups")))
             ,@body))
       (kill-buffer buffer)
       ;; A closed session's pending wake-ups stay scheduled; forget them.
       (setq niwa-schedule--closed nil)
       (niwa-schedule--rearm)
       (should-not niwa-schedule--timer)
       (set-time-zone-rule zone)
       (delete-directory root t))))

(defun niwa-tool-schedule-test--call (expression)
  "Run schedule EXPRESSION through the pipeline and return its outcome."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome
     (niwa-tool-get "schedule") (lambda (value) (setq outcome value))
     (cdr (read expression)))
    ;; Nested calls run from timers after the dispatch binding unwinds.
    (let ((niwa-tools--current-engine nil))
      (niwa-test--await 5 "schedule did not answer" outcome))
    outcome))

(defun niwa-tool-schedule-test--created (expression)
  "Return the created entry from a successful schedule EXPRESSION."
  (let ((outcome (niwa-tool-schedule-test--call expression)))
    (should (eq 'success (plist-get outcome :status)))
    (plist-get (json-parse-string (plist-get outcome :result) :object-type 'plist) :created)))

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
                     "(schedule :action \"create\" :when \"20m\" :note \"Check CI; tell the user only if it failed\")"))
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

  :doc "stores a wake-up's model and effort, reports overrides and rejects bad ones"
  (niwa-tool-schedule-test--with-request
    (put 'schedule-test-cheap :reasoning-effort '(member low high))
    (gptel-make-openai "schedule-models" :key "test"
                       :models '(schedule-test-cheap schedule-test-main))
    (setq-local gptel-backend (gptel-get-backend "schedule-models")
                gptel-model 'schedule-test-main)
    (let ((outcome (niwa-tool-schedule-test--call
                    "(schedule :action \"create\" :when \"20m\" :note \"poll\" :model \"schedule-models:schedule-test-cheap\" :effort \"low\")"))
          (entry (car (niwa-session-schedules session))))
      (ert-info ((format "%S" outcome))
        (should (eq 'success (plist-get outcome :status))))
      (should (string-search "\"model\":\"schedule-models:schedule-test-cheap\"" (plist-get outcome :result)))
      (should (string-search "\"effort\":\"low\"" (plist-get outcome :result)))
      (should (equal '("schedule-models:schedule-test-cheap" "low")
                     (list (plist-get entry :model) (plist-get entry :effort))))
      (should (equal (niwa-session-schedules session)
                     (niwa-tool-schedule-test--persisted root session))))
    (let ((same (niwa-tool-schedule-test--created
                 "(schedule :action \"create\" :when \"1h\" :note \"same\" :model \"schedule-models:schedule-test-main\")")))
      (should-not (plist-member same :model)))
    (dolist (case '(("(schedule :action \"create\" :when \"5m\" :note \"x\" :model \"schedule-models:missing\")" . "not registered")
                    ("(schedule :action \"create\" :when \"5m\" :note \"x\" :model \"schedule-models:schedule-test-cheap\" :effort \"extreme\")" . "unsupported")
                    ("(schedule :action \"create\" :when \"5m\" :note \"x\" :effort \"low\")" . "does not support")))
      (ert-info ((car case))
        (let ((outcome (niwa-tool-schedule-test--call (car case))))
          (should-not (eq 'success (plist-get outcome :status)))
          (should (string-search (cdr case) (plist-get outcome :result))))))
    (should (= 2 (length (niwa-session-schedules session)))))

  :doc "creation reports a tier's resolved model and effort only where they differ from the session's"
  (niwa-tool-schedule-test--with-request
    (put 'schedule-test-cheap :reasoning-effort '(member low high))
    (gptel-make-openai "schedule-models" :key "test"
                       :models '(schedule-test-cheap schedule-test-main))
    (setq-local gptel-backend (gptel-get-backend "schedule-models")
                gptel-model 'schedule-test-main
                gptel-reasoning-effort nil)
    (let ((niwa-model-tiers '((fast :provider "schedule-models:schedule-test-cheap" :effort low)
                                 (strong))))
      (let ((entries (mapcar #'niwa-tool-schedule-test--created
                             '("(schedule :action \"create\" :when \"20m\" :note \"cheap\" :model \"fast\")"
                               "(schedule :action \"create\" :when \"1h\" :note \"same\" :model \"strong\")"))))
        (should (equal '(("schedule-models:schedule-test-cheap" "low") (nil nil))
                       (mapcar (lambda (entry) (list (plist-get entry :model) (plist-get entry :effort)))
                               entries))))))

  :doc "accepts an absolute local time and an expiry after it"
  (niwa-tool-schedule-test--with-request
    (let ((outcome (niwa-tool-schedule-test--call
                    "(schedule :action \"create\" :when \"2026-11-21 10:00\" :note \"Push the release branch\" :expires \"2026-11-21 12:00\")"))
          (entry (car (niwa-session-schedules session))))
      (should (eq 'success (plist-get outcome :status)))
      ;; 2026-11-21T09:00:00Z and 11:00:00Z.
      (should (= 1795251600 (plist-get entry :due)))
      (should (= 1795258800 (plist-get entry :expires-at)))))

  :doc "a recurring wake-up persists its timing and expires after 7 days by default"
  (niwa-tool-schedule-test--with-request
    (let* ((outcome (niwa-tool-schedule-test--call
                     "(schedule :action \"create\" :when \"every 20m\" :note \"Babysit PR 412\")"))
           (cron (niwa-tool-schedule-test--call
                  "(schedule :action \"create\" :when \"0 9 * * 1-5\" :note \"Morning summary\" :expires \"30d\")"))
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
    (dolist (case '(("(schedule :action \"create\" :when \"every 30s\" :note \"x\")" . "at least one minute")
                    ("(schedule :action \"create\" :when \"0 9 * * MON\" :note \"x\")" . "names")
                    ("(schedule :action \"create\" :when \"every 1h\" :note \"x\" :expires \"31d\")" . "30 days")
                    ("(schedule :action \"create\" :when \"20m\" :note \"x\" :expires \"every 1h\")" . "expiry")))
      (ert-info ((car case))
        (let ((outcome (niwa-tool-schedule-test--call (car case))))
          (should-not (eq 'success (plist-get outcome :status)))
          (should (string-search (cdr case) (plist-get outcome :result))))))
    (should-not (niwa-session-schedules session)))

  :doc "invalid timing, a past time, a blank note, a late expiry and a 51st wake-up are tool errors"
  (niwa-tool-schedule-test--with-request
    (dolist (case '(("(schedule :action \"create\" :when \"soon\" :note \"x\")" . "Unrecognized")
                    ("(schedule :action \"create\" :when \"0m\" :note \"x\")" . "positive")
                    ("(schedule :action \"create\" :when \"2026-11-20 12:59\" :note \"x\")" . "not in the future")
                    ("(schedule :action \"create\" :when \"20m\" :note \"  \")" . "blank")
                    ("(schedule :action \"create\" :when \"20m\" :note \"x\" :expires \"10m\")" . "expiry")
                    ("(schedule :action \"cancel\" :id \"w-missing\")" . "No schedule")))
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
                    "(schedule :action \"create\" :when \"20m\" :note \"one too many\")")))
      (should (string-search "50 pending" (plist-get outcome :result)))
      (should (= 50 (length (niwa-session-schedules session))))))

  :doc "rejects listing and cancels only the wake-up named by its creation receipt"
  (niwa-tool-schedule-test--with-request
    (let* ((created (niwa-tool-schedule-test--call
                     "(schedule :action \"create\" :when \"20m\" :note \"first\")"))
           (receipt (json-parse-string (plist-get created :result) :object-type 'plist))
           (first (plist-get receipt :created)))
      (should (equal "2026-11-20T13:00:00+01:00" (plist-get receipt :now)))
      (niwa-tool-schedule-test--call
       "(schedule :action \"create\" :when \"1h\" :note \"second\")")
      (should (eq 'error (plist-get (niwa-tool-schedule-test--call "(schedule :action \"list\")") :status)))
      (should (equal '("first" "second")
                     (mapcar (lambda (entry) (plist-get entry :note))
                             (niwa-tool-schedule-test--persisted root session))))
      (should (eq 'success
                  (plist-get (niwa-tool-schedule-test--call
                              (format "(schedule :action \"cancel\" :id %S)"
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
     "(schedule :action \"create\" :when \"20m\" :note \"first\" :expires \"1h\")")
    (let* ((id (plist-get (car (niwa-session-schedules session)) :id))
           (outcome (niwa-tool-schedule-test--call
                     (format "(schedule :action \"change\" :id %S :when \"1h\" :note \"second\" :expires \"2h\" :model \"schedule-models:schedule-test-cheap\" :effort \"low\")" id)))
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
       (format "(schedule :action \"change\" :id %S :expires \"never\")" id))
      (let ((changed (car (niwa-session-schedules session))))
        (should (equal '("second" nil "low")
                       (list (plist-get changed :note) (plist-get changed :expires-at)
                             (plist-get changed :effort))))
        (should (= (+ now 3600) (plist-get changed :due))))
      ;; Turning it into a repeat applies the default recurring expiry.
      (niwa-tool-schedule-test--call
       (format "(schedule :action \"change\" :id %S :when \"every 20m\")" id))
      (should (= (+ now (* 7 86400))
                 (plist-get (car (niwa-session-schedules session)) :expires-at)))))

  :doc "a change is validated like a creation and leaves the wake-up as it was when refused"
  (niwa-tool-schedule-test--with-request
    (niwa-tool-schedule-test--call
     "(schedule :action \"create\" :when \"every 20m\" :note \"poll\")")
    (let* ((before (niwa-session-schedules session))
           (id (plist-get (car before) :id)))
      (dolist (case `((,(format "(schedule :action \"change\" :id %S :when \"every 30s\")" id) . "at least one minute")
                      (,(format "(schedule :action \"change\" :id %S :note \" \")" id) . "blank")
                      (,(format "(schedule :action \"change\" :id %S :expires \"31d\")" id) . "30 days")
                      (,(format "(schedule :action \"change\" :id %S :expires \"never\")" id) . "30 days")
                      (,(format "(schedule :action \"change\" :id %S :model \"nobody:none\")" id) . "not known")
                      ("(schedule :action \"change\" :id \"w-missing\" :note \"x\")" . "No pending wake-up")
                      ("(schedule :action \"change\" :note \"x\")" . "requires an id")))
        (ert-info ((car case))
          (let ((outcome (niwa-tool-schedule-test--call (car case))))
            (should-not (eq 'success (plist-get outcome :status)))
            (should (string-search (cdr case) (plist-get outcome :result))))))
      (should (equal before (niwa-session-schedules session)))
      (should (equal before (niwa-tool-schedule-test--persisted root session)))))

  :doc "the 30-day cap counts from creation, so changes cannot extend a recurring wake-up"
  (niwa-tool-schedule-test--with-request
    (niwa-tool-schedule-test--call
     "(schedule :action \"create\" :when \"every 5d\" :note \"poll\" :expires \"30d\")")
    (let* ((before (niwa-session-schedules session))
           (id (plist-get (car before) :id)))
      (setq now (+ now 86400))
      (let ((outcome (niwa-tool-schedule-test--call
                      (format "(schedule :action \"change\" :id %S :expires \"30d\")" id))))
        (should-not (eq 'success (plist-get outcome :status)))
        (should (string-search "30 days" (plist-get outcome :result))))
      (should (equal before (niwa-session-schedules session)))
      ;; A new timing without an expiry keeps the default within the cap.
      (niwa-tool-schedule-test--call
       (format "(schedule :action \"change\" :id %S :when \"every 1d\" :expires \"29d\")" id))
      (should (= (+ now (* 29 86400))
                 (plist-get (car (niwa-session-schedules session)) :expires-at))))))

(niwa-deftest niwa-tools-visibility/schedule ()
  ,test
  (test)
  :doc "schedule is offered to the root and refused to a child agent"
  (niwa-tool-schedule-test--with-request
    (should (funcall (niwa-tools-visibility fsm) "schedule"))
    (let ((niwa--agent-invocation
           (niwa-agent-invocation--create :path "/root/worker"
                                             :parent-session session)))
      (setq-local niwa--current-request nil)
      (should-not (funcall (niwa-tools-visibility niwa--agent-invocation)
                           "schedule"))
      (should-error (niwa-tool-schedule--handle
                     #'ignore '(:action "create" :when "20m" :note "x")))
      (should-not (niwa-session-schedules session)))))

(defmacro niwa-tool-schedule-test--with-workspace (&rest body)
  "Run BODY in a workspace schedule request.
The session runs on `ws-models:ws-main' at effort `low'; the standard
presets are registered.  `workspace' is the session's workspace."
  (declare (indent 0) (debug t))
  `(niwa-tool-schedule-test--with-request
     (let ((niwa-preset--registry niwa-preset--registry)
           (gptel--known-presets gptel--known-presets)
           (workspace (niwa-session-workspace session)))
       (niwa-tools-register)
       (niwa--define-presets)
       (put 'ws-main :reasoning-effort '(member low high))
       (gptel-make-openai "ws-models" :key "test" :models '(ws-main ws-cheap))
       (setq-local gptel-backend (gptel-get-backend "ws-models")
                   gptel-model 'ws-main
                   gptel-reasoning-effort 'low)
       (unwind-protect
           (progn ,@body)
         (setq niwa-schedule--workspaces nil)))))

(niwa-deftest niwa-tool-schedule--handle/workspace ()
  ,test
  (test)
  :doc "creating a workspace schedule stores its model policy directly"
  (niwa-tool-schedule-test--with-workspace
    (let* ((outcome (niwa-tool-schedule-test--call
                     "(schedule :action \"create\" :target \"workspace\" :name \"Triage\" :when \"0 7 * * 1-5\" :note \"Triage new issues.\")"))
           (stored (car (niwa-workspace-schedule-list workspace))))
      (should (eq 'success (plist-get outcome :status)))
      (should (equal '(:model-provider "ws-models:ws-main" :reasoning-effort low)
                     (plist-get stored :policy)))
      (should (eq 'niwa-minimal (plist-get stored :preset)))
      (should-not (plist-get stored :expires-at))
      (should (string-search (plist-get stored :id) (plist-get outcome :result)))))

  :doc "an explicit nil name is not an omitted workspace launch setting"
  (niwa-tool-schedule-test--with-workspace
    (dolist (key '(:preset :mode))
      (let ((outcome (niwa-tool-schedule-test--call
                      (format (concat "(schedule :action \"create\" :target \"workspace\" :name \"Check\" "
                                      ":when \"10m\" :note \"Check.\" %s \"nil\")") key))))
        (should-not (eq 'success (plist-get outcome :status)))
        (should-not (niwa-workspace-schedule-list workspace)))))

  :doc "change preserves the chosen preset on omission and refuses the literal nil without saving"
  (niwa-tool-schedule-test--with-workspace
    (let* ((created (niwa-tool-schedule-test--created
                     (concat "(schedule :action \"create\" :target \"workspace\" :name \"Check\" "
                             ":when \"10m\" :note \"Check.\" :preset \"niwa-standard\")")))
           (change (format "(schedule :action \"change\" :id %S" (plist-get created :id))))
      (should (eq 'success (plist-get (niwa-tool-schedule-test--call
                                       (concat change " :note \"Updated.\")")) :status)))
      (let ((stored (car (niwa-workspace-schedule-list workspace))))
        (should (eq 'niwa-standard (plist-get stored :preset)))
        (should (equal "Updated." (plist-get stored :prompt)))
        (let ((result (niwa-tool-schedule-test--call
                       (concat change " :note \"Refused.\" :preset \"nil\")"))))
          (should (string-search "Unknown preset nil" (plist-get result :result))))
        (should (equal (list stored) (niwa-workspace-schedule-list workspace))))))

  :doc "bound creation reports and stores the owner-named saved session ID"
  (niwa-tool-schedule-test--with-workspace
    (let* ((target (niwa-session-create "Build" workspace))
           (id (niwa-session-session-id target))
           (path (file-name-concat (niwa-session-artifacts-sessions-dir workspace) id)))
      (make-directory path t)
      (niwa-session-codec-write (file-name-concat path "session.meta.eld")
                               (niwa-session-codec-serialize target))
      (let* ((created (niwa-tool-schedule-test--created
                       (format (concat "(schedule :action \"create\" :target \"workspace\" :mode \"bound\" "
                                       ":name \"Follow CI\" :session_id %S :when \"every 20m\" :note \"Check CI\")") id)))
             (stored (car (niwa-workspace-schedule-list workspace))))
        (should (eq 'bound (plist-get stored :mode)))
        (should (equal id (plist-get stored :session-id)))
        (should (equal "bound" (plist-get created :mode)))
        (should (equal id (plist-get created :session_id))))))

  :doc "at capacity, a creation or a change reactivating a finished schedule fails"
  (niwa-tool-schedule-test--with-workspace
    (let ((niwa-workspace-schedule-max 1))
      (niwa-tool-schedule-test--call
       "(schedule :action \"create\" :target \"workspace\" :name \"Once\" :when \"30m\" :note \"Once.\")")
      (let ((id (plist-get (car (niwa-workspace-schedule-list workspace)) :id)))
        (niwa-workspace-schedule-update
         workspace id (lambda (entry) (plist-put (plist-put entry :status 'finished) :due nil)))
        (niwa-tool-schedule-test--call
         "(schedule :action \"create\" :target \"workspace\" :name \"Triage\" :when \"0 7 * * 1-5\" :note \"Triage.\")")
        (dolist (expression (list (format "(schedule :action \"change\" :id %S :when \"1h\")" id)
                                  "(schedule :action \"create\" :target \"workspace\" :name \"More\" :when \"1h\" :note \"More.\")"))
          (ert-info (expression)
            (let ((outcome (niwa-tool-schedule-test--call expression)))
              (should-not (eq 'success (plist-get outcome :status)))
              (should (string-search "already has 1" (plist-get outcome :result))))))
        (should (eq 'finished (plist-get (niwa-workspace-schedule-get workspace id) :status))))))

  :doc "a change can remove an expiry"
  (niwa-tool-schedule-test--with-workspace
    (niwa-tool-schedule-test--call
     "(schedule :action \"create\" :target \"workspace\" :name \"Triage\" :when \"0 7 * * 1-5\" :note \"Triage.\" :expires \"30d\")")
    (let ((id (plist-get (car (niwa-workspace-schedule-list workspace)) :id)))
      (should (plist-get (niwa-workspace-schedule-get workspace id) :expires-at))
      (should (eq 'success (plist-get (niwa-tool-schedule-test--call
                                       (format "(schedule :action \"change\" :id %S :expires \"never\")" id))
                                      :status)))
      (should-not (plist-get (niwa-workspace-schedule-get workspace id) :expires-at))))

  :doc "cancelling a workspace schedule leaves the session wake-up intact"
  (niwa-tool-schedule-test--with-workspace
    (let ((wake (niwa-tool-schedule-test--created
                 "(schedule :action \"create\" :when \"20m\" :note \"wake-up\")"))
          (workspace-entry (niwa-tool-schedule-test--created
                            "(schedule :action \"create\" :target \"workspace\" :name \"Triage\" :when \"0 7 * * 1-5\" :note \"Triage.\")")))
      (should (equal "session" (plist-get wake :target)))
      (should (equal "workspace" (plist-get workspace-entry :target)))
      (should (equal "Triage" (plist-get workspace-entry :name)))
      (should (eq 'success
                  (plist-get (niwa-tool-schedule-test--call
                              (format "(schedule :action \"cancel\" :id %S)"
                                      (plist-get workspace-entry :id)))
                             :status)))
      (should-not (niwa-workspace-schedule-list workspace))
      (should (equal (plist-get wake :id) (plist-get (car (niwa-session-schedules session)) :id)))))

  :doc "an id that is not a canonical workspace schedule key never reaches the store"
  (niwa-tool-schedule-test--with-workspace
    (niwa-tool-schedule-test--call
     "(schedule :action \"create\" :target \"workspace\" :name \"Triage\" :when \"0 7 * * 1-5\" :note \"Triage.\")")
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
                            (format "(schedule :action %S :id %S :note \"x\")" action id))))
              (should-not (eq 'success (plist-get outcome :status)))))))
      (should (file-directory-p decoy))
      (should-not (niwa-workspace-schedule-get workspace "s-aaaaaa"))
      (should (equal (list stored) (niwa-workspace-schedule-list workspace))))))

(provide 'test-niwa-tool-schedule)
;;; test-niwa-tool-schedule.el ends here
