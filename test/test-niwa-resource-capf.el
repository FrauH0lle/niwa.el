;;; test-niwa-resource-capf.el --- Resource address completion tests -*- lexical-binding: t; -*-

;;; Commentary:

;;; Code:

(require 'cl-lib)
(require 'niwa-structs)
(require 'niwa-agent-control)
(require 'niwa-coordination)
(require 'niwa-resource)
(require 'niwa-resource-capf)
(require 'niwa-skills-core)
(require 'niwa-system)
(require 'niwa-tool-ui)
(require 'mcp-hub)
(require 'niwa-execution-spool-test-support
         (file-name-concat (file-name-directory (or buffer-file-name load-file-name))
                           "niwa-execution-spool-test-support"))
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))


;;
;;; Helpers

(defun niwa-resource-capf-test--candidates (result)
  "Return plain candidates from CAPF RESULT."
  (when result
    (all-completions "" (nth 2 result))))

(defun niwa-resource-capf-test--annotation (result candidate)
  "Return RESULT's annotation for CANDIDATE."
  (funcall (plist-get (nthcdr 3 result) :annotation-function) candidate))

(defun niwa-resource-capf-test--session (save-path)
  "Return a throwaway session rooted at SAVE-PATH."
  (niwa-session--create
   :name "resource-capf"
   :session-id "here"
   :save-path save-path
   :agent-registry nil
   :skills nil))


;;
;;; Completion

(niwa-deftest niwa-resource-capf-prefixes
  (:doc "offers the canonical scheme prefixes without a session")
  (with-temp-buffer
    (let ((niwa--session nil))
      (let ((result (niwa-resource-capf)))
        (should (equal
                 '("artifact://" "info://"
                   "mcp://" "memory://" "niwa://" "sessions://"
                   "skill://" "tools://" "workspace://")
                 (sort (niwa-resource-capf-test--candidates result)
                       #'string-lessp)))
        (dolist (candidate (niwa-resource-capf-test--candidates result))
          (should-not (get-text-property 0 'niwa-mention-binding
                                         candidate)))))))

(niwa-deftest niwa-resource-capf-paths
  (:doc "completes one bounded local or artifact directory level")
  (let* ((save-path (make-temp-file "niwa-resource-capf-" t))
         (local-root (file-name-concat save-path "local"))
         (artifact-root (file-name-concat save-path "tool-results"))
         (session (niwa-resource-capf-test--session save-path)))
    (unwind-protect
        (progn
          (make-directory (file-name-concat local-root "nested") t)
          (make-directory (file-name-concat artifact-root "batch") t)
          (with-temp-file (file-name-concat local-root "space name.md")
            (insert "local"))
          (with-temp-file (file-name-concat local-root "nested" "note.md")
            (insert "nested"))
          (with-temp-file (file-name-concat artifact-root "batch" "result.txt")
            (insert "artifact"))
          (make-directory (file-name-concat local-root "plans") t)
          (with-temp-file
              (file-name-concat local-root "plans" "current.md")
            (insert "# Managed plan"))
          (with-temp-buffer
            (setq niwa--session session)
            (insert "sessions://current/work/")
            (let* ((scanned nil)
                   (candidates
                    (cl-letf (((symbol-function 'niwa-agent-control-list-agents)
                               (lambda (&rest _) (setq scanned t) nil))
                              ((symbol-function 'niwa-tool-ui-workspace-roster)
                               (lambda (&rest _) (setq scanned t) nil)))
                      (niwa-resource-capf-test--candidates (niwa-resource-capf)))))
              (should-not scanned)
              (should (equal '("sessions://current/work/nested/"
                               "sessions://current/work/space%20name.md")
                             candidates))))
          (with-temp-buffer
            (setq niwa--session session)
            (insert "sessions://current/plans/")
            (should
             (member "sessions://current/plans/current.md"
                     (niwa-resource-capf-test--candidates
                      (niwa-resource-capf)))))
          (with-temp-buffer
            (setq niwa--session session)
            (insert "sessions://current/work/nested/")
            (should
             (member "sessions://current/work/nested/note.md"
                     (niwa-resource-capf-test--candidates
                      (niwa-resource-capf))))
            (dotimes (i 100)
              (with-temp-file (file-name-concat local-root "nested" (number-to-string i))))
            (should (length= (niwa-resource-capf-test--candidates (niwa-resource-capf)) 100))
            (insert "no")
            (should (equal (niwa-resource-capf-test--candidates (niwa-resource-capf))
                           '("sessions://current/work/nested/note.md"))))
          (with-temp-buffer
            (setq niwa--session session)
            (insert "sessions://here/executions/output/batch/")
            (should
             (member "sessions://here/executions/output/batch/result.txt"
                     (niwa-resource-capf-test--candidates
                      (niwa-resource-capf)))))
          (make-directory (file-name-concat artifact-root "logs"))
          (with-temp-file (file-name-concat artifact-root "logs" "old.log.gz"))
          (with-temp-buffer
            (setq niwa--session session)
            (insert "sessions://here/executions/output/logs/")
            (should (equal '("sessions://here/executions/output/logs/old.log")
                           (niwa-resource-capf-test--candidates (niwa-resource-capf)))))
          (let ((remote-session
                 (niwa-resource-capf-test--session
                  "/ssh:example.invalid:/tmp/resource-capf")))
            (cl-letf (((symbol-function 'file-directory-p)
                       (lambda (path)
                         (when (file-remote-p path)
                           (error "Remote root was probed"))
                         nil))
                      ((symbol-function 'directory-files)
                       (lambda (&rest _)
                         (error "Remote directory was listed"))))
              (with-temp-buffer
                (setq niwa--session remote-session)
                (insert "sessions://current/work/")
                (should-not (niwa-resource-capf))))))
      (delete-directory save-path t))))

(niwa-deftest niwa-resource-capf-skills
  (:doc "offers exact skill sources and bounded descendants")
  (let* ((root (make-temp-file "niwa-resource-capf-skill-" t))
         (skill-dir (file-name-concat root "alpha"))
         (skill-file (file-name-concat skill-dir "SKILL.md"))
         (plugin-dir (file-name-concat root "beta"))
         (plugin-file (file-name-concat plugin-dir "SKILL.md"))
         (session (niwa-resource-capf-test--session nil))
         (skill (niwa-skill--create
                 :name "alpha" :raw-name "alpha"
                 :source-file skill-file :source-dir skill-dir
                 :source 'project :source-family 'niwa
                 :description "Alpha skill"))
         (plugin-skill (niwa-skill--create
                        :name "demo:beta" :raw-name "beta"
                        :plugin-name "demo" :source-file plugin-file
                        :source-dir plugin-dir :source 'plugin
                        :description "Beta skill")))
    (unwind-protect
        (progn
          (make-directory skill-dir t)
          (make-directory plugin-dir t)
          (with-temp-file skill-file (insert "skill"))
          (with-temp-file (file-name-concat skill-dir "template.txt")
            (insert "template"))
          (make-directory (file-name-concat skill-dir "nested"))
          (with-temp-file (file-name-concat skill-dir "nested" "deep.txt")
            (insert "deep"))
          (with-temp-file plugin-file (insert "skill"))
          (with-temp-file (file-name-concat plugin-dir "prompt.md")
            (insert "prompt"))
          (setf (niwa-session-skills session) (list skill plugin-skill))
          (let ((exact (format "skill://alpha@%s"
                               (niwa-resource-skill-digest skill-file)))
                (plugin-exact
                 (format "skill://demo%%3Abeta@%s"
                         (niwa-resource-skill-digest plugin-file))))
            (cl-letf (((symbol-function 'niwa-skill-load-body)
                       (lambda (&rest _)
                         (error "Skill body must not be loaded")))
                      ((symbol-function 'niwa-mention-bindings-set)
                       (lambda (&rest _)
                         (error "Mention binding must not be created"))))
              (with-temp-buffer
                (setq niwa--session session)
                (insert "skill://")
                (let* ((result (niwa-resource-capf))
                       (candidates
                        (niwa-resource-capf-test--candidates result)))
                  (should (equal (sort candidates #'string<) (list exact plugin-exact)))
                  (dolist (candidate candidates)
                    (should-not (get-text-property
                                 0 'niwa-mention-binding candidate)))))
              (with-temp-buffer
                (setq niwa--session session)
                (insert "skill://alpha@")
                (let ((result (niwa-resource-capf)))
                  (should (member exact
                                  (niwa-resource-capf-test--candidates
                                   result)))
                  (should (string-match-p
                           "\\[local-niwa\\]"
                           (niwa-resource-capf-test--annotation
                            result exact)))))
              (with-temp-buffer
                (setq niwa--session session)
                (insert (concat exact "/"))
                (let* ((result (niwa-resource-capf))
                       (candidates
                        (niwa-resource-capf-test--candidates result)))
                  (should
                   (member (concat exact "/template.txt")
                           candidates))
                  (should
                   (string-match-p
                    "\\[local-niwa\\].*Alpha skill"
                    (niwa-resource-capf-test--annotation
                     result (concat exact "/template.txt"))))
                  (should (member (concat exact "/nested/")
                                  candidates))
                  (should-not
                   (member (concat exact "/nested/deep.txt")
                           candidates))))
              (with-temp-buffer
                (setq niwa--session session)
                (insert (concat plugin-exact "/"))
                (should
                 (member (concat plugin-exact "/prompt.md")
                         (niwa-resource-capf-test--candidates
                          (niwa-resource-capf)))))
              (with-temp-buffer
                (setq niwa--session session)
                (insert (concat exact "/"))
                (should
                 (member (concat exact "/template.txt")
                         (niwa-resource-capf-test--candidates
                          (niwa-resource-capf))))))))
      (delete-directory root t))))

(niwa-deftest niwa-resource-capf-niwa
  (:doc "completes documentation one level using directories and Markdown")
  (let* ((package (make-temp-file "niwa-resource-capf-docs-" t))
         (niwa-resource--source-dir package)
         (root (file-name-concat package "docs")))
    (unwind-protect
        (progn
          (make-directory (file-name-concat root "nested") t)
          (dolist (name '("guide.md" "notes.txt" "image.png" "upper.MD" "nested/deep #.md"))
            (with-temp-file (file-name-concat root name) (insert name)))
          (make-symbolic-link (file-name-concat root "guide.md")
                              (file-name-concat root "alias.md"))
          (cl-labels ((complete (token)
                        (with-temp-buffer
                          (insert token)
                          (niwa-resource-capf-test--candidates (niwa-resource-capf)))))
            (should (equal '("niwa://docs/" "niwa://models/" "niwa://presets/") (complete "niwa://")))
            (let ((gptel--known-backends nil))
              (gptel-make-openai "Lab /A" :models '(a/b))
              (should (equal '("niwa://models/Lab%20%2FA/") (complete "niwa://models/L")))
              (should (equal '("niwa://models/Lab%20%2FA/a%2Fb")
                             (complete "niwa://models/Lab%20%2FA/a")))
              (should-not (complete "niwa://models/Lab%20%2FA/a%2Fb/")))
            (should (equal '("niwa://docs/guide.md" "niwa://docs/nested/")
                           (complete "niwa://docs/")))
            (let ((candidates (complete "niwa://docs/nested/d")))
              (should (equal '("niwa://docs/nested/deep%20%23.md") candidates))
              (should (string-search "nested/deep #.md"
                                     (plist-get (test-niwa-spool--tool nil 'read (car candidates))
                                                :result))))
            (should-not (complete "niwa://docs/../"))
            (let ((moved (file-name-concat package "other")))
              (rename-file root moved)
              (make-symbolic-link moved root)
              (should-not (complete "niwa://docs/"))
              (should-not (complete "niwa://docs/nested/"))
              (dolist (op '(read glob grep))
                (should-error (test-niwa-spool--tool nil op "niwa://docs/" :pattern ".")
                              :type 'niwa-resource-error)))))
      (delete-directory package t))))

(niwa-deftest niwa-resource-capf-agents
  ()
  ,test
  (test)
  :doc "completes agents while limiting history to available conversations"
  (let* ((session (niwa-resource-capf-test--session nil))
         (record
          (niwa-agent-record--create
           :path "/root/reviewer" :role "reviewer" :activity 'idle
           :conversation-location "agents/reviewer.chat.org")))
    (setf (niwa-session-agent-registry session)
          (list (cons "/root/reviewer" record)))
    (with-temp-buffer
      (setq niwa--session session)
      (insert "sessions://here/agents/")
      (let ((candidates
             (niwa-resource-capf-test--candidates
              (niwa-resource-capf))))
        (should-not (member "sessions://here/agents/root" candidates))
        (should (member "sessions://here/agents/root/reviewer" candidates))))
    (with-temp-buffer
      (setq niwa--session session)
      (insert "sessions://current/history/")
      (should (equal '("sessions://current/history/root/reviewer")
                     (niwa-resource-capf-test--candidates
                      (niwa-resource-capf))))))
  :doc "offers root history without children or reading the root transcript"
  (let ((session (niwa-resource-capf-test--session nil)))
    (with-temp-buffer
      (let ((root (current-buffer)))
        (insert "Root transcript stays untouched\n")
        (niwa-session-set-root-buffer session root)
        (with-temp-buffer
          (setq-local niwa--session session)
          (cl-letf (((symbol-function 'niwa-agent-conversation-project-history)
                     (lambda (&rest _) (ert-fail "Completion read history"))))
            (insert "sessions://current/history/")
            (let ((result (niwa-resource-capf)))
              (should (equal '("sessions://current/history/root")
                             (niwa-resource-capf-test--candidates result)))
              (should (string-match-p
                       "ready"
                       (niwa-resource-capf-test--annotation
                        result "sessions://current/history/root"))))
            (erase-buffer)
            (insert "sessions://current/history/ro")
            (should (equal '("sessions://current/history/root")
                           (niwa-resource-capf-test--candidates
                            (niwa-resource-capf)))))
          (erase-buffer)
          (insert "sessions://here/agents/")
          (should-not (member "sessions://here/agents/root"
                              (niwa-resource-capf-test--candidates
                               (niwa-resource-capf)))))))
    (with-temp-buffer
      (setq-local niwa--session session)
      (insert "sessions://current/history/")
      (should-not (niwa-resource-capf-test--candidates
                   (niwa-resource-capf))))
    (should-not (niwa-session-save-path session)))
  :doc "offers saved history from workspace metadata without filesystem discovery"
  (let* ((root (make-temp-file "niwa-history-capf-" t))
         (session (niwa-resource-capf-test--session nil))
         (workspace (niwa-workspace--create :type 'project :root root)))
    (unwind-protect
        (progn
          (setf (niwa-session-workspace session) workspace)
          (with-temp-buffer
            (setq-local niwa--session session)
            (insert "workspace://hi")
            (cl-letf (((symbol-function 'directory-files)
                       (lambda (&rest _) (ert-fail "Completion enumerated saved storage")))
                      ((symbol-function 'niwa-session-control-fs-run-program)
                       (lambda (&rest _) (ert-fail "Completion read saved storage"))))
              (should (equal '("workspace://history/")
                             (niwa-resource-capf-test--candidates
                              (niwa-resource-capf)))))))
      (delete-directory root t))))

(niwa-deftest niwa-resource-capf-memory
  (:doc "completes configured memory topics without recursive scans")
  (let* ((root (make-temp-file "niwa-resource-capf-memory-" t))
         (workspace (niwa-workspace--create
                     :type 'test :id root :root root :name "memory-capf"))
         (session (niwa-resource-capf-test--session nil))
         (remote-root "/ssh:example.invalid:/tmp/resource-memory")
         (curated (file-name-concat root "curated"))
         (niwa-memory-dirs (list curated remote-root))
         (key (niwa-resource-memory-root-key curated))
         (file-truename-function (symbol-function 'file-truename)))
    (setf (niwa-session-workspace session) workspace)
    (unwind-protect
        (progn
          (make-directory (file-name-concat curated "nested") t)
          (with-temp-file (file-name-concat curated "topic.md")
            (insert "topic"))
          (with-temp-file (file-name-concat curated "nested" "deep.md")
            (insert "deep"))
          (with-temp-buffer
            (let* ((local (file-name-concat root ".niwa/memory"))
                   (niwa-memory-dirs (list local "/ssh:host:/tmp/.niwa/memory/."))
                   (address (format "memory://%s/" (niwa-resource-memory-root-key local)))
                   (context (list :workspace workspace)))
              (make-directory local t)
              (with-temp-file (file-name-concat local "topic.md") (insert "topic"))
              (cl-letf (((symbol-function 'file-truename)
                         (lambda (path &rest args)
                           (if (file-remote-p path) (signal 'file-error '("Unavailable"))
                             (apply file-truename-function path args)))))
                (let ((candidates (niwa-resource-completions "memory://" workspace)))
                  (should-not (assoc "memory://global-niwa/" candidates))
                  (should (assoc (concat address "topic.md") candidates)))
                (should-error (niwa-resource-prepare 'read "memory://global-niwa/" context)
                              :type 'niwa-resource-error)
                (should (niwa-resource-prepare 'read (concat address "topic.md") context)))))
          (with-temp-buffer
            (let* ((remote-home "/ssh:example.invalid:~/.agents/memory")
                   (niwa-memory-dirs (list curated remote-home))
                   (expand (symbol-function 'expand-file-name)))
              (cl-letf (((symbol-function 'expand-file-name)
                         (lambda (path &optional base)
                           (when (string-prefix-p remote-home path)
                             (ert-fail "Completion expanded a remote home"))
                           (funcall expand path base))))
                (should (assoc (format "memory://%s/topic.md" key)
                               (niwa-resource-completions "memory://" workspace))))))
          (with-temp-buffer
            (let (remote-probes)
              (cl-letf (((symbol-function 'file-truename)
                         (lambda (path &rest args)
                           (if (file-remote-p path)
                               (progn (push path remote-probes) (error "Remote root probed"))
                             (apply file-truename-function path args)))))
                (should (assoc (format "memory://%s/topic.md" key)
                               (niwa-resource-completions "memory://" workspace)))
                (should-not remote-probes))))
          (with-temp-buffer
            (setq niwa--session session)
            (insert "memory://")
            (cl-letf (((symbol-function 'niwa-coordination-snapshot)
                       (lambda (&rest _) (ert-fail "Memory completion loaded coordination")))
                      ((symbol-function 'file-truename)
                       (lambda (path &rest args)
                         (when (file-remote-p path)
                           (error "Remote memory root was canonicalized"))
                         (apply file-truename-function path args))))
              (let ((candidates
                     (niwa-resource-capf-test--candidates
                      (niwa-resource-capf))))
                (should (member "memory://" candidates))
                (should-not (member "memory://root" candidates))
                (should (member (format "memory://%s/" key) candidates))
                (should (member (format "memory://%s/topic.md" key)
                                candidates))
                (should (member (format "memory://%s/nested/" key)
                                candidates))
                (should-not
                 (member (format "memory://%s/nested/deep.md" key)
                         candidates)))))
          (with-temp-buffer
            (setq niwa--session session)
            (insert (format "memory://%s/nested/" key))
            (should
             (member (format "memory://%s/nested/deep.md" key)
                     (niwa-resource-capf-test--candidates
                      (niwa-resource-capf)))))
          ;; A configured `.niwa' root has a unique readable key, which
          ;; replaces its digest in completion.
          (let* ((relative (file-name-concat ".niwa" "memory"))
                 (memory-dir (file-name-concat root relative))
                 (niwa-memory-dirs (list relative)))
            (make-directory memory-dir t)
            (with-temp-file (file-name-concat memory-dir "MEMORY.md")
              (insert "index"))
            (with-temp-buffer
              (setq niwa--session session)
              (insert "memory://local-niwa/")
              (should
               (member "memory://local-niwa/MEMORY.md"
                       (niwa-resource-capf-test--candidates
                        (niwa-resource-capf)))))))
      (delete-directory root t))))

(niwa-deftest niwa-resource-capf-mcp
  (:doc "returns canonical addresses only for a connected server's catalog")
  (with-temp-buffer
    (let ((status 'connected))
      (cl-letf (((symbol-function 'mcp-hub-get-servers)
                 (lambda () `((:name "a/b" :status ,status
                               :resources [(:uri "db:%2F") (:uri "") (:uri "..")])))))
        (insert "mcp://a%2fb/")
        (should (equal '("mcp://a%2Fb/db%3A%252F")
                       (niwa-resource-capf-test--candidates (niwa-resource-capf))))
        (setq status 'disconnected)
        (erase-buffer)
        (insert "mcp://a%2Fb/")
        (should-not (niwa-resource-capf))))))

(niwa-deftest niwa-resource-capf-mcp-metadata
  (:doc "uses configured MCP metadata without reading resources")
  (let ((servers
         '((:name "docs" :status connected
                  :resources ((:uri "file:///guide" :name "Guide")))))
        (session (niwa-resource-capf-test--session nil)))
    (cl-letf (((symbol-function 'mcp-hub-get-servers)
               (lambda () servers))
              ((symbol-function 'mcp-read-resource)
               (lambda (&rest _) (error "MCP content must not be read"))))
      (with-temp-buffer
        (setq niwa--session session)
        (insert "mcp://")
        (should
         (member "mcp://docs"
                 (niwa-resource-capf-test--candidates
                  (niwa-resource-capf))))
        (erase-buffer)
        (insert "mcp://docs/")
        (let ((result (niwa-resource-capf))
              (address "mcp://docs/file%3A%2F%2F%2Fguide"))
          (should (member address (niwa-resource-capf-test--candidates result)))
          (should (equal " [mcp] Guide (connected)"
                         (niwa-resource-capf-test--annotation result address))))))))

(niwa-deftest niwa-resource-capf-no-session
  (:doc "does not materialize a session while completing local addresses")
  (let ((niwa--session nil)
        (session-create-called nil))
    (cl-letf (((symbol-function 'niwa-session-create)
               (lambda (&rest _)
                 (setq session-create-called t)
                 (error "resource completion must not create a session"))))
      (with-temp-buffer
        (insert "sessions://current/work/")
        (should-not (niwa-resource-capf))
        (should-not session-create-called)
        (should (equal "sessions://current/work/" (buffer-string)))))))

(provide 'test-niwa-resource-capf)
;;; test-niwa-resource-capf.el ends here
