;;; test-niwa-tools-prompts.el --- Turn-local tool Markdown -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the gptel WAIT and Claude MCP schema boundaries without transport.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'gptel)
(require 'niwa-hooks)
(require 'niwa-mcp-tools)
(require 'niwa-presets)
(require 'niwa-prompt-overrides)
(require 'niwa-tools)

(defun niwa-tools-prompts-test--approve (session name mode body)
  "Write and approve a MODE override of NAME with BODY in SESSION's project."
  (let* ((workspace (niwa-session-workspace session))
         (tool (niwa-tool-get name))
         (base (secure-hash 'sha256 (encode-coding-string (string-trim (niwa-tool-prompt tool)) 'utf-8-unix)))
         (file (file-name-concat (niwa-workspace-state-dir workspace)
                                 (plist-get (niwa-tool-prompt-source tool) :file))))
    (make-directory (file-name-directory file) t)
    (with-temp-file file (insert (format "<!-- niwa: %s sha256:%s -->\n%s\n" mode base body)))
    (niwa-hooks--write-trust-db
     (cons (list :workspace-id (niwa-hooks--workspace-id workspace) :prompt file
                 :hash (plist-get (niwa-hooks--config-snapshot file) :hash))
           (niwa-hooks--read-trust-db)))
    file))

(defun niwa-tools-prompts-test--fsm ()
  "Return a gptel request with the current buffer's initial offer."
  (gptel-make-fsm :info (list :buffer (current-buffer) :tools gptel-tools
                              :data (list :tools (gptel--parse-tools nil gptel-tools)))))

(niwa-deftest niwa-tool-prompt-override
  (:vars* ((dir (make-temp-file "niwa-tools-prompts-" t))
           (niwa-user-dir (file-name-concat dir "user"))
           (a (niwa-skills-test--make-session "a" (file-name-concat dir "a")))
           (b (niwa-skills-test--make-session "b" (file-name-concat dir "b")))
           (gptel--known-presets nil) (niwa-preset--registry nil))
   :before-each (progn (make-directory niwa-user-dir) (niwa-tools-register) (niwa--define-presets))
   :after-each (delete-directory dir t))
  ,test
  (test)
  :doc "Version the full registration, compose on the preset, respect explicit copies"
  (with-temp-buffer
    (niwa-tools-prompts-test--approve a "apply-patch" 'append "Check the build.")
    (niwa-preset--refresh-tools 'niwa-standard)
    (let* ((snapshot (niwa-prompt-overrides-snapshot (niwa-session-workspace a)))
           (tool (niwa-tool-get "apply-patch"))
           (provider (cl-find "apply-patch" gptel-tools :test #'equal :key #'gptel-tool-name))
           (short (gptel-tool-description provider))
           (custom (car (plist-get (niwa-tool-resolve-gptel
                                    `((:tool "apply-patch" :description ,short))) :active)))
           (override (niwa-tool-prompt-override tool snapshot provider)))
      (should (string-suffix-p "/tools/applypatch.md" (plist-get override :path)))
      (should (equal (niwa-tool-prompt tool) (plist-get override :default)))
      (should-not (plist-get override :updated))
      (should (equal (concat short "\n\nCheck the build.") (plist-get override :text)))
      (should (eq custom (niwa-tool-project-provider custom snapshot)))
      (should-not (niwa-tool-prompt-override tool snapshot custom))
      (should (eq provider (niwa-tool-project-provider provider nil)))))

  :doc "Interleaved sessions use their own wire and discovery offers without leaking to presets"
  (let* ((file (niwa-tools-prompts-test--approve a "read" 'replace "Project A"))
         (tool (niwa-tool-get "read"))
         (registered (niwa-tool-gptel-tool tool)))
    (niwa-tools-prompts-test--approve b "read" 'replace "Project B")
    (with-temp-buffer
      (setq-local niwa--session a)
      (niwa-preset--refresh-tools 'niwa-standard)
      (let ((first (niwa-tools-prompts-test--fsm)) (configured (car gptel-tools)))
        (with-temp-buffer
          (setq-local niwa--session b)
          (niwa-preset--refresh-tools 'niwa-standard)
          (should (eq configured (car gptel-tools)))
          (let* ((request (niwa-request--create :session b :context (list :buffer (current-buffer))))
                 (roster (niwa-tools-native-roster request))
                 (providers (niwa-tools-offered-providers roster request)))
            (should (eq tool (car roster)))
            (should (equal "Project B" (plist-get (aref (niwa-mcp-tools-schemas providers) 0) :description)))
            (niwa-tools--handle-plan-tool-filter first)
            (let* ((info (gptel-fsm-info first))
                   (wire (aref (plist-get (plist-get info :data) :tools) 0))
                   (offer (car (plist-get info :tools))))
              (should (equal "Project A" (plist-get (plist-get wire :function) :description)))
              (should (eq tool (niwa-tool-for-gptel offer)))
              (should (eq (gptel-tool-args registered) (gptel-tool-args offer)))
              (should (equal "Project B" (gptel-tool-description (car providers)))))))
        (with-temp-file file (insert "Unapproved change"))
        (niwa-tools--handle-plan-tool-filter first)
        (should (string-search "Project A" (cdar (niwa-tools-resource-entries
                                                 (list :engine first :buffer (current-buffer)) "read"))))
        (let ((next (niwa-tools-prompts-test--fsm)))
          (niwa-tools--handle-plan-tool-filter next)
          (should (eq configured (car (plist-get (gptel-fsm-info next) :tools)))))
        (setq-local niwa--session b)
        (should (string-search "Project B" (cdar (niwa-tools-resource-entries
                                                 (list :buffer (current-buffer)) "read"))))
        (should (equal niwa-preset--short-read (gptel-tool-description configured)))
        (should (equal (niwa-tool-prompt tool) (gptel-tool-description (gptel-get-tool "read")))))))

  :doc "Agent visibility, Eval discovery and inspection-only read remain independent of prose"
  (with-temp-buffer
    (setq-local niwa--session a)
    (niwa-tools-prompts-test--approve a "eval" 'replace "Project Eval")
    (niwa-tools-prompts-test--approve a "read" 'replace "Ordinary read")
    (niwa-tools-prompts-test--approve a "imenu" 'replace "Project symbols")
    (niwa-tools-prompts-test--approve a "monitor" 'replace "Root only")
    (setf (niwa-session-tool-catalog a) '((("niwa" "imenu") . "Symbols")))
    (should (string-search "Project symbols" (niwa-tools-catalog-contracts a "imenu")))
    (let* ((inv (niwa-agent-invocation--create
                 :buffer (current-buffer) :parent-session a
                 :tool-inspections '((:inspect tools) (:discoverable (:inspect tasks)))
                 :tool-catalog '((("niwa" "imenu") . "Symbols") (("niwa" "monitor") . "Monitor"))))
           (gptel-tools (list (gptel-get-tool "eval") (gptel-get-tool "monitor"))))
      (setq-local niwa--agent-invocation inv)
      (setf (niwa-engine-info inv) (list :buffer (current-buffer) :niwa-agent-invocation inv))
      (dolist (engine (list inv (niwa-tools-prompts-test--fsm)))
        (if (eq engine inv)
            (setf (plist-get (niwa-engine-info inv) :tools)
                  (niwa-tools-offered-providers (niwa-tools-native-roster inv) inv))
          (niwa-tools--handle-plan-tool-filter engine))
        (let* ((context (list :engine engine :buffer (current-buffer)))
               (providers (plist-get (niwa-engine-info engine) :tools))
               (bridge (gptel-tool-description (cadr providers))))
          (should (equal '("read" "eval") (mapcar #'gptel-tool-name providers)))
          (should (equal "Read only tools://." (gptel-tool-description (car providers))))
          (should (= 1 (length (gptel-tool-args (car providers)))))
          (should (string-prefix-p "Project Eval" bridge))
          (should (string-search "sessions://current/tasks/" bridge))
          (should (string-search "Project symbols" (cdar (niwa-tools-resource-entries context "imenu"))))
          (should-not (niwa-tools-resource-entries context "monitor"))
          (unless (eq engine inv)
            (niwa-tools--handle-plan-tool-filter engine)
            (should (equal providers (plist-get (niwa-engine-info engine) :tools))))))))

  :doc "Withdrawing a promotion still narrows overridden read on the next sample"
  (with-temp-buffer
    (setq-local niwa--session a)
    (niwa-tools-prompts-test--approve a "read" 'replace "Ordinary read")
    (setf (niwa-session-tool-inspections a) '((:inspect tools))
          (niwa-session-tool-catalog a) '((("niwa" "read") . "Read")))
    (let* ((gptel-tools nil) (fsm (niwa-tools-prompts-test--fsm)) (info (gptel-fsm-info fsm)))
      (niwa-tools--handle-plan-tool-filter fsm)
      (should (equal "Ordinary read" (gptel-tool-description (car (plist-get info :tools)))))
      (setf (niwa-session-tool-catalog a) nil)
      (niwa-tools--handle-plan-tool-filter fsm)
      (let ((offer (car (plist-get info :tools))))
        (should (equal "Read only tools://." (gptel-tool-description offer)))
        (should (= 1 (length (gptel-tool-args offer))))))))

(provide 'test-niwa-tools-prompts)
;;; test-niwa-tools-prompts.el ends here
