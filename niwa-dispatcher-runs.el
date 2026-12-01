;;; niwa-dispatcher-runs.el --- Restricted event report runs -*- lexical-binding: t -*-

;;; Commentary:
;; Check the mandate and claim the thread before starting a saved chat.
;; The thread record, not the timed schedule store, owns the run.

;;; Code:

(require 'niwa-agent-control)
(require 'niwa-dispatcher)
(require 'niwa-dispatcher-support)
(require 'niwa-session-artifacts)
(require 'niwa-session-persistence)
(require 'niwa-utilities)
(require 'niwa-workspace-schedule)

(defun niwa-dispatcher--event-header-line (entry)
  "Render only schema facts from ENTRY, never source prose."
  (let* ((snapshot (gethash "snapshot" entry))
         (context (gethash "context" entry))
         (count (and (hash-table-p context) (gethash "behind_by" context)))
         (behind (and (hash-table-p snapshot) (gethash "behind" snapshot)))
         (ci (and (hash-table-p snapshot) (gethash "merge_base_ci" snapshot)))
         (status (cond ((eq behind t) "yes") ((eq behind :false) "no") (t "unknown")))
         (color (cond ((equal ci "success") "green")
                      ((member ci '("failure" "timed_out" "startup_failure" "action_required" "stale")) "red")
                      (t "unknown")))
         (kinds (seq-filter (lambda (kind)
                              (assoc kind niwa-workspace-schedule-event-kind-labels))
                            (gethash "kinds" entry))))
    (format "- %S (%s): behind base: %s%s; base CI at build time: %s%s"
            (gethash "id" entry) (string-join (append kinds nil) ", ") status
            (if (and (natnump count) (memq behind '(t :false)))
                (format " (by %d)" count) "")
            color (if (and (eq behind t) (equal color "red"))
                      "; stale: recheck after rebase" ""))))

(defun niwa-dispatcher--event-prompt (schedule key thread entries)
  "Return approved SCHEDULE instructions plus header for KEY, THREAD and ENTRIES."
  (let ((print-escape-newlines t) (print-escape-control-characters t))
    (format "%s\n\nEvent report\nAssignment: %S / %S\nThread: %S\nEntries:\n%s"
            (plist-get schedule :prompt) (car key) (cdr key) thread
            (mapconcat #'niwa-dispatcher--event-header-line entries "\n"))))

(defun niwa-dispatcher--enqueue-run-event (session thread entry)
  "Queue the THREAD's ENTRY as separate untrusted mail for SESSION."
  (let ((author (gethash "author" entry))
        (snapshot (gethash "snapshot" entry)))
    (niwa-agent-control-enqueue-event
     session (gethash "source" entry) thread (gethash "id" entry)
     (when (hash-table-p author)
       (cl-loop for (field key) in '(("id" :id) ("login" :login) ("type" :type)
                                    ("association" :association) ("edited" :edited))
                for value = (gethash field author)
                when (and value (not (eq value :null)))
                append (list key (if (eq key :edited) (eq value t) value))))
     (if snapshot
         (niwa--truncate-bytes (json-serialize snapshot) 65536 "\n[Snapshot truncated]")
       ""))))

(defun niwa-dispatcher-settle-run (run outcome)
  "Clear the thread's RUN if it still owns the claim, consuming mail on success.
OUTCOME is the first request's terminal result, or `setup-error'."
  (let ((thread (plist-get run :thread))
        (session-id (plist-get run :session-id)))
    (niwa-dispatcher-update-record
     thread
     (lambda (record)
       (let ((current (plist-get record :run)))
         (when (equal session-id (plist-get current :session-id))
           (when (eq outcome 'success)
             (let* ((key (plist-get current :assignment))
                    (ids (plist-get current :entries))
                    (section (cdr (assoc key (plist-get record :assignments)))))
               (dolist (field '(:waiting :context))
                 (let ((delivered (lambda (entry) (member (gethash "id" entry) ids))))
                   (setq record (niwa-dispatcher--consume-entries
                                 record (seq-filter delivered (plist-get section field))))
                   (setf (plist-get section field) (seq-remove delivered (plist-get section field)))))
               (setf (alist-get key (plist-get record :assignments) nil nil #'equal) section)))
           (setq record (plist-put record :run nil))))
       record))))

(defun niwa-dispatcher--claim-and-launch (thread key workspace schedule)
  "Claim THREAD for assignment KEY and launch its checked SCHEDULE in WORKSPACE."
  (let* ((session-id (niwa-session-persistence-allocate-session-id
                      (niwa-session-artifacts-sessions-dir workspace)))
         (started-at (niwa-schedule-now))
         (claimed
          (niwa-dispatcher-update-record
           thread
           (lambda (record)
             (let ((section (cdr (assoc key (plist-get record :assignments)))))
               (when (and (not (plist-get record :run)) (plist-get section :waiting))
                 (setq record
                       (plist-put record :run
                                  (list :assignment key :session-id session-id :started-at started-at
                                        :entries (mapcar (lambda (entry) (gethash "id" entry))
                                                         (append (plist-get section :waiting)
                                                                 (plist-get section :context)))
                                        :state 'starting)))))
             record))))
    (when (equal session-id (plist-get (plist-get claimed :run) :session-id))
      (let* ((section (cdr (assoc key (plist-get claimed :assignments))))
             (entries (append (plist-get section :waiting) (plist-get section :context)))
             (launched
              (condition-case err
                  (niwa-workspace-schedule-launch-event
                   workspace schedule thread session-id
                   (niwa-dispatcher--event-prompt schedule key thread entries)
                   (lambda (session)
                     (dolist (entry entries)
                       (niwa-dispatcher--enqueue-run-event session thread entry))))
                (error
                 (niwa-dispatcher-settle-run (list :thread thread :session-id session-id) 'setup-error)
                 (niwa-diagnostic-message 'global "Dispatcher event setup failed (%s)" (car err))
                 nil))))
        (when launched
          (niwa-dispatcher-update-record
           thread
           (lambda (record)
             (let ((run (plist-get record :run)))
               (when (equal session-id (plist-get run :session-id))
                 (setf (plist-get run :state) 'running)))
             record)))))))

(defun niwa-dispatcher-start-runs (assignments)
  "Start eligible thread runs for the host's indexed event ASSIGNMENTS."
  (when (default-value 'niwa-dispatcher-unattended)
    (niwa-dispatcher-map-records
     (lambda (record)
       (unless (plist-get record :run)
         (let ((thread (plist-get record :thread)))
           (cl-loop for (key . section) in (plist-get record :assignments)
                    when (plist-get section :waiting)
                    thereis
                    (when-let* ((indexed (assoc key assignments))
                                (workspace (niwa-workspace-schedule-workspace (car key)))
                                (schedule (niwa-workspace-schedule-get workspace (cdr key)))
                                ((equal (cdr indexed) (plist-get schedule :event)))
                                ((niwa-dispatcher-check-launch workspace thread schedule))
                                ((default-value 'niwa-dispatcher-unattended)))
                      (niwa-dispatcher--claim-and-launch thread key workspace schedule)))))))))

(provide 'niwa-dispatcher-runs)
;;; niwa-dispatcher-runs.el ends here
