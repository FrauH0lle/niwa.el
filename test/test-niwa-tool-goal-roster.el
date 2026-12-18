;;; test-niwa-tool-goal-roster.el --- Goal control across engines -*- lexical-binding: t -*-

;;; Commentary:
;; Inspect and control a live Goal through admitted offline turns.

;;; Code:

(require 'niwa-goal)
(require 'niwa-roster-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-roster-test-support"))

(niwa-deftest niwa-tool-goal-roster
  (:quiet t :doc "Create a Goal through eval and inspect its state through read")
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (cl-letf (((symbol-function 'niwa-goal-schedule-continuation) #'ignore))
      (pcase-let ((`(,_ ,_ ,_ ,_ (,empty ,created ,page ,active ,contract))
                   (niwa-roster-test--turn
                    "Create a Goal to publish the index."
                    '(("read" :file_path "sessions://current/goal")
                      ("eval" :expression "(niwa-call-tool \"goal-create\" :objective \"Publish the index\")")
                      ("read" :file_path "sessions://current/goal" :limit 1)
                      ("read" :file_path "sessions://current/goal")
                      ("read" :file_path "tools://goal-update")))))
        (should (string-search "null" empty))
        (should-not (string-search "goal-create" empty))
        (should (string-search "Publish the index" created))
        (should-not (string-search "goal-update" page))
        (should (string-search "Publish the index" active))
        (should (string-search "tools://goal-update" active))
        (should (string-search "niwa-call-tool \"goal-update\"" contract))))))

(niwa-deftest niwa-tool-goal-native-roster
  (:quiet t :doc "Expose native Goal creation only while eligible")
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (dolist (spec '((:inspect goal) (:tool ("niwa" "goal-create")) (:tool ("niwa" "goal-update"))))
      (niwa-preset-add-session-tool spec))
    (cl-letf (((symbol-function 'niwa-goal-schedule-continuation) #'ignore))
      (pcase-let ((`(,names ,_ ,_ ,_ (,created ,refused ,active ,contract))
                   (niwa-roster-test--turn
                    "Create a Goal to publish the index."
                    '(("goal-create" :objective "Publish the index")
                      ("goal-create" :objective "Replace the index")
                      ("read" :file_path "sessions://current/goal")
                      ("read" :file_path "tools://goal-update")))))
        (should (member "goal-create" names))
        (should (eq (eq engine 'acp) (not (null (member "goal-update" names)))))
        (should (string-search "Publish the index" created))
        (should (string-search (if (eq engine 'acp) "unavailable" "Unknown tool") refused))
        (should (string-search "Publish the index" active))
        (should (string-search "Native: call goal-update directly" contract))
        (should (string-search "tools://goal-update" active))))))

(niwa-deftest niwa-tool-goal-restricted-roster
  (:quiet t :doc "Respect tool restrictions when offering Goal operations")
  (niwa-roster-test--with-engines
    (niwa-define-preset goal-observer
      :description "Goal inspection fixture"
      :tools '((:inspect goal) (:tool "goal-create") ,extra)
      :agents nil :system "Inspect progress.")
    (niwa-preset-apply 'goal-observer)
    (cl-letf (((symbol-function 'niwa-goal-schedule-continuation) #'ignore))
      (pcase-let ((`(,names ,_ ,_ ,_ (,created ,active))
                   (niwa-roster-test--turn
                    "Create a Goal to publish the index."
                    '(("goal-create" :objective "Publish the index")
                      ("read" :file_path "sessions://current/goal")))))
        (should (member "read" names))
        (should-not (member "eval" names))
        (should (eq (and (eq engine 'acp) (equal ',extra '(:tool "goal-update")))
                    (not (null (member "goal-update" names)))))
        (should (string-search "Publish the index" created))
        (should (string-search "Publish the index" active))
        (should-not (string-search "goal-update" active)))))
  (extra)
  (:tool ("niwa" "read")) (:tool "goal-update"))

(niwa-deftest niwa-tool-goal-decision
  (:quiet t :doc "Persist the blocked Goal decision and reject stale updates")
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (when ,native (niwa-preset-add-session-tool '(:tool ("niwa" "goal-update"))))
    (cl-letf (((symbol-function 'niwa-goal-schedule-continuation) #'ignore))
      (let ((goal (niwa-goal-start "Publish the index")))
        (setf (niwa-goal-turns-run goal) 3)
        (pcase-let ((`(,names ,input ,_ ,_ (,reply ,inactive ,stale))
                     (niwa-roster-test--turn
                      nil
                      (list (if ,native '("goal-update" :status "blocked" :summary "Restore service")
                              '("eval" :expression "(niwa-call-tool \"goal-update\" :status \"blocked\" :summary \"Restore service\")"))
                            '("read" :file_path "sessions://current/goal")
                            (if ,native '("goal-update" :status "complete")
                              '("eval" :expression "(niwa-call-tool \"goal-update\" :status \"complete\")")))
                      nil 'goal)))
          (should (eq ,native (not (null (member "goal-update" names)))))
          (should (string-search "three consecutive goal turns" input))
          (should (string-search "Goal blocked" reply))
          (should (string-search "Restore service" inactive))
          (should-not (string-search "goal-update" inactive))
          (should (string-search (cond ((not ,native) "not available")
                                       ((eq engine 'acp) "unavailable")
                                       (t "Unknown tool")) stale)))
        (cl-labels ((check-decision (&optional reopened)
                      (let ((current (niwa-session-goal session)))
                        (should (equal (niwa-goal-id goal) (niwa-goal-id current)))
                        (should (eq 'blocked (niwa-goal-status current)))
                        (should (equal "Restore service" (niwa-goal-reason current))))
                      (with-current-buffer (niwa-view--ensure buffer)
                        (niwa-view--full-rerender)
                        (when (and reopened (eq engine 'gptel)) (niwa-view-previous-segment))
                        (goto-char (niwa-view-transcript-tail))
                        (should (search-backward "goal-update: blocked" nil t))
                        (niwa-view-toggle-section)
                        (should (search-forward "Goal blocked" (niwa-view-transcript-tail) t)))))
          (check-decision)
          (niwa-roster-test--turn "Check current status." '(("read" :file_path "sessions://current/goal")) t t)
          (let ((path (niwa-session-save-path session)))
            (test-niwa-session-persistence--release-and-kill buffer session)
            (setq buffer (niwa-session-persistence-restore path nil nil workspace))
            (set-buffer buffer)
            (setq session niwa--session))
          (check-decision t)))))
  (native)
  t nil)

(provide 'test-niwa-tool-goal-roster)
;;; test-niwa-tool-goal-roster.el ends here
