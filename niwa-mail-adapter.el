;;; niwa-mail-adapter.el --- Maildir ingress to the Inbox, drafts only -*- lexical-binding: t -*-

;;; Commentary:

;; Reads RFC 822 messages from a local maildir's `new/' directory and submits
;; each as an Inbox event.  There is no sending code: this adapter registers no
;; sender with the Outbox, so a reply the session stages stays a draft the
;; owner can only read (`niwa-workspace-outbox-describe').
;;
;; Sender trust boundary.  A message's From header is display text; anyone can
;; write it.  The sender is the address in `X-Niwa-Verified-From', which the
;; owner-controlled ingress (the delivery agent that writes the maildir) must
;; delete from every inbound message and set only after it has verified the
;; sender (for example SPF/DKIM/DMARC).  A message whose verified address is
;; absent or not in `:senders' is never submitted, in a bound thread as well
;; as for a new one, because the Inbox itself skips start rules on a bound
;; thread.  Rejected mail stays in `new/' untouched.
;;
;; Keys: the event key is the Message-ID and the thread key the first id in
;; References (else In-Reply-To, else the message's own).  A file moves to
;; `cur/' only after the Inbox acknowledges the saved event, so a crash
;; before that leaves it in `new/' and a re-read is deduplicated.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'mail-utils)
(require 'niwa-workspace-inbox)
(require 'niwa-workspace-outbox)

(cl-defstruct (niwa-mail-adapter
               (:constructor niwa-mail-adapter--make)
               (:copier nil))
  "A maildir (MAILDIR) whose mail from SENDERS reaches CONNECTION's Inbox."
  workspace connection maildir senders)

(defun niwa-mail--ids (header)
  "Return the message ids, without angle brackets, named by HEADER."
  (let ((start 0) ids)
    (while (and header (string-match "<\\([^<>[:space:]]+\\)>" header start))
      (push (match-string 1 header) ids)
      (setq start (match-end 0)))
    (nreverse ids)))

(defun niwa-mail--parse (file)
  "Return FILE's (:id :thread :author :subject :body), or nil when unusable.
At most 64 KB are read.  :author is the ingress-verified sender, or nil."
  (with-temp-buffer
    (insert-file-contents file nil 0 65536)
    (goto-char (point-min))
    (let ((body-start (and (re-search-forward "\n\n" nil t) (point))))
      (narrow-to-region (point-min) (or body-start (point-max)))
      (when-let* ((id (car (niwa-mail--ids (mail-fetch-field "message-id")))))
        (list :id id
              :thread (concat "mail:" (or (car (niwa-mail--ids (mail-fetch-field "references")))
                                          (car (niwa-mail--ids (mail-fetch-field "in-reply-to")))
                                          id))
              :author (when-let* ((v (mail-fetch-field "x-niwa-verified-from")))
                        (downcase (string-trim v)))
              :subject (or (mail-fetch-field "subject") "")
              :body (progn (widen) (if body-start (buffer-substring body-start (point-max)) "")))))))

(defun niwa-mail--acknowledge (adapter name message)
  "For ADAPTER, move NAME to cur/ and tell the owner once about MESSAGE.
Call this only once the Inbox has saved the event."
  (let* ((maildir (niwa-mail-adapter-maildir adapter))
         (workspace (niwa-mail-adapter-workspace adapter))
         (connection (niwa-mail-adapter-connection adapter))
         (id (plist-get message :id)))
    (when (eq 'committed (plist-get (niwa-workspace-inbox-find-receipt workspace connection id)
                                    :status))
      (niwa-workspace-outbox-notify-owner
       workspace (format "mail:%s:%s" connection id)
       (format "Mail from %s (%s) went to a task session; any reply stays a draft: M-x niwa-workspace-outbox-review."
               (plist-get message :author)
               (truncate-string-to-width
                (replace-regexp-in-string "[^[:print:]]" " " (plist-get message :subject)) 80))))
    (rename-file (file-name-concat maildir "new" name) (file-name-concat maildir "cur" name) t)))

(defun niwa-mail-poll (adapter)
  "Submit ADAPTER's maildir mail from permitted senders to the Inbox once.
Return nothing; the Inbox's receipts make a repeated poll harmless."
  (dolist (name (directory-files (file-name-concat (niwa-mail-adapter-maildir adapter) "new")
                                 nil "\\`[^.]"))
    (when-let* ((message (ignore-errors
                           (niwa-mail--parse
                            (file-name-concat (niwa-mail-adapter-maildir adapter) "new" name))))
                ((member (plist-get message :author) (niwa-mail-adapter-senders adapter))))
      (niwa-workspace-inbox-submit
       (niwa-mail-adapter-workspace adapter) (niwa-mail-adapter-connection adapter)
       (list :event-id (plist-get message :id) :thread-id (plist-get message :thread)
             :facts (list :author (plist-get message :author)
                          :body (format "%s\n%s" (plist-get message :subject)
                                        (plist-get message :body))))
       (lambda (_ok) (niwa-mail--acknowledge adapter name message))))))

(cl-defun niwa-mail-connection-start (workspace connection &key maildir senders settings)
  "Start CONNECTION reading MAILDIR for SENDERS in WORKSPACE; return the adapter.
Store SETTINGS first, if given; without Inbox settings nothing matches.
Run one recovery pass over this connection's saved Inbox state.  No sender
is registered with the Outbox, so nothing can be sent."
  (unless (and (stringp maildir) (file-name-absolute-p maildir) senders)
    (error "Mail connection %s needs an absolute maildir and at least one sender" connection))
  (when settings (niwa-workspace-inbox-write-settings workspace connection settings))
  (niwa-workspace-inbox-replay workspace connection)
  (niwa-mail-adapter--make :workspace workspace :connection connection
                           :maildir maildir :senders (mapcar #'downcase senders)))

;;; Setup and use from Lisp configuration

(defcustom niwa-mail-connections nil
  "Configured mail connections: an alist of (NAME . PLIST).
PLIST holds `:maildir', `:senders', `:settings'.  Nothing runs until the
owner calls `niwa-mail-start'; see docs/workspace-providers.md."
  :type '(alist :key-type string :value-type plist)
  :group 'niwa)

(defvar niwa-mail--started nil
  "Alist of ((WORKSPACE . NAME) . ADAPTER) for connections started this session.")

(defun niwa-mail--read-name ()
  "Read the name of a configured mail connection."
  (or (and niwa-mail-connections
           (completing-read "Mail connection: " (mapcar #'car niwa-mail-connections) nil t))
      (user-error "No `niwa-mail-connections' configured")))

;;;###autoload
(defun niwa-mail-start (name)
  "Start the configured mail connection NAME in this workspace."
  (interactive (list (niwa-mail--read-name)))
  (let ((workspace (niwa-workspace-current)))
    (setf (alist-get (cons workspace name) niwa-mail--started nil nil #'equal)
          (apply #'niwa-mail-connection-start workspace name
                 (or (cdr (assoc name niwa-mail-connections))
                     (user-error "No configured mail connection %s" name))))
    (message "Mail connection %s started; run M-x niwa-mail-poll-now" name)))

;;;###autoload
(defun niwa-mail-poll-now (name)
  "Read the new mail of started connection NAME once."
  (interactive (list (niwa-mail--read-name)))
  (niwa-mail-poll (or (alist-get (cons (niwa-workspace-current) name) niwa-mail--started
                                 nil nil #'equal)
                      (user-error "Mail connection %s is not started; run M-x niwa-mail-start" name)))
  (message "Mail connection %s polled" name))

(provide 'niwa-mail-adapter)
;;; niwa-mail-adapter.el ends here
