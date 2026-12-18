;;; test-niwa-resource-discovery.el --- Caller-scoped resource discovery -*- lexical-binding: t; -*-

;;; Commentary:
;; Compare advertised addresses with the Read and completion boundaries.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-artifact-store)
(require 'niwa-resource-capf)
(require 'niwa-skills-core)
(require 'niwa-tool-fs-read)
(require 'niwa-workspace-resource)

(defun niwa-resource-discovery-test--read (address context)
  "Return the delivered Read text for ADDRESS prepared in CONTEXT."
  (let* ((attempt (niwa-resource-prepare 'read address context))
         (niwa-resource-current-attempts (list (cons address attempt)))
         outcome)
    (unwind-protect
        (progn
          (niwa-tool-fs-read (lambda (value) (setq outcome value)) (list :file_path address))
          (niwa-test--await 5 "Read did not settle" outcome)
          (when (eq 'error (plist-get outcome :status)) (ert-fail outcome))
          (plist-get outcome :result))
      (niwa-resource-discard-attempts (list attempt)))))

(defun niwa-resource-discovery-test--complete (token buffer)
  "Return completion candidates for TOKEN from BUFFER's composer."
  (with-temp-buffer
    (setq-local niwa--data-buffer buffer)
    (insert token)
    (all-completions "" (nth 2 (niwa-resource-capf)))))

(niwa-deftest niwa-workspace-resource-execute/discovery
  (:doc "The workspace index and composer use the caller's root and Inbox access")
  (let* ((workspace (niwa-workspace--create :root default-directory))
         (session (niwa-session--create :session-id "here" :workspace workspace))
         (agent (niwa-agent-invocation--create :parent-session session :path "/root/reviewer"))
         (requests "workspace://requests/"))
    (with-temp-buffer
      (setq-local niwa--session session)
      (pcase-dolist (`(,invocation ,inbox-grant) `((nil nil) (nil t) (,agent t)))
        (setq-local niwa--agent-invocation invocation)
        (setf (niwa-session-tool-inspections session) (when inbox-grant '((:inspect inbox))))
        (let* ((context (list :session session :invocation invocation :origin (niwa-current-origin)))
               (text (niwa-resource-discovery-test--read "workspace://" context))
               (entries (niwa-resource-discovery-test--complete "workspace://" (current-buffer))))
          (should (string-search "workspace://work/" text))
          (should (member "workspace://work/" entries))
          (dolist (link '("workspace://connections/" "workspace://inbox/"))
            (should (eq (and inbox-grant (not invocation)) (and (string-search link text) t)))
            (should (eq (and inbox-grant (not invocation)) (and (member link entries) t))))
          (if invocation
              (progn
                (should-not (string-search requests text))
                (should-not (member requests entries))
                (should-not (niwa-resource-discovery-test--complete requests (current-buffer)))
                (dolist (op '(read glob grep))
                  (should-error (niwa-resource-prepare op requests context)
                                :type 'niwa-resource-error)))
            (should (string-search requests text))
            (should (member requests entries))))))))

(niwa-deftest niwa-resource--skill-list-result/discovery
  (:doc "A user-only skill remains discoverable while inspection-only Read explains its limit")
  (let* ((root default-directory)
         (dir (file-name-concat root ".niwa/skills/implement"))
         (workspace (niwa-workspace--create :root root))
         (session (niwa-session--create :session-id "here" :workspace workspace
                                        :tool-inspections '((:inspect skills))))
         (niwa-skills-include-bundled nil))
    (make-directory dir t)
    (with-temp-file (file-name-concat dir "SKILL.md")
      (insert "---\nname: implement\ndescription: Check a change\n"
              "disable-model-invocation: true\n---\nFixture guidance body\n"))
    (setf (niwa-session-skills session) (niwa-skills-scan root '(".niwa/skills/") workspace))
    (with-temp-buffer
      (setq-local niwa--session session)
      (let* ((limit (list :owner session :session session :native '(skills)))
             (context (list :session session :limited-read limit))
             (text (niwa-resource-discovery-test--read "skill://" context)))
        (should (string-search "opening skill sources requires ordinary read" text))
        (should (string-search "[guidance available; user-only invocation]" text))
        (should (string-match "skill://implement@[0-9a-f]\\{64\\}" text))
        (should-not (string-search "Fixture guidance body" text))
        (let ((address (match-string 0 text)))
          (should-error (niwa-resource-prepare 'read address context) :type 'niwa-resource-error)
          (should (equal (file-name-concat dir "SKILL.md")
                         (niwa-resource-visit-path address (list :session session)))))))))

(niwa-deftest niwa-workspace-resource--agents/discovery
  (:doc "Inspection-only roster links to activity, not exact metadata or private results")
  (let* ((workspace (niwa-workspace--create :root default-directory))
         (session (niwa-session-create "Caller" workspace nil "here"))
         (path "/root/work")
         (record (niwa-agent-record--create :path path :role "worker" :activity 'idle
                                            :settled-outcome 'completed :settled-result "Fixture result"))
         (activity "sessions://current/agents/")
         (result "sessions://here/agents/root/work"))
    (niwa-session--set-agent-registry session (list (cons path record)))
    (setf (niwa-session-tool-inspections session) '((:inspect agents)))
    (with-temp-buffer
      (setq-local niwa--session session)
      (setf (niwa-session-root-buffer session) (current-buffer))
      (let* ((ordinary (list :session session))
             (limit (list :owner session :session session :native '(agents)))
             (restricted (list :session session :limited-read limit))
             (roster (niwa-resource-discovery-test--read "sessions://" restricted))
             (tree (niwa-resource-discovery-test--read activity restricted)))
        (should (string-search activity roster))
        (should (string-search "session:here" roster))
        (should-not (string-search "sessions://here" roster))
        (should (string-search path tree))
        (should-not (string-search result tree))
        (dolist (address (list "sessions://here" result))
          (should-error (niwa-resource-prepare 'read address restricted) :type 'niwa-resource-error))
        (should (string-search "sessions://here" (niwa-resource-discovery-test--read "sessions://" ordinary)))
        (should (string-search result (niwa-resource-discovery-test--read activity ordinary)))
        (should (string-search "Fixture result" (niwa-resource-discovery-test--read result ordinary)))))))

(niwa-deftest niwa-resource-capf/discovery
  (:doc "Completes authored HTML files and retained output under the caller alias")
  (let* ((workspace (niwa-workspace--create :root default-directory))
         (session (niwa-session--create :session-id "here" :workspace workspace
                                        :save-path (file-name-concat default-directory "here")))
         (retained (file-name-concat (niwa-session-save-path session) "tool-results")))
    (niwa-artifact-store-create-meta workspace "site" "index.html")
    (niwa-artifact-store-create-meta workspace "board" "board.json" 'whiteboard)
    (make-directory retained t)
    (with-temp-file (file-name-concat retained "result.txt") (insert "Retained result"))
    (with-temp-buffer
      (setq-local niwa--session session)
      (let ((buffer (current-buffer)))
        (should (equal '("sessions://current")
                       (niwa-resource-discovery-test--complete "sessions://cur" buffer)))
        (dolist (owner '("current" "here"))
          (let ((prefix (concat "sessions://" owner "/executions/output/")))
            (should (equal (list (concat prefix "result.txt"))
                           (niwa-resource-discovery-test--complete prefix buffer)))))
        (should-not (niwa-resource-discovery-test--complete "sessions://other/executions/output/" buffer))
        (should (equal '("artifact://site/files")
                       (niwa-resource-discovery-test--complete "artifact://site/f" buffer)))
        (should-not (niwa-resource-discovery-test--complete "artifact://board/f" buffer))))))

(provide 'test-niwa-resource-discovery)
;;; test-niwa-resource-discovery.el ends here
