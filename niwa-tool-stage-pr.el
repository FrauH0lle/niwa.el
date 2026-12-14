;;; niwa-tool-stage-pr.el --- StagePullRequest tool -*- lexical-binding: t -*-

;;; Commentary:

;; Lets the responsible session propose a draft pull request.  It only stages:
;; the owner reviews and approves in Emacs, and a host publisher posts it, unless
;; the connection's `outbox.publish_permission' is `allow'.  The
;; destination, commits and diff come from host code and the connection; the
;; model supplies the branch name, wording and its own test report.

;;; Code:

(require 'subr-x)
(require 'niwa-structs)
(require 'niwa-tool-registry)
(require 'niwa-workspace)

(declare-function niwa-publication-stage "niwa-publication"
                  (workspace connection session-id thread-id directory args))

(defun niwa-tool-stage-pr--handle (callback args)
  "Stage the pull request described by ARGS and call CALLBACK with the result."
  (require 'niwa-publication)
  (let* ((session (or (bound-and-true-p niwa--session)
                      (user-error "StagePullRequest requires an active session")))
         (record (niwa-publication-stage
                  (niwa-session-workspace session) (plist-get args :connection)
                  (niwa-session-session-id session) (plist-get args :thread_id)
                  (niwa-session-working-directory session)
                  (list :branch (plist-get args :branch) :update-of (plist-get args :update_of)
                        :title (plist-get args :title) :body (plist-get args :body)
                        :tests (plist-get args :tests)))))
    (funcall callback
             (list :result (json-serialize
                            (if (eq 'pending (plist-get record :status))
                                (list :staged t :publication_id (plist-get record :id)
                                      :status "awaiting owner review"
                                      :message "Nothing is published until the owner approves this exact request.")
                              (list :staged t :publication_id (plist-get record :id)
                                    :status (symbol-name (plist-get record :status))
                                    :message "The owner allows draft pull requests on this connection, so this exact request was approved automatically. The status shows how far it got.")))))
    nil))

(defun niwa-tool-stage-pr--register ()
  "Register the StagePullRequest tool."
  (niwa-define-tool
   :name "StagePullRequest"
   :description "Propose a DRAFT pull request from your committed work for the owner to review. Commit first, check out the branch niwa/<name> in this checkout, run the tests on that commit, then call this. The owner reviews the exact diff and approves separately, unless they allowed draft pull requests on this connection; the result says which applied. To add review fixes to the same pull request, commit on the same branch and pass update_of with the earlier publication_id."
   :handler #'niwa-tool-stage-pr--handle
   :async-p t
   :args ((connection string :required "The connection that delivered the task.")
          (thread_id string :required "The thread you are responsible for, e.g. issue:1.")
          (branch string :optional "Local branch niwa/<name> holding the commits. Omit when update_of is given.")
          (update_of string :optional "publication_id of an earlier published request to continue on its branch.")
          (title string :required "Pull request title, one line. For updates, a review label only.")
          (body string :required "Pull request description. For updates, notes for the owner, not posted.")
          (tests string :required "The test commands you ran on this exact commit and their results."))
   :groups ()))

(provide 'niwa-tool-stage-pr)
;;; niwa-tool-stage-pr.el ends here
