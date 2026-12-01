;;; niwa-merge.el --- Request a device-approved pull request merge -*- lexical-binding: t -*-

;;; Commentary:
;; A run or owner selects an exact head and author for the signed thread.
;; The forge checks those facts again and only writes on device approval.

;;; Code:

(require 'gptel)
(require 'niwa-forge-action)
(require 'niwa-tool-registry)
(require 'niwa-workspace-schedule)

(defun niwa-merge--mandate (schedule thread)
  "Return the active SCHEDULE's signed apply mandate for THREAD, or nil."
  (let ((signed (plist-get schedule :signed-mandate))
        (expiry (plist-get schedule :expires-at)))
    (when (and (eq (plist-get schedule :status) 'active) expiry (> expiry (niwa-schedule-now))
               (equal "apply" (plist-get (plist-get schedule :event) :ceiling))
               (equal thread (plist-get signed :thread)))
      (let ((payload (json-parse-string (plist-get signed :payload) :object-type 'plist)))
        (when (and (equal thread (plist-get payload :thread)) (equal "merge" (plist-get payload :operation)))
          payload)))))

(defun niwa-merge--request (workspace session-id schedule thread head author)
  "Request THREAD at HEAD by AUTHOR on SCHEDULE in WORKSPACE for SESSION-ID."
  (let* ((mandate (or (niwa-merge--mandate schedule thread)
                      (user-error "This thread is not covered by an active signed apply assignment")))
         (repo (plist-get mandate :repository))
         (case-fold-search nil))
    (unless (string-match (concat "\\`github:" (regexp-quote repo) "/pull/\\([1-9][0-9]*\\)\\'") thread)
      (user-error "The signed thread does not identify a GitHub pull request"))
    (let ((pr (string-to-number (match-string 1 thread))))
      (unless (and (stringp head) (string-match-p "\\`[0-9a-f]\\{40\\}\\'" head))
        (user-error "Provide the exact 40-character pull request head SHA"))
      (unless (and (stringp author) (seq-some (lambda (item) (string-equal-ignore-case item author))
                                             (plist-get mandate :authors)))
        (user-error "The PR author is not covered by this signed apply assignment"))
      (niwa-forge-action-enqueue
       'merge (niwa-workspace-schedule--root workspace) session-id
       (list :kind "approval" :operation "merge" :repository repo :thread thread
             :mandateId (plist-get mandate :mandateId) :version (plist-get mandate :version)
             :expiresAt (plist-get mandate :expiresAt) :pr pr :head head :author author
             :base (plist-get mandate :base) :method (plist-get mandate :method)))
      "Merge requested. An enrolled owner device must approve the exact head.")))

;;;###autoload
(defun niwa-merge-request (thread head author)
  "Request a merge for THREAD at HEAD by AUTHOR in the active owner session."
  (interactive "sGitHub pull request thread (github:owner/repo/pull/N): \nsPull request head SHA: \nsPull request author: ")
  (let* ((session (or niwa--session
                      (and (buffer-live-p niwa--data-buffer)
                           (buffer-local-value 'niwa--session niwa--data-buffer))
                      (user-error "Open a Niwa session in the assignment workspace")))
         (workspace (niwa-session-workspace session))
         (schedule (seq-find (lambda (job) (niwa-merge--mandate job thread))
                             (niwa-workspace-schedule-list workspace))))
    (when (niwa-session-source-text-unattended-p session)
      (user-error "Use Merge through the active signed run"))
    (message "%s" (niwa-merge--request workspace (niwa-session-session-id session) schedule thread head author))))

(defun niwa-merge--handle (args)
  "Request the active signed run's merge with the head and author in ARGS."
  (let* ((run (niwa-workspace-schedule-active-run))
         (session niwa--session)
         (workspace (and session (niwa-session-workspace session))))
    (unless (and workspace (plist-get run :signed-merge)
                 (equal (niwa-session-session-id session) (plist-get run :session-id)))
      (user-error "Merge is only available to the active signed apply run"))
    (niwa-merge--request workspace (plist-get run :session-id)
                         (niwa-workspace-schedule-get workspace (plist-get run :schedule-id))
                         (plist-get run :thread) (plist-get args :head) (plist-get args :author))))

(defun niwa-merge-install-run-tool ()
  "Offer Merge only in the signed run's local tool list."
  (setq-local gptel-tools (cons (niwa-tool-gptel-tool (niwa-tool-ensure "Merge")) gptel-tools)))

(defun niwa-merge-register ()
  "Register the signed merge request tool for both engines."
  (niwa-define-tool
    :name "Merge"
    :description "Request that an enrolled owner device approve merging this run's pull request at the exact head."
    :args ((head string "Exact pull request head SHA.") (author string "Pull request author login."))
    :handler #'niwa-merge--handle
    :read-only-p t))

(provide 'niwa-merge)
;;; niwa-merge.el ends here
