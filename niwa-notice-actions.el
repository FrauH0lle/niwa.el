;;; niwa-notice-actions.el --- Owner notice actions -*- lexical-binding: t; -*-

;;; Commentary:
;; Share durable notice selection and actions between Emacs and owner lobbies.

;;; Code:

(require 'button)
(require 'cl-lib)
(require 'seq)
(require 'niwa-notice-store)
(require 'niwa-utilities)

;; `niwa-chat'
(declare-function niwa--display-chat-buffer "niwa-chat" (chat-buffer))
(autoload 'niwa--display-chat-buffer "niwa-chat")

;; `niwa-collaboration-lobby'
(declare-function niwa-collaboration-lobby-session-buffer
                  "niwa-collaboration-lobby" (workspace id))
(autoload 'niwa-collaboration-lobby-session-buffer "niwa-collaboration-lobby")

;; `niwa-workspace'
(declare-function niwa-workspace-for-directory "niwa-workspace" (directory))
(autoload 'niwa-workspace-for-directory "niwa-workspace")

(defvar niwa-notice--handlers nil
  "Registered owner actions as (ACTION FUNCTION AVAILABLE) entries.")

(defun niwa-notice-register-action (action function &optional available)
  "Register FUNCTION for the owner ACTION.
FUNCTION takes the stored notice and cause, with `default-directory' bound
to the notice's workspace.  Signal `user-error' when the action is refused.
A `start' or `publish' handler may return a live session data buffer to
present it in the requesting viewer or Emacs.  `publish' opens review only;
it must not approve or publish the proposal.
A cause advertises ACTION with the corresponding keyword in its `:action'
plist, which can also carry handler data and an optional `:session-id'.
`start-acp' and `start-gptel' share the `:start' flag, but are explicit choices.
Optional AVAILABLE takes the notice and narrows where the action appears."
  (unless (memq action '(start start-acp start-gptel dismiss release publish discard
                              forge-approve forge-reconcile forge-close))
    (error "Unknown notice action: %s" action))
  (setf (alist-get action niwa-notice--handlers) (list function available)))

(autoload 'niwa-forge-action-approve "niwa-forge-action")
(autoload 'niwa-forge-action-recover "niwa-forge-action")
(niwa-notice-register-action 'forge-approve #'niwa-forge-action-approve)
(niwa-notice-register-action 'forge-reconcile (apply-partially #'niwa-forge-action-recover "reconcile"))
(niwa-notice-register-action 'forge-close (apply-partially #'niwa-forge-action-recover "close"))

(defun niwa-notice-cause-actions (cause &optional notice)
  "Return the actions available to an owner for CAUSE in NOTICE."
  (let ((data (plist-get cause :action)))
    (unless (plist-get data :host-only)
      (cons 'open
            (if (eq (plist-get cause :kind) 'notify)
                '(clear)
              (cl-loop for (action _ available) in niwa-notice--handlers
                       when (and (plist-get data (if (memq action '(start-acp start-gptel)) :start
                                                   (intern (format ":%s" action))))
                                 (or (not available) (funcall available notice)))
                       collect action))))))

(defun niwa-notice-act (action workspace id key open present)
  "Run ACTION on cause KEY in notice ID of WORKSPACE.
Resolve the exact stored cause before calling a handler.  For `open', call
OPEN with the notice and cause before marking it seen, and return its value.
For a start or `publish', pass a returned live session buffer
to PRESENT and return its value.  Mark the notice seen after opening review."
  (let* ((notice (cl-find-if (lambda (item)
                               (and (equal workspace (plist-get item :workspace))
                                    (equal id (plist-get item :id))))
                             (niwa-notice-store-list workspace)))
         (cause (cl-find key (plist-get notice :causes) :test #'equal
                         :key (lambda (item) (plist-get item :key)))))
    (unless (and cause (memq action (niwa-notice-cause-actions cause notice)))
      (user-error "This notice action is no longer available; refresh the list"))
    (let ((default-directory (plist-get notice :workspace)))
      (pcase action
        ('open (prog1 (funcall open notice cause)
                 (niwa-notice-store-mark-seen workspace id)))
        ('clear (niwa-notice-store-remove-cause workspace key) nil)
        (_ (let ((result (funcall (car (alist-get action niwa-notice--handlers)) notice cause)))
             (when (and (memq action '(start start-acp start-gptel publish)) (buffer-live-p result))
               (prog1 (funcall present result)
                 (when (eq action 'publish)
                   (niwa-notice-store-mark-seen workspace id))))))))))

(defun niwa-notice-cause-change-request-url (cause)
  "Return CAUSE's change request URL if it is a canonical GitHub link."
  (let ((url (plist-get (plist-get cause :action) :change-request-url))
        (case-fold-search nil))
    (when (and (stringp url)
               (string-match-p
                "\\`https://github\\.com/[a-zA-Z0-9-]+/[a-zA-Z0-9._-]+/pull/[1-9][0-9]*\\'" url)
               (not (string-match-p "/\\.\\.?/" url)))
      url)))

(defun niwa-notice-groups (&optional include-seen workspace)
  "Group owner notices by workspace, retaining seen proposal causes.
INCLUDE-SEEN retains all other seen causes too.  WORKSPACE sees only its
local causes and local conflict text; the host sees the full conflict once.
Host-only suggestions group under nil, without publishing a state path."
  (seq-group-by
   (lambda (notice)
     (unless (cl-every (lambda (cause) (plist-get (plist-get cause :action) :host-only))
                       (plist-get notice :causes))
       (plist-get notice :workspace)))
   (cl-loop for notice in (niwa-notice-store-list workspace)
            for unseen = (or include-seen (not (plist-get notice :seen-at)))
            for causes =
            (cl-loop for cause in (plist-get notice :causes)
                     for action = (plist-get cause :action)
                     for local = (plist-get action :workspace-text)
                     when (or unseen (eq 'proposal (plist-get cause :kind))
                              (plist-get action :forge-close) (plist-get action :forge-incident))
                     append (cond
                             ((not workspace) (unless (plist-get action :workspace-only) (list cause)))
                             ((plist-get action :host-only) nil)
                             ((stringp local) (list (plist-put (copy-sequence cause) :text local)))
                             ;; Conflicts written before scoping have no safe local text.
                             ((or (not (eq 'conflict (plist-get cause :kind)))
                                  (plist-get action :workspace-only)) (list cause))))
            when causes collect (plist-put (copy-sequence notice) :causes causes))))

(defun niwa-notice--open-in-emacs (notice cause)
  "Display NOTICE's CAUSE session in Emacs when it has one."
  (when-let* ((id (plist-get (plist-get cause :action) :session-id)))
    (niwa--display-chat-buffer
     (niwa-collaboration-lobby-session-buffer
      (niwa-workspace-for-directory (plist-get notice :workspace)) id))))

(defun niwa-notice--list-button (action notice cause)
  "Insert a button for ACTION on the stored NOTICE and CAUSE."
  (let ((workspace (plist-get notice :workspace))
        (id (plist-get notice :id))
        (key (plist-get cause :key))
        (list-buffer (current-buffer)))
    (insert "  ")
    (insert-text-button
     (pcase action
       ('start-acp "Start with Claude Code (scoped API key and budget)")
       ('start-gptel "Start with gptel")
       ('discard "Discard proposal")
       ('forge-approve "Approve")
       ('forge-reconcile "Reconcile")
       ('forge-close "Close without retry")
       (_ (capitalize (symbol-name action))))
     'follow-link t
     'action (lambda (_button)
               (niwa-with-diagnostic-errors workspace
                 (niwa-notice-act action workspace id key #'niwa-notice--open-in-emacs
                                  #'niwa--display-chat-buffer)
                 (with-current-buffer list-buffer (niwa-notice--render-list)))))))

(defun niwa-notice--render-list (&rest _)
  "Refresh the current notice list, including retained seen notices."
  (let ((groups (niwa-with-diagnostic-errors 'global (niwa-notice-groups t)))
        (inhibit-read-only t))
    (erase-buffer)
    (unless groups (insert "No owner notices.\n"))
    (dolist (group groups)
      (insert (propertize (or (car group) "Unassigned repository") 'face 'bold) "\n")
      (dolist (notice (cdr group))
        (insert (format-time-string "%F %R %Z" (plist-get notice :created-at))
                (if (plist-get notice :seen-at) "  (seen)\n" "\n"))
        (dolist (cause (plist-get notice :causes))
          (insert "  " (plist-get cause :text) "\n")
          (dolist (action (niwa-notice-cause-actions cause notice))
            (niwa-notice--list-button action notice cause))
          (when-let* ((url (niwa-notice-cause-change-request-url cause)))
            (insert "  ")
            (insert-text-button "Open change request" 'follow-link t
                                'action (lambda (_button) (browse-url url))))
          (insert "\n")))
      (insert "\n"))
    (goto-char (point-min))))

;;;###autoload
(defun niwa-notices ()
  "List owner notices from all workspaces, with buttons to act on them."
  (interactive)
  (let ((buffer (get-buffer-create "*Niwa Notices*")))
    (with-current-buffer buffer
      (special-mode)
      (setq-local revert-buffer-function #'niwa-notice--render-list)
      (niwa-notice--render-list))
    (pop-to-buffer buffer)))

(provide 'niwa-notice-actions)
;;; niwa-notice-actions.el ends here
