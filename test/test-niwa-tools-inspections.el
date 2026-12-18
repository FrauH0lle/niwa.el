;;; test-niwa-tools-inspections.el --- Inspection-only requests -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the delivered schemas and results, including guesses beyond them.

;;; Code:

(require 'niwa-roster-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-roster-test-support"))
(require 'niwa-skills-invoke)
(require 'niwa-workspace-inbox)
(require 'niwa-subscription-usage-provider)
(require 'niwa-goal)
(require 'info)

(defun niwa-inspections-test--role (specs)
  "Return a frozen role with exactly SPECS."
  (niwa-agent--create :name "auditor" :description "Check status" :frozen-p t
                      :system-prompt "Report the requested evidence." :tools specs))

(niwa-deftest niwa-tools-inspection-retired (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (let* ((calls (cl-loop for name in niwa-roster-test--retired
                           append `((,name) ("eval" :expression ,(format "(niwa-call-tool %S)" name))
                                    ("read" :file_path ,(concat "tools://" name)))))
           (replies (nth 4 (niwa-roster-test--turn "Check unavailable tools." calls))))
      (should (= (length calls) (length replies)))
      (dolist (name niwa-roster-test--retired)
        (ert-info (name)
          (should (string-search (if (eq engine 'acp) "lacks its admitted tool"
                                   (concat "Unknown tool " name)) (pop replies)))
          (should (string-search (concat name " is not available in this eval") (pop replies)))
          (should (string-search "Tool unavailable to this caller" (pop replies))))))))

(niwa-deftest niwa-tools-inspection-tasks (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (with-temp-file (file-name-concat root "private") (insert "file-secret"))
    (pcase-let ((`(,names ,_ ,result ,schemas)
                 (niwa-roster-test--turn
                  "Check assigned tasks."
                  '(("read" :file_path "sessions://current/tasks/")
                    ("read" :file_path "sessions://current/goal")
                    ("read" :file_path "private"))
                  nil (niwa-inspections-test--role '((:inspect tasks))))))
      (should (equal names '("read")))
      (should (string-search "sessions://current/tasks/" (plist-get (elt schemas 0) :description)))
      (should (string-search "live observed" result))
      (should-not (string-search "file-secret" result))
      (should (= 2 (1- (length (split-string result "Outside this inspection"))))))))

(niwa-deftest niwa-tools-inspection-catalog (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (with-temp-file (file-name-concat root "check.el") (insert "(defun local-check () t)\n"))
    (pcase-let ((`(,names ,_ ,_ ,_ ,results)
                 (niwa-roster-test--turn
                  "Check agents and available tools."
                  '(("read" :file_path "tools://")
                    ("read" :file_path "tools://imenu")
                    ("read" :file_path "sessions://")
                    ("read" :file_path "sessions://current/agents/")
                    ("read" :file_path "sessions://current/agents/root/auditor")
                    ("read" :file_path "sessions://current/history/root")
                    ("imenu" :file_path "check.el") ("read" :file_path "check.el"))
                  nil (niwa-inspections-test--role
                       '((:inspect tools) (:discoverable (:inspect agents))
                         (:discoverable (:tool "imenu")))))))
      (should (equal (sort names) '("imenu" "read")))
      (should (string-search "tools://imenu imenu [Native" (nth 0 results)))
      (should (string-search "file_path" (nth 1 results)))
      (should (string-search "Workspace roots observed" (nth 2 results)))
      (should (string-search "/root/auditor" (nth 3 results)))
      (should (string-search "Outside this inspection" (nth 4 results)))
      (should (string-search "Outside this inspection" (nth 5 results)))
      (should (string-search "check.el:1: local-check" (nth 6 results)))
      (should (string-search "Outside this inspection" (nth 7 results))))))

(niwa-deftest niwa-tools-inspection-deferred-only (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (with-temp-file (file-name-concat root "check.el") (insert "(defun local-check () t)\n"))
    (pcase-let ((registered (gptel-get-tool "imenu"))
                (`(,names ,_ ,_ ,_ ,results)
                 (niwa-roster-test--turn
                  "Check agents and available tools."
                  '(("read" :file_path "tools://") ("imenu" :file_path "check.el")
                    ("read" :file_path "sessions://current/agents/") ("TaskList"))
                  nil (niwa-inspections-test--role
                       '((:inspect agents) (:discoverable (:inspect tools))
                         (:discoverable (:tool "imenu")))))))
      (should (equal names '("read")))
      (should (string-search "Outside this inspection" (nth 0 results)))
      (should-not (string-search "local-check" (nth 1 results)))
      (should (string-search "Live agents observed" (nth 2 results)))
      (should (eq registered (gptel-get-tool "imenu")))
      (should-error (gptel-get-tool "TaskList")))))

(niwa-deftest niwa-tools-inspection-inheritance (:quiet t)
  (niwa-roster-test--with-engines
    (setq-local niwa-preset-extra-tool-specs
                '((niwa-minimal (:inspect agents) (:discoverable (:group tasks)))))
    (niwa-preset-apply 'niwa-minimal)
    (pcase-let ((`(,names ,_ ,_ ,_ ,results)
                 (niwa-roster-test--turn
                  "Check assigned tasks and running commands."
                  '(("read" :file_path "sessions://current/agents/")
                    ("read" :file_path "sessions://current/executions/")
                    ("eval" :expression "(niwa-call-tool \"read\" :file_path \"sessions://current/tasks/\")"))
                  nil (niwa-agent-default))))
      (should (member "read" names))
      (should (string-search "Live agents observed" (nth 0 results)))
      (should (string-search "Outside this inspection" (nth 1 results)))
      (should (string-search "live observed" (nth 2 results))))))

(niwa-deftest niwa-tools-inspection-bridge (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (pcase-let ((`(,names ,_ ,_ ,schemas ,results)
                 (niwa-roster-test--turn
                  "Check assigned tasks and running commands."
                  '(("eval" :expression "(niwa-call-tool \"read\" :file_path \"sessions://current/executions/\")")
                    ("eval" :expression "(niwa-call-tool \"read\" :file_path \"sessions://current/executions/output/\")")
                    ("eval" :expression "(niwa-call-tool \"read\" :file_path \"sessions://current/tasks/\")"))
                  nil (niwa-inspections-test--role
                       '((:tool "eval") (:discoverable (:inspect executions))
                         (:discoverable (:inspect tasks)))))))
      (should (equal names '("eval")))
      (should (string-search "sessions://current/executions/" (plist-get (elt schemas 0) :description)))
      (should (string-search "Live here" (nth 0 results)))
      (should (string-search "Outside this inspection" (nth 1 results)))
      (should (string-search "live observed" (nth 2 results))))))

(niwa-deftest niwa-tools-inspection-plan (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-minimal)
    (niwa-plan-mode-enter session)
    (dolist (family '(skills info quotas goal inbox))
      (niwa-preset-add-session-tool (list :inspect family)))
    (niwa-workspace-inbox--tx
     workspace "route" "issue:2" nil
     (lambda (thread)
       (plist-put (plist-put thread :owner (list :session (niwa-session-session-id session)))
                  :events '((:event-id "note:1" :epoch 1 :phase claimed :title "Stored proof")))))
    (setf (niwa-session-goal session) (niwa-goal--create :id "g" :objective "Goal proof" :status 'complete
                                                        :tokens-used 7 :time-used-seconds 9 :turns-run 1))
    (niwa-skills-test--write-skill (file-name-concat root ".niwa/skills") "check"
                                   "name: check\ndescription: Check receipts" "Hidden source")
    (niwa-skills-install session buffer)
    (let ((Info-directory-list (list root)) (Info-additional-directory-list nil) (Info-file-completions nil))
      (with-temp-file (file-name-concat root "demo.info") (insert "Demo\n\x1f\nFile: demo,  Node: Top\n\nManual proof\n"))
      (cl-letf (((symbol-function 'niwa-subscription-usage-provider-backends)
                 (lambda () (list (cons gptel-backend t))))
                ((symbol-function 'niwa-subscription-usage-provider-readings)
                 (lambda (_ callback) (funcall callback '((:quota "Quota proof")) nil) #'ignore)))
        (pcase-let ((`(,names ,_ ,_ ,_ ,results)
                     (niwa-roster-test--turn
                      "Check progress."
                      `(("read" :file_path "sessions://current/goal") ("read" :file_path "niwa://quotas/")
                        ("read" :file_path "workspace://inbox/route/events/note%3A1")
                        ("read" :file_path "workspace://inbox/") ("read" :file_path "info://demo/Top")
                        ("read" :file_path "skill://")
                        ("read" :file_path ,(niwa-resource--skill-address
                                             (cl-find "check" (niwa-session-skills session)
                                                      :key #'niwa-skill-name :test #'equal)))))))
          (should (member "read" names))
          (should-not (member "eval" names))
          (should (string-search "Goal proof" (nth 0 results)))
          (should (string-search "Quota proof" (nth 1 results)))
          (should (string-search "Stored proof" (nth 2 results)))
          (should (string-search "Outside this inspection" (nth 3 results)))
          (should (string-search "Manual proof" (nth 4 results)))
          (should (string-search "Check receipts" (nth 5 results)))
          (should (string-search "Outside this inspection" (nth 6 results))))))))

(niwa-deftest niwa-tools-inspection-revocation (:quiet t)
  (niwa-roster-test--with-engines
    (setq-local niwa-preset-extra-tool-specs
                '((niwa-minimal (:inspect tools) (:inspect tasks) (:discoverable (:inspect quotas))
                             (:discoverable (:tool "imenu")))))
    (niwa-preset-apply 'niwa-minimal)
    (niwa-plan-mode-enter session)
    (with-temp-file (file-name-concat root "check.el") (insert "(defun local-check () t)\n"))
    (niwa-skills-activate-context 'user :bridge-tools '("imenu" "read" "inspect:quotas"))
    (let ((calls 0))
      (cl-letf (((symbol-function 'niwa-subscription-usage-provider-backends)
                 (lambda () (list (cons gptel-backend t))))
                ((symbol-function 'niwa-subscription-usage-provider-readings)
                 (lambda (_ callback)
                   (cl-incf calls)
                   (run-at-time 0 nil
                                (lambda ()
                                  (with-current-buffer buffer
                                    (niwa-skills-activate-context 'internal :bridge-tools nil)
                                    (funcall callback '((:quota "late-secret")) nil))))
                   #'ignore)))
        (pcase-let ((`(,names ,_ ,result ,_ ,results)
                     (niwa-roster-test--turn
                      "Check the file and quotas."
                      '(("read" :file_path "check.el") ("imenu" :file_path "check.el")
                        ("read" :file_path "niwa://quotas/") ("imenu" :file_path "check.el")
                        ("read" :file_path "niwa://quotas/") ("read" :file_path "tools://")
                        ("read" :file_path "check.el") ("read" :file_path "sessions://current/tasks/")))))
          (should (member "read" names))
          (should (member "imenu" names))
          (should-not (member "eval" names))
          (should (= calls 1))
          (should (string-search "defun local-check" (nth 0 results)))
          (should (string-search "check.el:1: local-check" (nth 1 results)))
          (should (string-search "quota access denied" (nth 2 results)))
          (should-not (string-search "late-secret" result))
          (should (string-search (if (eq engine 'acp) "imenu is no longer available" "Unknown tool imenu")
                                 (nth 3 results)))
          (should (string-search "Outside this inspection" (nth 4 results)))
          (should (string-search "tools://read" (nth 5 results)))
          (should-not (string-search "tools://imenu" (nth 5 results)))
          (should (string-search "Outside this inspection" (nth 6 results)))
          (should (string-search "live observed" (nth 7 results))))))))

(provide 'test-niwa-tools-inspections)
;;; test-niwa-tools-inspections.el ends here
