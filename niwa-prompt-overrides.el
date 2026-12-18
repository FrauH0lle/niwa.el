;;; niwa-prompt-overrides.el --- Versioned interactive prompt files -*- lexical-binding: t -*-

;;; Commentary:

;; Take one snapshot per request.  Project text comes only from the
;; reviewed bytes; resolving a component never reopens its source file.

;;; Code:

(require 'subr-x)
(require 'niwa-structs)
(require 'niwa-utilities)

;; `niwa-hooks'
(declare-function niwa-hooks-approved-prompt-snapshots "niwa-hooks" (workspace))
(declare-function niwa-hooks-prompt-store-eligible-p "niwa-hooks" (workspace))
(autoload 'niwa-hooks-approved-prompt-snapshots "niwa-hooks")
(autoload 'niwa-hooks-prompt-store-eligible-p "niwa-hooks")

(defconst niwa-prompt-overrides--relative
  (rx string-start
      (or "system/bash" (seq (or "system/interactive-" "tools/")
                             (+ (any "a-z0-9_-"))))
      ".md" string-end))

(defconst niwa-prompt-overrides--header
  (rx string-start (? "\ufeff") (* (any " \t\r\n"))
      "<!--" (* blank) "niwa:" (+ blank)
      (group (or "prepend" "append" "replace")) (+ blank)
      "sha256:" (group (= 64 xdigit)) (* blank) "-->" (* blank) (? "\r") "\n"))

(defconst niwa-prompt-overrides--invalid-text "[^\1-\U0010ffff]"
  "Match NUL or a non-Unicode character, including undecoded raw bytes.")

(defun niwa-prompt-overrides--user-file (path)
  "Read a regular user prompt at PATH once, excluding links."
  (ignore-error file-error
    (when-let* ((attrs (file-attributes path))
                ((null (file-attribute-type attrs)))
                ((= 1 (file-attribute-link-number attrs)))
                ((file-regular-p path)))
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert-file-contents-literally path)
        (let ((text (decode-coding-string (buffer-string) 'utf-8)))
          (if (string-match-p niwa-prompt-overrides--invalid-text text)
              (progn
                (niwa--warn-once 'global (list 'prompt-encoding path)
                                 "Ignoring %s; save as UTF-8 text without NUL bytes" path)
                nil)
            (list :path path :hash (secure-hash 'sha256 (current-buffer))
                  :content text :scope 'global)))))))

(defun niwa-prompt-overrides--user-section (prompts section local snapshot)
  "Add user files in PROMPTS/SECTION outside LOCAL checkout to SNAPSHOT."
  (let ((dir (file-name-concat prompts section)))
    (when (and (not (file-symlink-p dir)) (file-directory-p dir)
               (not (and local (file-in-directory-p dir local))))
      (dolist (name (directory-files dir nil "\\.md\\'"))
        (when-let* ((relative (file-name-concat section name))
                    ((string-match-p niwa-prompt-overrides--relative relative))
                    ((not (assoc relative snapshot)))
                    (file (niwa-prompt-overrides--user-file (file-name-concat dir name))))
          (push (cons relative file) snapshot)))))
  snapshot)

(defun niwa-prompt-overrides-snapshot (workspace)
  "Return prompt files for WORKSPACE keyed by name below prompts/.
Approved project files take precedence over user files.  Never trust
the user settings or their approval database from inside a checkout."
  (let* ((case-fold-search nil)
         (root (and workspace (niwa-workspace-root workspace)))
         (local (and root (not (file-remote-p root)) root))
         (user (directory-file-name (expand-file-name niwa-user-dir)))
         (prompts (file-name-concat user "prompts"))
         snapshot)
    (ignore-error file-error
      (when workspace
        (dolist (entry (niwa-hooks-approved-prompt-snapshots workspace))
          (when (string-match-p niwa-prompt-overrides--relative (car entry))
            (push `(,(car entry) :scope ,root ,@(cdr entry)) snapshot))))
      (when (and (not (file-remote-p user)) (not (file-symlink-p prompts))
                 (file-directory-p prompts) (niwa-hooks-prompt-store-eligible-p workspace))
        (dolist (section '("system" "tools"))
          (setq snapshot (niwa-prompt-overrides--user-section
                          prompts section local snapshot)))))
    snapshot))

(defun niwa-prompt-overrides-resolve (snapshot file default &optional projected-description)
  "Resolve FILE under prompts/ from SNAPSHOT against built-in text DEFAULT.
Compose around PROJECTED-DESCRIPTION for a preset tool projection, but
check the base version against the full DEFAULT.  Return nil for no
change, otherwise a plist describing the effective text and its source."
  (when-let* (((string-prefix-p "prompts/" file))
              (relative (string-remove-prefix "prompts/" file))
              (entry (cdr (assoc relative snapshot))))
    (let ((case-fold-search nil)
          (content (plist-get entry :content))
          (path (plist-get entry :path))
          (hash (plist-get entry :hash)))
      (save-match-data
        (if-let* (((string-match-p niwa-prompt-overrides--relative relative))
                  ((stringp content))
                  ((not (string-match-p niwa-prompt-overrides--invalid-text content)))
                  ((string-match niwa-prompt-overrides--header content))
                  (mode (intern (match-string 1 content)))
                  (base (downcase (match-string 2 content)))
                  (body (string-trim (substring content (match-end 0))))
                  ((not (string-empty-p body))))
            (let* ((builtin (string-trim default))
                   (original (string-trim (or projected-description builtin)))
                   (text (cond ((or (eq mode 'replace) (string-empty-p original)) body)
                               ((eq mode 'prepend) (concat body "\n\n" original))
                               (t (concat original "\n\n" body)))))
              (unless (or (equal text original) (equal text builtin))
                (let ((current (secure-hash 'sha256 (encode-coding-string builtin 'utf-8-unix))))
                  (list :text text :mode mode :path path :hash hash :base base
                        :updated (not (equal base current))))))
          (niwa--warn-once (or (plist-get entry :scope) 'unavailable)
                           (list 'prompt-override path hash)
                           (concat "Ignoring %s; use <!-- niwa: MODE sha256:HASH --> "
                                   "followed by nonempty UTF-8 text") path)
          nil)))))

(provide 'niwa-prompt-overrides)
;;; niwa-prompt-overrides.el ends here
