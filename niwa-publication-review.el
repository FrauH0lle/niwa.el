;;; niwa-publication-review.el --- Owner review of a staged draft pull request -*- lexical-binding: t -*-

;;; Commentary:

;; Shows everything the owner approves -- exact destination, branch, commits,
;; the full diff, the session's test report and the title and body -- then
;; approves or rejects it.  Text is read-only: to change anything, reject and
;; ask the session to stage a revision.  `niwa-publication-view' returns the
;; same facts as data for other front ends, which must call
;; `niwa-publication-approve' with the hash they were shown.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'niwa-publication)

(defun niwa-publication-view (workspace id)
  "Return ID's reviewable facts in WORKSPACE as a plist, with :hash to approve."
  (let ((r (or (niwa-publication-find workspace id) (user-error "No such publication"))))
    (append (cl-loop for key in '(:id :status :connection :repository :base-branch :base-sha :branch
                                  :head-sha :tree-sha :expected-remote-head :commits :stat :diff
                                  :diff-sha :tests :title :body :receipt :reason :announce-error)
                     append (list key (plist-get r key)))
            (list :standing (and (plist-get (plist-get r :approver) :standing) t)
                  :disclosure
                  (concat (if-let* ((number (plist-get r :expected-remote-id)))
                              (format "Approving pushes the commits to DRAFT pull request #%s.  Its title and description stay unchanged.  " number)
                            "Approving pushes the branch and opens a DRAFT pull request.  ")
                          "Everyone who can read the repository can see the changes.  Niwa never merges.")
                  :hash (plist-get r :request-hash)
                  :open (and (memq (plist-get r :status) '(pending approved)) t)))))

(defun niwa-publication-describe (workspace id)
  "Return the review text for ID in WORKSPACE."
  (let ((v (niwa-publication-view workspace id)))
    (format "%s\n\nStatus: %s%s\nDestination: %s, branch %s (%s), base %s at %s\nHead: commit %s, tree %s\n\nCommits:\n%s\n\nChanged files:\n%s\nTests, as reported by the session for this exact commit (Niwa did not run or verify them):\n%s\n\n%s: %s\n\n%s\n\nDiff (sha256 %s):\n%s"
            (plist-get v :disclosure) (plist-get v :status)
            (concat (if-let* ((reason (plist-get v :reason))) (format " (%s)" reason) "")
                    (if (eq (plist-get v :status) 'unknown) " -- check the remote before trying again" "")
                    (if-let* ((receipt (plist-get v :receipt)))
                        (format " -- %s" (or (plist-get receipt :url) (plist-get receipt :thread-id))) "")
                    (if (plist-get v :standing) " -- approved under Allow, not by a person" "")
                    (if-let* ((e (plist-get v :announce-error)))
                        (format " -- follow-up not set up: %s" e) ""))
            (plist-get v :repository) (plist-get v :branch)
            (if (plist-get v :expected-remote-head)
                (format "update, fast-forward from %s" (substring (plist-get v :expected-remote-head) 0 12))
              "new branch")
            (plist-get v :base-branch) (substring (plist-get v :base-sha) 0 12)
            (plist-get v :head-sha) (plist-get v :tree-sha)
            (mapconcat #'identity (plist-get v :commits) "\n") (plist-get v :stat)
            (plist-get v :tests) (if (plist-get v :expected-remote-head) "Update notes (not posted)" "Title")
            (plist-get v :title) (plist-get v :body)
            (plist-get v :diff-sha) (plist-get v :diff))))

(defun niwa-publication-review--approve (workspace view)
  "Confirm and publish VIEW in WORKSPACE if its review hash still matches."
  (when (yes-or-no-p (if (plist-get view :expected-remote-head)
                         "Push these commits to the existing DRAFT pull request? "
                       "Open this DRAFT pull request exactly as shown? "))
    (niwa-publication-approve workspace (plist-get view :id) (plist-get view :hash))
    (niwa-publication-publish workspace (plist-get view :id))))

;;;###autoload
(defun niwa-publication-review (workspace id)
  "Review publication ID in WORKSPACE, then approve or reject it."
  (interactive
   (let* ((workspace (niwa-workspace-current))
          (choices (mapcar (lambda (r) (cons (format "%s: %s %s (%s)" (plist-get r :status)
                                                     (plist-get r :repository) (plist-get r :title)
                                                     (plist-get r :id))
                                             (plist-get r :id)))
                           (niwa-publication-list workspace))))
     (unless choices (user-error "No pull requests to review in this workspace"))
     (list workspace (cdr (assoc (completing-read "Review publication: " choices nil t) choices)))))
  (let ((v (niwa-publication-view workspace id)))
    (with-current-buffer (get-buffer-create "*niwa publication review*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (special-mode)
        (insert (niwa-publication-describe workspace id) "\n\n")
        (when (plist-get v :open)
          (when (eq (plist-get v :status) 'pending)
            (insert-text-button (if (plist-get v :expected-remote-head)
                                    "[Approve and update draft PR]" "[Approve and open draft PR]")
                                'follow-link t
                                'action (lambda (_) (niwa-publication-review--approve workspace v)))
            (insert "  "))
          (insert-text-button "[Reject]" 'follow-link t
                              'action (lambda (_) (niwa-publication-reject workspace id)
                                        (message "Rejected; nothing was sent")))))
      (goto-char (point-min))
      (pop-to-buffer (current-buffer)))))

(provide 'niwa-publication-review)
;;; niwa-publication-review.el ends here
