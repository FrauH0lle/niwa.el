;;; test-niwa-prompt-overrides.el --- Interactive prompt file tests -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise both the project trust boundary and request-local composition.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-hooks)
(require 'niwa-prompt-overrides)

(niwa-deftest niwa-prompt-overrides-snapshot
  (:vars* ((tmp (file-truename (make-temp-file "niwa-prompts-" t)))
           (root (file-name-concat tmp "checkout"))
           (niwa-user-dir (file-name-concat tmp "user"))
           (workspace (niwa-workspace--create :type 'project :id root :root root))
           (relative "system/interactive-role.md")
           (file "prompts/system/interactive-role.md")
           (user (file-name-concat niwa-user-dir file))
           (project (file-name-concat root ".niwa" file))
           (header (format "<!-- niwa: replace sha256:%s -->\n" (make-string 64 ?a)))
           (approved (concat header "Approved"))
           (grant (list :workspace-id (niwa-hooks--workspace-id workspace)
                        :prompt project :hash (secure-hash 'sha256 approved))))
   :before-each (progn
                  (make-directory (file-name-directory user) t)
                  (make-directory (file-name-directory project) t)
                  (with-temp-file project (insert approved)))
   :after-each (delete-directory tmp t))
  ,test
  (test)
  :doc "Only approved bytes precede user files, and only for this workspace"
  (progn
    (should-not (niwa-prompt-overrides-snapshot workspace))
    (with-temp-file user (insert header "User"))
    (should (equal user (plist-get (cdr (assoc relative (niwa-prompt-overrides-snapshot workspace)))
                                   :path)))
    (niwa-hooks--write-trust-db (list grant))
    (let ((snapshot (niwa-prompt-overrides-snapshot workspace))
          (other (niwa-workspace--create :type 'project :id "other" :root root)))
      (should (equal project (plist-get (cdr (assoc relative snapshot)) :path)))
      (should (equal user (plist-get (cdr (assoc relative (niwa-prompt-overrides-snapshot other)))
                                     :path)))
      (with-temp-file project (insert header "Changed"))
      (should (equal "Approved" (plist-get (niwa-prompt-overrides-resolve snapshot file "Base")
                                          :text)))
      (should (equal "User" (plist-get (niwa-prompt-overrides-resolve
                                        (niwa-prompt-overrides-snapshot workspace) file "Base")
                                       :text)))))
  :doc "A checkout cannot supply both global files and its own approval database"
  (let ((niwa-user-dir (file-name-concat root ".niwa/")))
    (niwa-hooks--write-trust-db (list grant))
    (should-not (niwa-hooks-approved-prompt-snapshots workspace))
    (should-not (niwa-prompt-overrides-snapshot workspace)))
  :doc "A linked approval store cannot supersede a genuine user override"
  (let ((store (niwa-hooks--trust-file))
        (alias (file-name-concat root "grant.eld")))
    (with-temp-file user (insert header "User"))
    (niwa-hooks--write-trust-db (list grant))
    (rename-file store alias)
    (dolist (link '(make-symbolic-link add-name-to-file))
      (let ((niwa--warn-once-table (make-hash-table :test #'equal)) diagnostic)
        (funcall link alias store)
        (niwa-test--with-captured-diagnostics diagnostic
          (should (equal user (plist-get (cdr (assoc relative (niwa-prompt-overrides-snapshot workspace)))
                                         :path))))
        (should (string-search "repair" diagnostic))
        (delete-file store))))
  :doc "A user directory can contain a separate checkout without losing user prompts"
  (let ((child (file-name-concat niwa-user-dir "projects" "child")))
    (make-directory child t)
    (with-temp-file user (insert header "User"))
    (should (assoc relative (niwa-prompt-overrides-snapshot
                             (niwa-workspace--create :type 'project :id child :root child)))))
  :doc "No user prompt is read through a file, section, tree or settings link"
  (let ((section (directory-file-name (file-name-directory user)))
        (prompts (file-name-concat niwa-user-dir "prompts")))
    (make-symbolic-link project user)
    (should-not (niwa-prompt-overrides-snapshot workspace))
    (delete-file user)
    (add-name-to-file project user)
    (should-not (niwa-prompt-overrides-snapshot workspace))
    (delete-file user)
    (delete-directory section)
    (make-symbolic-link (file-name-directory project) section)
    (should-not (niwa-prompt-overrides-snapshot workspace))
    (delete-file section)
    (delete-directory prompts)
    (make-symbolic-link (file-name-concat root ".niwa/prompts") prompts)
    (should-not (niwa-prompt-overrides-snapshot workspace))
    (let ((niwa-user-dir (file-name-concat tmp "alias")))
      (make-symbolic-link (file-name-concat root ".niwa") niwa-user-dir)
      (should-not (niwa-prompt-overrides-snapshot workspace))))
  :doc "Select interactive system and tool files only, hashing exact bytes"
  (let* ((body (concat header "Caf\u00e9\n"))
         (coding-system-for-write 'utf-8-dos)
         (raw (encode-coding-string body coding-system-for-write)))
    (dolist (name '("system/bash.md" "system/base.md" "tools/goal-create.md"))
      (let ((path (file-name-concat niwa-user-dir "prompts" name)))
        (make-directory (file-name-directory path) t)
        (with-temp-file path (insert body))))
    (let* ((snapshot (niwa-prompt-overrides-snapshot nil))
           (tool (cdr (assoc "tools/goal-create.md" snapshot))))
      (should (assoc "system/bash.md" snapshot))
      (should-not (assoc "system/base.md" snapshot))
      (should (equal body (plist-get tool :content)))
      (should (equal (secure-hash 'sha256 raw) (plist-get tool :hash)))))
  :doc "Invalid UTF-8 cannot become system guidance"
  (let ((niwa--warn-once-table (make-hash-table :test #'equal)) diagnostic)
    (with-temp-file user
      (set-buffer-multibyte nil)
      (insert header (unibyte-string 255)))
    (niwa-test--with-captured-diagnostics diagnostic
      (should-not (niwa-prompt-overrides-snapshot workspace)))
    (should (string-match-p "UTF-8" diagnostic)))
  :doc "Identical overrides are ignored in memory only, even after the default changed"
  (progn
    (with-temp-file user (insert header " Base \n"))
    (should-not (niwa-prompt-overrides-resolve
                 (niwa-prompt-overrides-snapshot workspace) file "Base"))
    (should (equal (concat header " Base \n")
                   (with-temp-buffer (insert-file-contents user) (buffer-string))))))

(niwa-deftest niwa-prompt-overrides-resolve
  (:vars* ((file "prompts/tools/read.md")
           (default " \nb\u00f9ilt-in\t\n")
           (base "b90a2c979b398f4c9db4847242813034febcbd89d6bc1340901539b98617577c")
           (path "/synthetic/prompts/tools/read.md")
           (entry (list "tools/read.md" :path path :hash "raw" :content nil))
           (snapshot (list entry))
           (niwa--warn-once-table (make-hash-table :test #'equal))))
  ,test
  (test)
  :doc "Whitespace, UTF-8 base version, composition and provenance"
  (dolist (pair '((prepend . "Body\n\nb\u00f9ilt-in")
                  (append . "b\u00f9ilt-in\n\nBody") (replace . "Body")))
    (setf (plist-get (cdr entry) :content)
          (format "\n <!-- niwa:\t%s sha256:%s --> \r\n\n Body \t\n" (car pair) base))
    (should (equal (niwa-prompt-overrides-resolve snapshot file default)
                   (list :text (cdr pair) :mode (car pair) :path path :hash "raw"
                         :base base :updated nil)))
    (should (plist-get (niwa-prompt-overrides-resolve snapshot file "Changed") :updated)))
  :doc "Preset tool projections compose without changing the base revision"
  (progn
    (setf (plist-get (cdr entry) :content) (format "<!-- niwa: append sha256:%s -->\nNew" base))
    (let ((result (niwa-prompt-overrides-resolve snapshot file default "Short")))
      (should (equal "Short\n\nNew" (plist-get result :text)))
      (should-not (plist-get result :updated))))
  :doc "Missing, identical and unrelated entries have no effect"
  (progn
    (setf (plist-get (cdr entry) :content) (format "<!-- niwa: replace sha256:%s -->\n%s" base default))
    (should-not (niwa-prompt-overrides-resolve nil file default))
    (should-not (niwa-prompt-overrides-resolve snapshot file default))
    (should-not (niwa-prompt-overrides-resolve snapshot file default "Short"))
    (should-not (niwa-prompt-overrides-resolve snapshot "tools/read.md" "Different")))
  :doc "Missing or malformed mode, hash and body must not silently replace guidance"
  (dolist (bad (list "No header" "<!-- niwa: replace sha256:abc -->\nBad"
                     (format "<!-- niwa: insert sha256:%s -->\nBad" base)
                     (format "<!-- niwa: replace sha256:%s -->\n\t " base)
                     (format "Prefix\n<!-- niwa: replace sha256:%s -->\nBad" base)))
    (setf (plist-get (cdr entry) :content) bad)
    (let (diagnostic)
      (niwa-test--with-captured-diagnostics diagnostic
        (should-not (niwa-prompt-overrides-resolve snapshot file default)))
      (should (string-search path diagnostic)))))

(provide 'test-niwa-prompt-overrides)
;;; test-niwa-prompt-overrides.el ends here
