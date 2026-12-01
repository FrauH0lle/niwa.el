;;; test-niwa-notice-store.el --- Durable host notices -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the notice store with real per-workspace files.

;;; Code:

(require 'niwa-notice-store)
(require 'niwa-collaboration-lobby)
(require 'niwa-schedule)
(require 'niwa-session-control-fs)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

(niwa-deftest niwa-notice-store/add ()
  ,test
  (test)
  :doc "stores notices outside the workspace and lists them with no lobby"
  (let* ((process-environment (copy-sequence process-environment))
         (workspace (expand-file-name "project/"))
         (other (expand-file-name "other/")))
    (setenv "XDG_STATE_HOME" (expand-file-name "state"))
    (make-directory workspace)
    (make-directory other)
    (let ((default-directory workspace))
      (should (plist-get (niwa-notice-store-add workspace 'suggestion "Take a look" "one"
                                               :thread "pull/1" :action '(:kind start)) :id)))
    (niwa-notice-store-add other 'summary "Waiting" "two")
    (should-not (file-in-directory-p (niwa-notice-store-directory) workspace))
    (should (= 2 (length (niwa-notice-store-list))))
    (let ((notice (car (niwa-notice-store-list workspace))))
      (should (equal (plist-get notice :workspace) workspace))
      (should (equal (plist-get notice :thread) "pull/1"))
      (should (equal (plist-get (car (plist-get notice :causes)) :action) '(:kind start))))))

(niwa-deftest niwa-notice-store/durable-admission
  (:doc "a visible rename is not durable admission or permission to push")
  (let* ((process-environment (copy-sequence process-environment))
         (workspace (expand-file-name "project/"))
         (program (symbol-function 'niwa-session-control-fs-run-program))
         (fail t) events)
    (setenv "XDG_STATE_HOME" (expand-file-name "state"))
    (cl-letf (((symbol-function 'niwa-session-control-fs-run-program)
               (lambda (operations &optional lock)
                 (when (eq (plist-get (car operations) :op) 'sync-file-and-directories)
                   (should (file-exists-p (plist-get (car operations) :path)))
                   (push 'sync events)
                   (when fail (signal 'file-error '("Injected sync failure"))))
                 (funcall program operations lock)))
              ((symbol-function 'niwa-collaboration-lobby-push-owner-notice)
               (lambda () (push 'push events))))
      (dotimes (_ 2)
        (should-error (niwa-notice-store-add workspace 'conflict "Conflict" "one" :push t)
                      :type 'file-error))
      (setq fail nil)
      (should-not (niwa-notice-store-add workspace 'conflict "Conflict" "one" :push t))
      (should (length= (niwa-notice-store-list workspace) 1))
      (should (equal events '(sync sync sync)))
      (should (plist-get (niwa-notice-store-add workspace 'hold "Held" "two" :push t) :push))
      (should (equal events '(push sync sync sync sync))))))

(niwa-deftest niwa-notice-store/thread ()
  ,test
  (test)
  :doc "coalesces by thread, preserves actions and only claims the first push"
  (let* ((process-environment (copy-sequence process-environment))
         (workspace (expand-file-name "project/")))
    (setenv "XDG_STATE_HOME" (expand-file-name "state"))
    (let ((suggestion (niwa-notice-store-add workspace 'suggestion "Take a look" "one"
                                            :thread "pull/1" :push t :action '(:kind start)))
          (hold (niwa-notice-store-add workspace 'hold "Run failed" "two"
                                      :thread "pull/1" :push t :action '(:kind release))))
      (should-not (plist-get suggestion :push))
      (should (equal (plist-get suggestion :id) (plist-get hold :id)))
      (should (plist-get hold :push))
      (should-not (plist-get (niwa-notice-store-add workspace 'conflict "Two matches" "three"
                                                   :thread "pull/1" :push t) :push))
      (should-not (niwa-notice-store-add workspace 'permission "Replay" "two"
                                         :thread "pull/2" :push t))
      (let* ((notices (niwa-notice-store-list workspace))
             (causes (plist-get (car notices) :causes)))
        (should (= (length notices) 1))
        (should (equal (mapcar (lambda (cause) (plist-get cause :kind)) causes)
                       '(hold conflict suggestion)))
        (should (equal (mapcar (lambda (cause) (plist-get cause :action)) causes)
                       '((:kind release) nil (:kind start))))))))

(niwa-deftest niwa-notice-store/lifecycle ()
  ,test
  (test)
  :doc "opening permits a new unseen slot; seen run notices expire and causes can be cleared"
  (let* ((process-environment (copy-sequence process-environment))
         (workspace (expand-file-name "project/"))
         (now 1000000)
         (niwa-schedule-clock (lambda () now)))
    (setenv "XDG_STATE_HOME" (expand-file-name "state"))
    (let ((first (niwa-notice-store-add workspace 'notify "CI red" "one"
                                        :thread "pull/1" :push t)))
      (should (niwa-notice-store-mark-seen workspace (plist-get first :id)))
      (let ((next (niwa-notice-store-add workspace 'hold "Held" "two"
                                         :thread "pull/1" :push t)))
        (should (plist-get next :push))
        (should-not (equal (plist-get first :id) (plist-get next :id))))
      (cl-incf now (1- (* 14 86400)))
      (should (= (length (niwa-notice-store-list workspace)) 2))
      (cl-incf now)
      (should (= (length (niwa-notice-store-list workspace)) 1))
      (should (niwa-notice-store-remove-cause workspace "two"))
      (should-not (niwa-notice-store-list workspace))
      (should-not (niwa-notice-store-add workspace 'hold "Held" "two"
                                         :thread "pull/1" :push t)))))

(niwa-deftest niwa-notice-store/quarantine ()
  ,test
  (test)
  :doc "quarantines malformed or structurally damaged files without affecting other workspaces"
  (let* ((process-environment (copy-sequence process-environment))
         (workspace (expand-file-name "project/"))
         (other (expand-file-name "other/")))
    (setenv "XDG_STATE_HOME" (expand-file-name "state"))
    (niwa-notice-store-add workspace 'summary "Waiting" "one")
    (let ((file (car (directory-files (niwa-notice-store-directory) t "\\.eld\\'"))))
      (niwa-notice-store-add other 'summary "Queued" "two")
      (dolist (damage '("(:keys" "(:keys (\"one\") :notices (broken))"))
        (write-region damage nil file)
        (let (warnings)
          (niwa-test--with-captured-diagnostics warnings
            (should (equal (mapcar (lambda (n) (plist-get n :workspace)) (niwa-notice-store-list))
                           (list other))))
          (should warnings))
        (should-not (file-exists-p file)))
      (should (= (length (directory-files (niwa-notice-store-directory) t "\\.damaged-")) 2))
      (should (niwa-notice-store-add workspace 'summary "Waiting" "one")))))

(niwa-deftest niwa-notice-store/receipts ()
  ,test
  (test)
  :doc "text receipts for threadless notices span runs but are scoped to a workspace"
  (let* ((process-environment (copy-sequence process-environment))
         (workspace (expand-file-name "project/"))
         (other (expand-file-name "other/"))
         (now 1000000)
         (niwa-schedule-clock (lambda () now)))
    (setenv "XDG_STATE_HOME" (expand-file-name "state"))
    (should (plist-get (niwa-notice-store-add workspace 'notify "CI red" "one"
                                             :push t :run-id "run-1") :push))
    (should-not (plist-get (niwa-notice-store-add workspace 'notify "On a thread" "two"
                                                 :thread "pull/1" :push t :run-id "run-1") :push))
    (cl-incf now 86399)
    (should-not (niwa-notice-store-add workspace 'notify "CI red" "three" :push t :run-id "run-2"))
    (should (niwa-notice-store-add other 'notify "CI red" "one" :run-id "run-3"))
    (cl-incf now)
    (should (niwa-notice-store-add workspace 'notify "CI red" "four" :run-id "run-2"))
    (should-not (niwa-notice-store-add workspace 'notify "CI red" "three" :run-id "run-2"))))

(niwa-deftest niwa-notice-store/proposal-replacement
  (:doc "proposal versions can replace a seen cause silently without dropping other causes")
  (let* ((process-environment (copy-sequence process-environment))
         (workspace (expand-file-name "project/")))
    (setenv "XDG_STATE_HOME" (expand-file-name "state"))
    (niwa-notice-store-add workspace 'permission "Needs permission" "permission"
                           :thread "pull/1" :push t)
    (let ((first (niwa-notice-store-add workspace 'proposal "Review change" "v1"
                                        :thread "pull/1" :push t :action '(:publish t))))
      (should (plist-get first :push))
      (should (equal '(permission proposal)
                     (mapcar (lambda (cause) (plist-get cause :kind))
                             (plist-get (car (niwa-notice-store-list workspace)) :causes))))
      (niwa-notice-store-mark-seen workspace (plist-get first :id))
      (let ((next (niwa-notice-store-add workspace 'proposal "Review change" "v2"
                                         :thread "pull/1" :push t :replace "v1")))
        (should (plist-get next :id))
        (should-not (plist-get next :push)))
      (should-not (niwa-notice-store-add workspace 'proposal "Replay" "v2" :replace "v1"))
      (should-not (niwa-notice-store-remove-cause workspace "v1"))
      (should (equal '("v2" "permission")
                     (mapcan (lambda (notice)
                               (mapcar (lambda (cause) (plist-get cause :key))
                                       (plist-get notice :causes)))
                             (niwa-notice-store-list workspace)))))))

(provide 'test-niwa-notice-store)
;;; test-niwa-notice-store.el ends here
