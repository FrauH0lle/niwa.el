;;; niwa-collaboration-publication.el --- Browser review of draft pull requests -*- lexical-binding: t; -*-

;;; Commentary:

;; A workspace lobby's owner links can read each staged draft pull request
;; exactly as Emacs shows it (`niwa-publication-view': destination, commits,
;; full diff, test report, title, body and the hash to approve).  Only an
;; owner whose access derives from live host authority may approve or reject:
;; the check runs on every frame, so revoking the host owner or invitation
;; takes effect at once, and a direct workspace owner link never decides.
;; The lobby dispatches "publication-list", "publication-view",
;; "publication-approve" and "publication-reject" to
;; `niwa-collaboration-publication-handle'.  Approving publishes at once,
;; which rechecks the approver; the browser never skips the exact hash.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'niwa-collaboration)
(require 'niwa-workspace)
(require 'niwa-publication-review)

;; `niwa-collaboration-owner'
(declare-function niwa-collaboration--owner "niwa-collaboration-owner" (room peer))
(autoload 'niwa-collaboration--owner "niwa-collaboration-owner")

;; `niwa-collaboration-guest'
(declare-function niwa-collaboration--request-id-p "niwa-collaboration-guest" (value))
(autoload 'niwa-collaboration--request-id-p "niwa-collaboration-guest")

;; `niwa-collaboration-invitation'
(declare-function niwa-collaboration-invitation-derived-owner-p
                  "niwa-collaboration-invitation" (lobby guest))
(defvar niwa-collaboration-lobby--lobbies)

(defconst niwa-collaboration-publication--listed 50
  "Most publications one list frame carries.")

(defun niwa-collaboration-publication--flag (value)
  "Return VALUE as a JSON boolean."
  (if value t :json-false))

(defun niwa-collaboration-publication--decider (lobby peer)
  "Return PEER's guest in LOBBY if its owner access derives from host authority.
Fail closed while the invitation module is unavailable."
  (when-let* ((guest (niwa-collaboration--owner lobby peer))
              ((or (fboundp 'niwa-collaboration-invitation-derived-owner-p)
                   (require 'niwa-collaboration-invitation nil t)))
              ((niwa-collaboration-invitation-derived-owner-p lobby guest)))
    guest))

(defun niwa-collaboration-publication--list-frame (workspace)
  "Return WORKSPACE's publication list frame."
  (list :t "publication-list"
        :items (vconcat
                (mapcar (lambda (r)
                          (list :id (plist-get r :id) :status (symbol-name (plist-get r :status))
                                :repository (plist-get r :repository) :branch (plist-get r :branch)
                                :title (plist-get r :title)
                                :open (niwa-collaboration-publication--flag
                                       (memq (plist-get r :status) '(pending approved)))))
                        (take niwa-collaboration-publication--listed (niwa-publication-list workspace))))))

(defun niwa-collaboration-publication--view (workspace id)
  "Return ID's exact review facts in WORKSPACE with browser key names."
  (let* ((v (niwa-publication-view workspace id)) (receipt (plist-get v :receipt)))
    (list :id (plist-get v :id) :status (symbol-name (plist-get v :status))
          :connection (plist-get v :connection) :repository (plist-get v :repository)
          :baseBranch (plist-get v :base-branch) :baseSha (plist-get v :base-sha)
          :branch (plist-get v :branch) :headSha (plist-get v :head-sha)
          :treeSha (plist-get v :tree-sha) :expectedRemoteHead (plist-get v :expected-remote-head)
          :commits (vconcat (plist-get v :commits)) :stat (plist-get v :stat)
          :diff (plist-get v :diff) :diffSha (plist-get v :diff-sha) :tests (plist-get v :tests)
          :title (plist-get v :title) :body (plist-get v :body)
          :receipt (and receipt (list :url (plist-get receipt :url) :remoteId (plist-get receipt :remote-id)
                                      :threadId (plist-get receipt :thread-id)))
          :reason (and (plist-get v :reason) (format "%s" (plist-get v :reason)))
          :followUpFailed (niwa-collaboration-publication--flag (plist-get v :announce-error))
          :disclosure (plist-get v :disclosure) :hash (plist-get v :hash)
          :open (niwa-collaboration-publication--flag (plist-get v :open)))))

(defun niwa-collaboration-publication--decide (workspace frame approver)
  "Apply FRAME's decision in WORKSPACE for APPROVER and return the reply fields."
  (let ((id (plist-get frame :id)) (hash (plist-get frame :hash)))
    (unless (stringp id) (user-error "Choose a publication"))
    (if (equal (plist-get frame :t) "publication-reject")
        (progn (niwa-publication-reject workspace id) (list :ok t :status "rejected"))
      (unless (stringp hash) (user-error "The review hash is missing"))
      (niwa-publication-approve workspace id hash (list :invitation (plist-get approver :invitation)))
      (let ((status (niwa-publication-publish workspace id)))
        (if (memq status '(published publishing))
            (list :ok t :status (symbol-name status))
          (list :ok :json-false :status (symbol-name status)
                :message (if (eq status 'unknown) "Publication could not be confirmed. Check the remote."
                           (format "Not published (%s)" status))))))))

(defun niwa-collaboration-publication-broadcast (workspace)
  "Send WORKSPACE's publication list to every owner link of its lobby."
  (when (hash-table-p (bound-and-true-p niwa-collaboration-lobby--lobbies))
    (maphash
     (lambda (_root lobby)
       (when (equal (niwa-workspace-root workspace) (niwa-workspace-root (plist-get lobby :workspace)))
         (maphash (lambda (peer guest)
                    (when (plist-get guest :owner)
                      (niwa-collaboration--send-guarded
                       lobby peer (niwa-collaboration-publication--list-frame workspace))))
                  (plist-get lobby :guests))))
     niwa-collaboration-lobby--lobbies)))

(defun niwa-collaboration-publication-handle (lobby peer frame)
  "Handle a publication FRAME from PEER in workspace LOBBY.
Any owner link may list and view.  Deciding needs live host authority."
  (when (niwa-collaboration--owner lobby peer)
    (let* ((workspace (plist-get lobby :workspace)) (type (plist-get frame :t))
           (id (plist-get frame :id)) (req (plist-get frame :reqId))
           (decider (niwa-collaboration-publication--decider lobby peer))
           (reply (lambda (frame) (niwa-collaboration--send-guarded lobby peer frame))))
      (pcase type
        ("publication-list" (funcall reply (niwa-collaboration-publication--list-frame workspace)))
        ("publication-view"
         (funcall reply
                  (condition-case err
                      (list :t "publication" :ok t :canDecide (niwa-collaboration-publication--flag decider)
                            :view (niwa-collaboration-publication--view workspace id))
                    (user-error (list :t "publication" :ok :json-false :id id :message (error-message-string err))))))
        ((or "publication-approve" "publication-reject")
         (when (niwa-collaboration--request-id-p req)
           (funcall reply
                    (append (list :t "publication-decision" :reqId req :id id)
                            (condition-case err
                                (progn (unless decider (user-error "Approval needs the host owner link"))
                                       (niwa-collaboration-publication--decide workspace frame decider))
                              (user-error (list :ok :json-false :message (error-message-string err)))
                              ;; Never echo an unexpected error: it could quote the frame.
                              (error (list :ok :json-false :message "The decision failed")))))))))))

(with-eval-after-load 'niwa-publication
  (add-hook 'niwa-publication-changed-functions #'niwa-collaboration-publication-broadcast))

(provide 'niwa-collaboration-publication)
;;; niwa-collaboration-publication.el ends here
