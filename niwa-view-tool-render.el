;;; niwa-view-tool-render.el --- Tool renderer interpreter for views -*- lexical-binding: t -*-

;;; Commentary:

;; Interprets the rendering plists that tool renderers return from the
;; `render-data' that `niwa-tool-render-data' encodes: parsing tool
;; segments, invoking renderers with a generic fallback, inserting tool
;; rows and nested child calls, and caching renderings per view.
;; `niwa-view-render' requires this module and assembles turns around the
;; rows it inserts; the interpreter calls back into that turn assembly for
;; pending rows and agent-block decoration, so it declares those functions
;; rather than requiring their module.

;;; Code:

(require 'niwa-tool-render-data)
(require 'niwa-view-fontify)

;; `ext:org'
(declare-function org-mode "ext:org" ())

;; `ext:org-src'
(declare-function org-unescape-code-in-string "ext:org-src" (s))

;; `niwa-execution-transcript'
(declare-function niwa-execution-transcript-pending-render-data
                  "niwa-execution-transcript"
                  (data-buffer tool-use-id))

;; `niwa-gptel-retry'
(declare-function niwa-gptel-retry-available-p "niwa-gptel-retry" (buffer &optional failure-id))
(declare-function niwa-gptel-retry-failed-turn "niwa-gptel-retry" (buffer failure-id))
(autoload 'niwa-gptel-retry-available-p "niwa-gptel-retry")
(autoload 'niwa-gptel-retry-failed-turn "niwa-gptel-retry")

;; `niwa-session-output'
(autoload 'niwa-session-output-project "niwa-session-output")

;; `niwa-session-artifacts'
(autoload 'niwa-session-artifacts-find-in-transcript "niwa-session-artifacts")

;; `niwa-tool-registry'
(declare-function niwa-tool-display-string "niwa-tool-registry"
                  (tool-name args &optional scope))
(declare-function niwa-tool-for-call "niwa-tool-registry" (name))
(declare-function niwa-tool-get "niwa-tool-registry"
                  (name &optional category))
(declare-function niwa-tool-name "niwa-tool-registry" (cl-x) t)
(declare-function niwa-tool-renderer "niwa-tool-registry" (cl-x)
                  t)
(defvar niwa-tool-render-summary-only)

;; `niwa-utilities'
(autoload 'niwa-diagnostic-format "niwa-utilities")
(autoload 'niwa-diagnostic-user-error "niwa-utilities")
(autoload 'niwa--duration-label "niwa-utilities")

;; `niwa-view-agent'
(defvar niwa-view--agent-label-map)

;; `niwa-view-audit'
(autoload 'niwa-view--hook-audit-records-from-text "niwa-view-audit")
(autoload 'niwa-view--insert-hook-audit-block "niwa-view-audit")
(autoload 'niwa-view--merge-hook-audits "niwa-view-audit")
(autoload 'niwa-view-audit-insert-history-link "niwa-view-audit")
(autoload 'niwa-view-audit-show-control-result "niwa-view-audit")

;; `niwa-view-disclosure'
(declare-function niwa-view-disclosure--toggle-mailbox
                  "niwa-view-disclosure" ())
(declare-function niwa-view-disclosure-apply-rendering-state
                  "niwa-view-disclosure" (rendering source))
(declare-function niwa-view-disclosure-capture-state
                  "niwa-view-disclosure" (from to))
(declare-function niwa-view-disclosure-record-state-for-key
                  "niwa-view-disclosure" (key collapsed))
(declare-function niwa-view-disclosure-section-bounds
                  "niwa-view-disclosure" (&optional property))
(declare-function niwa-view-disclosure-source-range
                  "niwa-view-disclosure" (data-buffer start end))
(declare-function niwa-view-disclosure-source-start "niwa-view-disclosure" (source))
(declare-function niwa-view-disclosure-state-for-key
                  "niwa-view-disclosure" (key))
(declare-function niwa-view-disclosure-state-key
                  "niwa-view-disclosure"
                  (source vtype &optional previous-key))

;; `niwa-view-mailbox'
(declare-function niwa-view-mailbox-decorate "niwa-view-mailbox" (start end))

;; `niwa-view-markdown'
(autoload 'niwa-view--decorate-markdown-in-range
  "niwa-view-markdown")

;; `niwa-view-prepare'
(declare-function niwa-view-prepare-get "niwa-view-prepare" (source start end key))
(defvar niwa-view-prepare-enabled)

;; `niwa-view-redraw'
(declare-function niwa-view-render--gap "niwa-view-redraw" (first last))
(declare-function niwa-view-render--page-end "niwa-view-redraw" (start end))
(defvar niwa-view-render--page-readers)
(autoload 'niwa-view-render--gap "niwa-view-redraw")
(autoload 'niwa-view-render--page-end "niwa-view-redraw")

;; `niwa-view-render'
(declare-function niwa-view-render-decoration "niwa-view-render" (text &optional inset))
(declare-function niwa-view-render-decoration-style "niwa-view-render" ())
(declare-function niwa-view--complete-wrapped-tool-text-p
                  "niwa-view-render" (raw))
(declare-function niwa-view--direct-tool-readable-text-p
                  "niwa-view-render" (raw))
(declare-function niwa-view--fit-group-header
                  "niwa-view-render" (header rendering))
(declare-function niwa-view--insert-pending-tool-row
                  "niwa-view-render" (entry))
(declare-function niwa-view--insert-summary-region
                  "niwa-view-render" (summary props))
(declare-function niwa-view--operation-line
                  "niwa-view-render" (marker marker-face label &optional detail metadata label-face))
(declare-function niwa-view--read-args-media-p "niwa-view-render" (args))
(declare-function niwa-view--request-summary-render-data-from-text
                  "niwa-view-render" (text))
(declare-function niwa-view--running-header
                  "niwa-view-render" (line count &optional virtual))
(declare-function niwa-view--source-position "niwa-view-render" (pos))
(declare-function niwa-view--strip-trailing-tool-marker
                  "niwa-view-render" (text))
(declare-function niwa-view--tool-block-bounds
                  "niwa-view-render" (seg-start seg-end))
(declare-function niwa-view--tool-call-line
                  "niwa-view-render" (marker marker-face name &optional primary-arg metadata name-face))
(declare-function niwa-view--tool-readable-start "niwa-view-render" (raw))
(declare-function niwa-view--tool-result-error-p
                  "niwa-view-render" (result-text))
(declare-function niwa-view--tool-segment-text
                  "niwa-view-render" (seg-start seg-end &optional raw))
(declare-function niwa-view--tool-wrapped-text-p "niwa-view-render" (raw))
(declare-function niwa-view-render-add-display-properties
                  "niwa-view-render" (start end &optional default-vtype))
(declare-function niwa-view-render-mutate
                  "niwa-view-render" (key function &optional replacement cleanup))
(declare-function niwa-view-render-set-fold
                  "niwa-view-render" (source vtype collapsed splice))
(defvar niwa-view--tool-rendering-cache)
(defvar niwa-view-mailbox-collapse-line-threshold)

;; `niwa-view-sealed-pages'
(autoload 'niwa-view-render-source-offset "niwa-view-sealed-pages")

;; `niwa-view-segments'
(declare-function niwa-view-segments-display-buffer
                  "niwa-view-segments" ())
(autoload 'niwa-view-segments-display-buffer "niwa-view-segments")

;; `niwa-view-stream'
(defvar niwa-view--execution-events)

;; `niwa-view-viewport'
(declare-function niwa-view--call-with-render-boundaries-advancing
                  "niwa-view-viewport" (thunk &optional types))
(declare-function niwa-view-call-preserving-user-view-state
                  "niwa-view-viewport" (thunk &optional region follow-output))
(declare-function niwa-view-response-cut "niwa-view-viewport" (map offset text))
(declare-function niwa-view-response-translate "niwa-view-viewport" (map offset &optional to-source))
(declare-function niwa-view-transcript-tail "niwa-view-viewport" ())

;;
;;; Renderer plist interpreter

;; Tools can register a pure `renderer' function that consumes the `render-data'
;; side-channel attached to their result and returns a rendering plist of the
;; form:
;;
;;   (:header STRING            ; one-line collapsed summary
;;    :body STRING              ; full expanded body text
;;    :preview-body STRING      ; body shown when the row renders expanded
;;                              ; by default; explicit expansion shows :body
;;    :body-mode SYMBOL         ; major-mode symbol for fontification (or nil)
;;    :status SYMBOL            ; optional visual status, e.g. success/error
;;    :expandable-p BOOL        ; nil means render as a compact event line
;;    :hidden-p BOOL            ; non-nil means insert nothing
;;    :coalesce-key STRING      ; adjacent equal keys keep only the last row
;;    :child-calls LIST         ; nested calls rendered as their own rows
;;    :initially-collapsed-p BOOL)
;;
;; `:child-calls' belongs to compound tools that run other tools
;; (Eval and historical ToolCall rows).  Each entry is a plist (:id ID :tool NAME :args PLIST :result STRING :status SYM
;; :render-data DATA) and is rendered by that tool's own registered renderer,
;; so a nested grep row gets grep's header and `grep-mode' body.  Rows are
;; inserted only while the owning block is expanded, and each row is its own
;; collapsible section.
;;
;; The interpreter below parses the tool segment in the data buffer, invokes the
;; renderer (with a condition-case fallback to the generic renderer on error),
;; and inserts the rendered output. Expand and collapse re-invoke the renderer
;; on every transition so no state is cached in text properties.

(defvar niwa-view-render--parse-checkpoint nil
  "Optional callback between source-preparation stages.
Preparation owners may validate their source and yield here.  Ordinary callers
leave this nil.  Registered renderers are never invoked at these checkpoints.")

(defmacro niwa-view-render--parse-step (&rest body)
  "Evaluate BODY, then offer a source-preparation checkpoint."
  (declare (indent 0) (debug t))
  `(prog1 (progn ,@body)
     (when niwa-view-render--parse-checkpoint
       (funcall niwa-view-render--parse-checkpoint))))

(defun niwa-view--tool-call-parse (data-buf seg-start seg-end &optional raw)
  "Parse the tool segment in DATA-BUF between SEG-START and SEG-END.
Return a plist (:name NAME :args ARGS :result STRING :render-data DATA)
or nil when the segment is not a well-formed tool block.

When RAW is non-nil, use it as the already-expanded segment text.

Skips any leading `#+begin_tool …' / `#+end_reasoning' / blank-line
scaffolding before reading the call sexp -- gptel writes the open
tool marker on its own line with no `gptel' property, so a segment
whose start drifted onto the marker (boundary expansion, patched
render-data block) would otherwise fail to parse and force the
renderer to fall back to the bare `Tool' one-liner."
  (with-current-buffer data-buf
    (let* ((raw (or raw
                    (niwa-view--tool-segment-text seg-start seg-end)))
           (wrapped-p (niwa-view--tool-wrapped-text-p raw))
           (read-start (niwa-view--tool-readable-start raw))
           (tool-id
            (let ((pos seg-start)
                  found prop)
              (while (and (< pos seg-end) (not found))
                (setq prop (get-text-property pos 'gptel))
                (when (and (consp prop) (eq (car prop) 'tool))
                  (setq found (cdr prop)))
                (setq pos (or (next-single-property-change
                               pos 'gptel nil seg-end)
                              seg-end)))
              found)))
      (condition-case nil
          ;; gptel Org-escapes the call and result together, including
          ;; heading-like lines inside literal patch arguments.
          (let* ((raw (if (and (derived-mode-p 'org-mode)
                               (fboundp 'org-unescape-code-in-string))
                          (niwa-view-render--parse-step
                            (org-unescape-code-in-string raw))
                        raw))
                 (parsed (read-from-string raw read-start))
                 (sexp (car parsed))
                 (name (plist-get sexp :name))
                 (args (plist-get sexp :args)))
            (when (stringp name)
              (let* ((full-result (niwa-view-render--parse-step
                                   (niwa--trim-tool-result (substring raw (cdr parsed)))))
                     (hook-audits
                      (pcase-let* ((bounds
                                    (niwa-view--tool-block-bounds
                                     seg-start seg-end))
                                   (audit-start
                                    (min seg-start
                                         (or (car-safe bounds) seg-start)))
                                   (audit-end
                                    (max seg-end
                                         (or (cdr-safe bounds) seg-end))))
                        (save-excursion
                          (goto-char audit-start)
                          (when (search-forward niwa--hook-audit-open audit-end t)
                            (niwa-view--hook-audit-records-from-text
                             (buffer-substring audit-start audit-end)
                             nil data-buf audit-start)))))
                     (full-result
                      (niwa--strip-hook-audit-blocks full-result))
                     (extract (niwa-view-render--parse-step
                               (niwa-tool-render-data-extract
                               full-result
                               niwa--session
                               tool-id
                               (and (stringp tool-id)
                                    (not (string-empty-p tool-id))
                                    (member name '("read" "Read"))
                                    (niwa-view--read-args-media-p args)))))
                     (visible-result (car extract)))
                (list :name name
                      :tool-use-id tool-id
                      :args args
                      :result (if wrapped-p
                                  (niwa-view--strip-trailing-tool-marker
                                   visible-result)
                                visible-result)
                      :render-data
                      (if (and niwa--session (cdr extract) tool-id
                               (or (plist-get (cdr extract) :output-path)
                                   (plist-get (cdr extract) :calls)))
                          (niwa-session-output-project
                           niwa--session
                           (when-let* ((save (niwa-session-save-path niwa--session))
                                       (file buffer-file-name))
                             (file-relative-name file save))
                           tool-id (cdr extract))
                        (cdr extract))
                      :hook-audits hook-audits))))
        (error nil)))))

(defun niwa-view--rendering-plist-p (p)
  "Return non-nil when P is a structurally valid rendering plist.
Requires:
  `:header'               -- a string (required).
  `:body' (if present)    -- must be a string.
  `:preview-body' (if present) -- must be a string.
  `:body-mode' (if present) -- must be a symbol.
  `:status' (if present) -- must be a symbol.
  `:expandable-p' (if present) -- must be a boolean.
  `:hidden-p' (if present) -- must be a boolean.
  `:coalesce-key' (if present) -- must be a string.
  `:child-calls' (if present) -- must be a list of plists.
Malformed plists are rejected here so the interpreter never tries to
insert a non-string or `funcall' a non-symbol."
  (and (listp p)
       (stringp (plist-get p :header))
       (let ((body (plist-get p :body))
             (preview (plist-get p :preview-body))
             (mode (plist-get p :body-mode))
             (status (plist-get p :status))
             (expandable (plist-get p :expandable-p))
             (hidden (plist-get p :hidden-p))
             (children (plist-get p :child-calls))
             (coalesce-key (plist-get p :coalesce-key)))
         (and (or (null body) (stringp body))
              (or (null preview) (stringp preview))
              (or (null children)
                  (and (listp children)
                       (seq-every-p (lambda (child)
                                      (and (listp child)
                                           (keywordp (car-safe child))))
                                    children)))
              (or (null mode) (symbolp mode))
              (or (not (plist-member p :status)) (symbolp status))
              (or (not (plist-member p :expandable-p))
                  (memq expandable '(nil t)))
              (or (not (plist-member p :hidden-p))
                  (memq hidden '(nil t)))
              (or (not (plist-member p :coalesce-key))
                  (stringp coalesce-key))))))

(defun niwa-view--presentation-render-data (render-data)
  "Return RENDER-DATA with a successful observation's visual status.
The handler's error status is still sent to the model, including nested
ToolCall error values.  A collected process failure belongs to bash, not
to the input or poll that successfully observed it."
  (if (and (memq (plist-get render-data :execution-control) '(input poll))
           (eq (plist-get render-data :control-succeeded-p) t))
      (plist-put (copy-sequence render-data) :status 'success)
    render-data))

(defun niwa-view--permission-approval-reason (render-data)
  "Return the bounded reviewer explanation in canonical RENDER-DATA.
This is display-only provenance for this invocation, not permission authority.
Child approvals belong to child render data, never the enclosing call."
  (let ((records (plist-get render-data :permission-approvals)) reasons)
    (when (proper-list-p records)
      (dolist (record records)
        (when (and (proper-list-p record)
                   (eq (plist-get record :source) 'reviewer)
                   (eq (plist-get record :outcome) 'allow-once)
                   (stringp (plist-get record :reason)))
          (push (substring-no-properties (plist-get record :reason)) reasons))))
    (when reasons
      (truncate-string-to-width
       (string-join (delete-dups (nreverse reasons)) "\n") 1024 nil nil "…"))))

(defun niwa-view--permission-approval-hint (reason)
  "Return a subdued approval hint with REASON as its tooltip, or nil."
  (when reason
    (propertize "Auto-approved · once"
                'font-lock-face 'niwa-view-tool-metadata
                'help-echo reason)))

(defun niwa-view--tool-render-status (result &optional render-data)
  "Return the renderer dispatch status for RESULT and RENDER-DATA."
  (setq render-data (niwa-view--presentation-render-data render-data))
  (or (pcase (plist-get render-data :status)
        ('success 'success)
        ((or 'error 'failed 'denied 'blocked) 'error))
      (and (niwa-view--tool-result-error-p result) 'error)
      'success))

(defun niwa-view--renderer-for-status (renderer status)
  "Return renderer function from RENDERER for STATUS, or nil.

RENDERER may be a function or an alist mapping status symbols to
functions.  Alist lookup tries STATUS first, then `default'."
  (cond
   ((functionp renderer) renderer)
   ((listp renderer)
    (let ((fn (or (alist-get status renderer nil nil #'eq)
                  (alist-get 'default renderer nil nil #'eq))))
      (and (functionp fn) fn)))))

(defun niwa-view--renderer-malformed-p (renderer status)
  "Return non-nil if RENDERER is present but unusable for STATUS."
  (cond
   ((null renderer) nil)
   ((functionp renderer) nil)
   ((listp renderer)
    (let ((entry (or (assoc status renderer)
                     (assoc 'default renderer))))
      (and entry (not (functionp (cdr entry))))))
   (t t)))

(defcustom niwa-view-legacy-toolcall-collapse-line-threshold 10
  "ToolCall returned values longer than this many lines fold to a row.
The folded `Returned' row follows the nested call rows, defaults to
collapsed, and expands to the complete returned value.  Zero keeps
every returned value inline in the block body."
  :type 'integer
  :group 'niwa)

(defun niwa-view--legacy-toolcall-render (result render-data)
  "Render archived ToolCall RESULT and RENDER-DATA without executing it.

The body carries only what the script returned.  Every nested call
becomes a `:child-calls' row that the view renders through that tool's
own renderer, so a nested grep gets grep's header and `grep-mode' body
instead of one flat dump fontified in a single mode.  A completed
script's returned value longer than
`niwa-view-legacy-toolcall-collapse-line-threshold' lines moves out of
the body into a trailing collapsed `Returned' row that reuses the same
nested-row machinery."
  (when (eq (plist-get render-data :kind) 'ptc)
    (let* ((calls (plist-get render-data :calls))
           (live-p (plist-get render-data :live-p))
           (active-tool (plist-get render-data :active-tool))
           (known-total (plist-get render-data :known-total))
           (permission-waits (plist-get render-data :permission-waits))
           (outcome (plist-get render-data :outcome))
           (elapsed (plist-get render-data :elapsed-seconds))
           (error-count
            (cl-count-if (lambda (call)
                           (let ((status (plist-get call :status))
                                 (facts (plist-get call :render-data)))
                             (or (eq status 'denied)
                                 (and (eq status 'error)
                                      (not (and (equal (plist-get call :tool)
                                                       "execution-io")
                                                (memq (plist-get facts :execution-control)
                                                      '(input poll))
                                                (plist-get facts :control-succeeded-p)))))))
                         calls))
           (returned-value
            (and (not (bound-and-true-p niwa-tool-render-summary-only))
                 (not live-p)
                 (if (stringp result) result (format "%S" result))))
           (fold-returned-p
            (and returned-value
                 (eq outcome 'completed)
                 (> niwa-view-legacy-toolcall-collapse-line-threshold 0)
                 (> (length (split-string returned-value "\n"))
                    niwa-view-legacy-toolcall-collapse-line-threshold))))
      (list :header (if live-p
                        (format "ToolCall: %d%s completed%s%s%s"
                                (or (plist-get render-data :completed-count)
                                    (length calls))
                                (if known-total (format "/%d" known-total) "")
                                (if active-tool
                                    (format ", %s active" active-tool)
                                  "")
                                (if (> error-count 0)
                                    (format ", %d failed" error-count)
                                  "")
                                (if permission-waits
                                    (format ", awaiting permission for %s"
                                            (string-join permission-waits ", "))
                                  ""))
                      (format "ToolCall: %d call%s%s%s (%s)"
                              (length calls)
                              (if (= (length calls) 1) "" "s")
                              (if (numberp elapsed)
                                  (format " \u00b7 %s"
                                          (niwa--duration-label elapsed))
                                "")
                              (if (> error-count 0)
                                  (format " \u00b7 %d failed" error-count)
                                "")
                              outcome))
            :body (and returned-value
                       (not fold-returned-p)
                       (concat (if (eq outcome 'completed) "Returned:\n" "")
                               returned-value))
            :child-calls (and (not (bound-and-true-p niwa-tool-render-summary-only))
                              (not live-p)
                              (append calls
                                      (when fold-returned-p
                                        (list
                                         (list :id "returned"
                                               :order (length calls)
                                               :tool "Returned"
                                               :status 'success
                                               :result returned-value)))))
            :status (cond
                     (live-p 'running)
                     ((not (eq outcome 'completed)) 'error)
                     ((or (> error-count 0)
                          (cl-some (lambda (call)
                                     (eq (plist-get call :status) 'warning))
                                   calls))
                      'warning)
                     (t 'success))
            :initially-collapsed-p t))))


(defun niwa-view--invoke-renderer (tool render-data args result &optional name)
  "Invoke TOOL's renderer with NAME, ARGS, RESULT, and RENDER-DATA.
Return the rendering plist, or nil when no renderer is registered, the
renderer returns nil (opt-out), the renderer signals an error, or the
returned plist fails `niwa-view--rendering-plist-p'.  Errors and
malformed returns are surfaced once per tool via `niwa--warn-once';
callers treat a nil return as \"use the generic tool renderer\".

The renderer receives RENDER-DATA as-is (possibly nil): data-driven
renderers like the apply-patch summary can check for their kind
and opt out; output-driven renderers (grep, bash, read, ...) work
straight off ARGS and RESULT without needing render-data.
NAME is needed when no registered tool exists for a historical row."
  (setq name (or name (and tool (niwa-tool-name tool))))
  ;; Historical evidence uses current renderers, never dispatch aliases.
  (when (member name '("Eval" "Skill"))
    (setq tool (niwa-tool-for-call (downcase name))))
  (if-let* ((child (niwa-tool-render-data-direct-call name render-data args)))
      (let* ((result (niwa-tool-render-data-direct-result name child result))
             (name (plist-get child :tool))
             (underlying (niwa-tool-for-call name))
             (data (plist-get child :render-data)))
        (or (niwa-view--invoke-renderer underlying data
                                           (plist-get child :args) result name)
            (niwa-view--generic-tool-rendering
             name (plist-get child :args) result nil data)))
    (if (and (equal name "ToolCall") (eq (plist-get render-data :kind) 'ptc))
        (niwa-view--legacy-toolcall-render result render-data)
      (let* ((render-data (niwa-view--presentation-render-data render-data))
             (explicit-status
              (and (memq (plist-get render-data :status) '(success error))
                 (plist-get render-data :status)))
             (renderer (and tool (niwa-tool-renderer tool)))
             (status (niwa-view--tool-render-status result render-data))
             (fn (and renderer
                      (niwa-view--renderer-for-status renderer status))))
        (when renderer
        (let ((tool-label (or name "tool")))
            (cond
             ((not fn)
              (when (niwa-view--renderer-malformed-p renderer status)
                (niwa--warn-once
                 (niwa-diagnostic-scope niwa--data-buffer)
                 (list 'view-render-renderer-uncallable tool-label)
                 "Renderer for %s is not callable for status %s"
                 tool-label status))
              nil)
             (t
              (condition-case err
                (let ((plist (funcall fn tool-label args result render-data)))
                    (cond
                     ((null plist) nil)
                     ((niwa-view--rendering-plist-p plist)
                      (when-let* ((reason (niwa-view--permission-approval-reason
                                          render-data)))
                        (setq plist (plist-put (copy-sequence plist)
                                               :permission-approval-reason reason)))
                      (if (or (eq status 'error)
                              (and explicit-status
                                   (not (memq (plist-get plist :status)
                                              '(warning running cancelled)))))
                        (plist-put (copy-sequence plist)
                                     :status status)
                        plist))
                     (t
                      (niwa--warn-once
                       (niwa-diagnostic-scope niwa--data-buffer)
                       (list 'view-render-renderer-malformed tool-label)
                       "Renderer for %s returned malformed plist: %S"
                       tool-label plist)
                      nil)))
                (error
                 (niwa--warn-once
                (niwa-diagnostic-scope niwa--data-buffer)
                (list 'view-render-renderer-failed tool-label)
                "%s (Renderer for %s failed)"
                (error-message-string err) tool-label)
                 nil))))))))))

(defun niwa-view--tool-result-line-count (result)
  "Count lines in RESULT including interior blank lines."
  (if (not (stringp result))
      0
    (let ((pos 0)
          (lines 0)
          (len (length result)))
      (while (< pos len)
        (let ((next (or (string-search "\n" result pos) len)))
          (cl-incf lines)
          (setq pos (1+ next))))
      lines)))

(defun niwa-view--generic-tool-rendering
    (name args result &optional collapsed-only render-data)
  "Return a generic rendering plist for parsed tool NAME, ARGS, and RESULT.
This is used for tools without a custom renderer, including third-party
and MCP-style tools that are not registered in niwa's tool registry.
When COLLAPSED-ONLY is non-nil, omit the body from the returned plist.
RENDER-DATA may carry the pipeline's structured `:status'."
  (let* ((tool-name (or name "Tool"))
         (primary (and (listp args)
                       (condition-case nil
                           (niwa-tool-display-string
                            tool-name args (niwa-diagnostic-scope niwa--data-buffer))
                         (error nil))))
         (status (if (memq (plist-get render-data :status) '(cancelled running))
                     (plist-get render-data :status)
                   (niwa-view--tool-render-status result render-data)))
         (metadata (cond ((memq status '(cancelled running error)) (symbol-name status))
                         (t (pcase (niwa-view--tool-result-line-count result)
                              (0 "no output") (1 "1 line") (n (format "%d lines" n))))))
         (header (concat tool-name
                         (when (and primary
                                    (not (string-empty-p primary)))
                           (concat ": " (replace-regexp-in-string "[[:cntrl:]]+" " " primary)))
                         (format " (%s)" metadata))))
    (list :header header
          :body (and (not collapsed-only) (stringp result) result)
          ;; Saved location rows outlive their callable registrations.
          :body-mode (and (member name '("Imenu" "XrefDefinitions" "XrefReferences"))
                          'grep-mode)
          :status status
          :permission-approval-reason
          (niwa-view--permission-approval-reason render-data)
          :initially-collapsed-p t)))

(defun niwa-view-data-buffer-major-mode ()
  "Return the major mode of the data buffer the view is attached to.

Use this from a tool renderer that wants to fontify its body in the
same flavor as the chat transcript.  Niwa data buffers are
`org-mode' for gptel state and tool-result storage, while assistant
responses are stored as raw Markdown and converted only by the view's
response renderer.

Returns nil (verbatim) when no data buffer is attached, so
`niwa-view--fontify-as' inserts the text without activating a mode."
  (when-let* ((data-buffer (niwa-view-segments-display-buffer))
              ((buffer-live-p data-buffer)))
    (buffer-local-value 'major-mode data-buffer)))

(defun niwa-view--session-render-state-fingerprint (session)
  "Return state from SESSION that can affect cached tool renderings.

Agent registry state is deliberately absent: it changes on every agent
tick and would defeat the cache exactly when it matters.  An agent handle's
status is looked up when its rendering is inserted instead, by
`niwa-view--rendering-agent-status'.  New live-state dependencies must do
the same, ride a text patch or clear `niwa-view--tool-rendering-cache' at
the mutation point."
  (when session
    (list           :plan-pending
          (and (niwa-session-pending-plan-approval session) t))))

(defun niwa-view-agent-start-status (agent-id status)
  "Return the current status of AGENT-ID, whose start row holds STATUS.
A sealed row, or one started from Lisp, keeps the status it was written with.
The session's transcript entry has the current one, also after a reopen.
Return nil for an agent said to run that the session no longer retains."
  (if-let* ((agent-id)
            (session (or (bound-and-true-p niwa--session)
                         (and (buffer-live-p niwa--data-buffer)
                              (buffer-local-value 'niwa--session niwa--data-buffer)))))
      (let* ((entry (assoc agent-id (niwa-session-agent-transcripts session)))
             (status (if entry (plist-get (cdr entry) :status) status)))
        (unless (and (eq status 'running)
                     (not (cl-find agent-id (niwa-session-agent-registry session)
                                   :key (lambda (pair) (niwa-agent-record-id (cdr pair))) :test #'equal)))
          status))
    status))

(defun niwa-view--rendering-agent-status (rendering)
  "Return the current status of agent RENDERING, which may be cached."
  (niwa-view-agent-start-status (plist-get rendering :agent-id)
                                (plist-get rendering :agent-status)))

(defun niwa-view--stamp-agent-handle (start end rendering)
  "Stamp START..END with handle properties from RENDERING."
  (when-let* ((agent-path (plist-get rendering :agent-path)))
    (add-text-properties
     start end
     `(niwa-view-agent-path ,agent-path
       niwa-view-agent-handle-p t
       niwa-view-agent-status ,(niwa-view--rendering-agent-status rendering)))))

(defun niwa-view--rendering-header-face (rendering)
  "Return the face for RENDERING's visible header line."
  (cond
   ((eq (plist-get rendering :vtype) 'request-failure)
    'niwa-view-handle-error)
   ((and (eq (or (plist-get rendering :vtype) 'tool-summary)
             'agent-handle)
         (eq (niwa-view--rendering-agent-status rendering) 'running))
    'niwa-view-agent-running)
   (t 'niwa-view-tool-summary)))

(defun niwa-view--buttonize-agent-header-label (line agent-path)
  "Return LINE with its visible AGENT-PATH made clickable.
AGENT-PATH is stored on the label so it opens the retained transcript."
  (when (and agent-path
             (string-match (regexp-quote agent-path) line))
    (add-text-properties
     (match-beginning 0) (match-end 0)
     `(font-lock-face link
       keymap ,niwa-view--agent-label-map
       mouse-face highlight
       follow-link t
       help-echo "Open agent transcript"
       niwa-view-agent-path ,agent-path)
     line))
  line)

(defun niwa-view--split-rendering-tool-header (header)
  "Split renderer HEADER into (NAME ARG METADATA).
Return nil when HEADER is not a `Tool: argument' style line."
  (when (string-match "\\`\\([^:\n]+\\):[ \t]*\\(.+\\)\\'" header)
    (let ((name (match-string 1 header))
          (arg (match-string 2 header))
          metadata)
      (when (string-match
             "\\`\\(.*\\)[ \t]+\\(([^()\n]+)\\)\\'"
             arg)
        (setq metadata (match-string 2 arg))
        (setq arg (match-string 1 arg)))
      (list name arg metadata))))

(defun niwa-view--rendering-status (rendering &optional render-data)
  "Return RENDERING's visual status, with errors preceding warnings.
RENDER-DATA supplies child status before attachment.
Execution outcome remains independent of lifecycle and disclosure state."
  (let ((status (plist-get rendering :status))
        (render-data (niwa-view--presentation-render-data render-data)))
    (cond
     ((or (memq status '(error failed denied blocked))
          (memq (plist-get render-data :status) '(error failed denied blocked)))
      'error)
     ((memq status '(running cancelled)) status)
     ((memq (plist-get render-data :status) '(warning running cancelled))
      (plist-get render-data :status))
     (t status))))

(defun niwa-view--rendering-header-line (rendering)
  "Return the propertized collapsed header line for RENDERING."
  (let* ((vtype (or (plist-get rendering :vtype) 'tool-summary))
         (group-p (eq vtype 'tool-group))
         (header (if group-p
                     (niwa-view--fit-group-header
                      (or (plist-get rendering :header) "Tool") rendering)
                   (or (plist-get rendering :header) "Tool")))
         (status (niwa-view--rendering-agent-status rendering))
         (tool-status (niwa-view--rendering-status rendering))
         (agent-p (eq vtype 'agent-handle))
         (prompt-p (eq vtype 'prompt-summary))
         (marker (cond
                  ((eq vtype 'request-failure) "✗")
                  ((eq vtype 'tool-preparing) "…")
                  (prompt-p "◆")
                  ((eq tool-status 'error) "×")
                  ((eq tool-status 'cancelled) "●")
                  ((and (not agent-p) (eq tool-status 'running)) "●")
                  ((and agent-p (eq status 'running)) "●")
                  ((and agent-p (memq status '(blocked waiting))) "!")
                  ((and agent-p (memq status '(error failed))) "×")
                  ((and agent-p (eq status 'aborted)) "✗")
                  ((and agent-p (memq status '(incomplete nil))) "…")
                  ((and agent-p (eq status 'completed)) "✓")
                  (agent-p "›")
                  ((eq tool-status 'warning) "!")
                  (t "✓")))
         (marker-face (cond
                       ((eq tool-status 'cancelled)
                        'niwa-view-tool-metadata)
                       ((equal marker "×") 'error)
                       ((member marker '("!" "✗"))
                        'niwa-view-tool-warning)
                       ((string= marker "●")
                        'niwa-view-agent-running)
                       ((member marker '("…" "›"))
                        'niwa-view-tool-metadata)
                       (prompt-p
                        'niwa-view-response-marker)
                       (t 'niwa-view-tool-marker)))
         (tool-split
          (and (not agent-p)
               (not group-p)
               (niwa-view--split-rendering-tool-header header))))
    (if (memq vtype '(system-reminder-summary thinking-summary compaction-summary))
        header
      (let ((line
             (cond
              (group-p
               (niwa-view--group-header-text marker marker-face header))
              (tool-split
               (niwa-view--tool-call-line
                marker marker-face
                (nth 0 tool-split)
                (nth 1 tool-split)
                (nth 2 tool-split)))
              (t
               (niwa-view--operation-line
                marker marker-face header nil nil
                (niwa-view--rendering-header-face rendering))))))
        (when-let* ((agent-path (plist-get rendering :agent-path)))
          (setq line (niwa-view--buttonize-agent-header-label
                      line agent-path)))
        (when-let* ((id (plist-get rendering :failure-id))
                    (data (plist-get rendering :failure-buffer))
                    ((niwa-gptel-retry-available-p data id)))
          (setq line
                (concat line "  "
                        (propertize
                         "[Retry]" 'font-lock-face 'link 'mouse-face 'highlight
                         'help-echo (if (plist-get rendering :external-history)
                                        "Retry from before the failed prompt (older sessions reuse native history); file effects are not undone"
                                      "Replay the prepared request without repeating completed tools")
                         'niwa-view-zone-activate
                         (lambda ()
                           (niwa-with-diagnostic-errors (niwa-diagnostic-scope data)
                             (niwa-gptel-retry-failed-turn data id)))))))
        (when-let* ((id (plist-get rendering :execution-control-id)))
          (setq line
                (concat line "  "
                        (propertize
                         "[Show result]"
                         'font-lock-face 'link
                         'mouse-face 'highlight
                         'help-echo "RET: open the controlled execution"
                         'niwa-view-zone-activate
                         (lambda ()
                           (niwa-view-audit-show-control-result id))))))
        (when-let* ((hint (niwa-view--permission-approval-hint
                          (plist-get rendering :permission-approval-reason))))
          (setq line (concat line "  " hint)))
        (let* ((count (plist-get rendering :pending-count))
               (pending-failed (plist-get rendering :pending-failed)))
          (when (or count pending-failed)
            (setq line (niwa-view--running-header
                        line count (plist-get rendering :pending-virtual))))
          ;; The disclosure marker follows the running count, so stopping a
          ;; turn removes the count without moving the marker's text.
          (if group-p
              (concat line " "
                      (propertize
                       (if (plist-get rendering :disclosure-open) "▾" "▸")
                       'font-lock-face 'niwa-view-tool-metadata))
            line))))))

(defun niwa-view--group-header-text (marker marker-face summary)
  "Return an activity group's header from MARKER, MARKER-FACE and SUMMARY.
SUMMARY comes from `niwa-activity-group-partition': its call count
takes the tool-name face, like the `Name:' of a tool row, and its failure
counts take the error face."
  (let ((text (propertize summary 'font-lock-face 'niwa-view-tool-summary))
        (pos 0))
    (while (< pos (length text))
      (let ((part (get-text-property pos 'niwa-activity-group-part text))
            (next (next-single-property-change
                   pos 'niwa-activity-group-part text (length text))))
        (when part
          (put-text-property pos next 'font-lock-face
                             (pcase part
                               ('count '(niwa-view-tool-name bold))
                               ('failure 'error)
                               (_ 'niwa-view-tool-metadata))
                             text))
        (setq pos next)))
    (concat (propertize (concat "  " marker " ") 'font-lock-face marker-face)
            text)))

(defun niwa-view--rendering-header-block (rendering)
  "Return RENDERING's header with any execution completions attached."
  (let ((header (niwa-view--rendering-header-line rendering)))
    ;; A collapsed group still projects the completions folded into it.
    (if-let* ((records (plist-get rendering :execution-completions)))
        (propertize header 'niwa-view-execution-completions records)
      header)))

(defvar niwa-view--rendering-indent ""
  "Line prefix applied to the rendering currently being inserted.
Bound to a non-empty string while a nested call row is inserted so its
header and body sit one level in from the block that ran it.")

(defun niwa-view--rendering-indent-blank ()
  "Return the current rendering indent as plain spaces.
A batch glyph belongs on the first line of a row only, so wrapped text
and body lines are inset by the same width without repeating it."
  (make-string (string-width niwa-view--rendering-indent) ?\s))

(defun niwa-view--apply-rendering-indent (start end)
  "Indent START..END by `niwa-view--rendering-indent' when it is set."
  (unless (string-empty-p niwa-view--rendering-indent)
    (add-text-properties
     start end
     `(line-prefix ,niwa-view--rendering-indent
       wrap-prefix ,(niwa-view--rendering-indent-blank)
       rear-nonsticky (line-prefix wrap-prefix)))))

(defun niwa-view--render-collapsed-header (rendering source)
  "Insert the collapsed header for RENDERING with SOURCE coordinates.
RENDERING is a rendering plist.  SOURCE is (DATA-START . DATA-END)."
  (let* ((vtype (or (plist-get rendering :vtype) 'tool-summary))
         (ins-start (point)))
    (niwa-view--insert-summary-region
     (niwa-view--rendering-header-block rendering)
     `(niwa-view-type ,vtype
       niwa-view-collapsed t
       niwa-view-source ,source
       niwa-view-source-key ,(niwa-view-disclosure-state-key
                                 source vtype)
       niwa-view-tool-use-id ,(plist-get rendering :tool-use-id)
       niwa-view-rendered t))
    (when (eq vtype 'agent-handle)
      (niwa-view--stamp-agent-handle ins-start (point) rendering))
    ;; A group header is generated from counts and tool names, so it has no
    ;; Markdown, links or paths to decorate.
    (unless (eq vtype 'tool-group)
      (niwa-view--decorate-markdown-in-range ins-start (point)))
    (niwa-view--apply-rendering-indent ins-start (point))))

(defun niwa-view--pp-expression (text)
  "Return one-line Lisp TEXT pretty-printed, or TEXT unchanged.
Multi-line text keeps its authored layout and comments; so does text that
is not exactly one readable form.  Re-printing would turn a character
literal into its code, so text that may contain one stays unchanged too."
  (or (ignore-errors
        (unless (or (string-search "\n" text)
                    (string-match-p "\\(?:^\\|\\W\\)\\?" text))
          (pcase-let ((`(,form . ,end) (read-from-string text)))
            (when (string-blank-p (substring text end))
              (let ((print-escape-newlines t))
                (string-trim-right (pp-to-string form)))))))
      text))

(defun niwa-view--tool-input-text (args)
  "Return tool call ARGS in full, one `name: value' entry per argument."
  (cl-loop for (key value) on args by #'cddr
           for text = (cond ((not (stringp value)) (prin1-to-string value))
                            ;; Only eval takes an expression argument.
                            ((eq key :expression) (niwa-view--pp-expression value))
                            (t value))
           concat (format "%s:%s\n" (string-remove-prefix ":" (format "%s" key))
                          (if (string-search "\n" text)
                              (concat "\n" (string-trim-right text "\n+"))
                            (concat " " text)))))

(defun niwa-view--tool-input-key (tool-use-id)
  "Return the input fold key for TOOL-USE-ID, or nil without a usable ID.
The ID is stable across turn settlement and earlier edits."
  (when (and (stringp tool-use-id) (not (string-empty-p tool-use-id)))
    (list 'tool-input tool-use-id)))

(defun niwa-view--insert-tool-input-block (args key props)
  "Insert the collapsible full input of a tool call with ARGS.
KEY identifies the block and its remembered fold.  PROPS are the owning
row's properties, kept whole so the block stays part of the row for its
fold, anchors and restamping."
  (let ((start (point))
        (expanded (when-let* ((entry (niwa-view-disclosure-state-for-key key)))
                    (not (cdr entry))))
        body)
    (insert "◇ input\n")
    (setq body (point))
    (when expanded (insert (niwa-view--tool-input-text args)))
    (set-text-properties start (point) props)
    (remove-list-of-text-properties start (point) '(invisible display face))
    (add-text-properties start (point)
                         `(niwa-view-tool-input ,args
                           niwa-view-tool-input-key ,key
                           niwa-view-tool-input-open ,expanded))
    (put-text-property start body 'font-lock-face 'niwa-view-tool-metadata)
    (put-text-property body (point) 'font-lock-face 'niwa-view-tool-argument)))

(defun niwa-view-render-toggle-tool-input (key)
  "Toggle the full tool input block KEY as the projection writer."
  (niwa-view-render-mutate
   (list 'tool-input (niwa-view-segments-display-buffer) key)
   (lambda ()
     (when-let* ((start (let ((pos (point-min)) found)
                          (while (and (not found)
                                      (setq pos (text-property-not-all
                                                 pos (point-max) 'niwa-view-tool-input nil)))
                            (if (equal key (get-text-property pos 'niwa-view-tool-input-key))
                                (setq found pos)
                              (setq pos (next-single-property-change
                                         pos 'niwa-view-tool-input nil (point-max)))))
                          found)))
       (save-excursion
         (goto-char start)
         (niwa-view-render-set-fold
          nil 'tool-input nil
          (lambda ()
            (let* ((inhibit-read-only t)
                   (end (next-single-property-change start 'niwa-view-tool-input nil (point-max)))
                   (props (text-properties-at start))
                   (args (get-text-property start 'niwa-view-tool-input)))
              (niwa-view-disclosure-record-state-for-key
               key (get-text-property start 'niwa-view-tool-input-open))
              (delete-region start end)
              (goto-char start)
              (niwa-view--insert-tool-input-block args key props)))))))))

(defvar niwa-view-render-page-bytes (* 256 1024)
  "Trial source budget for a history page, not a limit on evidence.
An indivisible activity group or a pinned selection can exceed it.")

(defvar-local niwa-view-render--bodies nil
  "Resident oversized disclosures by (source start . child discriminator).")

(defun niwa-view-render--body-version ()
  "Return the projection version to which body addresses belong."
  (let ((data (niwa-view-segments-display-buffer)))
    (list data (and (buffer-live-p data) (buffer-chars-modified-tick data))
          niwa-view-render-page-bytes (niwa-view-render-decoration-style))))

(defun niwa-view-render--body (address)
  "Look up ADDRESS, a (START CHUNK CHILD) in the current projection."
  (when niwa-view-render--bodies
    (let* ((key (cons (car address) (nth 2 address)))
           (entry (gethash key niwa-view-render--bodies)))
      (when entry
        (if (equal (plist-get entry :version) (niwa-view-render--body-version)) entry
          (remhash key niwa-view-render--bodies)
          nil)))))

(defun niwa-view-render-body-text (address)
  "Return the shared, read-only body string for ADDRESS, or nil."
  (plist-get (niwa-view-render--body address) :text))

(defun niwa-view-render-body-bounds (address)
  "Return zero-based half-open character bounds of ADDRESS or nil."
  (when-let* ((cuts (plist-get (niwa-view-render--body address) :cuts))
              (chunk (cadr address))
              ((<= 0 chunk (- (length cuts) 2))))
    (cons (aref cuts chunk) (aref cuts (1+ chunk)))))

(defun niwa-view-render-body-chunk (address offset)
  "Find the chunk at character OFFSET in ADDRESS's body, including EOF."
  (when-let* ((cuts (plist-get (niwa-view-render--body address) :cuts))
              ((<= 0 offset (aref cuts (1- (length cuts))))))
    (let ((lo 0) (hi (1- (length cuts))))
      (while (> (- hi lo) 1)
        (let ((mid (/ (+ lo hi) 2)))
          (if (<= (aref cuts mid) offset) (setq lo mid) (setq hi mid))))
      lo)))

(defun niwa-view-render-body-evict (&optional source-start child)
  "Drop CHILD of SOURCE-START, the entire source, or all resident bodies."
  (when niwa-view-render--bodies
    (cond ((null source-start) (setq niwa-view-render--bodies nil))
          (child (remhash (cons source-start child) niwa-view-render--bodies))
          (t (maphash (lambda (key _entry)
                        (when (eql source-start (car key))
                          (remhash key niwa-view-render--bodies)))
                      niwa-view-render--bodies)))))

(defun niwa-view-render-sweep-bodies ()
  "Keep only indexed disclosures visible in the current projection."
  (when niwa-view-render--bodies
    (let ((version (niwa-view-render--body-version))
          (visible (make-hash-table :test #'equal))
          (pos (point-min)))
      (while (< pos (point-max))
        (when-let* ((address (get-text-property pos 'niwa-view-body-address)))
          (puthash (cons (car address) (nth 2 address)) t visible))
        (setq pos (next-single-property-change pos 'niwa-view-body-address nil (point-max))))
      (maphash (lambda (key entry)
                 (unless (and (gethash key visible) (equal (plist-get entry :version) version))
                   (remhash key niwa-view-render--bodies)))
               niwa-view-render--bodies)
      (when (zerop (hash-table-count niwa-view-render--bodies))
        (niwa-view-render-body-evict)))))

(defun niwa-view-render-body-size ()
  "Return resident disclosure count, body bytes and indexed chunks."
  (let ((count 0) (bytes 0) (chunks 0))
    (when niwa-view-render--bodies
      (maphash (lambda (_key entry)
                 (cl-incf count)
                 (cl-incf bytes (string-bytes (plist-get entry :text)))
                 (cl-incf chunks (1- (length (plist-get entry :cuts)))))
               niwa-view-render--bodies))
    (list :count count :bytes bytes :chunks chunks)))

(defun niwa-view-render--body-cuts (body)
  "Index BODY once, retaining character offsets rather than page copies."
  (with-temp-buffer
    (insert body)
    (let ((pos (point-min)) (cuts (list 0)))
      (while (< pos (point-max))
        (setq pos (niwa-view-render--page-end pos (point-max)))
        (push (1- pos) cuts))
      (vconcat (nreverse cuts)))))

(defun niwa-view-render--index-body (body rendering)
  "Index BODY with its canonical RENDERING, merging empty display slices."
  (let* ((raw (niwa-view-render--body-cuts body))
         (fontified (niwa-view--fontify-as body (plist-get rendering :body-mode)))
         (result (unless (memq (plist-get rendering :vtype) '(thinking-summary tool-group))
                   (niwa-view-render-decoration fontified (concat (niwa-view--rendering-indent-blank) "    "))))
         (text (or (car result) fontified)) (map (cdr result))
         ;; A path button can span a cut even when display offsets are unchanged.
         (cuts (let ((visible (list 0)))
                 (cl-loop for i from 1 below (1- (length raw))
                          for offset = (niwa-view-response-cut map (aref raw i) text)
                          when (< (car visible) offset (length text)) do (push offset visible))
                 (vconcat (nreverse (cons (length text) visible))))))
    (list :text body :cuts cuts :version (niwa-view-render--body-version)
          :display (unless (equal-including-properties body text) text)
          :map map :rendering rendering)))

(defun niwa-view-render-body-page (body source &optional child rendering)
  "Return requested chunks of BODY for SOURCE and CHILD.
Share RENDERING with the resident index to avoid re-preparing its result."
  (if-let* (((> (string-bytes body) niwa-view-render-page-bytes))
            (start (+ (niwa-view-disclosure-source-start source)
                      (niwa-view-render-source-offset source))))
      (let* ((address (list start 0 child))
             (old (niwa-view-render--body address))
             (entry (if (eq body (plist-get old :text)) old
                      (niwa-view-render--index-body body rendering)))
             (cuts (plist-get entry :cuts))
             (display (or (plist-get entry :display) body))
             (map (plist-get entry :map))
             (count (1- (length cuts))) (wanted (list 0)) (next 0) parts)
        (unless niwa-view-render--bodies
          (setq niwa-view-render--bodies (make-hash-table :test #'equal)))
        (puthash (cons start child) entry niwa-view-render--bodies)
        ;; Only a temporary canonical turn asks for all chunks.
        (if (eq niwa-view-render--page-readers 'all)
            (setq wanted (number-sequence 0 count))
          (dolist (reader niwa-view-render--page-readers)
            (when (and (eql start (car reader)) (consp (cdr reader))
                       (equal child (nth 2 reader)) (natnump (cadr reader))
                       (< (cadr reader) count))
              (push (cadr reader) wanted)))
          (setq wanted (sort (cons count wanted) #'<)))
        (dolist (index wanted)
          (when (> index next)
            (push (niwa-view-render--gap (list start next child) (list start (1- index) child)) parts))
          (when (<= next index (1- count))
            (let ((text (substring display (aref cuts index) (aref cuts (1+ index)))))
              (add-text-properties 0 (length text)
                                   (list 'niwa-view-body-page index
                                         'niwa-view-response-map map
                                         'niwa-view-response-base (niwa-view-response-translate map (aref cuts index) t)
                                         'niwa-view-body-address (list start index child)) text)
              (push text parts))
            (setq next (1+ index))))
        (apply #'concat (nreverse parts)))
    body))

(defun niwa-view--render-expanded-body (rendering source &optional child)
  "Insert expanded RENDERING with SOURCE coordinates and CHILD identity."
  (let* ((body (or (plist-get rendering :body) ""))
         (body-mode (plist-get rendering :body-mode))
         (vtype (or (plist-get rendering :vtype) 'tool-summary))
         (page (niwa-view-render-body-page body source child rendering))
         (fontified (if (eq page body) (niwa-view--fontify-as body body-mode) page))
         (header-line (niwa-view--rendering-header-block
                       ;; Only an expanded group header points its marker down.
                       (if (eq vtype 'tool-group)
                           (plist-put (copy-sequence rendering) :disclosure-open t)
                         rendering)))
         (ins-start (point))
         body-start)
    (insert header-line "\n")
    (when (eq vtype 'agent-handle)
      (niwa-view--stamp-agent-handle ins-start (point) rendering))
    (setq body-start (copy-marker (point)))
    (insert fontified)
    (when (memq vtype '(tool-summary tool-child))
      (niwa-view-audit-insert-history-link rendering source))
    (unless (eq (char-before) ?\n)
      (insert "\n"))
    (add-text-properties ins-start (point)
                         `(niwa-view-type ,vtype
                           niwa-view-collapsed nil
                           niwa-view-source ,source
                           niwa-view-source-key ,(niwa-view-disclosure-state-key
                                                     source vtype)
                           niwa-view-tool-use-id
                           ,(plist-get rendering :tool-use-id)
                           niwa-view-force-expanded
                           ,(and (plist-get rendering :force-expanded-p) t)
                           niwa-view-rendered t))
    ;; Stamp the body inset before decoration so a rendered table
    ;; subtracts it from its usable width, then again afterwards so
    ;; decoration-inserted text (panel labels, padding) is indented too.
    (let ((inset (concat (niwa-view--rendering-indent-blank) "    ")))
      (add-text-properties body-start (point)
                           `(line-prefix ,inset
                             wrap-prefix ,inset
                             rear-nonsticky (line-prefix wrap-prefix)))
      ;; Thinking uses the same fontification-only body as an explicit
      ;; disclosure expansion, preserving the exact reasoning payload.
      ;; A group's own rows follow and decorate themselves.
      (unless (memq vtype '(thinking-summary tool-group))
        (niwa-view--decorate-markdown-in-range ins-start (if (eq page body) (point) body-start)))
      (add-text-properties body-start (point)
                           `(line-prefix ,inset
                             wrap-prefix ,inset
                             rear-nonsticky (line-prefix wrap-prefix))))
    (niwa-view--apply-rendering-indent ins-start body-start)
    ;; After decoration, so markdown cannot hide characters of the input, and
    ;; last, so reader anchors into the body keep their offsets.
    ;; Without a call ID, compound children share the parent's source but
    ;; carry distinct ordinal IDs; that key is lost if earlier text resizes.
    (when-let* ((args (plist-get rendering :input-args))
                (key (or (plist-get rendering :input-key)
                         (when-let* ((start (niwa-view-disclosure-source-start source)))
                           (list 'tool-input start (plist-get rendering :input-id))))))
      (niwa-view--insert-tool-input-block args key (text-properties-at (1- (point)))))
    (set-marker body-start nil)
    ;; Nested call rows follow the body so a compound tool's children are
    ;; visible exactly while the block that ran them is expanded.
    (niwa-view--insert-child-calls rendering source)))

(defun niwa-view--insert-rendered-tool (rendering source)
  "Insert a rendered tool block honouring RENDERING's initial state.
SOURCE is (DATA-START . DATA-END) identifying the data-buffer segment.
When `:initially-collapsed-p' is nil the body is inserted expanded;
otherwise only the header is shown.

When RENDERING carries `:expandable-p' nil, insert a compact event line
with no source coordinates so expand/collapse commands cannot reveal
the raw tool segment.  When `:hidden-p' is non-nil, insert nothing."
  (unless (plist-get rendering :hidden-p)
    (let ((hook-audits (plist-get rendering :hook-audits)))
      (setq rendering
            (niwa-view-disclosure-apply-rendering-state rendering source))
      (if (and (plist-member rendering :expandable-p)
               (not (plist-get rendering :expandable-p)))
          (let ((ins-start (point)))
            (niwa-view--insert-summary-region
             (niwa-view--rendering-header-block
              (plist-put (copy-sequence rendering) :vtype 'tool-event))
             '(niwa-view-type tool-event
               niwa-view-rendered t))
            (niwa-view-render-add-display-properties
             ins-start (point) 'tool-event)
            (niwa-view--decorate-markdown-in-range ins-start (point)))
        (if (plist-member rendering :initially-collapsed-p)
            (if (plist-get rendering :initially-collapsed-p)
                (niwa-view--render-collapsed-header rendering source)
              ;; `:preview-body' replaces `:body' for this initial
              ;; expansion only.  A later explicit expansion goes
              ;; through the disclosure path, which re-invokes the
              ;; renderer and inserts the complete `:body'.
              (niwa-view--render-expanded-body
               (if-let* ((preview (plist-get rendering :preview-body)))
                   (plist-put (copy-sequence rendering) :body preview)
                 rendering)
               source))
          ;; Default: collapsed.
          (niwa-view--render-collapsed-header rendering source)))
      (when hook-audits
        (let ((audit-start (point)))
          (dolist (audit hook-audits)
            (niwa-view--insert-hook-audit-block
             audit (or (plist-get audit :source) source)))
          (niwa-view-render-add-display-properties
           audit-start (point) 'hook-audit))))))

(defconst niwa-view--child-call-indent "  "
  "Extra line prefix that sets a nested call row in from its own block.")

(defvar niwa-view--child-call-depth 0
  "Nesting depth of the child call currently being rendered.")

(defun niwa-view--child-call-rendering (child)
  "Return the rendering plist for nested call CHILD, or nil.

CHILD is one `:child-calls' entry.  The nested tool's own registered
renderer produces the row, which is why a nested grep gets grep's header
and `grep-mode' body without the compound tool formatting anything
itself.  Mailbox and completion children carry their prepared rendering.
Tool rows start collapsed, including failures.

A nested compound call keeps its own `:child-calls', so expanding it
inside a block or an activity group shows the calls it ran rather than
the text it returned."
  (let* ((name (plist-get child :tool))
         (args (plist-get child :args))
         (data (niwa-view-segments-display-buffer))
         (direct (niwa-tool-render-data-direct-call
                  name (plist-get child :render-data) args))
         (child-id (or (and (member name '("bash" "monitor"))
                            (stringp (plist-get child :id))
                            (plist-get child :id))
                       (and (member (plist-get direct :tool) '("bash" "monitor"))
                            (stringp (plist-get direct :id))
                            (plist-get direct :id))))
         (terminal (and child-id
                        (niwa-view--execution-terminal-render-data
                         data child-id
                         (plist-get (or (plist-get direct :render-data)
                                        (plist-get child :render-data))
                                    :execution-id))))
         (event (and (not terminal) child-id
                     (bound-and-true-p niwa-view--execution-events)
                     (hash-table-p niwa-view--execution-events)
                     (gethash child-id niwa-view--execution-events)))
         (progress (and (eq (plist-get event :type) 'progress)
                        (append (copy-sequence (plist-get event :facts))
                                (list :permission-approvals
                                      (plist-get event :permission-approvals)
                                      :status 'success :live-execution-p t
                                      :output-preview-truncated-p
                                      (plist-get event :output-preview-truncated-p)))))
         (latest (or terminal progress))
         (result (cond
                  ((plist-member latest :execution-output)
                   (or (plist-get latest :execution-output) ""))
                  (progress (or (plist-get event :output-tail) ""))
                  ((plist-member (plist-get direct :render-data)
                                 :execution-output)
                   (or (plist-get (plist-get direct :render-data)
                                  :execution-output) ""))
                  ((and (member name '("bash" "monitor"))
                        (plist-member (plist-get child :render-data)
                                      :execution-output))
                   (or (plist-get (plist-get child :render-data)
                                  :execution-output) ""))
                  (t (plist-get child :result))))
         (child-status (plist-get child :status))
         (render-data
          (cond ((and latest direct)
                 (plist-put
                  (copy-sequence (plist-get child :render-data)) :calls
                  (list (plist-put
                         (plist-put (copy-sequence direct)
                                    :render-data latest)
                         :status (plist-get latest :status)))))
                (latest latest)
                ((and (not (memq (plist-get (plist-get child :render-data)
                                            :state)
                                 '(completed interrupted lost archived)))
                      (memq child-status '(success error failed denied blocked)))
                 (plist-put (copy-sequence (plist-get child :render-data)) :status
                            (if (eq child-status 'success) 'success 'error)))
                (t (plist-get child :render-data))))
         (tool (and (stringp name) (niwa-tool-get name)))
         (rendering
          (if (memq (plist-get child :kind) '(mailbox completion))
              (plist-get child :rendering)
            (or (niwa-view--invoke-renderer tool render-data args result name)
                (niwa-view--generic-tool-rendering
                 name args result nil render-data)))))
    (when rendering
      (setq rendering (copy-sequence rendering))
      (dolist (cell (list (cons :vtype 'tool-child)
                          (cons :expandable-p t)
                          (cons :coalesce-key nil)
                          (cons :hook-audits nil)
                          (cons :force-expanded-p nil)
                          (cons :initially-collapsed-p t)))
        (setq rendering (plist-put rendering (car cell) (cdr cell))))
      (when child-id
        (setq rendering (plist-put rendering :tool-use-id child-id))
        (setq rendering (plist-put rendering :execution-id
                                  (or (plist-get latest :execution-id)
                                      (plist-get render-data :execution-id)
                                      (plist-get (plist-get direct :render-data)
                                                 :execution-id)))))
      (when (and (not latest) (memq child-status '(warning running cancelled))
                 (not (eq (niwa-view--rendering-status rendering) 'error)))
        (setq rendering (plist-put rendering :status child-status)))
      (when (consp args)
        (setq rendering (plist-put (plist-put (plist-put rendering :input-args args)
                                              :input-key (plist-get child :input-key))
                                   :input-id (plist-get child :id))))
      (when-let* ((media (plist-get child :media)))
        (setq rendering
              (plist-put rendering :body
                         (concat (or (plist-get rendering :body) "")
                                 (format "\nMedia: %S" media)))))
      rendering)))

(defun niwa-view--child-call-state-key (child source)
  "Return the disclosure key for CHILD's row under SOURCE, or nil.
Grouped transcript rows keep their standalone identity.  Compound-tool
children use their id to discriminate one block's shared coordinates."
  (if-let* ((own-source (plist-get child :source)))
      (niwa-view-disclosure-state-key
       own-source (if (eq (plist-get child :kind) 'mailbox)
                      'tool-child
                    'tool-summary))
    (when-let* ((base (niwa-view-disclosure-state-key source 'tool-child))
                (id (plist-get child :id)))
      (append base (list id)))))

(defun niwa-view--child-call-prefixes (children)
  "Return one line prefix per entry in CHILDREN, or nil.

A `:batch' value marks the calls of one concurrent join.  When some call
ran in a batch every row gets a two-column glyph gutter so the join is
visible as a group and every marker still lines up; a block that ran
everything in sequence pays no gutter at all."
  (let ((batches (mapcar (lambda (child) (plist-get child :batch)) children))
        previous)
    (when (cl-some #'identity batches)
      (cl-loop
       for (batch next) on batches
       collect
       (concat
        niwa-view--child-call-indent
        (if (null batch)
            "  "
          (let ((first (not (equal batch previous)))
                (last (not (equal batch next))))
            (concat (cond ((and first last) "\u2500")
                          (first "\u250c")
                          (last "\u2514")
                          (t "\u251c"))
                    " "))))
       do (setq previous batch)))))

(defun niwa-view--insert-child-call-block
    (child source &optional collapsed indent)
  "Insert the nested call row for CHILD under SOURCE.

COLLAPSED is `derive' to use the remembered state, or a boolean to force
one.  INDENT overrides the row's line prefix, which is how a concurrent
batch keeps its glyph gutter across a toggle.  The row gets its own copy
of SOURCE's coordinates because section bounds compare source identity
with `eq', which is what separates one row from the next and from the
body of the block that ran them."
  (if (eq (plist-get child :kind) 'pending)
      ;; An in-flight call has no source or result: it is a running row
      ;; with no disclosure of its own.
      (let ((niwa-view--rendering-indent
             (concat niwa-view--rendering-indent
                     (or indent niwa-view--child-call-indent))))
        (niwa-view--insert-pending-tool-row (plist-get child :entry)))
    (niwa-view--insert-settled-child-call-block
     child source collapsed indent)))

(defun niwa-view--resident-child-rendering (child source discriminator)
  "Reuse a settled CHILD under SOURCE with the same DISCRIMINATOR.
Only an identical call object can skip the renderer.  Execution rows
also depend on transient progress and later terminal events."
  (let* ((address (list (niwa-view-disclosure-source-start source) 0 discriminator))
         (resident (plist-get (niwa-view-render--body address) :rendering)))
    (if (eq child (plist-get resident :body-call)) resident
      (when-let* ((row (niwa-view--child-call-rendering child)))
        (if (or (member (plist-get child :tool) '("bash" "monitor" "eval"))
                (eq (plist-get row :status) 'running)
                (<= (string-bytes (or (plist-get row :body) "")) niwa-view-render-page-bytes))
            row
          (plist-put row :body-call child))))))

(defun niwa-view--insert-settled-child-call-block
    (child source collapsed indent)
  "Insert CHILD's nested row under SOURCE; see the caller for COLLAPSED, INDENT."
  (let* ((source (or (plist-get child :source) source))
         (source (and (consp source) (cons (car source) (cdr source))))
         (key (niwa-view--child-call-state-key child source))
         (rendering (and source (niwa-view--resident-child-rendering child source (nthcdr 4 key))))
         (remembered (and (eq collapsed 'derive) (niwa-view-disclosure-state-for-key key)))
         (mailbox-default-p (and (plist-get rendering :mailbox-text)
                                 (eq collapsed 'derive) (not remembered)))
         (collapsed (cond (remembered (cdr remembered))
                          ((eq collapsed 'derive) (plist-get rendering :initially-collapsed-p))
                          (t collapsed)))
         (indent (or indent niwa-view--child-call-indent))
         (niwa-view--rendering-indent (concat niwa-view--rendering-indent indent))
         (niwa-view--child-call-depth (1+ niwa-view--child-call-depth))
         (start (point)))
    (when (and rendering (not (plist-get rendering :hidden-p)))
      (cond
       ((plist-get rendering :completion-record)
        (let ((record (plist-get rendering :completion-record)))
          (niwa-view--insert-hook-audit-block record source)
          (add-text-properties
           start (point)
           `(niwa-view-type tool-child
                               niwa-view-source ,source
                               niwa-view-collapsed ,collapsed))
          (niwa-view--apply-rendering-indent start (point))))
       ((plist-get rendering :mailbox-text)
          (let ((text (plist-get rendering :mailbox-text))
                (niwa-view-mailbox-collapse-line-threshold
                 (cond (mailbox-default-p
                        niwa-view-mailbox-collapse-line-threshold)
                       (collapsed 0)
                       (t most-positive-fixnum))))
            (insert text "\n")
            (niwa-view-mailbox-decorate start (point))
            ;; Notices default to collapsed independently of the line threshold.
            ;; An explicit or remembered expansion must override that default.
            (when (and (not mailbox-default-p) (not collapsed)
                       (get-text-property start 'niwa-view-collapsed))
              (save-excursion
                (goto-char start)
                (niwa-view-disclosure--toggle-mailbox)))
            (when mailbox-default-p
              (setq collapsed
                    (get-text-property
                     (or (text-property-any start (point)
                                            'niwa-view-type 'mailbox-delivery)
                         start)
                     'niwa-view-collapsed)))
            (add-text-properties
             start (point)
             `(niwa-view-type tool-child
                                 niwa-view-source ,source
                                 niwa-view-collapsed ,collapsed))))
       (collapsed
        (niwa-view--render-collapsed-header rendering source))
       (t
        (niwa-view--render-expanded-body rendering source (nthcdr 4 key))))
      ;; Descendants have their own source identity and disclosure state.
      ;; Stamp only this row's body, even when it contains a compound call.
      ;; Retain the full prefix so a row-local toggle keeps its parent inset.
      (add-text-properties
       start (next-single-property-change start 'niwa-view-source nil (point))
       `(niwa-view-tool-child ,child
         niwa-view-child-indent ,niwa-view--rendering-indent
         niwa-view-child-depth ,niwa-view--child-call-depth
         niwa-view-source-key ,key))
      (niwa-view-render-add-display-properties start (point) 'tool-child)
      (niwa-view-disclosure-record-state-for-key key collapsed))))

(defun niwa-view--insert-child-calls (rendering source)
  "Insert one row per nested call in RENDERING under SOURCE."
  (let* ((children (plist-get rendering :child-calls))
         (prefixes (niwa-view--child-call-prefixes children)))
    (dolist (child children)
      (niwa-view--insert-child-call-block
       child source 'derive (pop prefixes)))))

(defun niwa-view-render-child-calls-end (start limit source &optional parent-depth)
  "Return the end of the nested call rows that begin at START, before LIMIT.
Return START when no owned row begins there.  Only rows contained in SOURCE
belong to the section: an independent mailbox delivery can also have the
`tool-child' type.  With PARENT-DEPTH, stop before any row at that depth or
shallower, preserving siblings of a nested compound call."
  (let ((pos start))
    (while (and (< pos limit)
                (eq (get-text-property pos 'niwa-view-type) 'tool-child)
                (let ((child-source (get-text-property pos 'niwa-view-source)))
                  (and (consp child-source)
                       (<= (car source) (car child-source))
                       (<= (cdr child-source) (cdr source))))
                (or (null parent-depth)
                    (> (get-text-property pos 'niwa-view-child-depth)
                       parent-depth)))
      (setq pos (or (next-single-property-change
                     pos 'niwa-view-source nil limit)
                    limit)))
    pos))

(defun niwa-view-render-section-body-end (start limit)
  "Return the end of the section body in START..LIMIT.
Stops before any nested call rows so re-stamping a re-rendered section
does not overwrite the identity of the rows it owns."
  (let ((pos start))
    (while (and (< pos limit)
                (not (eq (get-text-property pos 'niwa-view-type)
                         'tool-child)))
      (setq pos (or (next-single-property-change
                     pos 'niwa-view-type nil limit)
                    limit)))
    pos))

(defun niwa-view-render-toggle-child-call ()
  "Toggle the nested call row at point."
  (let* ((bounds (niwa-view-disclosure-section-bounds))
         (start (car-safe bounds))
         (child (and start (get-text-property start 'niwa-view-tool-child)))
         (source (and start (get-text-property start 'niwa-view-source)))
         (collapsed (and start (get-text-property start 'niwa-view-collapsed)))
         (indent (and start (get-text-property start 'niwa-view-child-indent)))
         (depth (and start (get-text-property start 'niwa-view-child-depth)))
         (turn-id (and start (get-text-property start 'niwa-view-turn-id))))
    (unless (and bounds child)
      (niwa-diagnostic-user-error (niwa-diagnostic-scope (current-buffer)) "No collapsible section at point"))
    (let ((inhibit-read-only t))
      (save-excursion
        (goto-char start)
        (delete-region start (niwa-view-render-child-calls-end
                              (cdr bounds) (point-max) source depth))
        (let ((niwa-view--child-call-depth (1- depth))
              (niwa-view--rendering-indent ""))
          (niwa-view--insert-child-call-block
           child source (not collapsed) indent))
        (unless collapsed (niwa-view-render-sweep-bodies))
        (when turn-id
          (put-text-property start (point) 'niwa-view-turn-id turn-id))))))


(defvar-local niwa-view--source-revisions nil
  "Bounded map of source ranges to disposable rendering identities.")

(defvar-local niwa-view--source-revision-tick nil
  "Character modification tick accounted for by source revision tracking.")

(defvar-local niwa-view--source-change-start nil
  "Beginning of an observed source edit awaiting its after-change hook.")

(defun niwa-view--source-before-change (beg _end)
  "Record an upcoming source modification at BEG.
Discard identities if an earlier character modification escaped the hooks."
  (when niwa-view--source-revisions
    (unless (eql niwa-view--source-revision-tick (buffer-chars-modified-tick))
      (clrhash niwa-view--source-revisions))
    (setq niwa-view--source-revision-tick (buffer-chars-modified-tick)
          niwa-view--source-change-start beg)))

(defun niwa-view--source-after-change (beg _end _old-length)
  "Account for a source modification beginning at BEG.
Character changes invalidate ranges at or after BEG.  Property-only changes
leave character identities intact; rendering keys inspect provenance directly."
  (when niwa-view--source-revisions
    (unless (eql niwa-view--source-revision-tick (buffer-chars-modified-tick))
      (if (null niwa-view--source-change-start)
          (clrhash niwa-view--source-revisions)
        (let ((start (min beg niwa-view--source-change-start)))
          (maphash (lambda (range _identity)
                     (when (> (cdr range) start)
                       (remhash range niwa-view--source-revisions)))
                   niwa-view--source-revisions))))
    (setq niwa-view--source-revision-tick (buffer-chars-modified-tick)
          niwa-view--source-change-start nil)))

(defun niwa-view--source-revision (start end)
  "Return a character identity for the current buffer's range START..END.
Any unobserved character modification, including one made with hooks inhibited,
discards identities before reuse.  No source text is copied or retained.
Property provenance is checked separately by the rendering key."
  (unless (and niwa-view--source-revisions
               (eql niwa-view--source-revision-tick (buffer-chars-modified-tick))
               (memq #'niwa-view--source-before-change before-change-functions)
               (memq #'niwa-view--source-after-change after-change-functions))
    (setq niwa-view--source-revisions (make-hash-table :test #'equal)
          niwa-view--source-revision-tick (buffer-chars-modified-tick)
          niwa-view--source-change-start nil)
    (add-hook 'before-change-functions #'niwa-view--source-before-change nil t)
    (add-hook 'after-change-functions #'niwa-view--source-after-change nil t))
  (let ((range (cons start end)))
    (or (gethash range niwa-view--source-revisions)
        (puthash range (make-symbol "source-revision")
                 niwa-view--source-revisions))))

(defun niwa-view--tool-source-properties (start end)
  "Return relevant provenance intervals in the source range START..END.
Inspect buffer properties directly without copying the payload."
  (let ((pos start) intervals)
    (while (< pos end)
      (let ((next (min (next-single-property-change pos 'gptel nil end)
                       (next-single-property-change pos 'niwa-render-data nil end)
                       (next-single-property-change pos 'niwa-hook-audit nil end))))
        (push (list (- pos start) (- next start)
                    (copy-tree (get-text-property pos 'gptel))
                    (copy-tree (get-text-property pos 'niwa-render-data))
                    (copy-tree (get-text-property pos 'niwa-hook-audit)))
              intervals)
        (setq pos next)))
    (nreverse intervals)))

(defvar niwa-view--tool-cache-used nil
  "Tool keys visited by the current complete projection, or nil.
Staged projection jobs retain this table across their callbacks.")

(defun niwa-view--sweep-tool-rendering-cache (used)
  "Retain only the current projection's USED tool keys and source identities.
Call after a successful complete projection, never for an incremental tail."
  (when (hash-table-p niwa-view--tool-rendering-cache)
    (maphash (lambda (key _rendering)
               (unless (gethash key used)
                 (remhash key niwa-view--tool-rendering-cache)))
             niwa-view--tool-rendering-cache))
  (let ((sources (make-hash-table :test #'eq)))
    (maphash (lambda (key _)
               (let* ((data (car key))
                      (ranges (or (gethash data sources)
                                  (puthash data (make-hash-table :test #'equal) sources))))
                 (puthash (cons (nth 1 key) (nth 2 key)) t ranges))) used)
    (maphash (lambda (data ranges)
               (when (buffer-live-p data)
                 (with-current-buffer data
                   (when (hash-table-p niwa-view--source-revisions)
                     (maphash (lambda (range _identity)
                                (unless (gethash range ranges)
                                  (remhash range niwa-view--source-revisions)))
                              niwa-view--source-revisions))))) sources)))

(defun niwa-view--tool-cache-key
    (data-buf seg-start seg-end collapsed-only)
  "Return a source-tracked key for DATA-BUF SEG-START..SEG-END rendering.
COLLAPSED-ONLY distinguishes header and body renderings.  Unchanged source
characters and provenance reuse the key without copying or hashing payloads.
Archived rows also depend on the live transcript's terminal completions."
  (let ((live-data niwa--data-buffer))
    (with-current-buffer data-buf
      (let ((start (niwa-view--source-position seg-start))
            (end (niwa-view--source-position seg-end)))
        (let ((key (list data-buf start end
                         (niwa-view--source-revision start end)
                         (niwa-view--session-render-state-fingerprint niwa--session)
                         (and collapsed-only t)
                         (niwa-view--tool-source-properties start end)
                         (and (buffer-live-p live-data)
                              (not (eq live-data data-buf))
                              (list live-data
                                    (with-current-buffer live-data
                                      (buffer-modified-tick)))))))
          (when niwa-view--tool-cache-used
            (puthash key t niwa-view--tool-cache-used))
          key)))))

(defun niwa-view--collapsed-rendering-p (rendering)
  "Return non-nil when RENDERING initially renders as a collapsed header."
  (and rendering
       (not (and (plist-member rendering :expandable-p)
                 (not (plist-get rendering :expandable-p))))
       (or (not (plist-member rendering :initially-collapsed-p))
           (plist-get rendering :initially-collapsed-p))))

(defun niwa-view--omit-rendering-body-for-cache (rendering)
  "Return RENDERING with its body omitted for collapsed-header caching.
Nested call rows go with the body: a collapsed block shows neither, and
retaining them would keep every child result in the header cache."
  (if (niwa-view--collapsed-rendering-p rendering)
      (plist-put (plist-put (plist-put (copy-sequence rendering) :body nil)
                            :child-calls nil)
                 :input-args nil)
    rendering))

(defun niwa-view--execution-terminal-render-data
    (data-buf tool-use-id &optional yielded-id)
  "Return TOOL-USE-ID's latest completion in DATA-BUF or the live transcript.
An archived row still belongs to the live transcript: completion may have
arrived in an intermediate segment after the source row was archived.
YIELDED-ID limits older-segment inspection to yielded executions."
  (or (and (buffer-live-p niwa--data-buffer)
           (not (eq niwa--data-buffer data-buf))
           (niwa-execution-transcript-pending-render-data
            niwa--data-buffer tool-use-id))
      (and (buffer-live-p data-buf)
           (niwa-execution-transcript-pending-render-data
            data-buf tool-use-id))
      (when (and yielded-id (buffer-live-p niwa--data-buffer)
                 (not (eq niwa--data-buffer data-buf)))
        (when-let* ((session (buffer-local-value
                              'niwa--session niwa--data-buffer)))
          (niwa-session-artifacts-find-in-transcript
           session niwa--data-buffer
           (lambda (descriptor)
             (unless (plist-get descriptor :current-p)
               (niwa-execution-transcript-pending-render-data (current-buffer) tool-use-id)))
           niwa-view--agent-transcript-p t)))))

(defun niwa-view--render-tool-call (call data-buf &optional collapsed-only)
  "Render parsed CALL from DATA-BUF using the current view and tool registry.
COLLAPSED-ONLY requests summary-only renderer work.  Source preparation must
finish before this function invokes registered renderers or reads live events."
  (when call
    (let* ((niwa-tool-render-summary-only collapsed-only)
           (name (plist-get call :name))
           (args (plist-get call :args))
           (tool-use-id (plist-get call :tool-use-id))
           (event
            (and (bound-and-true-p niwa-view--execution-events)
                 (hash-table-p niwa-view--execution-events)
                 (gethash tool-use-id niwa-view--execution-events)))
           (call-render-data (plist-get call :render-data))
           (terminal-render-data
            (and (member name '("bash" "monitor"))
                 (niwa-view--execution-terminal-render-data
                  data-buf tool-use-id
                  (plist-get call-render-data :execution-id))))
           (event-type (plist-get event :type))
           (direct-child (niwa-tool-render-data-direct-call
                          name call-render-data args))
           (direct-terminal
            (and (member (plist-get direct-child :tool) '("bash" "monitor"))
                 (stringp (plist-get direct-child :id))
                 (niwa-view--execution-terminal-render-data
                  data-buf (plist-get direct-child :id)
                  (plist-get (plist-get direct-child :render-data)
                             :execution-id))))
           (direct-event
            (and (not direct-terminal)
                 (stringp (plist-get direct-child :id))
                 (bound-and-true-p niwa-view--execution-events)
                 (hash-table-p niwa-view--execution-events)
                 (gethash (plist-get direct-child :id)
                          niwa-view--execution-events)))
           (direct-progress
            (and (eq (plist-get direct-event :type) 'progress)
                 (append (copy-sequence (plist-get direct-event :facts))
                         (list :permission-approvals
                               (plist-get direct-event :permission-approvals)
                               :status 'success :live-execution-p t
                               :output-preview-truncated-p
                               (plist-get direct-event :output-preview-truncated-p)))))
           (direct-latest (or direct-terminal direct-progress))
           (result
            (cond
             ((eq event-type 'progress)
              (or (plist-get event :output-tail) ""))
             ((plist-member terminal-render-data :execution-output)
              (or (plist-get terminal-render-data :execution-output) ""))
             ((plist-member direct-latest :execution-output)
              (or (plist-get direct-latest :execution-output) ""))
             (direct-progress
              (or (plist-get direct-event :output-tail) ""))
             ((plist-member call-render-data :execution-output)
              (or (plist-get call-render-data :execution-output) ""))
             ((plist-member (plist-get direct-child :render-data)
                            :execution-output)
              (or (plist-get (plist-get direct-child :render-data)
                             :execution-output) ""))
             (t (plist-get call :result))))
           (render-data
            (if (eq event-type 'progress)
                (let ((facts (copy-sequence (plist-get event :facts))))
                  (append
                   facts
                   (list :permission-approvals
                         (plist-get event :permission-approvals)
                         :status 'success
                         :live-execution-p t
                         :output-preview-truncated-p
                         (plist-get event :output-preview-truncated-p))))
              (or terminal-render-data call-render-data)))
           (tool (niwa-tool-get name))
           custom rendering)
      ;; Direct ToolCall rows unwrap the child without creating a separate view
      ;; row.  Reconcile its settled facts before that shortcut invokes bash's
      ;; renderer, just as a separately rendered compound child would do.
      (when direct-latest
        (setq render-data
              (plist-put (copy-sequence render-data) :calls
                         (list (plist-put
                                (plist-put (copy-sequence direct-child)
                                           :render-data direct-latest)
                                :status (plist-get direct-latest :status))))))
      (setq custom (niwa-view--invoke-renderer tool render-data args result name))
      (setq rendering (or custom
                          (niwa-view--generic-tool-rendering
                           name args result collapsed-only render-data)))
      (when-let* (((eq (plist-get rendering :vtype) 'agent-handle))
                  (path (plist-get render-data :path)))
        (setq rendering (plist-put rendering :agent-path path)))
      ;; A direct ToolCall renders its child as the outer row.  Its terminal
      ;; facts can arrive after the envelope, so retain the child's execution
      ;; identity on that same row without changing the source ID.
      (when (member (plist-get direct-child :tool) '("bash" "monitor"))
        (when-let* ((id (or (plist-get direct-latest :execution-id)
                           (plist-get (plist-get direct-child :render-data)
                                      :execution-id))))
          (setq rendering (plist-put rendering :execution-id id))))
      (when tool-use-id
        (setq rendering
              (plist-put rendering :tool-use-id tool-use-id)))
      (when (and args (eq (or (plist-get rendering :vtype) 'tool-summary) 'tool-summary))
        (setq rendering (plist-put (plist-put rendering :input-args args)
                                   :input-key (niwa-view--tool-input-key tool-use-id))))
      (when-let* ((audits
                   (niwa-view--merge-hook-audits
                    (plist-get call :hook-audits)
                    (plist-get rendering :hook-audits))))
        (setq rendering (plist-put rendering :hook-audits audits)))
      ;; Grouping needs the same normalized result and render data.  Carry
      ;; them with this one computation; the cache drops the payload below
      ;; so a collapsed header does not retain a large result indefinitely.
      (setq rendering
            (plist-put rendering :group-tool
                       (or (plist-get direct-child :tool) name)))
      (setq rendering
            (plist-put
             rendering :group-child
             (list :tool name :args args :result result :render-data render-data
                   :input-key (niwa-view--tool-input-key tool-use-id)
                   :status (if (and direct-child (plist-get rendering :status))
                               (niwa-view--rendering-status rendering)
                             (niwa-view--tool-render-status
                              result render-data)))))
      (if collapsed-only
          (niwa-view--omit-rendering-body-for-cache rendering)
        rendering))))

(defun niwa-view--prepare-tool-segment (data-buf seg-start seg-end)
  "Prepare DATA-BUF's SEG-START..SEG-END without invoking a renderer.
Return a parsed call or request failure and whether the complete span can be
cached under its own source identity.  Partial spans keep their recovery path.
The returned data is temporary; it can contain large hidden result payloads."
  (let* ((text (niwa-view-render--parse-step
                (with-current-buffer data-buf
                  (buffer-substring seg-start seg-end))))
         (request-data (niwa-view-render--parse-step
                         (niwa-view--request-summary-render-data-from-text text))))
    (if (eq (plist-get request-data :outcome) 'error)
        (list :request-failure request-data :cacheable t)
      (let* ((raw (niwa-view-render--parse-step
                   (with-current-buffer data-buf
                     (niwa-view--tool-segment-text seg-start seg-end text))))
             ;; The key's revision covers the whole span, so a complete block
             ;; inside it -- followed by its merged hook audits -- is as
             ;; stable as the span.  Requiring equality left every audited
             ;; tool reparsed on each streamed update.
             (cacheable
              (niwa-view-render--parse-step
                (and (string-search raw text)
                     (or (niwa-view--complete-wrapped-tool-text-p raw)
                         (and (not (niwa-view--tool-wrapped-text-p raw))
                              (niwa-view--direct-tool-readable-text-p raw)))))))
        (list :call (niwa-view--tool-call-parse data-buf seg-start seg-end raw)
              :cacheable cacheable)))))

(defun niwa-view--render-prepared-tool (prepared data-buf &optional collapsed-only)
  "Render PREPARED source data using the current view's presentation state.
DATA-BUF supplies live execution metadata; COLLAPSED-ONLY requests summaries."
  (if-let* ((request-data (plist-get prepared :request-failure)))
      (let* ((backend (or (plist-get request-data :backend) "Provider"))
             (status (plist-get request-data :status))
             (type (plist-get request-data :error-type))
             (code (plist-get request-data :error-code))
             (error-data (plist-get request-data :error-data))
             (retry-errors (plist-get request-data :retry-errors))
             (retry-exhausted (plist-get request-data :retry-exhausted))
             (message-text (plist-get request-data :message))
             (extra-data (and (listp error-data)
                              (niwa-view--request-failure-extra-data
                               error-data message-text type code))))
        (list
         :header (concat backend " request failed"
                         (if type (format " · %s" type) "")
                         (if retry-exhausted " · retries exhausted" ""))
         :body
         (string-join
          (delq nil
                (list (and status (format "Status: %s" status))
                      (and type (format "Type: %s" type))
                      (and code (format "Code: %s" code))
                      (and extra-data (format "Provider data: %S" extra-data))
                      ""
                      (niwa-diagnostic-format
                       (niwa-diagnostic-scope data-buf) "%s"
                       (or message-text "Request failed"))
                      (and retry-exhausted
                           (format "Automatic retries exhausted%s."
                                   (if retry-errors
                                       (format " after %d attempts"
                                               (length retry-errors))
                                     "")))
                      (and retry-errors
                           (concat
                            "Attempt history (oldest first):\n"
                            (mapconcat
                             (lambda (attempt)
                               (format
                                "Attempt %s%s: %s"
                                (plist-get attempt :attempt)
                                (let ((details
                                       (delq nil
                                             (list (plist-get attempt :http-status)
                                                   (plist-get attempt :type)
                                                   (plist-get attempt :code)))))
                                  (if details
                                      (concat " · " (string-join details " · "))
                                    ""))
                                (plist-get attempt :message)))
                             retry-errors "\n")))
                      ""
                      (if (plist-get request-data :external-history)
                          "Retry forks native history before the failed prompt and replays it. Older sessions without answer coordinates reuse their native history, which may retain partial context. Failed partial output is removed; prior tool effects and the error disclosure remain."
                        "Retry replays the prepared request while it remains retained and the transcript is unchanged.")))
          "\n")
         :body-mode 'text-mode
         :vtype 'request-failure
         :failure-id (plist-get request-data :request-id)
         :failure-buffer data-buf
         :external-history (plist-get request-data :external-history)
         :status 'error
         :initially-collapsed-p nil))
    (niwa-view--render-tool-call (plist-get prepared :call) data-buf collapsed-only)))

(defun niwa-view--request-failure-extra-data (error-data message type code)
  "Return ERROR-DATA without the fields a failure block already shows.
A plist's :message, :type and :code equal to MESSAGE, TYPE or CODE are
dropped: the block states those on their own lines, and repeating them
under \"Provider data\" printed an agent's error twice.  Return nil when
nothing else remains, and other list data unchanged."
  (if (not (and (consp error-data) (proper-list-p error-data)
                (zerop (% (length error-data) 2))
                (cl-loop for key in error-data by #'cddr always (keywordp key))))
      error-data
    (cl-loop for (key value) on error-data by #'cddr
             unless (or (and (eq key :message) (equal value message))
                        (and (eq key :type) (equal value type))
                        (and (eq key :code) (equal value code)))
             append (list key value))))

(defun niwa-view--retire-tool-renderings (data-buf start end)
  "Discard renderings overlapping DATA-BUF START..END before a local refresh.
Local refreshes need this too: a full projection may not run again for a long
conversation, and patched agent handles otherwise retain every old body."
  (when (eq data-buf (niwa-view-segments-display-buffer))
    (niwa-view-render-body-evict start))
  (when (hash-table-p niwa-view--tool-rendering-cache)
    (maphash
     (lambda (key _rendering)
       (when (and (eq (car-safe key) data-buf)
                  (< (nth 1 key) end) (> (nth 2 key) start))
         (remhash key niwa-view--tool-rendering-cache)))
     niwa-view--tool-rendering-cache)))

(defun niwa-view--segment-rendering (data-buf seg-start seg-end
                                                 &optional collapsed-only)
  "Return rendering for DATA-BUF's SEG-START..SEG-END.
Provider-failure request summaries and tool segments are renderable.
Return nil only when the segment is malformed or unparseable.
COLLAPSED-ONLY requests a cached summary without retaining large bodies."
  (let* ((cache (and (hash-table-p niwa-view--tool-rendering-cache)
                     niwa-view--tool-rendering-cache))
         (key (and cache (niwa-view--tool-cache-key
                          data-buf seg-start seg-end collapsed-only)))
         (resident (and key (plist-get (niwa-view-render--body (list (cadr key))) :rendering))))
    (or (and key (gethash key cache))
        (and key (equal key (plist-get resident :body-cache-key)) resident)
        (let* ((prepared (or (and collapsed-only (bound-and-true-p niwa-view-prepare-enabled)
                                  (niwa-view-prepare-get data-buf seg-start seg-end key))
                             (niwa-view--prepare-tool-segment data-buf seg-start seg-end)))
               (rendering (or (plist-get prepared :pending)
                              (niwa-view--render-prepared-tool prepared data-buf collapsed-only))))
          ;; A live execution's header reads transient progress (elapsed time,
          ;; output) that the source-based key cannot see.  Caching it would
          ;; freeze one snapshot per key, and render paths would alternate.
          (when (and key rendering (plist-get prepared :cacheable)
                     (not (eq (plist-get rendering :status) 'running)))
            (if (> (string-bytes (or (plist-get rendering :body) "")) niwa-view-render-page-bytes)
                (setq rendering (plist-put rendering :body-cache-key key))
              (puthash key (plist-put (copy-sequence rendering) :group-child nil) cache)))
          rendering))))

(defvar-local niwa-view--tool-row-starts nil
  "Hash table from tool-use ID to a marker at its last found view row.
A hint only: `niwa-view--tool-row-region' revalidates it before use.")

(defconst niwa-view--tool-row-starts-limit 32
  "Maximum number of remembered tool row markers per view.")

(defun niwa-view--forget-tool-row-starts ()
  "Drop every remembered tool row marker in the current view."
  (when (hash-table-p niwa-view--tool-row-starts)
    (maphash (lambda (_id marker) (set-marker marker nil))
             niwa-view--tool-row-starts)
    (clrhash niwa-view--tool-row-starts)))

(defun niwa-view--tool-row-start-p (pos limit tool-use-id)
  "Return non-nil when TOOL-USE-ID's refreshable row starts at POS before LIMIT."
  (and (< pos limit)
       (consp (get-text-property pos 'niwa-view-source))
       (eq (get-text-property pos 'niwa-view-type) 'tool-summary)
       (equal (get-text-property pos 'niwa-view-tool-use-id) tool-use-id)))

(defun niwa-view--tool-row-start (tool-use-id limit)
  "Return the start of TOOL-USE-ID's refreshable row before LIMIT.
A projection shows each tool-use ID in at most one summary row.  Progress
refreshes the same row repeatedly, so a remembered start that still begins
that row spares scanning the transcript."
  (let* ((marker (and (hash-table-p niwa-view--tool-row-starts)
                      (gethash tool-use-id niwa-view--tool-row-starts)))
         (hint (and marker (marker-position marker))))
    (if (and hint
             (niwa-view--tool-row-start-p hint limit tool-use-id)
             (or (= hint (point-min))
                 (not (equal (get-text-property (1- hint) 'niwa-view-tool-use-id)
                             tool-use-id))))
        hint
      (when marker
        (set-marker marker nil)
        (remhash tool-use-id niwa-view--tool-row-starts))
      (let ((pos (point-min)) found)
        (while (and (< pos limit) (not found))
          (if (niwa-view--tool-row-start-p pos limit tool-use-id)
              (setq found pos)
            (setq pos (or (next-single-property-change
                           pos 'niwa-view-tool-use-id nil limit)
                          limit))))
        (when found
          (unless (hash-table-p niwa-view--tool-row-starts)
            (setq niwa-view--tool-row-starts (make-hash-table :test #'equal)))
          (when (>= (hash-table-count niwa-view--tool-row-starts)
                    niwa-view--tool-row-starts-limit)
            (niwa-view--forget-tool-row-starts))
          (puthash tool-use-id (copy-marker found) niwa-view--tool-row-starts))
        found))))

(defun niwa-view--tool-row-region (data-buffer tool-use-id)
  "Return the visible source-backed row for TOOL-USE-ID in DATA-BUFFER.
The result is `(VIEW-START VIEW-END SOURCE-BOUNDS)' or nil."
  (when-let* ((bounds
               (with-current-buffer data-buffer
                 (niwa-tool-render-data-segment-bounds tool-use-id)))
              ;; Yanking a tool row keeps its identity properties.  A draft is
              ;; never a refresh target, even if grouping hides the original row.
              (limit (if niwa-view--agent-transcript-p
                         (point-max)
                       (or (niwa-view-transcript-tail) (point-max))))
              (pos (niwa-view--tool-row-start tool-use-id limit)))
    (let ((source (get-text-property pos 'niwa-view-source))
          (next (or (next-single-property-change
                     pos 'niwa-view-tool-use-id nil limit)
                    limit)))
      ;; Expanded compound tools append child rows with their own IDs.
      ;; Replace the whole parent section, not just its text up to the
      ;; first child, or every progress refresh duplicates the children.
      (list pos (niwa-view-render-child-calls-end next limit source)
            ;; Restoring transcript properties can split the metadata into an
            ;; ignored run.  The projected source still owns the complete
            ;; canonical span.
            (if (and (markerp (car source))
                     (markerp (cdr source))
                     (eq (marker-buffer (car source)) data-buffer)
                     (eq (marker-buffer (cdr source)) data-buffer)
                     (<= (car source) (car bounds))
                     (<= (cdr bounds) (cdr source)))
                (cons (marker-position (car source))
                      (marker-position (cdr source)))
              bounds)))))

(defun niwa-view--refresh-tool-row (data-buffer tool-use-id)
  "Refresh only TOOL-USE-ID's visible row from DATA-BUFFER."
  (niwa-view-render-mutate
   (list 'tool-row tool-use-id)
   (lambda () (niwa-view-render--refresh-tool-row-now data-buffer tool-use-id))))

(defun niwa-view-render--refresh-tool-row-now (data-buffer tool-use-id)
  "Rediscover TOOL-USE-ID in DATA-BUFFER with projection ownership held."
  (let ((owner tool-use-id) region)
    ;; Compound children share the outer gptel segment.  Refresh that row for
    ;; both attended events and deferred updates when focus returns.
    (while (and (not region) owner)
      (setq region (niwa-view--tool-row-region data-buffer owner)
            owner (and (string-match "/[0-9]+\\'" owner)
                       (substring owner 0 (match-beginning 0)))))
    (when region
    (let* ((start (nth 0 region))
           (end (nth 1 region))
           (bounds (nth 2 region))
           (source (niwa-view-disclosure-source-range
                    data-buffer (car bounds) (cdr bounds)))
           (collapsed (get-text-property start 'niwa-view-collapsed))
           (previously-forced-p
            (get-text-property start 'niwa-view-force-expanded))
           (turn-id (get-text-property start 'niwa-view-turn-id)))
      ;; Rebase visible nested choices before replacing their source-backed row.
      (niwa-view-disclosure-capture-state start end)
      ;; Progress changes rendering even when its source text stays unchanged.
      (niwa-view--retire-tool-renderings data-buffer (car source) (cdr source))
      (when-let* ((rendering
                  (niwa-view--segment-rendering
                   data-buffer (car source) (cdr source))))
        ;; The source span can include following audits, but this replacement
        ;; owns only the tool and its nested calls.  Their separate audit and
        ;; completion rows remain outside START..END; reinserting them here
        ;; would add another copy on every progress event.
        (setq rendering (plist-put (copy-sequence rendering) :hook-audits nil))
        (unless (or (plist-get rendering :force-expanded-p)
                    previously-forced-p)
          (setq rendering
                (plist-put (copy-sequence rendering)
                           :initially-collapsed-p collapsed)))
        (niwa-view-call-preserving-user-view-state
         (lambda ()
           (niwa-view--call-with-render-boundaries-advancing
            (lambda ()
              (let ((inhibit-read-only t)
                    (inhibit-modification-hooks t))
                (save-excursion
                  (goto-char start)
                  (delete-region start end)
                  (let ((insert-start (point)))
                    (niwa-view--insert-rendered-tool rendering source)
                    (niwa-view-render-add-display-properties
                     insert-start (point))
                    (when turn-id
                      (put-text-property
                       insert-start (point)
                       'niwa-view-turn-id turn-id))))))))
         ;; A live row can add output without starting a new turn.
         (cons start end) t)
        t)))))

(provide 'niwa-view-tool-render)
;;; niwa-view-tool-render.el ends here
