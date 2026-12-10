;;; niwa-execution-telemetry.el -- Execution telemetry adapter -*- lexical-binding: t -*-

;;; Commentary:

;; Owns the opaque per-execution telemetry context, privacy-safe event
;; projection, sandbox summaries, Eask profiler recognition, and optional GNU
;; time resource capture.  The context retains live ownership provenance and
;; mutable aggregation cells, but never observes live process records.

;;; Code:

(eval-when-compile
  (require 'cl-lib))

;; `niwa-execution-target'
(autoload 'niwa-execution-target-native-path "niwa-execution-target")
(autoload 'niwa-execution-target-prefix "niwa-execution-target")
(autoload 'niwa-execution-target-remote-p "niwa-execution-target")

(require 'niwa-telemetry)
(require 'niwa-utilities)

(defconst niwa-execution-telemetry--audit-prop-keys
  '(:additional-read-count :additional-write-count
    :cache-identity :chunk-bytes :command-hash
    :duration-ms :exit-code :filesystem :lane :native-resource-capture
    :native-resource-report-bytes :network :output-bytes :output-limit
    :overlap-count :preparation-state :proc :protected-path-count :queue-depth
    :queue-duration-ms :reason-class :sandbox :termination :test-scope
    :timed-out :tty :workload :yield-time-ms)
  "Execution properties allowed in a side conversation's durable audit.")

(defvar niwa-execution-telemetry--resource-capture-claims
  (make-hash-table :test #'equal :weakness 'key)
  "Weak set of native resource report paths claimed by live runs.")

(cl-defstruct (niwa-execution-telemetry--context
               (:constructor niwa-execution-telemetry--context-create))
  "Private telemetry state for one execution."
  execution-id
  owner
  resource-report-path
  session
  span
  tool-use-id)

(cl-defun niwa-execution-telemetry-context-create
    (&key session execution-id tool-use-id owner span-event span-properties)
  "Create an opaque telemetry context for one execution."
  (niwa-execution-telemetry--context-create
   :execution-id execution-id
   :owner owner
   :session session
   :span (and span-event session
              (apply #'niwa-telemetry-start
                     session span-event span-properties))
   :tool-use-id tool-use-id))

(defun niwa-execution-telemetry-context-properties (context)
  "Return profiler properties currently available from CONTEXT."
  (when-let* ((report
               (niwa-execution-telemetry--context-resource-report-path
                context)))
    (append
     (list :native-resource-capture t
           :resource-report-relative-path
           (file-name-concat
            "diagnostics"
            (file-name-nondirectory
             (directory-file-name (file-name-directory report)))
            (file-name-nondirectory report)))
     (when (file-readable-p report)
       (list :native-resource-report-bytes
             (file-attribute-size (file-attributes report)))))))

(defun niwa-execution-telemetry-finish (context &rest properties)
  "Finish CONTEXT's optional telemetry span with PROPERTIES."
  (when-let* ((span (niwa-execution-telemetry--context-span context)))
    (apply #'niwa-telemetry-finish span properties)))

(defun niwa-execution-telemetry-sandbox-summary-class (summary)
  "Return SUMMARY's disclosure class, or nil for the default boundary.

`warning' marks a call where something the model asked for did not run: a
child was refused, or one never started.  Everything else noteworthy is a
`note' -- a wider boundary than the strictest default is what the session
was configured or granted to run with, so network access, an additional
write path, an escalation, or an unavailable sandbox record the boundary
without claiming anything went wrong."
  (and summary
       (let ((attempts (or (plist-get summary :attempt-count) 0))
             (sandbox (plist-get summary :sandbox)))
         (when
             (or (> (or (plist-get summary :additional-write-count) 0) 0)
                 (> (or (plist-get summary :refused-count) 0) 0)
                 (< (or (plist-get summary :started-count) 0) attempts)
                 (not (eq sandbox 'bubblewrap))
                 (not (eq (plist-get summary :filesystem) 'workspace-write))
                 (not (eq (plist-get summary :network) 'isolated))
                 (eq (plist-get summary :proc) 'host))
           (if (or (> (or (plist-get summary :refused-count) 0) 0)
                   (< (or (plist-get summary :started-count) 0) attempts))
               'warning
             'note)))))

(defun niwa-execution-telemetry--eask-command-p (command)
  "Return non-nil when COMMAND invokes Eask directly or through npx."
  (and (stringp command)
       (string-match-p
        (concat
         "\\(?:^\\|[;&|][[:space:]]*\\)"
         "\\(?:[[:alpha:]_][[:alnum:]_]*=[^[:space:]]+[[:space:]]+\\)*"
         "\\(?:npx[ ]+@emacs-eask/cli\\|eask\\)\\(?:[ ]\\|$\\)")
        command)))

(defun niwa-execution-telemetry--eask-targets (command)
  "Return bounded test file targets named by Eask COMMAND."
  (let ((start 0)
        targets)
    (while (and (< (length targets) 16)
                (string-match "test/[[:alnum:]_./*-]+\\.el" command start))
      (push (match-string 0 command) targets)
      (setq start (match-end 0)))
    (nreverse (delete-dups targets))))

(defun niwa-execution-telemetry--cache-identity ()
  "Return a hash identifying the parent package-cache environment."
  (secure-hash
   'sha256
   (mapconcat (lambda (name) (or (getenv name) ""))
              '("HOME" "XDG_CACHE_HOME" "XDG_CONFIG_HOME" "EASK_HOME")
              "\0")))

(defun niwa-execution-telemetry--full-eask-command-p (command)
  "Return non-nil when COMMAND appears to run the full Eask ERT suite."
  (and (niwa-execution-telemetry--eask-command-p command)
       (string-match-p "\\btest[ ]+ert\\b" command)
       (null (niwa-execution-telemetry--eask-targets command))))

(defun niwa-execution-telemetry--eask-scope (command targets)
  "Classify Eask COMMAND, with its test TARGETS, as a workload scope.
Named test files make it `focused'; an untargeted ERT run or the test
script `full'; otherwise `compile', `clean', or `other'.  Calling every
untargeted command full once made cleanups count as complete suites."
  (cond
   (targets 'focused)
   ((string-match-p "\\btest[ ]+ert\\b\\|\\brun[ ]+script[ ]+test\\b" command) 'full)
   ((string-match-p "\\bcompile\\b" command) 'compile)
   ((string-match-p "\\bclean\\b" command) 'clean)
   (t 'other)))

(defun niwa-execution-telemetry-command-properties (command)
  "Return non-sensitive profiler properties for COMMAND text."
  (when (niwa-execution-telemetry--eask-command-p command)
    (let ((targets (niwa-execution-telemetry--eask-targets command)))
      (list :workload 'eask
            :test-targets targets
            :test-scope (niwa-execution-telemetry--eask-scope command targets)
            :cache-identity
            (niwa-execution-telemetry--cache-identity)))))

(defun niwa-execution-telemetry-prepare-resource-capture
    (context command-text command)
  "Return an optional profiled COMMAND and record it in CONTEXT."
  (let* ((session (niwa-execution-telemetry--context-session context))
         (target (niwa-session-execution-target session))
         (remote (and target
                      (niwa-execution-target-remote-p target))))
    (when-let* ((target target)
                (directory (niwa-telemetry-profiler-directory session))
                ((niwa-execution-telemetry--full-eask-command-p
                  command-text))
                (time-program
                 (if remote
                     (executable-find
                      "time" (niwa-execution-target-prefix target))
                   (executable-find "time")))
                ((equal
                  (niwa-execution-target-native-path
                   target (file-truename time-program))
                  "/usr/bin/time"))
                (report (file-name-concat directory "full-suite-time.txt"))
                ((not (or (file-exists-p report)
                          (gethash
                           report
                           niwa-execution-telemetry--resource-capture-claims)))))
      (make-directory directory t)
      (puthash report t
               niwa-execution-telemetry--resource-capture-claims)
      (setf
       (niwa-execution-telemetry--context-resource-report-path context)
       report)
      (append (list time-program "-v" "-o" report "--") command))))

(defun niwa-execution-telemetry-record
    (context event props &optional audit)
  "Record execution EVENT and PROPS from CONTEXT.
When AUDIT is non-nil, retain only the safe forwarded-audit property set."
  (let* ((session (niwa-execution-telemetry--context-session context))
         (props
          (if (not (and audit
                        (niwa-telemetry-forwarded-audit-p session)))
              props
            (let ((safe nil))
              (dolist (key niwa-execution-telemetry--audit-prop-keys)
                (when (plist-member props key)
                  (setq safe (plist-put safe key (plist-get props key)))))
              safe))))
    (when session
      (apply (if audit
                 #'niwa-telemetry-record-audit
               #'niwa-telemetry-record)
             session event
             (append
              (when audit
                (list
                 :execution-id
                 (niwa-execution-telemetry--context-execution-id context)
                 :tool-use-id
                 (niwa-execution-telemetry--context-tool-use-id context)
                 :owner
                 (niwa-execution-telemetry--context-owner context)))
              props)))))

(provide 'niwa-execution-telemetry)
;;; niwa-execution-telemetry.el ends here
