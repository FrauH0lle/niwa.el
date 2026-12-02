;;; niwa-merge.el --- Request a device-approved pull request merge -*- lexical-binding: t -*-

;;; Commentary:
;; A run or owner selects an exact head and author for the signed thread.
;; The forge checks those facts again before accepting signed authority.

;;; Code:

(require 'gptel)
(require 'niwa-forge)
(require 'niwa-forge-action)
(require 'niwa-session-artifacts)
(require 'niwa-tool-registry)
(require 'niwa-turn)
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

(defun niwa-merge--request (workspace session-id schedule thread head author &optional run)
  "Request THREAD at HEAD by AUTHOR on SCHEDULE in WORKSPACE for SESSION-ID.
Only an active unattended RUN can use standing authorization."
  (let* ((mandate (or (niwa-merge--mandate schedule thread)
                      (user-error "This thread is not covered by an active signed apply assignment")))
         (repo (plist-get mandate :repository))
         (standing (plist-get mandate :standing))
         ;; A GitLab approval repeats its mandate's signed binding; GitHub approvals stay unbound.
         (binding (let ((value (plist-get mandate :binding)))
                    (and (equal (plist-get value :kind) "gitlab") value)))
         (niwa-forge-binding (if binding (list (plist-get binding :name) (plist-get binding :kind)
                                              (plist-get binding :baseUrl))
                               niwa-forge-github-binding))
         (kind (niwa-forge-bound-kind))
         (case-fold-search nil)
         (parts (when (stringp thread)
                  (when binding (require 'niwa-forge-gitlab))
                  (niwa-forge-thread-parts kind thread))))
    (unless (and (eq (nth 1 parts) 'change-request) (equal (car parts) repo))
      (user-error "The signed thread does not identify a pull or merge request"))
    (let ((pr (string-to-number (nth 2 parts))))
      (unless (and (stringp head) (string-match-p "\\`[0-9a-f]\\{40\\}\\'" head))
        (user-error "Provide the exact 40-character pull request head SHA"))
      (unless (and (stringp author) (seq-some (lambda (item) (string-equal-ignore-case item author))
                                             (plist-get mandate :authors)))
        (user-error "The PR author is not covered by this signed apply assignment"))
      (when (and standing run)
        (unless (and (equal (niwa-current-origin) "/root")
                     (not (niwa-session-audit-session niwa--session))
                     (not (niwa-session-plan-mode niwa--session))
                     (or (not niwa--current-request)
                         (not (or (niwa-request-ephemeral-p niwa--current-request)
                                  (niwa-request-cancelled-p niwa--current-request)
                                  (niwa-request-plan-read-only niwa--current-request)))))
          (user-error "Standing merge requires the active root run outside Plan mode"))
        (niwa-session-artifacts-assert-mutation-authority niwa--session (current-buffer)))
      (if (niwa-forge-action-request
           'merge (niwa-workspace-schedule--root workspace) session-id
           (append (when binding (list :format 2 :binding binding))
                   (list :kind "approval" :operation "merge" :repository repo :thread thread
                         :mandateId (plist-get mandate :mandateId) :version (plist-get mandate :version)
                         :expiresAt (plist-get mandate :expiresAt) :pr pr :head head :author author
                         :base (plist-get mandate :base) :method (plist-get mandate :method)))
           standing run)
          "Merge requested under standing authorization; see owner notices for the result."
        "Merge requested. An enrolled owner device must approve the exact head."))))

;;;###autoload
(defun niwa-merge-request (thread head author)
  "Request a merge for THREAD at HEAD by AUTHOR in the active owner session."
  (interactive "sThread (github:owner/repo/pull/N or INSTANCE:path/merge_requests/N): \nsHead SHA: \nsAuthor (GitHub login or GitLab user ID): ")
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
                         (plist-get run :thread) (plist-get args :head) (plist-get args :author)
                         (and (niwa-session-source-text-unattended-p session)
                              (equal (cons (niwa-workspace-root workspace) (plist-get run :schedule-id))
                                     (plist-get run :assignment))
                              run))))

(defun niwa-merge-install-run-tool ()
  "Offer Merge only in the signed run's local tool list."
  (setq-local gptel-tools (cons (niwa-tool-gptel-tool (niwa-tool-ensure "Merge")) gptel-tools)))

(defun niwa-merge-register ()
  "Register the signed merge request tool for both engines."
  (niwa-define-tool
    :name "Merge"
    :description "Request a merge of this run's pull or merge request at the exact head, using standing authorization if available or asking the owner."
    :args ((head string "Exact head SHA.") (author string "Author: GitHub login, or numeric GitLab user ID."))
    :handler #'niwa-merge--handle
    :read-only-p t))

(provide 'niwa-merge)
;;; niwa-merge.el ends here
