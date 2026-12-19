;;; niwa-skills-preparation.el -- Skill body preparation -*- lexical-binding: t -*-

;;; Commentary:

;; Owns provenance-preserving skill argument substitution and body
;; injection parsing/execution.

;;; Code:

(eval-when-compile
  (require 'cl-lib)
  (require 'niwa-tool-registry))
(require 'niwa-skills-syntax)

;; `niwa-execution-target'
(declare-function niwa-execution-target-native-path
                  "niwa-execution-target" (target path))
(declare-function niwa-execution-target-remote-p
                  "niwa-execution-target" (target))
(autoload 'niwa-execution-target-native-path "niwa-execution-target")
(autoload 'niwa-execution-target-remote-p "niwa-execution-target")

;; `niwa-pipeline'
(declare-function niwa-pipeline-run-tool
                  "niwa-pipeline" (tool callback args &optional metadata))
(autoload 'niwa-pipeline-run-tool "niwa-pipeline")

;; `niwa-skills-core'
(declare-function niwa-skill-argument-names
                  "niwa-skills-core" (cl-x) t)
(declare-function niwa-skill-effort "niwa-skills-core" (cl-x) t)
(declare-function niwa-skill-name "niwa-skills-core" (cl-x) t)
(declare-function niwa-skill-source "niwa-skills-core" (cl-x) t)
(declare-function niwa-skill-source-dir "niwa-skills-core" (cl-x) t)
(declare-function niwa-skill-source-file "niwa-skills-core" (cl-x) t)
(autoload 'niwa-skill-argument-names "niwa-skills-core")
(autoload 'niwa-skill-effort "niwa-skills-core")
(autoload 'niwa-skill-name "niwa-skills-core")
(autoload 'niwa-skill-source "niwa-skills-core")
(autoload 'niwa-skill-source-dir "niwa-skills-core")

;; `niwa-structs'
(declare-function niwa-session-execution-target
                  "niwa-structs" (cl-x) t)
(declare-function niwa-session-session-id "niwa-structs" (cl-x) t)
(autoload 'niwa-session-execution-target "niwa-structs")
(autoload 'niwa-session-session-id "niwa-structs")
(declare-function niwa-session-working-directory "niwa-structs" (cl-x) t)
(declare-function niwa-workspace-root "niwa-workspace" (cl-x) t)
(declare-function niwa-hooks-prepare-command "niwa-hooks" (handler event-plist &optional directory protect-path))
(autoload 'niwa-hooks-prepare-command "niwa-hooks")

;; `niwa-tool-registry'
(declare-function copy-niwa-tool "niwa-tool-registry" (cl-x) t)
(declare-function niwa-tool-args "niwa-tool-registry" (cl-x) t)
(declare-function niwa-tool-ensure "niwa-tool-registry" (name))
(autoload 'copy-niwa-tool "niwa-tool-registry")
(autoload 'niwa-tool-args "niwa-tool-registry")
(autoload 'niwa-tool-ensure "niwa-tool-registry")

;; `niwa-tool-render-data'
(declare-function niwa-tool-render-data-extract
                  "niwa-tool-render-data"
                  (result-string &optional session expected-tool-use-id
                                 allow-payload-tool-use-id))
(autoload 'niwa-tool-render-data-extract "niwa-tool-render-data")

;;
;;; Argument tokenization

(defun niwa-skills-preparation-parse-arguments (arguments)
  "Parse ARGUMENTS into a list of tokens, shell-style.
Returns nil when ARGUMENTS is nil or blank.  Falls back to
whitespace splitting when shell parsing fails (unbalanced quotes
etc.).  Empty tokens that can fall out of leading/trailing
whitespace are filtered.  Ports the parsing half of ccs's
argumentSubstitution.ts."
  (cond
   ((null arguments) nil)
   ((not (stringp arguments)) nil)
   ((string-blank-p arguments) nil)
   (t
    (cl-remove-if #'string-empty-p
                  (condition-case nil
                      (split-string-and-unquote arguments)
                    (error
                     (split-string arguments "[ \t\n]+" t)))))))


;;
;;; Variable substitution

(defconst niwa-skills-preparation--non-author-text-property
  'niwa-skills-non-author-text
  "Text property set on content not written literally in SKILL.md.")

(defconst niwa-skills-preparation--literal-placeholder-property
  'niwa-skills-literal-placeholder
  "Text property set on escaped placeholders that must stay literal.")

(defvar niwa-skills-preparation--substitution-made-p nil
  "Non-nil when skill variable substitution replaced text.")

(defun niwa-skills-preparation--word-char-p (ch)
  "Return non-nil when CH is a word character (`[A-Za-z0-9_]')."
  (and ch
       (or (and (>= ch ?a) (<= ch ?z))
           (and (>= ch ?A) (<= ch ?Z))
           (and (>= ch ?0) (<= ch ?9))
           (eq ch ?_))))

(defun niwa-skills-preparation--mark-non-author-text (value)
  "Return VALUE marked as text not written literally in SKILL.md."
  (let ((copy (copy-sequence (or value ""))))
    (add-text-properties
     0 (length copy)
     (list niwa-skills-preparation--non-author-text-property t)
     copy)
    copy))

(defun niwa-skills-preparation--property-range-p (text start end property)
  "Return non-nil when TEXT has PROPERTY anywhere from START to END."
  (let ((pos start)
        found)
    (while (and (< pos end) (not found))
      (if (get-text-property pos property text)
          (setq found t)
        (setq pos (or (next-single-property-change pos property text end)
                      end))))
    found))

(defun niwa-skills-preparation--non-author-range-p (text start end)
  "Return non-nil when TEXT has any non-author content from START to END."
  (niwa-skills-preparation--property-range-p
   text start end niwa-skills-preparation--non-author-text-property))

(defun niwa-skills-preparation--literal-placeholder-range-p (text start end)
  "Return non-nil when TEXT has literal placeholder content from START to END."
  (niwa-skills-preparation--property-range-p
   text start end niwa-skills-preparation--literal-placeholder-property))

(defun niwa-skills-preparation--protected-substitution-range-p (text start end)
  "Return non-nil when TEXT from START to END must not be substituted."
  (or (niwa-skills-preparation--non-author-range-p text start end)
      (niwa-skills-preparation--literal-placeholder-range-p text start end)))

(defun niwa-skills-preparation--replace-match-with-non-author (value)
  "Replace the current match with VALUE marked as non-author text."
  (let ((start (match-beginning 0))
        (end (match-end 0)))
    (setq niwa-skills-preparation--substitution-made-p t)
    (delete-region start end)
    (goto-char start)
    (insert (niwa-skills-preparation--mark-non-author-text value))))

(defconst niwa-skills-preparation--literal-variable-placeholders
  '("${CLAUDE_SESSION_ID}"
    "${CLAUDE_SKILL_DIR}"
    "${CLAUDE_EFFORT}"
    "${NIWA_SESSION_ID}"
    "${NIWA_SKILL_DIR}"
    "${NIWA_EFFORT}"
    "${NIWA_PARTNER}")
  "Literal skill variable placeholders supported by substitution.")

(defun niwa-skills-preparation--placeholder-end-at-point (argument-names)
  "Return placeholder end at point, or nil when point is not at one.
ARGUMENT-NAMES is the list of named skill arguments."
  (or (cl-loop for placeholder in niwa-skills-preparation--literal-variable-placeholders
               when (looking-at (regexp-quote placeholder))
               return (match-end 0))
      (when (looking-at "\\$ARGUMENTS\\(\\[[0-9]+\\]\\)?")
        (match-end 0))
      (when (looking-at "\\$\\([0-9]+\\)")
        (let ((end (match-end 0)))
          (unless (niwa-skills-preparation--word-char-p (char-after end))
            end)))
      (cl-loop for name in argument-names
               for target = (concat "$" name)
               for end = (+ (point) (length target))
               when (and (looking-at (regexp-quote target))
                         (not (eq (char-after end) ?\[))
                         (not (niwa-skills-preparation--word-char-p
                               (char-after end))))
               return end)))

(defun niwa-skills-preparation--protect-escaped-placeholders (text argument-names)
  "Return TEXT with escaped placeholders made literal.
ARGUMENT-NAMES is the list of named skill arguments.
A backslash before a recognized placeholder, such as `\\$ARGUMENTS',
is removed and the placeholder is protected from substitution."
  (with-temp-buffer
    (insert text)
    (goto-char (point-min))
    (while (search-forward "\\$" nil t)
      (let ((slash (match-beginning 0))
            (dollar (1- (point))))
        (goto-char dollar)
        (let ((end (niwa-skills-preparation--placeholder-end-at-point argument-names)))
          (if (and end (not (niwa-skills-preparation--protected-substitution-range-p
                             (buffer-string) slash end)))
              (progn
                (delete-region slash (1+ slash))
                (add-text-properties
                 slash (1- end)
                 (list niwa-skills-preparation--literal-placeholder-property t))
                (goto-char (1- end)))
            (goto-char (1+ dollar))))))
    (buffer-string)))

(defun niwa-skills-preparation--substitute-named (text name value)
  "Replace `$NAME' with VALUE in TEXT, strict word-boundary matching.

Skips `$NAME[...]' (indexed access form) and `$NAMEident' (longer
identifier).  Emulates ccs's `\\=$NAME(?![\\=[\\=w])' regex.
Case-sensitive."
  (let ((case-fold-search nil))
    (with-temp-buffer
      (insert text)
      (goto-char (point-min))
      (let ((target (concat "$" name)))
        (while (search-forward target nil t)
          (let ((next (char-after)))
            (cond
             ;; Followed by [ -> indexed-access form, skip
             ((eq next ?\[) nil)
             ;; Followed by word char -> longer identifier, skip
             ((niwa-skills-preparation--word-char-p next) nil)
             ((niwa-skills-preparation--protected-substitution-range-p
               (buffer-string) (match-beginning 0) (match-end 0))
              nil)
             (t
              (niwa-skills-preparation--replace-match-with-non-author value))))))
      (buffer-string))))

(defun niwa-skills-preparation--substitute-shorthand (text parsed-args)
  "Replace `$N' shorthand with PARSED-ARGS[N] (zero-based) in TEXT.

Strict word-boundary: `$1' followed by a word char (e.g. `$1foo') is
not substituted.  `$ARGUMENTS' starts with `A' (a word char following
the `$') so this regex naturally skips it.  Indices out of range are
substituted with the empty string.  Case-sensitive."
  (let ((case-fold-search nil))
    (with-temp-buffer
      (insert text)
      (goto-char (point-min))
      (while (re-search-forward "\\$\\([0-9]+\\)" nil t)
        (let ((next (char-after)))
          (unless (or (niwa-skills-preparation--word-char-p next)
                      (niwa-skills-preparation--protected-substitution-range-p
                       (buffer-string) (match-beginning 0) (match-end 0)))
            (let* ((idx (string-to-number (match-string 1)))
                   (val (or (nth idx parsed-args) "")))
              (niwa-skills-preparation--replace-match-with-non-author val)))))
      (buffer-string))))

(defun niwa-skills-preparation--substitute-regexp
    (text regexp replacement-fn &optional author-only-p)
  "Replace REGEXP matches in TEXT with non-author replacement text.
REPLACEMENT-FN is called before the match is deleted, so it may use
`match-string' to inspect subgroups in the current buffer.
When AUTHOR-ONLY-P is non-nil, skip matches that overlap non-author text."
  (with-temp-buffer
    (insert text)
    (goto-char (point-min))
    (while (re-search-forward regexp nil t)
      (unless (or (text-property-not-all
                   (match-beginning 0) (match-end 0)
                   niwa-skills-preparation--literal-placeholder-property nil)
                  (and author-only-p
                       (text-property-not-all
                        (match-beginning 0) (match-end 0)
                        niwa-skills-preparation--non-author-text-property nil)))
        (niwa-skills-preparation--replace-match-with-non-author
         (funcall replacement-fn))))
    (buffer-string)))

(defun niwa-skills-preparation-fill-partner (text reader)
  "Fill authored partner placeholders in TEXT with one selection from READER."
  (if (not (string-search "${NIWA_PARTNER}" text)) text
    (let ((niwa-skills-preparation--substitution-made-p nil)
          (case-fold-search nil)
          selection)
      (niwa-skills-preparation--substitute-regexp
       text (regexp-quote "${NIWA_PARTNER}")
       (lambda ()
         (or selection (setq selection (save-match-data (funcall reader)))))
       t))))

(defun niwa-skills-preparation--target-native-source-dir (skill session)
  "Return SKILL's source directory in SESSION's model-facing path domain."
  (let* ((dir (and skill (niwa-skill-source-dir skill)))
         (source (and skill (niwa-skill-source skill)))
         (target (and session (niwa-session-execution-target session))))
    (if (and dir target
             (niwa-execution-target-remote-p target)
             (or (eq source 'project)
                 (and (eq source 'plugin) (file-remote-p dir))))
        (progn
          (unless (file-remote-p dir)
            (signal 'niwa-execution-target-error
                    (list (format "Project skill is not on the session execution target: %s"
                                  dir))))
          (niwa-execution-target-native-path target dir))
      dir)))

(defconst niwa-skills-preparation--skill-dir-variables
  '("${CLAUDE_SKILL_DIR}" "${NIWA_SKILL_DIR}")
  "Variables naming a skill's directory in its text.")

(defun niwa-skills-preparation-substitute (text arguments session skill &optional command-only)
  "Return TEXT with skill placeholders expanded.

Algorithm follows ccs's `argumentSubstitution.ts' for unescaped
placeholders, with the niwa extension that a backslash before a
recognized placeholder keeps it literal.  Substitution order
\=(zero-based throughout):

1. Named arguments from SKILL's `argument-names' slot, mapping
   ARGUMENT-NAMES[i] -> PARSED-ARGS[i].
2. `$ARGUMENTS[N]'.
3. `$N' shorthand.
4. `$ARGUMENTS' (the raw argument string).
5. `${CLAUDE_SESSION_ID}', `${CLAUDE_SKILL_DIR}', `${CLAUDE_EFFORT}',
   and their `${NIWA_*}' aliases.  These are substituted after the
   placeholder-substituted check below.

If ARGUMENTS is non-empty AND none of steps 1-4 substituted
anything, append `\\nARGUMENTS: <raw>' so the body still receives
the user's input.

With COMMAND-ONLY, substitute in one shell payload, without appending
fallback arguments or recording injection templates.

Named-argument matching uses strict word-boundary semantics so
`$foo' does not match `$foo[0]' or `$foobar'.  Numeric-only
argument names are filtered out at scan time
\\=(see `niwa-skills--parse-argument-names') so they cannot
shadow `$0'/`$1' shorthand."
  (let* ((session-id (or (and session (niwa-session-session-id session))
                         ""))
         (skill-dir (or (niwa-skills-preparation--target-native-source-dir
                         skill session)
                        ""))
         (effort (or (and skill
                          (niwa-skill-effort skill)
                          (format "%s" (niwa-skill-effort skill)))
                     ""))
         (argument-names (and skill (niwa-skill-argument-names skill)))
         (raw-args arguments)
         (parsed-args (niwa-skills-preparation-parse-arguments raw-args))
         (full (or raw-args ""))
         (niwa-skills-preparation--substitution-made-p nil)
         (result (niwa-skills-preparation--protect-escaped-placeholders
                  (if (and (not command-only) skill (eq (niwa-skill-source skill) 'project))
                      (niwa-skills-preparation--remember-shell-templates text arguments)
                    text)
                  argument-names)))
    ;; 1. Named arguments.
    (cl-loop for name in argument-names
             for i from 0
             for value = (or (nth i parsed-args) "")
             do (setq result
                      (niwa-skills-preparation--substitute-named result name value)))
    ;; 2. $ARGUMENTS[N].
    (setq result
          (niwa-skills-preparation--substitute-regexp
           result
           "\\$ARGUMENTS\\[\\([0-9]+\\)\\]"
           (lambda ()
             (or (nth (string-to-number (match-string 1))
                      parsed-args)
                 ""))
           t))
    ;; 3. $N shorthand.
    (setq result (niwa-skills-preparation--substitute-shorthand result parsed-args))
    ;; 4. $ARGUMENTS (full).
    (setq result
          (niwa-skills-preparation--substitute-regexp
           result "\\$ARGUMENTS" (lambda () full) t))
    ;; Decide append-fallback BEFORE the niwa-specific ${...} subs
    ;; so they don't influence the "no placeholder substituted" check.
    (let ((args-substituted niwa-skills-preparation--substitution-made-p))
      ;; 5. Claude-compatible and niwa-native literal variables.
      (dolist (var `(("${CLAUDE_SESSION_ID}" . ,session-id)
                     ("${CLAUDE_SKILL_DIR}" . ,skill-dir)
                     ("${CLAUDE_EFFORT}" . ,effort)
                     ("${NIWA_SESSION_ID}" . ,session-id)
                     ("${NIWA_SKILL_DIR}" . ,skill-dir)
                     ("${NIWA_EFFORT}" . ,effort)))
        (setq result
              (niwa-skills-preparation--substitute-regexp
               result (regexp-quote (car var))
               (lambda () (cdr var)) t)))
      ;; 6. Append-fallback: only when args were supplied AND non-empty
      ;; AND nothing was substituted.
      (when (and (not command-only) (not args-substituted)
                 (stringp raw-args)
                 (not (string-empty-p raw-args)))
        (setq result
              (concat result "\n\nARGUMENTS: "
                      (niwa-skills-preparation--mark-non-author-text raw-args)))))
    result))


;;
;;; Body injections

(defun niwa-skills-preparation--classify-injection
    (result marker kind reason callback)
  "Report RESULT for MARKER to CALLBACK as an injection outcome.
KIND names the injection in messages and REASON is the failure reason to
report.  The pipeline's canonical status decides the outcome; the display
text only refines it, because a denial is worth naming separately.  Taking
the visible half also keeps the serialized side-channel block out of the
prompt, which only a tool result has stripped for it."
  (pcase-let* ((`(,visible . ,render-data)
                (niwa-tool-render-data-extract result))
               (status (plist-get render-data :status)))
    (cond
     ((and (stringp visible)
           (string-prefix-p "Error: Permission denied" visible))
      (funcall callback
               `(:status error :reason permission-denied
                         :message ,(format "%s expansion %s denied: %s"
                                           kind marker visible))))
     ((or (eq status 'error)
          (niwa-skills-preparation--injection-outcome-error-p visible))
      (funcall callback
               `(:status error :reason ,reason
                         :message ,(format "%s expansion %s failed: %s"
                                           kind marker visible))))
     (t
      (funcall callback
               `(:status ok :output ,(string-trim-right (or visible ""))))))))

(defun niwa-skills-preparation--injection-outcome-error-p (result)
  "Return non-nil when pipeline RESULT means body injection failed."
  (and (stringp result)
       (or (string-prefix-p "Error:" result)
           (string-prefix-p "Command failed with exit code" result)
           (string-prefix-p "Failed to start process:" result))))

(defun niwa-skills-preparation--shell-resource-error (skill session)
  "Return why SKILL shell injection cannot run in remote SESSION, or nil."
  (when-let* ((target (and session
                           (niwa-session-execution-target session))))
    (when (niwa-execution-target-remote-p target)
      (let ((source (and skill (niwa-skill-source skill)))
            (dir (and skill (niwa-skill-source-dir skill))))
        (cond
         ((not (memq source '(project plugin)))
          (format "Shell body injections from local %s skill %s cannot run in a remote session; the session stays on one execution target"
                  (or source 'unknown)
                  (or (and skill (niwa-skill-name skill)) "resource")))
         ((not (file-remote-p dir))
          (format "Shell body injections from local %s skill %s cannot run in a remote session; the session stays on one execution target"
                  source (niwa-skill-name skill)))
         (t
          (condition-case err
              (progn
                (niwa-execution-target-native-path target dir)
                nil)
            (niwa-execution-target-error
             (error-message-string err)))))))))

(defun niwa-skills-preparation--run-shell-command-async
    (command marker callback &optional hooks)
  "Run COMMAND through the bash tool pipeline, then call CALLBACK.

CALLBACK receives either \\=(:status ok :output STRING) or
\\=(:status error :reason SYMBOL :message STRING).  MARKER is the
original shell-injection marker used in diagnostics.  HOOKS are the
skill's hooks for this call only."
  (let ((tool (niwa-tool-ensure "bash")))
    (when tool
      (setq tool (copy-niwa-tool tool))
      (setf (niwa-tool-args tool)
            (append (niwa-tool-args tool)
                    '((trust-literal-p boolean :optional
                                       "Internal trusted skill input.")
                      (output-only-p boolean :optional
                                     "Keep execution metadata out of substituted output.")
                      (wait-for-completion-p boolean :optional
                                             "Wait for terminal settlement instead of yielding.")))))
    (cond
     ((null tool)
      (funcall callback
               `(:status error :reason shell-failure
                         :message "bash tool is not registered.")))
     (t
      (condition-case err
          (progn
            (unless (fboundp 'niwa-tools--current-context)
              (require 'niwa-tools))
            (niwa-pipeline-run-tool
             tool
             (lambda (result)
               (niwa-skills-preparation--classify-injection
                result marker "Shell" 'shell-failure callback))
             (list :command command
                   :description "Prepare skill shell injection"
                   :output-only-p t :wait-for-completion-p t
                   :trust-literal-p
                   (niwa-skills-syntax--author-ranges-p
                    command 0 (length command)))
             (list :skill-hook-rules hooks)))
        (error
         (funcall callback
                  `(:status error :reason shell-failure
                            :message ,(format "Shell expansion %s errored: %s"
                                              marker
                                              (error-message-string err))))))))))

(defun niwa-skills-preparation--run-elisp-expression-async
    (expression marker callback &optional hooks)
  "Run EXPRESSION through the eval tool pipeline, then call CALLBACK.

CALLBACK receives either \\=(:status ok :output STRING) or
\\=(:status error :reason SYMBOL :message STRING).  MARKER is the
original elisp-injection marker used in diagnostics.  HOOKS are the
skill's hooks for this call only."
  (let ((tool (niwa-tool-ensure "eval")))
    (when tool
      (setq tool (copy-niwa-tool tool))
      (setf (niwa-tool-args tool)
            (append
             (niwa-tool-args tool)
             '((trust-literal-p boolean :optional
                                "Internal trusted skill input.")
               (result-format string :optional
                              "Internal skill result format.")))))
    (cond
     ((null tool)
      (funcall callback
               `(:status error :reason elisp-failure
                         :message "eval tool is not registered.")))
     (t
      (condition-case err
          (progn
            (unless (fboundp 'niwa-tools--current-context)
              (require 'niwa-tools))
            (niwa-pipeline-run-tool
             tool
             (lambda (result)
               (niwa-skills-preparation--classify-injection
                result marker "Elisp" 'elisp-failure callback))
             (list :expression expression
                   :trust-literal-p
                   (niwa-skills-syntax--author-ranges-p
                    expression 0 (length expression))
                   :result-format "injection")
             (list :skill-hook-rules hooks)))
        (error
         (funcall callback
                  `(:status error :reason elisp-failure
                            :message ,(format "Elisp expansion %s errored: %s"
                                              marker
                                              (error-message-string err))))))))))

(defun niwa-skills-preparation--injections (text)
  "Return body-injection matches in TEXT, in source order.

Each match is a plist with `:start', `:end', `:kind', and `:marker'."
  (let ((matches nil)
        (markdown-code-ranges (niwa-skills-syntax-markdown-code-ranges text)))
    (cl-labels
        ((scan-inline
          (opener kind payload-key)
          (let ((pos 0)
                (opener-re (regexp-quote opener))
                (len (length text)))
            (while (string-match opener-re text pos)
              (let* ((start (match-beginning 0))
                     (body-start (match-end 0))
                     (search body-start)
                     (done nil))
                (when (and (niwa-skills-syntax--author-ranges-p
                            text start body-start)
                           (not (niwa-skills-syntax--ranges-overlap-p
                                 markdown-code-ranges start body-start)))
                  (while (and (not done)
                              (string-match "`" text search))
                    (let ((close-start (match-beginning 0))
                          (close-end (match-end 0)))
                      (cond
                       ((string-match-p
                         "\n" (substring text body-start close-start))
                        (setq done t))
                       ((and (niwa-skills-syntax--author-ranges-p
                              text close-start close-end)
                             (not (niwa-skills-syntax--ranges-overlap-p
                                   markdown-code-ranges close-start close-end)))
                        (let ((payload (substring text body-start
                                                  close-start)))
                          (push (list :kind kind
                                      :start start
                                      :end close-end
                                      payload-key payload
                                      :marker (format "%s%s`" opener payload))
                                matches))
                        (setq done t))
                       (t
                        (setq search close-end))))))
                (setq pos (min len (max (1+ start) body-start)))))))
         (scan-fenced
          (opener-regexp kind payload-key marker)
          (let ((pos 0)
                (opener-re (concat "\\(^\\|\n\\)" opener-regexp)))
            (while (string-match opener-re text pos)
              (let* ((start (match-beginning 0))
                     (prefix-start (match-beginning 1))
                     (prefix-end (match-end 1))
                     (prefix (match-string 1 text))
                     (marker-start (+ start (length prefix)))
                     (body-start (match-end 0))
                     (search body-start)
                     (done nil))
                (when (and (niwa-skills-syntax--author-ranges-p
                            text prefix-start prefix-end marker-start body-start)
                           (not (niwa-skills-syntax--ranges-overlap-p
                                 markdown-code-ranges marker-start body-start)))
                  (while (and (not done)
                              (string-match "\n```\\(\n\\|\\'\\)"
                                            text search))
                    (let ((close-start (match-beginning 0))
                          (close-end (match-beginning 1))
                          (suffix-start (match-beginning 1))
                          (suffix-end (match-end 1)))
                      (if (and (niwa-skills-syntax--author-ranges-p
                                text close-start close-end suffix-start suffix-end)
                               (not (niwa-skills-syntax--ranges-overlap-p
                                     markdown-code-ranges close-start close-end)))
                          (let ((payload (substring text body-start
                                                    close-start)))
                            (push (list :kind kind
                                        :start start
                                        :end (match-end 0)
                                        payload-key payload
                                        :marker marker
                                        :prefix prefix
                                        :suffix (match-string 1 text))
                                  matches)
                            (setq done t))
                        (setq search (match-end 0))))))
                (setq pos (max (1+ start) body-start)))))))
      (scan-fenced (regexp-quote "```!\n")
                   'shell :command "(fenced shell block)")
      (scan-fenced "```!el[ \t]*\n"
                   'elisp :expression "(fenced elisp block)")
      (scan-inline "!`" 'shell :command)
      (scan-inline "!el`" 'elisp :expression)
      (sort matches (lambda (a b) (< (plist-get a :start) (plist-get b :start)))))))

(defun niwa-skills-preparation--injection-match (text)
  "Return the first body-injection match in TEXT."
  (car (niwa-skills-preparation--injections text)))

(defun niwa-skills-preparation--injection-opener (match)
  "Return the position of MATCH's authored opener, excluding any newline."
  (+ (plist-get match :start) (length (plist-get match :prefix))))

(defun niwa-skills-preparation--remember-shell-templates (text arguments)
  "Keep authored shell payloads and ARGUMENTS on their openers in TEXT."
  (let ((text (copy-sequence text)))
    (dolist (match (niwa-skills-preparation--injections text) text)
      (when-let* ((command (plist-get match :command))
                  (opener (niwa-skills-preparation--injection-opener match)))
        (put-text-property opener (1+ opener) 'niwa-skills-shell-template
                           (cons command arguments) text)))))

(defun niwa-skills-preparation--script-template (command skill-dir)
  "Expose only the static SKILL-DIR placeholders in authored COMMAND."
  (if skill-dir
      (let ((niwa-skills-preparation--substitution-made-p nil))
        (niwa-skills-preparation--substitute-regexp
         command (regexp-opt niwa-skills-preparation--skill-dir-variables)
         (lambda () (file-local-name (directory-file-name skill-dir))) t))
    command))

(defun niwa-skills-preparation--bind-shell-template (command template skill session key)
  "Bind SKILL's authored TEMPLATE, then substitute its arguments for SESSION.
COMMAND is the ordinary substituted form; preserve its permission provenance.
KEY is the trust record for the skill manifest.  Return a command or refusal."
  (let* ((authored (niwa-skills-preparation--script-template
                    (if template (car template) command)
                    (file-name-directory (niwa-skill-source-file skill))))
         (prepared (niwa-hooks-prepare-command
                    (list :source 'project-file :trust-key key :command authored)
                    (list :workspace-root (niwa-workspace-root (niwa-skill-workspace skill)))
                    (niwa-conversation-working-directory session)
                    (lambda (path)
                      (propertize path niwa-skills-preparation--literal-placeholder-property t)))))
    (if (consp prepared) prepared
      (when template
        (setq prepared (niwa-skills-preparation-substitute prepared (cdr template) session skill t)))
      (if (niwa-skills-syntax--author-ranges-p command 0 (length command))
          prepared
        (niwa-skills-preparation--mark-non-author-text prepared)))))

(defun niwa-skills-preparation--skip-injections (text match)
  "Remove executable markers from TEXT, starting with MATCH."
  (while match
    (setq text (concat (substring text 0 (plist-get match :start))
                       (plist-get match :prefix) "[injection skipped]"
                       (plist-get match :suffix) (substring text (plist-get match :end)))
          match (niwa-skills-preparation--injection-match text)))
  (concat (substring-no-properties text)
          "\n[Project skill injections require M-x niwa-hooks-trust-project.]"))

(defun niwa-skills-preparation-expand-body
    (text callback &optional skill session live-p hooks)
  "Replace skill body injection markers in TEXT, then call CALLBACK.

CALLBACK receives either \\=(:status ok :body STRING) or
\\=(:status error :reason SYMBOL :message STRING).

Supported markers:
- !`COMMAND`          inline: run COMMAND, substitute stdout
- ```!\\nSCRIPT\\n``` fenced block: run SCRIPT as a shell script
- !el`EXPRESSION`     inline: evaluate EXPRESSION, substitute result
- ```!el\\nEXPR\\n``` fenced block: evaluate EXPR, substitute result

Each command/expression goes through its normal tool pipeline with
`:trust-literal-p t', so permission checking, execution, and
oversized-result persistence stay aligned with normal tool
execution.  SKILL and SESSION identify the invoking skill and target.
LIVE-P, when non-nil, must still return non-nil before each command
starts; preparation lent to a turn stops once that turn has ended.
HOOKS, the skill's hooks, apply to
these commands only."
  (if-let* ((match (niwa-skills-preparation--injection-match text)))
      (let ((start (plist-get match :start))
            (end (plist-get match :end))
            (kind (plist-get match :kind))
            (marker (plist-get match :marker))
            (prefix (or (plist-get match :prefix) ""))
            (suffix (or (plist-get match :suffix) ""))
            (command (plist-get match :command))
            (origin-buffer (current-buffer)))
        (if-let* ((early-outcome
                   (cond
                    ((and live-p (not (funcall live-p)))
                     '(:status error :reason aborted
                               :message "The turn ended during skill preparation."))
                    ((and skill (eq (niwa-skill-source skill) 'project)
                          (not (niwa-skill-project-trusted-p skill)))
                     `(:status ok :body ,(niwa-skills-preparation--skip-injections text match)))
                    ((eq kind 'shell)
                     (if-let* ((message (niwa-skills-preparation--shell-resource-error skill session)))
                         `(:status error :reason resource-target :message ,message)
                       (when-let* (((and skill (niwa-skill-workspace skill)))
                                   (key (niwa-skill-project-trusted-p skill))
                                   ((consp key)))
                         (let* ((template (get-text-property
                                           (niwa-skills-preparation--injection-opener match)
                                           'niwa-skills-shell-template text))
                                (prepared (niwa-skills-preparation--bind-shell-template
                                           command template skill session key)))
                           (if (consp prepared)
                               `(:status error :reason untrusted-script
                                         :message ,(format "Skill script %s %s; run M-x niwa-hooks-trust-project"
                                                           (car prepared) (cdr prepared)))
                             (setq command prepared)
                             nil))))))))
            (funcall callback early-outcome)
          (funcall
           (pcase kind
             ('shell #'niwa-skills-preparation--run-shell-command-async)
             ('elisp #'niwa-skills-preparation--run-elisp-expression-async))
           (or command (plist-get match :expression))
           marker
           (lambda (outcome)
             (if (not (buffer-live-p origin-buffer))
                 (funcall callback
                          `(:status error :reason aborted
                                    :message "Skill buffer was killed during body injection expansion."))
               (with-current-buffer origin-buffer
                 (pcase (plist-get outcome :status)
                   ('ok
                    (niwa-skills-preparation-expand-body
                     (concat (substring text 0 start)
                             prefix
                             (niwa-skills-preparation--mark-non-author-text
                              (plist-get outcome :output))
                             suffix
                             (substring text end))
                     callback skill session live-p hooks))
                   (_
                    (funcall callback outcome))))))
           hooks)))
    (funcall callback `(:status ok :body ,(substring-no-properties text)))))


(provide 'niwa-skills-preparation)
;;; niwa-skills-preparation.el ends here
