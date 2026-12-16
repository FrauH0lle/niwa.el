;;; niwa-schedule-resource.el --- Read-only schedule inspection -*- lexical-binding: t -*-

;;; Commentary:
;; Project the Schedule listing without entering the firing or recovery paths.

;;; Code:

(require 'niwa-resource)
(require 'niwa-tool-schedule)
(require 'niwa-workspace-resource)

;; `niwa-tools'
(defvar niwa-tools--current-engine)

(defun niwa-schedule-resource--visible-ids (session)
  "Return the session IDs SESSION can open in the workspace roster."
  (cl-loop for row in (plist-get (niwa-workspace-resource--roster session) :sessions)
           collect (string-remove-prefix "session:" (plist-get row :address))))

(defun niwa-schedule-resource--delivery (session linked)
  "Recheck the original SESSION and LINKED session audience before delivery."
  (let ((caller (current-buffer)) (engine niwa-tools--current-engine)
        (request (bound-and-true-p niwa--current-request))
        (id (niwa-session-session-id session)) (workspace (niwa-session-workspace session)))
    (lambda ()
      (and (buffer-live-p caller) (eq workspace (niwa-session-workspace session))
           (equal id (niwa-session-session-id session))
           (with-current-buffer caller
             (let ((niwa-tools--current-engine engine))
               (and (eq request (bound-and-true-p niwa--current-request))
                    (niwa-workspace-resource-schedules-p session)
                    (or (not linked) (cl-subsetp linked (niwa-schedule-resource--visible-ids session) :test #'equal)))))))))

(defun niwa-schedule-resource--run (entry)
  "Project execution ENTRY without holder details or raw error text."
  (list :scheduled (niwa-schedule-format-time (plist-get entry :scheduled-at))
        :fired (niwa-schedule-format-time (plist-get entry :fired-at))
        :status (symbol-name (plist-get entry :status))
        :outcome (when-let* ((value (plist-get entry :outcome))) (symbol-name value))
        :settled (when-let* ((time (plist-get entry :settled-at))) (niwa-schedule-format-time time))
        :notice (if (plist-get entry :notified) "notified" "quiet")))

(defun niwa-schedule-resource--row (kind entry link visible)
  "Describe KIND's ENTRY with LINK and only VISIBLE session references."
  (let ((fields (pcase kind
                  ('wake (niwa-tool-schedule--entry-json entry))
                  ('job (niwa-tool-schedule--workspace-json entry))
                  ('run (niwa-schedule-resource--run entry))))
        (sid (unless (eq kind 'wake) (plist-get entry :session-id))))
    (cl-remf fields :session_id)
    ;; Generated hold reasons can repeat the unavailable target's ID.
    (when (and (plist-get fields :hold) (not (member sid visible)))
      (setf (plist-get fields :hold) "Target unavailable"))
    (concat link "  " (decode-coding-string (json-serialize fields :null-object nil) 'utf-8)
            (when (eq kind 'job) (concat "  Runs: " link "/runs/"))
            (when sid
              (concat (if (eq kind 'job) "  Target: " "  Execution: ")
                      (if (member sid visible) (niwa-workspace-resource--link sid) "unavailable"))))))

(defun niwa-schedule-resource--missing (path kind)
  "Report KIND missing only when a target listing proves PATH absent."
  (if (niwa-session-control-fs-prove-absent path)
      (signal 'niwa-resource-error (list (concat kind " not found")))
    (signal 'niwa-resource-unavailable (list (concat kind " unavailable")))))

(defun niwa-schedule-resource--entries (session kind job selected incomplete)
  "Read SESSION's SELECTED records of KIND for JOB, reporting skips to INCOMPLETE."
  (let ((workspace (niwa-session-workspace session)))
    (when (and job (not (niwa-workspace-schedule-id-p job)))
      (signal 'niwa-resource-error '("Expected a workspace schedule ID")))
    (cond
     ((eq kind 'wake) (niwa-session-schedules session))
     ((and (eq kind 'run) selected (not (string-match-p "\\`\\(?:0\\|[1-9][0-9]*\\)\\'" selected)))
      (signal 'niwa-resource-error '("Expected a run ID from runs/")))
     (t
      (let ((jobs (niwa-workspace-schedule--list workspace incomplete job)))
        (when (and job (not jobs))
          (niwa-schedule-resource--missing (niwa-workspace-schedule--path workspace job "schedule.eld")
                                           "Workspace schedule"))
        (if (eq kind 'job) jobs
          (let* ((at (and selected (string-to-number selected)))
                 (runs (niwa-workspace-schedule--runs workspace job incomplete at)))
            (when (and at (not runs))
              (niwa-schedule-resource--missing (niwa-workspace-schedule--run-path workspace job at) "Schedule run"))
            (nreverse runs))))))))

(defun niwa-schedule-resource-execute (operation scheme components session)
  "Run OPERATION on SCHEME schedule COMPONENTS for the calling SESSION."
  (let* ((wakes (eq scheme 'sessions))
         (job (unless wakes (cadr components)))
         (kind (cond (wakes 'wake) ((cddr components) 'run) (t 'job)))
         (prefix (pcase kind
                   ('wake (concat (niwa-workspace-resource--link (car components)) "/schedules/"))
                   ('run (concat "workspace://schedules/" job "/runs/"))
                   ('job "workspace://schedules/")))
         (selected (pcase kind ('wake (caddr components)) ('run (cadddr components)) ('job job))))
    (unless (and (niwa-workspace-resource-schedules-p session)
                 (or (not wakes) (equal (car components) (niwa-session-session-id session))))
      (signal 'niwa-resource-unavailable '("Only the owning root can inspect schedules")))
    (let* (warning
           (entries (condition-case nil
                        (niwa-schedule-resource--entries
                         session kind job selected (lambda () (setq warning "Schedule listing incomplete")))
                      ((file-error niwa-session-control-fs-absent)
                       (signal 'niwa-resource-unavailable '("Schedule store unavailable")))))
           (targets (unless (or wakes (eq operation 'glob))
                      (delq nil (mapcar (lambda (entry) (plist-get entry :session-id)) entries))))
           (visible (when targets (seq-intersection (niwa-schedule-resource--visible-ids session) targets)))
           (rows (cl-loop for entry in entries
                          for id = (if (eq kind 'run) (number-to-string (plist-get entry :scheduled-at))
                                     (plist-get entry :id))
                          for link = (concat prefix (niwa-resource-encode-component id))
                          when (or (not selected) (equal selected id))
                          collect (list link id (unless (eq operation 'glob)
                                                  (niwa-schedule-resource--row kind entry link visible))))))
      (when (and selected (not rows))
        (signal 'niwa-resource-unavailable '("Schedule unavailable")))
      (pcase operation
        ('glob (list :rows rows :warning warning))
        ('grep
         (let (docs maps)
           (cl-loop for (link _id text) in rows for i from 1
                    for name = (format "schedule/%d" i) do
                    (push (cons name text) docs)
                    (push (cons name (niwa-resource-text-document link text)) maps))
           (list :resource-search-documents docs :resource-search-maps maps :resource-search-warning warning
                 :resource-search-no-file-filters t
                 :resource-search-visible-p (niwa-schedule-resource--delivery session visible))))
        ('read
         (let ((stamp (concat (pcase kind ('wake "Live wake-ups") ('job "Stored jobs") ('run "Stored runs"))
                              " observed " (niwa-schedule-format-time (niwa-schedule-now)))))
           (string-join (append (when warning (list warning)) (mapcar #'caddr rows) (list stamp)) "\n")))))))

(provide 'niwa-schedule-resource)
;;; niwa-schedule-resource.el ends here
