;;; test-niwa-skills-prompt.el --- Skill discovery prompt tests -*- lexical-binding: t -*-

;;; Commentary:

;; Tests request-time skill discovery and event-shaped skill reminders.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-compact)
(require 'niwa-file-state)
(require 'niwa-reminders)
(require 'niwa-skills-core)
(require 'niwa-skills-invoke)
(require 'niwa-skills-prompt)
(require 'niwa-structs)
(require 'niwa-tool-patch)
(require 'niwa-tool-registry)
(require 'niwa-workspace)

(niwa-deftest niwa-skills-prompt-ownership ()
  ,test
  (test)
  (dolist (symbol '(niwa-skills-prompt-section
                    niwa-skills--post-tool-activate
                    niwa-skills-install-activation-hook))
    (should (equal "niwa-skills-prompt"
                   (file-name-base (or (symbol-file symbol 'defun) ""))))))


(niwa-deftest niwa-skills-prompt-section ()
  ,test
  (test)
  :doc "list dormant and read-to-use sources without paths or activation churn"
  (let* ((session (niwa-skills-test--make-session))
         (skill (niwa-skill--create :name "helper" :description "Short\n description"
                                    :source-file "/tmp/helper/SKILL.md"
                                    :model-invocable-p nil :path-patterns '("*.el")))
         (internal (niwa-skill--create :name "internal" :description "Child"
                                       :source-file "/tmp/internal/SKILL.md"
                                       :model-invocable-p nil :user-invocable-p nil)))
    (setf (niwa-session-skills session) (list internal))
    (should (equal (concat "## Skills\n"
                           "Available skills; use one when it fits the task. Full descriptions and exact links: `skill://`.\n"
                           "Skills marked [read to use] cannot be started with `skill`, "
                           "but you may read their exact links and follow them when they fit.\n"
                           "- internal [read to use]: Child")
                   (niwa-skills-prompt-section session)))
    (setf (niwa-session-skills session) (list skill))
    (let ((section (niwa-skills-prompt-section session)))
      (should (string-suffix-p "- helper [read to use]: Short description" section))
      (should-not (string-search "/tmp" section))
      (niwa-skills-maybe-activate session "sample.el")
      (should (niwa-skill-active-p skill))
      (should (equal section (niwa-skills-prompt-section session)))
      (dolist (n '(59 60 61))
        (let ((text (make-string n ?界)))
          (setf (niwa-skill-description skill) text)
          (should (string-suffix-p (concat ": " (if (> n 60) (concat (make-string 57 ?界) "...") text))
                                   (niwa-skills-prompt-section session)))
          (should (equal text (niwa-skill-description skill)))))
      (setf (niwa-skill-enabled-p skill) nil)
      (should-not (niwa-skills-prompt-section session))))
  :doc "plain guidance does not bypass explicit preparation"
  (let ((policy (niwa-system-render-prompt-file "prompts/system/skill-policy.md")))
    (dolist (text '("$SkillName" "Quoted, escaped, or Markdown-code" "tools://skill"
                    "optional" "Search the skill catalog by purpose with grep" "Reading does not invoke"))
      (should (string-search text policy)))))

(niwa-deftest niwa-skills--post-tool-activate ()
  ,test
  (test)
  :doc "root and agents independently discover a shared path skill and cancellation does not acknowledge it"
  (let* ((root (make-temp-file "niwa-path-discovery-" t))
         (niwa-user-dir (file-name-as-directory root))
         (session (niwa-skills-test--make-session))
         (gptel--known-backends nil)
         (backend (gptel-make-openai "path-discovery" :key "test" :models '(test)))
         (skill (niwa-skill--create :name "path-helper" :description "Inspect Elisp"
                                      :path-patterns '("*.el") :active-p nil))
         (tool (niwa-tool--create :name "PathRead" :get-path
                                     (lambda (args) (plist-get args :path))))
         (call '(:tool-name "PathRead" :tool-input (:path "sample.el")))
         (buffers (mapcar (lambda (name) (generate-new-buffer name))
                          '(" *path-root*" " *path-a*" " *path-b*"))))
    (unwind-protect
        (progn
          (setf (niwa-session-skills session) (list skill))
          (let ((niwa-tool--registry (copy-hash-table niwa-tool--registry)))
            (niwa-tool-register tool)
            (dolist (buffer buffers)
              (with-current-buffer buffer
                (setq-local niwa--session session
                            gptel-tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "skill"))))
                (if (eq buffer (car buffers))
                    (setq-local niwa--current-request
                                (niwa-request--create :id "root-1" :session session))
                  (setq-local niwa--agent-invocation
                              (niwa-agent-invocation--create :parent-session session)))
                (niwa-skills--post-tool-activate call)
                (let ((staged (niwa-reminders--stage-turn-events buffer))
                      (root-snapshot (niwa-skills-prompt-section session)))
                  (should (string-search
                           "path-helper" (plist-get (car (plist-get staged :entries)) :body)))
                  (should (equal root-snapshot (niwa-skills-prompt-section session)))
                  ;; Abandon this delivery and retry the observation.  An agent
                  ;; may already have activated the shared catalogue entry.
                  (setq niwa-reminders--turn-events nil)
                  (niwa-skills--post-tool-activate call)
                  (setq staged (niwa-reminders--stage-turn-events buffer))
                  (should (plist-get staged :entries))
                  (let* ((data (list :messages [(:role "user" :content "task")]))
                         (fsm (gptel-make-fsm
                               :info (list :buffer buffer :backend backend :data data
                                           :position (with-current-buffer buffer (point-marker))))))
                    (niwa-reminders--handle-inject fsm)
                    (should (string-search "path-helper" (json-encode data)))
                    (should (equal root-snapshot
                                   (niwa-skills-prompt-section session))))
                  (niwa-skills--post-tool-activate call)
                  (should-not (plist-get (niwa-reminders--stage-turn-events buffer)
                                         :entries)))
                (setf (niwa-skill-description skill)
                      (concat (niwa-skill-description skill) " changed"))
                (setq gptel-tools nil)
                (niwa-skills--post-tool-activate call)
                (should-not (plist-get niwa-reminders--turn-events :items))
                (setq gptel-tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "skill"))))
                (niwa-skills--post-tool-activate
                 '(:tool-name "PathRead" :tool-input (:path "unrelated.txt")))
                (should-not (plist-get niwa-reminders--turn-events :items))
                (niwa-skills--post-tool-activate call)
                (should (plist-get niwa-reminders--turn-events :items))))))
      (mapc #'kill-buffer buffers)
      (delete-directory root t)))

  :doc "offers path guidance for admitted Eval or independent native skill, not a closed bridge"
  (let* ((session (niwa-skills-test--make-session))
         (skill (niwa-skill--create :name "elisp" :path-patterns '("*.el")
                                    :active-p t :model-invocable-p t))
         (call '(:tool-name "read" :tool-category "niwa" :tool-input (:file_path "a.el"))))
    (setf (niwa-session-skills session) (list skill))
    (niwa-tool-ensure "read")
    (niwa-tool-ensure "skill")
    (with-temp-buffer
      (setq-local niwa--session session
                  niwa--agent-invocation
                  (niwa-agent-invocation--create
                   :buffer (current-buffer) :parent-session session
                   :tool-catalog '((("niwa" "skill") . "Invoke a skill")))
                  gptel-tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "eval")))
                  niwa--current-request (niwa-request--create :bridge-tools nil))
      (niwa-skills--post-tool-activate call)
      (should-not (plist-get (niwa-reminders--stage-turn-events (current-buffer)) :entries))
      (setf (niwa-request-bridge-tools niwa--current-request) '("skill"))
      (niwa-skills--post-tool-activate call)
      (should (plist-get (niwa-reminders--stage-turn-events (current-buffer)) :entries))
      (setq niwa-reminders--turn-events nil)
      (setf (niwa-request-bridge-tools niwa--current-request) nil)
      (push (niwa-tool-gptel-tool (niwa-tool-ensure "skill")) gptel-tools)
      (niwa-skills--post-tool-activate call)
      (should (plist-get (niwa-reminders--stage-turn-events (current-buffer)) :entries))))

  :doc "keeps path extraction scoped to the actual wrapped tool category"
  (let ((niwa-tool--registry (copy-hash-table niwa-tool--registry))
        (session (niwa-skills-test--make-session))
        (skill (niwa-skill--create :name "path-helper" :description "Elisp"
                                     :path-patterns '("*.el") :active-p nil)))
    (setf (niwa-session-skills session) (list skill))
    (niwa-tool-register (niwa-tool--create :name "Same" :category "server-a"
                                                 :get-path (lambda (args) (plist-get args :first))))
    (niwa-tool-register (niwa-tool--create :name "Same" :category "server-b"
                                                 :get-path (lambda (args) (plist-get args :second))))
    (with-temp-buffer
      (setq-local niwa--session session gptel-tools nil)
      (niwa-skills--post-tool-activate
       '(:tool-name "Same" :tool-category "server-a"
         :tool-input (:first "example.el" :second "unrelated.txt"))))
    (should (niwa-skill-active-p skill)))

  :doc "activates on every path a file-writing tool declares at once"
  ;; apply-patch is the only tool that writes a file, and it declares its
  ;; paths together rather than one at a time, so a path-scoped skill
  ;; never woke up on an edit -- only on the reads around it.
  (let* ((user-dir (make-temp-file "niwa-skills-state-" t))
         (niwa-user-dir (file-name-as-directory user-dir))
         (root (make-temp-file "niwa-skills-patch-" t))
         (ws (niwa-workspace--create
              :type 'file :id "p" :root root :name "p"
              :file-cache (niwa-file-cache--create
                           :table (make-hash-table :test #'equal)
                           :order nil :total-bytes 0)))
         (session (niwa-session-create "main" ws))
         (skill (niwa-skill--create
                 :name "elisp" :path-patterns '("*.el") :active-p nil
                 :model-invocable-p t))
         (other-skill (niwa-skill--create
                       :name "docs" :path-patterns '("*.md") :active-p nil
                       :model-invocable-p t))
         (fake-tool (niwa-tool--create
                     :name "apply-patch" :category "niwa"
                     :handler #'ignore
                     :get-paths #'niwa-tool-patch--get-paths)))
    (unwind-protect
        (progn
          (setf (niwa-session-skills session) (list skill other-skill))
          (let ((niwa-tool--registry (copy-hash-table niwa-tool--registry)))
            (niwa-tool-register fake-tool)
            (with-temp-buffer
              (setq-local default-directory (file-name-as-directory root))
              (setq-local niwa--session session
                          gptel-tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "skill"))))
              (setq-local niwa--current-request
                          (niwa-request--create :id "request-1"
                                                   :session session))
              (niwa-skills--post-tool-activate
               (list :tool-name "apply-patch"
                     :tool-input (list :patch
                                 (concat "*** Begin Patch\n"
                                         "*** Add File: lib/foo.el\n"
                                         "+x\n"
                                         "*** Add File: README.md\n"
                                         "+docs\n"
                                         "*** End Patch"))))
              (should (niwa-skill-active-p skill))
              (should (niwa-skill-active-p other-skill))
              (should (= 2 (length (plist-get niwa-reminders--turn-events :items))))
              (should (string-match-p
                       "foo\\.el"
                       (plist-get
                        (cdar (plist-get niwa-reminders--turn-events
                                         :items))
                        :body))))))
      (delete-directory user-dir t)
      (delete-directory root t)))

  :doc "activates conditional skills using the tool's get-path slot"
  (let* ((user-dir (make-temp-file "niwa-skills-state-" t))
         (niwa-user-dir (file-name-as-directory user-dir))
         (ws (niwa-workspace--create
              :type 'file :id "p"
              :root (niwa-test--placeholder-root) :name "p"
              :file-cache (niwa-file-cache--create
                           :table (make-hash-table :test #'equal)
                           :order nil :total-bytes 0)))
         (session (niwa-session-create "main" ws))
         (skill (niwa-skill--create
                 :name "elisp" :path-patterns '("*.el") :active-p nil
                 :model-invocable-p t))
         (user-only (niwa-skill--create
                     :name "user-only" :path-patterns '("*.el")
                     :active-p nil :model-invocable-p nil))
         (disabled (niwa-skills-test--stateful-skill
                    :name "disabled" :path-patterns '("*.el")
                    :active-p nil :model-invocable-p t
                    :workspace ws))
         (fake-tool (niwa-tool--create
                     :name "read" :category "niwa"
                     :handler #'ignore
                     :get-path (lambda (args) (plist-get args :path)))))
    (unwind-protect
        (progn
          (setf (niwa-session-skills session)
                (list skill user-only disabled))
          (niwa-skills-set-enabled disabled nil)
          (let ((niwa-tool--registry (copy-hash-table niwa-tool--registry)))
            (niwa-tool-register fake-tool)
            (with-temp-buffer
              (setq-local niwa--session session
                          gptel-tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "skill"))))
              (setq-local niwa--current-request
                          (niwa-request--create :id "request-1"
                                                   :session session))
              (niwa-skills--post-tool-activate
               (list :tool-name "read" :tool-input '(:path "lib/foo.el")))
              (should (niwa-skill-active-p skill))
              (should (niwa-skill-active-p user-only))
              (should-not (niwa-skill-active-p disabled))
              (should (= 1 (length
                            (plist-get niwa-reminders--turn-events
                                       :items))))
              (let ((reminder
                     (plist-get
                      (cdar (plist-get niwa-reminders--turn-events :items))
                      :body)))
                (should (string-match-p "lib/foo\\.el" reminder))
                (should (string-match-p "elisp" reminder))
                (should-not (string-match-p "user-only" reminder))
                (should-not (string-match-p "disabled" reminder)))
              (should-not (niwa-skills-prompt-section session)))))
      (delete-directory user-dir t))))

(provide 'test-niwa-skills-prompt)

;;; test-niwa-skills-prompt.el ends here
