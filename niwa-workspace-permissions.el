;;; niwa-workspace-permissions.el --- Workspace permission requests -*- lexical-binding: t -*-

;;; Commentary:

;; A local cockpit for inspecting and answering live permission queue heads
;; without switching into the sessions that raised them.  The queue still owns
;; rendering, revalidation, notification, and settlement.

;;; Code:

(require 'niwa-cockpit)
(require 'niwa-permission-queue)
(require 'niwa-structs)
(require 'niwa-utilities)

;; `niwa-chat'
(declare-function niwa--workspace-sessions "niwa-chat" (workspace))
(autoload 'niwa--workspace-sessions "niwa-chat")

;; `niwa-pending-inputs'
(defvar niwa-view--turn-guest-attribution)

;; `niwa-side-conversation'
(declare-function niwa-side-conversation-mutation-warning-pending-p
                  "niwa-side-conversation" (record))
(autoload 'niwa-side-conversation-mutation-warning-pending-p "niwa-side-conversation")

(defun niwa-workspace-permissions--collect (context)
  "Return the pending queue heads in CONTEXT's workspace, rendered or not."
  (let ((workspace (niwa-cockpit-context-workspace context)) heads)
    (dolist (pair (and workspace (niwa--workspace-sessions workspace)))
      (when-let* ((session (buffer-local-value 'niwa--session (cdr pair)))
                  (entry (niwa-permission-queue-current-head session)))
        (push entry heads)))
    (nreverse heads)))

(defun niwa-workspace-permissions--requester (entry)
  "Return ENTRY's requester only when the exact live turn identifies it."
  (or (when-let* ((id (plist-get entry :request-id))
                  ((equal "/root" (plist-get entry :origin)))
                  (root (niwa-session-root-buffer (plist-get entry :session)))
                  ((buffer-live-p root))
                  (request (buffer-local-value 'niwa--current-request root))
                  ((equal id (niwa-request-id request)))
                  (origin (buffer-local-value 'niwa-view--turn-guest-attribution root))
                  ((eq 'guest-prompt (plist-get origin :type)))
                  (name (plist-get origin :name)))
        (format "%s %s" (pcase (plist-get origin :role)
                          ('owner "Owner link") ('full "Collaborator") (_ "Guest"))
                name))
      "Unknown"))

(defun niwa-workspace-permissions--row (entry _context)
  "Return ENTRY's row, keyed by its request identity, not its visible label."
  (list (plist-get entry :permission-id)
        (vector (niwa-session-name (plist-get entry :session))
                (niwa-workspace-permissions--requester entry)
                (concat (or (plist-get entry :tool-name) "Schedule")
                        (unless (niwa-permission-queue-head-text entry)
                          " (details unavailable)")))))

(defun niwa-workspace-permissions--require-head (entry)
  "Return ENTRY's card text, refusing a stale row or one with no rendered card."
  (let ((session (plist-get entry :session)))
    (unless (eq entry (niwa-permission-queue-current-head session))
      (niwa-diagnostic-user-error (niwa-diagnostic-scope session)
                                   "Permission request is no longer pending"))
    (or (niwa-permission-queue-head-text entry)
        (niwa-diagnostic-user-error
         (niwa-diagnostic-scope session)
         "Exact permission details are unavailable; no decision can be made here"))))

(defun niwa-workspace-permissions--details (entry _context)
  "Build the local inspection report for ENTRY from its existing card text."
  (let ((text (niwa-workspace-permissions--require-head entry)))
    (list :title "Pending permission request"
          :subtitle (niwa-session-name (plist-get entry :session))
          :validate (lambda () (niwa-workspace-permissions--require-head entry))
          :sections
          (list (list :id 'request :title "Request"
                      :body (format "Session: %s\nPermission: %s\nRequester: %s\n\n%s"
                                    (niwa-session-session-id (plist-get entry :session))
                                    (plist-get entry :permission-id)
                                    (niwa-workspace-permissions--requester entry) text))))))

(defun niwa-workspace-permissions--decide (outcome)
  "Settle the selected request with OUTCOME, refreshing even when stale."
  (let ((entry (niwa-cockpit-surface-selected))
        (cockpit (current-buffer)))
    (unwind-protect
        (progn
          (niwa-workspace-permissions--require-head entry)
          (when (and (eq outcome 'allow-once) (plist-get entry :mutation-p)
                     (niwa-side-conversation-mutation-warning-pending-p entry))
            (niwa-permission-queue-redraw (plist-get entry :session))
            (niwa-diagnostic-user-error
             (niwa-diagnostic-scope (plist-get entry :session))
             "Parent activity changed; inspect the updated request before approving"))
          (niwa-permission-queue-decide-head entry outcome))
      (when (buffer-live-p cockpit)
        (with-current-buffer cockpit (niwa-cockpit-surface-refresh))))))

(defun niwa-workspace-permissions-approve ()
  "Approve the selected request once, without remembering authority."
  (interactive)
  (niwa-workspace-permissions--decide 'allow-once))

(defun niwa-workspace-permissions-deny ()
  "Deny the selected request once."
  (interactive)
  (niwa-workspace-permissions--decide 'deny-once))

(defun niwa-workspace-permissions--header (items _context)
  "Return the cockpit header for pending request ITEMS."
  (niwa-cockpit-format-header "Pending permissions" ""
                              (format "%d waiting" (length items))))

(defconst niwa-workspace-permissions--surface
  (list :buffer-name "*niwa workspace permissions*"
        :label "workspace permissions"
        :row-label "request"
        :mode 'niwa-workspace-permissions-mode
        :format [("Session" 30 t) ("Requester" 14 t) ("Tool" 0 t)]
        :collect #'niwa-workspace-permissions--collect
        :entry #'niwa-workspace-permissions--row
        :header #'niwa-workspace-permissions--header
        :details #'niwa-workspace-permissions--details
        :details-buffer "*niwa permission details*"
        :keys '(("a" "Approve once" niwa-workspace-permissions-approve)
                ("d" "Deny once" niwa-workspace-permissions-deny)))
  "Cockpit for the workspace's pending permission requests.")

(define-derived-mode niwa-workspace-permissions-mode tabulated-list-mode
  "niwa-permissions"
  "Major mode for inspecting and deciding workspace permission requests."
  (niwa-cockpit-setup-tabulated-surface niwa-workspace-permissions--surface))

;;;###autoload
(defun niwa-workspace-permissions-open (&optional context)
  "Open pending permissions for CONTEXT's workspace.
Interactively, use the workspace of the invoking niwa view or composer."
  (interactive)
  (niwa-cockpit-open-surface niwa-workspace-permissions--surface context))

(defun niwa-workspace-permissions-pending-count (workspace)
  "Return the count of WORKSPACE's pending permission requests, rendered or not.
Reads each live session's existing queue head only; it opens no buffer,
selects no window and steals no focus, so task status can show it on a
passive refresh."
  (length (niwa-workspace-permissions--collect
           (niwa-cockpit-workspace-context workspace))))

(provide 'niwa-workspace-permissions)
;;; niwa-workspace-permissions.el ends here
