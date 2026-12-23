;;; test-niwa-resource-skill.el --- Skill resource provider tests -*- lexical-binding: t -*-

;;; Commentary:

;; Tests for skill resource listing, search, and exact source resolution.

;;; Code:

(require 'niwa-execution)
(require 'niwa-execution-target)
(require 'niwa-hooks)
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

(niwa-deftest niwa-resource-skill-bundled-search
  (:quiet t :doc "A remote session searches bundled instructions on the client")
  (let* ((remote (niwa-workspace--create :root "/ssh:docs.invalid:/workspace/"))
         (session (niwa-session-create "remote" remote))
         (niwa-skills-include-bundled t)
         (niwa-permission-rules nil)
         (nearby (symbol-function 'make-nearby-temp-file))
         (start (symbol-function 'niwa-execution-start-one-shot))
         (call #'niwa-resource-skill-test--call)
         remote-scratch helpers)
    (should (niwa-execution-target-remote-p (niwa-session-execution-target session)))
    (setf (niwa-session-skills session) (niwa-skills-scan default-directory '("missing/")))
    (with-temp-buffer
      (org-mode)
      (setq-local niwa--session session)
      (niwa-tool-fs--register)
      (cl-letf (((symbol-function 'niwa-hooks-effective-rules) #'ignore)
                ((symbol-function 'tramp-maybe-open-connection)
                 (lambda (&rest _) (error "Unexpected remote connection")))
                ((symbol-function 'make-nearby-temp-file)
                 (lambda (prefix &rest args)
                   (when (file-remote-p prefix)
                     (push prefix remote-scratch)
                     (error "Refusing remote scratch"))
                   (apply nearby prefix args)))
                ((symbol-function 'niwa-execution-start-one-shot)
                 (lambda (callback &rest options)
                   (push options helpers)
                   (when (file-remote-p (plist-get options :workdir))
                     (error "Refusing remote helper"))
                   (apply start callback options))))
        (let* ((address (string-trim (funcall call "glob" :pattern "pair" :path "skill://")))
               (file (concat address "/SKILL.md")))
          (should (string-prefix-p "skill://pair@" address))
          (should (string-search "Partner selection" (funcall call "read" :file_path file)))
          (should (equal address (string-trim (funcall call "grep" :pattern "Pair with a partner"
                                                       :path "skill://"))))
          (let ((glob (funcall call "glob" :pattern "*.md" :path address))
                (grep (funcall call "grep" :pattern "Partner selection" :path address)))
            (should-not remote-scratch)
            (should (equal file glob))
            (should (equal file (string-trim grep))))
          (should (= 3 (length helpers)))
          (dolist (options helpers)
            (should (equal "/root" (plist-get options :owner)))
            (should-not (file-remote-p (plist-get options :workdir))))
          (dolist (options (seq-take helpers 2))
            (should (eq session (plist-get options :session)))))))))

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
          (insert "---\nname: demo\ndescription: " (nth 2 entry) " purpose " (make-string 65 ?x) " tail-cue\n"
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
  :doc "Immediate remote grep cancellation leaves later mutation available"
  (niwa-test--with-local-shell-tramp '("skill")
    (let* ((remote (concat "/niwamock:skill:" root))
           (target (niwa-workspace--create :root remote))
           (niwa--session (niwa-session-create "remote" target))
           (start (symbol-function 'niwa-execution-start-one-shot))
           ;; A loaded machine can report the process group after the normal
           ;; grace, which correctly settles as `unknown'.
           (niwa-execution-process--child-kill-delay 5))
      (setf (niwa-session-skills niwa--session)
            (niwa-skills-scan remote '(".agents/skills/") target))
      (cl-letf (((symbol-function 'niwa-hooks-effective-rules) #'ignore))
        (let ((address (string-trim (funcall call "glob" :pattern "demo" :path "skill://"))))
          (should (string-prefix-p "skill://demo@" address))
          (dolist (path (list address (file-name-concat root ".agents/skills/demo")))
            (let (cancel scratch results replies)
              (cl-letf (((symbol-function 'niwa-execution-start-one-shot)
                         (lambda (callback &rest options)
                           (setq scratch (plist-get options :workdir))
                           (apply start (lambda (result)
                                          (push result results)
                                          (funcall callback result))
                                  options))))
                (setq cancel (niwa-pipeline-run-tool-outcome
                              (niwa-tool-get "grep")
                              (lambda (value) (push (plist-get value :reason) replies))
                              (list :pattern "secret-body" :path path))))
              (funcall cancel)
              (funcall cancel)
              (niwa-test--await 10 "No remote grep settlement" results)
              (should (file-remote-p scratch))
              (should-not (file-exists-p (file-local-name scratch)))
              (should (equal '(cancelled) replies))
              (should (= 1 (length results)))
              (should (eq 'aborted (plist-get (car results) :termination)))
              (should (plist-get (car results) :group-id))
              (should-not (niwa-execution-mutation-blocked-p niwa--session))
              (should-not (niwa-execution-mutation-refused-p niwa--session))))))))
  :doc "A selected remote package still uses the caller's remote helper"
  (niwa-test--with-local-shell-tramp '("skill")
    (let* ((remote (concat "/niwamock:skill:" root))
           (target (niwa-workspace--create :root remote))
           (niwa--session (niwa-session-create "remote" target))
           (start (symbol-function 'niwa-execution-start-one-shot))
           helpers)
      (setf (niwa-session-skills niwa--session)
            (niwa-skills-scan remote '(".agents/skills/") target))
      (cl-letf (((symbol-function 'niwa-hooks-effective-rules) #'ignore)
                ((symbol-function 'niwa-execution-start-one-shot)
                 (lambda (callback &rest options)
                   (push (file-remote-p (plist-get options :workdir)) helpers)
                   (apply start callback options))))
        (let* ((address (string-trim (funcall call "glob" :pattern "demo" :path "skill://")))
               (file (concat address "/SKILL.md")))
          (should (string-prefix-p "skill://demo@" address))
          (let ((glob (funcall call "glob" :pattern "*.md" :path address))
                (grep (funcall call "grep" :pattern "secret-body" :path address)))
            (should (equal '("/niwamock:skill:" "/niwamock:skill:") helpers))
            (should (equal file glob))
            (should (equal file (string-trim grep))))))))
  :doc "cancelling catalog search tears down the snapshot and ignores late hits"
  (let (deliver cancel directory scratch outcomes (stops 0))
    (cl-letf (((symbol-function 'niwa-execution-start-one-shot)
               (lambda (callback &rest options)
                 (setq deliver callback directory default-directory
                       scratch (plist-get options :workdir))
                 (lambda () (cl-incf stops)))))
      (setq cancel (niwa-pipeline-run-tool-outcome
                    (niwa-tool-get "grep") (lambda (value) (push value outcomes))
                    '(:path "skill://" :pattern "purpose"))))
    (should (functionp deliver))
    (should (directory-files-recursively directory "."))
    (should (file-directory-p scratch))
    (funcall cancel)
    (funcall cancel)
    (should (= stops 1))
    (should (equal '(cancelled) (mapcar (lambda (row) (plist-get row :reason)) outcomes)))
    (let ((before (copy-tree outcomes)))
      ;; Cancellation stops the child; its terminal callback releases both copies.
      (funcall deliver '(:exit-code 1 :output ""))
      (should-not (file-exists-p directory))
      (should-not (file-exists-p scratch))
      (should (equal before outcomes))))
  :doc "a dirty caller sees changed guidance in the same request without a prompt refresh"
  (let ((niwa-skills-check-for-modifications nil)
        (niwa-skills--dirty-buffers (make-hash-table :test #'eq)))
    (unwind-protect
        (progn
          (should (string-search "Local purpose" (funcall call "read" :file_path "skill://")))
          (with-temp-file (file-name-concat root ".niwa/skills/demo/SKILL.md")
            (insert "---\nname: demo\ndescription: Revised purpose\n"
                    "disable-model-invocation: true\n---\nsecret-body\n"))
          (puthash (current-buffer) t niwa-skills--dirty-buffers)
          (let ((catalog (funcall call "read" :file_path "skill://")))
            (should (string-search "Revised purpose" catalog))
            (should-not (string-search "Local purpose" catalog))
            (should-not (string-search "secret-body" catalog))))
      (niwa-skills--unregister-buffer (current-buffer))))
  :doc "an empty caller catalog cannot be widened by guessing a local source"
  (let ((address (string-trim (funcall call "glob" :pattern "agents:*" :path "skill://"))))
    (should (string-prefix-p "skill://agents%3Ademo@" address))
    (setf (niwa-session-skills session) nil)
    (should (string-search "No discoverable skills" (funcall call "read" :file_path "skill://")))
    (dolist (result (list (funcall call "read" :file_path address)
                          (funcall call "glob" :pattern "*" :path address)
                          (funcall call "grep" :pattern "purpose" :path address)))
      (should (string-prefix-p "Error:" result))
      (should-not (string-search root result))))
  :doc "discovery never authorizes aliases, wildcard addresses or writes"
  (let* ((address (string-trim (funcall call "glob" :pattern "niwa:*" :path "skill://")))
         (file (concat address "/SKILL.md")))
    (should (string-prefix-p "skill://niwa%3Ademo@" address))
    (dolist (guess (list "skill://local-niwa/demo" (concat address "/*")
                         (concat address "/%2e%2e/SKILL.md")))
      (should (string-prefix-p "Error:" (funcall call "read" :file_path guess))))
    (should (string-search "apply-patch" (funcall call "apply-patch" :patch
                                               (concat "*** Begin Patch\n*** Delete File: " file
                                                       "\n*** End Patch"))))
    (should (string-search "Local secret-body" (funcall call "read" :file_path file))))
  :doc "one exact source per enabled skill, even dormant and user-only guidance"
  (let ((catalog (funcall call "read" :file_path "skill://"))
        (hits (split-string (funcall call "grep" :pattern "purpose" :path "skill://") "\n" t)))
    (should (= 2 (length hits)))
    (should (= 2 (length (split-string catalog "\n" t))))
    (should-not (string-search root catalog))
    (should-not (string-search "secret-body" catalog))
    (dolist (spec '(("niwa" "Local" "[read to use]")
                    ("agents" "Dormant" "dormant")))
      (should (string-match (concat "skill://" (car spec) "%3Ademo@[0-9a-f]\\{64\\}") catalog))
      (let* ((address (match-string 0 catalog))
             (line (seq-find (lambda (line) (string-search address line)) (split-string catalog "\n"))))
        (should (member address hits))
        (should (member (concat (car spec) ":demo") (split-string line "\t")))
        (should (string-search (caddr spec) line))
        (should (string-search "tail-cue" line))
        (should (string-search (concat (cadr spec) " purpose") line))
        (should (string-search (concat (cadr spec) " secret-body $ARGUMENTS")
                               (funcall call "read" :file_path address)))))
    (should (string-search "not model-invocable" (funcall call "skill" :name "niwa:demo")))
    (should (equal catalog (funcall call "read" :file_path "skill://")))
    (let ((section (niwa-skills-prompt-section session)))
      (should (string-search "agents:demo: Dormant purpose" section))
      (should (string-search "niwa:demo [read to use]: Local purpose" section))
      (should-not (string-search "secret-body" section))
      (should-not (string-search "tail-cue" section))
      (should-not (string-search root section))))
  :doc "the user override makes a model-disabled skill invocable by its visible name"
  (let ((niwa-skills-model-invocable '("demo"))
        (niwa-skills--dirty-buffers (make-hash-table :test #'eq))
        (niwa-skills--dir-buffers (make-hash-table :test #'equal)))
    ;; The bare name does not select the qualified niwa:demo.
    (setf (niwa-session-skills session) (niwa-skills-scan root nil workspace))
    (should (string-search "not model-invocable" (funcall call "skill" :name "niwa:demo")))
    (puthash root (list (current-buffer)) niwa-skills--dir-buffers)
    (customize-set-variable 'niwa-skills-model-invocable '("niwa:demo"))
    (should (gethash (current-buffer) niwa-skills--dirty-buffers))
    (setf (niwa-session-skills session) (niwa-skills-scan root nil workspace))
    (should-not (string-search "[read to use]" (funcall call "read" :file_path "skill://")))
    (should (string-search "niwa:demo: Local purpose" (niwa-skills-prompt-section session)))
    (should (string-search "Local secret-body" (funcall call "skill" :name "niwa:demo"))))
  :doc "search logical names and purposes, not bodies; follow hits into one package"
  (let* ((address (string-trim (funcall call "glob" :pattern "agents:*" :path "skill://")))
         (page (funcall call "read" :file_path "skill://" :offset 1 :limit 1)))
    (should (string-prefix-p "skill://agents%3Ademo@" address))
    (should (string-search address page))
    (should-not (string-search "Local purpose" page))
    (should (string-prefix-p "Error:" (funcall call "grep" :pattern "purpose"
                                              :path "skill://" :glob "*.md")))
    (should (equal address (string-trim (funcall call "glob" :pattern "AGENTS:?emo"
                                                :path "skill://"))))
    (should (equal address (string-trim (funcall call "grep" :pattern "Dormant purpose"
                                                :path "skill://"))))
    (should (string-search (concat "skill://:1:" address)
                           (funcall call "grep" :pattern "purpose" :path "skill://"
                                    :output_mode "content" :head_limit 1)))
    (should (string-search "No matches" (funcall call "grep" :pattern "secret-body" :path "skill://")))
    (should (string-search (concat address "/SKILL.md:6:Dormant secret-body")
                           (funcall call "grep" :pattern "secret-body" :path address
                                    :output_mode "content")))
    (should (string-search "Dormant secret-body"
                           (funcall call "read" :file_path
                                    (string-trim (funcall call "glob" :pattern "*.md" :path address)))))))

(niwa-deftest niwa-resource-skill-external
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
          (let* ((niwa-permission-rules nil)
                 (listing (niwa-resource-skill-test--call "read" :file_path "skill://"))
                 address result)
            (should (string-match "skill://demo@[0-9a-f]\\{64\\}" listing))
            (setq address (match-string 0 listing))
            (should (string-search "Known skill" listing))
            (should-not (string-match-p (regexp-quote external) listing))
            (should-not (string-search address (niwa-skills-prompt-section session)))
            (niwa-pipeline-run-tool
             (niwa-tool-get "read") (lambda (value) (setq result value))
             (list :file_path address))
            (should (string-match-p "Registered skill contents" result))
            (setf (niwa-skill-enabled-p skill) nil)
            (setq result nil)
            (niwa-pipeline-run-tool
             (niwa-tool-get "read") (lambda (value) (setq result value))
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
