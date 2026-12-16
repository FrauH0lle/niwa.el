;;; test-niwa-resource-skill.el --- Skill resource provider tests -*- lexical-binding: t -*-

;;; Commentary:

;; Tests for skill resource listing, search, and exact source resolution.

;;; Code:

(require 'niwa-execution)
(require 'niwa-resource)
(require 'niwa-skills-core)
(require 'niwa-structs)
(require 'niwa-pipeline)
(require 'niwa-skills-prompt)
(require 'niwa-tool-fs)
(require 'niwa-tool-patch-registration)
(require 'niwa-tool-skills)
(require 'niwa-tools)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

(defun niwa-resource-skill-test--call (name &rest args)
  "Run tool NAME with ARGS and wait for its result."
  (let (result)
    (niwa-pipeline-run-tool (niwa-tool-get name) (lambda (value) (setq result value)) args)
    (with-timeout (10 (ert-fail (format "%s did not settle" name)))
      (while (not result) (accept-process-output nil 0.02)))
    result))

(niwa-deftest niwa-resource-skill-catalog (:quiet t)
  (let* ((root default-directory)
         (workspace (niwa-workspace--create :root root :id root :type 'project))
         (session (niwa-session--create :workspace workspace :working-directory root))
         (niwa-skills-include-bundled nil)
         (niwa-skill-dirs '(".niwa/skills/" ".agents/skills/"))
         (niwa-permission-rules nil)
         (call #'niwa-resource-skill-test--call))
    (dolist (entry '((".niwa" "disable-model-invocation: true" "Local")
                     (".agents" "paths: ['*.el']" "Dormant")))
      (let ((dir (file-name-concat root (car entry) "skills/demo")))
        (make-directory dir t)
        (with-temp-file (file-name-concat dir "SKILL.md")
          (insert "---\nname: demo\ndescription: " (nth 2 entry) " purpose\n"
                  (cadr entry) "\n---\n" (nth 2 entry) " secret-body $ARGUMENTS\n"))))
    (setf (niwa-session-skills session) (niwa-skills-scan root nil workspace))
    (with-temp-buffer
      (org-mode)
      (setq-local niwa--session session)
      (niwa-tool-fs--register)
      (niwa-tool-patch-register)
      (niwa-tool-skills--register)
      ,test))
  (test)
  :doc "cancelling catalog search tears down the snapshot and ignores late hits"
  (let (deliver cancel directory outcomes)
    (cl-letf (((symbol-function 'niwa-execution-start-helper)
               (lambda (callback _name _command _reads _writes &rest options)
                 (setq deliver callback directory default-directory)
                 (plist-get options :teardown-callback))))
      (setq cancel (niwa-pipeline-run-tool-outcome
                    (niwa-tool-get "Grep") (lambda (value) (push value outcomes))
                    '(:path "skill://" :pattern "purpose"))))
    (should (functionp deliver))
    (should (directory-files-recursively directory "."))
    (funcall cancel)
    (should-not (file-exists-p directory))
    (let ((before (copy-tree outcomes)))
      (funcall deliver '(:exit-code 1 :output ""))
      (should (equal before outcomes))))
  :doc "an empty caller catalog cannot be widened by guessing a local source"
  (let ((address (string-trim (funcall call "Glob" :pattern "agents:*" :path "skill://"))))
    (should (string-prefix-p "skill://agents%3Ademo@" address))
    (setf (niwa-session-skills session) nil)
    (should (string-search "No discoverable skills" (funcall call "Read" :file_path "skill://")))
    (dolist (result (list (funcall call "Read" :file_path address)
                          (funcall call "Glob" :pattern "*" :path address)
                          (funcall call "Grep" :pattern "purpose" :path address)))
      (should (string-prefix-p "Error:" result))
      (should-not (string-search root result))))
  :doc "discovery never authorizes aliases, wildcard addresses or writes"
  (let* ((address (string-trim (funcall call "Glob" :pattern "niwa:*" :path "skill://")))
         (file (concat address "/SKILL.md")))
    (should (string-prefix-p "skill://niwa%3Ademo@" address))
    (dolist (guess (list "skill://local-niwa/demo" (concat address "/*")
                         (concat address "/%2e%2e/SKILL.md")))
      (should (string-prefix-p "Error:" (funcall call "Read" :file_path guess))))
    (should (string-search "ApplyPatch" (funcall call "ApplyPatch" :patch
                                               (concat "*** Begin Patch\n*** Delete File: " file
                                                       "\n*** End Patch"))))
    (should (string-search "Local secret-body" (funcall call "Read" :file_path file))))
  :doc "one exact source per enabled skill, even dormant and user-only guidance"
  (let ((catalog (funcall call "Read" :file_path "skill://"))
        (legacy (funcall call "ListSkills" :query "purpose")))
    (should (string-search "agents:demo" legacy))
    (should (string-search "$niwa:demo" legacy))
    (should (= 2 (length (split-string catalog "\n" t))))
    (should-not (string-search root catalog))
    (should-not (string-search "secret-body" catalog))
    (dolist (spec '(("niwa" "Local" "user-only") ("agents" "Dormant" "dormant")))
      (should (string-match (concat "skill://" (car spec) "%3Ademo@[0-9a-f]\\{64\\}") catalog))
      (let* ((address (match-string 0 catalog))
             (line (seq-find (lambda (line) (string-search address line)) (split-string catalog "\n"))))
        (should (string-search (caddr spec) line))
        (should (string-search (concat (cadr spec) " purpose") line))
        (should (string-search (concat (cadr spec) " secret-body $ARGUMENTS")
                               (funcall call "Read" :file_path address)))))
    (should (string-search "not model-invocable" (funcall call "Skill" :name "niwa:demo")))
    (should-not (string-search "agents:demo" (funcall call "ListSkills"))))
  :doc "search logical names and purposes, not bodies; follow hits into one package"
  (let* ((address (string-trim (funcall call "Glob" :pattern "agents:*" :path "skill://")))
         (page (funcall call "Read" :file_path "skill://" :offset 1 :limit 1)))
    (should (string-prefix-p "skill://agents%3Ademo@" address))
    (should (string-search address page))
    (should-not (string-search "Local purpose" page))
    (should (string-prefix-p "Error:" (funcall call "Grep" :pattern "purpose"
                                              :path "skill://" :glob "*.md")))
    (should (equal address (string-trim (funcall call "Glob" :pattern "AGENTS:?emo"
                                                :path "skill://"))))
    (should (equal address (string-trim (funcall call "Grep" :pattern "Dormant purpose"
                                                :path "skill://"))))
    (should (string-search (concat "skill://:1:" address)
                           (funcall call "Grep" :pattern "purpose" :path "skill://"
                                    :output_mode "content" :head_limit 1)))
    (should (string-search "No matches" (funcall call "Grep" :pattern "secret-body" :path "skill://")))
    (should (string-search (concat address "/SKILL.md:6:Dormant secret-body")
                           (funcall call "Grep" :pattern "secret-body" :path address
                                    :output_mode "content")))
    (should (string-search "Dormant secret-body"
                           (funcall call "Read" :file_path
                                    (string-trim (funcall call "Glob" :pattern "*.md" :path address)))))))

(niwa-deftest niwa-skills--entry-base
  (:quiet t :doc "listed external skill address reads through the pipeline without host grants")
  (let* ((root (make-temp-file "niwa-skill-roster-workspace-" t))
         (external (make-temp-file "niwa-skill-roster-source-" t))
         (file (file-name-concat external "SKILL.md"))
         (workspace (niwa-workspace--create :root root :id root :type 'project))
         (skill (niwa-skill--create
                 :name "demo" :description "Known skill"
                 :source-file file :source-dir external
                 :model-invocable-p t :active-p t))
         (session (niwa-session--create
                   :workspace workspace :working-directory root :skills (list skill))))
    (unwind-protect
        (with-temp-buffer
          (org-mode)
          (setq-local niwa--session session)
          (setq-local temporary-file-directory root)
          (with-temp-file file
            (insert "---\nname: demo\n---\nRegistered skill contents.\n"))
          (niwa-tool-fs--register)
          (niwa-tool-skills--register)
          (let ((niwa-permission-rules nil)
                listing address result)
            (niwa-pipeline-run-tool
             (niwa-tool-get "ListSkills")
             (lambda (value) (setq listing value)) nil)
            (should (string-match "skill://demo@[[:xdigit:]]+" listing))
            (setq address (match-string 0 listing))
            (should-not (string-match-p (regexp-quote external) listing))
            (should-not (string-search address (niwa-skills-prompt-section session)))
            (niwa-pipeline-run-tool
             (niwa-tool-get "Read") (lambda (value) (setq result value))
             (list :file_path address))
            (should (string-match-p "Registered skill contents" result))
            (setf (niwa-skill-enabled-p skill) nil)
            (setq result nil)
            (niwa-pipeline-run-tool
             (niwa-tool-get "Read") (lambda (value) (setq result value))
             (list :file_path address))
            (should (string-prefix-p "Error:" result))
            (should-not (string-match-p "Registered skill contents" result))))
      (delete-directory external t)
      (delete-directory root t))))

(niwa-deftest niwa-resource-skill-provider ()
  ,test
  (test)
  :doc "lists and reads an exact discovered skill source"
  (let* ((root (make-temp-file "niwa-resource-skill-" t))
         (skill-dir (file-name-concat root "demo"))
         (skill-file (file-name-concat skill-dir "SKILL.md"))
         (workspace (niwa-workspace--create
                     :type 'test :id root :root root :name "resource-skill"))
         (skill (niwa-skill--create
                 :name "demo" :description "A test skill"
                 :source-file skill-file :source-dir skill-dir))
         (session (niwa-session--create
                   :workspace workspace :skills (list skill)))
         (digest (niwa-resource-skill-digest skill-file))
         (address (format "skill://demo@%s" digest)))
    (unwind-protect
        (progn
          (make-directory skill-dir t)
          (with-temp-file skill-file
            (insert "---\nname: demo\n---\nUse the demo skill.\n"))
          (make-directory (file-name-concat skill-dir "templates") t)
          (with-temp-file (file-name-concat skill-dir "templates" "prompt.tmpl")
            (insert "template needle\n"))
          (let* ((listing
                  (niwa-resource-execute
                   (niwa-resource-prepare
                    'read "skill://" (list :session session))))
                 (attempt (niwa-resource-prepare
                           'read address (list :session session)))
                 (body
                  (niwa-resource-execute
                   attempt
                   (lambda (path _address)
                     (with-temp-buffer
                       (insert-file-contents path)
                       (buffer-string))))))
            (should (string-match-p (regexp-quote address)
                                    (plist-get listing :result)))
            (should (string-match-p "Use the demo skill" body)))
          (let (glob-path grep-path)
            (niwa-resource-execute
             (niwa-resource-prepare 'glob address
                                       (list :session session))
             (lambda (path authored)
               (setq glob-path (list path authored))))
            (niwa-resource-execute
             (niwa-resource-prepare 'grep address
                                       (list :session session))
             (lambda (path authored)
               (setq grep-path (list path authored))))
            (should (equal (list skill-dir address) glob-path))
            (should (equal (list skill-dir address) grep-path))))
      (delete-directory root t)))

  :doc "disabled skills are absent from listings and reject exact resolution"
  (let* ((root (make-temp-file "niwa-resource-disabled-skill-" t))
         (skill-dir (file-name-concat root "demo"))
         (skill-file (file-name-concat skill-dir "SKILL.md"))
         (workspace (niwa-workspace--create
                     :type 'test :id root :root root
                     :name "resource-disabled-skill"))
         (skill (niwa-skill--create
                 :name "demo" :raw-name "demo" :source 'project
                 :source-family 'agents :source-file skill-file
                 :source-dir skill-dir :enabled-p nil))
         (session (niwa-session--create
                   :workspace workspace :skills (list skill)))
         (address (format "skill://demo@%s"
                          (niwa-resource-skill-digest skill-file))))
    (unwind-protect
        (progn
          (make-directory skill-dir t)
          (with-temp-file skill-file (insert "disabled\n"))
          (let ((listing
                 (niwa-resource-execute
                  (niwa-resource-prepare
                   'read "skill://" (list :session session)))))
            (should-not (string-match-p
                         (regexp-quote address)
                         (plist-get listing :result))))
          (should-error
           (niwa-resource-execute
            (niwa-resource-prepare
             'read address (list :session session)))
           :type 'niwa-resource-unavailable))
      (delete-directory root t)))

  :doc "exact descendants and stale sources never fall back to another package"
  (let* ((root (make-temp-file "niwa-resource-skill-alias-" t))
         (skill-dir (file-name-concat root "demo"))
         (skill-file (file-name-concat skill-dir "SKILL.md"))
         (replacement-dir (file-name-concat root "replacement"))
         (replacement-file (file-name-concat replacement-dir "SKILL.md"))
         (workspace (niwa-workspace--create
                     :type 'test :id root :root root
                     :name "resource-skill-alias"))
         (skill (niwa-skill--create
                 :name "demo" :raw-name "demo" :source 'project
                 :source-family 'agents :source-file skill-file
                 :source-dir skill-dir :description "A project skill"))
         (replacement (niwa-skill--create
                       :name "demo" :raw-name "demo" :source 'project
                       :source-family 'agents :source-file replacement-file
                       :source-dir replacement-dir))
         (session (niwa-session--create
                   :workspace workspace :skills (list skill)))
         (exact (format "skill://demo@%s"
                        (niwa-resource-skill-digest skill-file))))
    (unwind-protect
        (progn
          (make-directory skill-dir t)
          (make-directory replacement-dir t)
          (make-directory (file-name-concat skill-dir "templates") t)
          (with-temp-file skill-file (insert "original\n"))
          (with-temp-file (file-name-concat skill-dir "templates" "prompt.tmpl")
            (insert "prompt\n"))
          (with-temp-file replacement-file (insert "replacement\n"))
          (let ((child (concat exact "/templates/prompt.tmpl")))
            (should (equal (file-name-concat skill-dir "templates/prompt.tmpl")
                           (niwa-resource-execute
                            (niwa-resource-prepare 'read child (list :session session))
                            (lambda (path _address) path)))))
          (let ((attempt
                 (niwa-resource-prepare
                  'read exact (list :session session))))
            (delete-file skill-file)
            (should-error (niwa-resource-execute attempt)
                          :type 'niwa-resource-unavailable)
            (with-temp-file skill-file (insert "original\n")))
          (let ((attempt
                 (niwa-resource-prepare
                  'read exact (list :session session))))
            (setf (niwa-session-skills session) (list replacement))
            (should-error (niwa-resource-execute attempt)
                          :type 'niwa-resource-unavailable)))
      (delete-directory root t)))

  :doc "resolves every supported exact origin address to its own source"
  (let* ((root (make-temp-file "niwa-resource-skill-origins-" t))
         (specs '(("local-niwa" project niwa nil)
                  ("local-agents" project agents nil)
                  ("global-niwa" user niwa nil)
                  ("global-agents" user agents nil)
                  ("bundled" bundled nil nil)
                  ("managed" managed nil nil)
                  ("plugin/demo-plugin" plugin nil "demo-plugin")))
         skills)
    (unwind-protect
        (progn
          (dolist (spec specs)
            (let* ((label (car spec))
                   (dir (file-name-concat root label))
                   (source-file (file-name-concat dir "SKILL.md")))
              (make-directory dir t)
              (with-temp-file source-file (insert label "\n"))
              (push (niwa-skill--create
                     :name (concat (string-replace "/" "-" label) ":demo")
                     :raw-name "demo"
                     :plugin-name (nth 3 spec)
                     :source-file source-file
                     :source-dir dir
                     :source (nth 1 spec)
                     :source-family (nth 2 spec))
                    skills)))
          (let ((session (niwa-session--create :skills skills)))
            (dolist (spec specs)
              (let* ((name (string-replace "/" "-" (car spec)))
                     (expected (file-name-concat root (car spec) "SKILL.md"))
                     (exact (format "skill://%s%%3Ademo@%s" name (niwa-resource-skill-digest expected)))
                 seen)
                (niwa-resource-execute
                 (niwa-resource-prepare
                  'read exact (list :session session))
                 (lambda (path authored)
                   (setq seen (list path authored))))
                (should (equal (list expected exact) seen))))))
      (delete-directory root t))))

(provide 'test-niwa-resource-skill)
;;; test-niwa-resource-skill.el ends here
