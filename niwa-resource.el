;;; niwa-resource.el -- Canonical resource addresses -*- lexical-binding: t -*-

;;; Commentary:

;; The closed address parser and the session-owned directory seam used by the
;; filesystem tools.  This module deliberately keeps physical storage out of
;; model-visible values: callers carry the authored address and use the opaque
;; preparation result only after authorization.

;;; Code:


(eval-when-compile
  (require 'cl-lib)
  (require 'subr-x))


;; `cl-lib'
(declare-function cl-count-if "cl-lib" (predicate sequence &rest args))
(declare-function cl-find-if "cl-lib" (predicate sequence &rest args))
(declare-function cl-remove-if-not "cl-lib" (predicate sequence &rest args))

;; `files'
(defvar remote-file-name-inhibit-cache)

;; `mcp'
(declare-function mcp-read-resource "mcp" (connection uri))
(defvar mcp-server-connections)

;; `mcp-hub'
(declare-function mcp-hub-get-servers "mcp-hub" ())

;; `niwa-agent-control'
(declare-function niwa-agent-control-active-activity-p
                  "niwa-agent-control" (activity))
(declare-function niwa-agent-control-settled-result
                  "niwa-agent-control" (record))
(declare-function niwa-agent-record-activity
                  "niwa-agent-control" (record) t)
(declare-function niwa-agent-record-conversation-buffer
                  "niwa-agent-control" (record) t)
(declare-function niwa-agent-record-conversation-location
                  "niwa-agent-control" (record) t)
(declare-function niwa-agent-record-path
                  "niwa-agent-control" (record) t)
(declare-function niwa-agent-record-role "niwa-agent-control" (record) t)
(autoload 'niwa-agent-control-active-activity-p "niwa-agent-control")
(autoload 'niwa-agent-control-settled-result "niwa-agent-control")
(autoload 'niwa-agent-record-activity "niwa-agent-control")
(autoload 'niwa-agent-record-conversation-buffer "niwa-agent-control")
(autoload 'niwa-agent-record-conversation-location "niwa-agent-control")
(autoload 'niwa-agent-record-path "niwa-agent-control")
(autoload 'niwa-agent-record-role "niwa-agent-control")

;; `niwa-agent-conversation'
(declare-function niwa-agent-conversation-project-history
                  "niwa-agent-conversation" (buffer &optional session))
(autoload 'niwa-agent-conversation-project-history
  "niwa-agent-conversation")

;; `niwa-agent-persistence'
(declare-function niwa-agent-persistence-ensure-conversation
                  "niwa-agent-persistence"
                  (session record root-buffer &optional readonly-p))
(autoload 'niwa-agent-persistence-ensure-conversation
  "niwa-agent-persistence")

;; `niwa-artifact-backend'
(declare-function niwa-artifact-backend-catalog "niwa-artifact-backend"
                  (workspace &optional detail))
(declare-function niwa-artifact-backend-kind "niwa-artifact-backend" (workspace id))
(declare-function niwa-artifact-backend-registered-p "niwa-artifact-backend" (workspace id))
(autoload 'niwa-artifact-backend-catalog "niwa-artifact-backend")
(autoload 'niwa-artifact-backend-kind "niwa-artifact-backend")
(autoload 'niwa-artifact-backend-registered-p "niwa-artifact-backend")

;; `niwa-artifact-store'
(declare-function niwa-artifact-store-artifact-directory "niwa-artifact-store" (workspace id))
(declare-function niwa-artifact-store-file-path "niwa-artifact-store" (workspace id file))
(declare-function niwa-artifact-store-file-text "niwa-artifact-store" (bytes))
(declare-function niwa-artifact-store-version-path "niwa-artifact-store" (workspace id n))
(declare-function niwa-artifact-store-versions "niwa-artifact-store" (workspace id))
(autoload 'niwa-artifact-store-artifact-directory "niwa-artifact-store")
(autoload 'niwa-artifact-store-file-path "niwa-artifact-store")
(autoload 'niwa-artifact-store-file-text "niwa-artifact-store")
(autoload 'niwa-artifact-store-version-path "niwa-artifact-store")
(autoload 'niwa-artifact-store-versions "niwa-artifact-store")

;; `niwa-collaboration-discussions'
(autoload 'niwa-collaboration-discussions-artifact-rows "niwa-collaboration-discussions")

;; `niwa-coordination'
(declare-function niwa-coordination-completion-metadata "niwa-coordination" (session))
(declare-function niwa-coordination-external-task-ids "niwa-coordination" (session))
(declare-function niwa-coordination-externally-triggered-p "niwa-coordination" (session))
(autoload 'niwa-coordination-completion-metadata "niwa-coordination")
(autoload 'niwa-coordination-external-task-ids "niwa-coordination")
(autoload 'niwa-coordination-externally-triggered-p "niwa-coordination")

;; `niwa-execution'
(declare-function niwa-execution-list-user "niwa-execution" (session))

;; `niwa-execution-spool'
(declare-function niwa-execution-spool-logical-name "niwa-execution-spool" (path))
(declare-function niwa-execution-spool-private-p "niwa-execution-spool" (path))
(declare-function niwa-execution-spool-with-path "niwa-execution-spool"
                  (path operation callback executor &optional max-lines proofs))
(autoload 'niwa-execution-spool-logical-name "niwa-execution-spool")
(autoload 'niwa-execution-spool-private-p "niwa-execution-spool")
(autoload 'niwa-execution-spool-with-path "niwa-execution-spool")

;; `niwa-journal-index'
(declare-function niwa-journal-index-entries "niwa-journal-index" (workspace &optional cached-only))
(autoload 'niwa-journal-index-entries "niwa-journal-index")

;; `niwa-journal-store'
(declare-function niwa-journal-store-directory "niwa-journal-store" (root))
(declare-function niwa-journal-store-entries "niwa-journal-store" (root))
(declare-function niwa-journal-store-file-name-p "niwa-journal-store" (name))
(declare-function niwa-journal-store-read "niwa-journal-store" (root file))
(declare-function niwa-journal-store-recall-p "niwa-journal-store" (entry &optional now))
(declare-function niwa-journal-store-state-directory "niwa-journal-store" (directory))
(autoload 'niwa-journal-store-directory "niwa-journal-store")
(autoload 'niwa-journal-store-entries "niwa-journal-store")
(autoload 'niwa-journal-store-file-name-p "niwa-journal-store")
(autoload 'niwa-journal-store-read "niwa-journal-store")
(autoload 'niwa-journal-store-recall-p "niwa-journal-store")

;; `niwa-model-resource'
(autoload 'niwa-model-resource-execute "niwa-model-resource")

;; `niwa-note-resource'
(declare-function niwa-note-resource-execute "niwa-note-resource" (operation components session))
(autoload 'niwa-note-resource-execute "niwa-note-resource")

;; `niwa-pipeline'
(declare-function niwa-pipeline-handler-resumable "niwa-pipeline" (function))
(autoload 'niwa-pipeline-handler-resumable "niwa-pipeline")

;; `niwa-preset-resource'
(autoload 'niwa-preset-resource-execute "niwa-preset-resource")

;; `niwa-resource-info'
(autoload 'niwa-resource-info-result "niwa-resource-info")

;; `niwa-session-artifacts'
(declare-function niwa-session-artifacts--read-published-artifact "niwa-session-artifacts"
                  (publication logical))
(declare-function niwa-session-artifacts-read-artifact "niwa-session-artifacts"
                  (session logical &optional committed-only))
(autoload 'niwa-session-artifacts--read-published-artifact "niwa-session-artifacts")
(autoload 'niwa-session-artifacts-read-artifact "niwa-session-artifacts")

;; `niwa-session-codec'
(autoload 'niwa-session-codec-exchange-id-p "niwa-session-codec")

;; `niwa-session-control-fs'
(autoload 'niwa-session-control-fs-read-file "niwa-session-control-fs")

;; `niwa-session-control-transfer'
(declare-function niwa-session-control-transfer-root-buffer-for-id "niwa-session-control-transfer" (session-id))
(autoload 'niwa-session-control-transfer-root-buffer-for-id "niwa-session-control-transfer")

;; `niwa-session-output'
(autoload 'niwa-session-output-entries "niwa-session-output")
(autoload 'niwa-session-output-local-proofs "niwa-session-output")
(autoload 'niwa-session-output-resolve "niwa-session-output")
(autoload 'niwa-session-output-with-view "niwa-session-output")

;; `niwa-session-persistence'
(declare-function niwa-session-persistence-load-sidecar "niwa-session-persistence" (path &optional scope))
(autoload 'niwa-session-persistence-load-sidecar "niwa-session-persistence")

;; `niwa-session-publication'
(declare-function niwa-session-publication-read "niwa-session-publication" (session-dir &optional head names))
(autoload 'niwa-session-publication-read "niwa-session-publication")

;; `niwa-skills-core'
(declare-function niwa-skill-active-p "niwa-skills-core" (skill) t)
(declare-function niwa-skill-description "niwa-skills-core" (skill) t)
(declare-function niwa-skill-display-name "niwa-skills-core" (skill) t)
(declare-function niwa-skill-effective-model-invocable-p "niwa-skills-core" (skill) t)
(declare-function niwa-skill-model-invocable-p "niwa-skills-core" (skill) t)
(declare-function niwa-skill-name "niwa-skills-core" (skill) t)
(declare-function niwa-skill-path-patterns "niwa-skills-core" (skill) t)
(declare-function niwa-skill-source "niwa-skills-core" (skill) t)
(declare-function niwa-skill-source-dir "niwa-skills-core" (skill) t)
(declare-function niwa-skill-source-family "niwa-skills-core" (skill) t)
(declare-function niwa-skill-source-file "niwa-skills-core" (skill) t)
(declare-function niwa-skills-ensure-fresh "niwa-skills-core" (buffer session))
(declare-function niwa-skills-skill-enabled-p "niwa-skills-core" (skill))
(declare-function niwa-skills-source-key "niwa-skills-core" (source-file))
(autoload 'niwa-skills-ensure-fresh "niwa-skills-core")

;; `niwa-structs'
(declare-function niwa-agent-path-p "niwa-structs" (path))
(declare-function niwa-session-agent-registry "niwa-structs" (cl-x) t)
(declare-function niwa-session-attached-artifacts "niwa-structs" (cl-x) t)
(declare-function niwa-session-audit-target "niwa-structs" (session))
(declare-function niwa-session-root-buffer "niwa-structs" (cl-x) t)
(declare-function niwa-session-save-path "niwa-structs" (cl-x) t)
(declare-function niwa-session-session-id "niwa-structs" (cl-x) t)
(declare-function niwa-session-skills "niwa-structs" (cl-x) t)
(declare-function niwa-session-workspace "niwa-structs" (cl-x) t)
(declare-function niwa-workspace-root "niwa-structs" (cl-x) t)
(defvar niwa--agent-invocation)
(defvar niwa--session)
(defvar niwa--workspace)

;; `niwa-system'
(declare-function niwa-system--memory-roots "niwa-system"
                  (workspace &optional session routes completion))
(declare-function niwa-system--memory-updated-header "niwa-system" (memory-file))
(declare-function niwa-system-memory-guidance "niwa-system" (session))
(autoload 'niwa-system--memory-roots "niwa-system")

;; `niwa-tool-usage'
(autoload 'niwa-tool-usage-available-p "niwa-tool-usage")

;; `niwa-tools'
(autoload 'niwa-tools-inspection-allowed-p "niwa-tools")
(autoload 'niwa-tools-resource-entries "niwa-tools")

;; `niwa-turn'
(autoload 'niwa-current-origin "niwa-turn")

;; `niwa-utilities'
(declare-function niwa--transcript-org-mode "niwa-utilities" ())
(declare-function niwa-collapse-leading-slashes "niwa-utilities" (path))
(declare-function niwa-file-truename "niwa-utilities" (filename))
(declare-function niwa-library-source-directory "niwa-utilities" (file))
(autoload 'niwa--transcript-org-mode "niwa-utilities")
(autoload 'niwa-collapse-leading-slashes "niwa-utilities")
(autoload 'niwa-file-truename "niwa-utilities")
(autoload 'niwa-library-source-directory "niwa-utilities")

;; `niwa-working-note-files'
(declare-function niwa-working-note-files-listing "niwa-working-note-files" (directory address))
(autoload 'niwa-working-note-files-listing "niwa-working-note-files")

;; `niwa-workspace-resource'
(declare-function niwa-workspace-resource-completions "niwa-workspace-resource" (session context))
(declare-function niwa-workspace-resource-execute "niwa-workspace-resource"
                  (operation scheme components session context))
(declare-function niwa-workspace-resource-plan-owner "niwa-workspace-resource" (session id))
(autoload 'niwa-workspace-resource-completions "niwa-workspace-resource")
(autoload 'niwa-workspace-resource-execute "niwa-workspace-resource")
(autoload 'niwa-workspace-resource-plan-owner "niwa-workspace-resource")

(defconst niwa-resource-supported-schemes
  '(skill memory mcp artifact niwa info workspace sessions tools)
  "Closed set of resource address schemes understood by niwa.")

(defconst niwa-resource--unreserved
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
  "RFC 3986 unreserved bytes.")

(defconst niwa-resource--memory-alias-keys
  '("local-niwa" "local-agents" "global-niwa" "global-agents")
  "Closed readable root keys accepted by `memory://' aliases.")

(defvar niwa-resource--source-dir
  (niwa-library-source-directory
   (or load-file-name buffer-file-name (locate-library "niwa-resource")))
  "Canonical package directory containing Niwa's documentation.")

(defvar niwa-resource-current-attempts nil
  "Dynamically bound resource attempts for the active pipeline handler.
The pipeline binds this around each handler; it is the module's
dynamic seam, not private state.")

(defvar niwa-resource--attempt-table (make-hash-table :test #'eq)
  "Private table mapping opaque attempt tokens to resolver data.")

(defvar niwa-resource-attempts-cell nil
  "Dynamically bound cell collecting attempts for one pipeline run.")

(define-error 'niwa-resource-error "Resource address error")
(define-error 'niwa-resource-unavailable "Resource unavailable")

(defun niwa-resource-error-message (failure &optional address private-paths)
  "Format FAILURE once, naming ADDRESS and hiding PRIVATE-PATHS.
Resource conditions already contain a useful message; omit their redundant
condition labels.  Other conditions retain their ordinary diagnostic text."
  (let ((message (if (memq (car failure)
                           '(niwa-resource-error niwa-resource-unavailable))
                     (cadr failure)
                   (error-message-string failure))))
    (when address
      (dolist (path (sort (delete-dups (delq nil (copy-sequence private-paths)))
                          (lambda (left right) (> (length left) (length right)))))
        (dolist (variant (delete-dups
                          (list (directory-file-name path)
                                (file-local-name (directory-file-name path)))))
          (setq message (string-replace
                         (concat variant "/")
                         (if (string-suffix-p "/" address) address
                           (concat address "/"))
                         message))
          (setq message (string-replace variant address message))))
      (unless (string-search address message)
        (setq message (format "%s (%s)" message address))))
    message))

(defun niwa-resource--control-character-p (character)
  "Return non-nil when CHARACTER is a disallowed control character."
  (or (< character #x20) (= character #x7f)))

(defun niwa-resource--has-control-character-p (value)
  "Return non-nil when VALUE contains a disallowed control character."
  (let ((index 0)
        found)
    (while (and (< index (length value)) (not found))
      (setq found (niwa-resource--control-character-p
                   (aref value index)))
      (setq index (1+ index)))
    found))

(defun niwa-resource--lowercase-digest-p (value)
  "Return non-nil when VALUE is a lowercase SHA-256 digest."
  (let ((case-fold-search nil))
    (and (stringp value)
         (string-match-p "\\`[0-9a-f]\\{64\\}\\'" value))))

(defun niwa-resource-supported-scheme-p (scheme)
  "Return the scheme symbol SCHEME names, or nil.
SCHEME is a name or a symbol; a name is looked up, never interned."
  (let ((symbol (if (stringp scheme)
                    (intern-soft (downcase scheme))
                  scheme)))
    (and (memq symbol niwa-resource-supported-schemes) symbol)))

(defun niwa-resource--scheme-prefix (value)
  "Return the scheme name before `://` in VALUE, or nil.
Any URI-shaped prefix answers, not only a supported one: that is what
makes an unknown scheme a rejected address rather than a relative
filesystem path."
  (when (and (stringp value)
             (string-match "\\`\\([[:alnum:]][[:alnum:]+.-]*\\)://" value))
    (downcase (match-string 1 value))))

(defun niwa-resource-address-like-p (value)
  "Return non-nil when VALUE has a URI-like `scheme://` prefix."
  (and (stringp value) (niwa-resource--scheme-prefix value)))

(defun niwa-resource-address-p (value)
  "Return non-nil when VALUE starts with a supported resource prefix."
  (and (stringp value)
       (niwa-resource-supported-scheme-p
        (niwa-resource--scheme-prefix value))))

(defun niwa-resource-normalize-file-path (value &optional directory)
  "Return ordinary filesystem VALUE as an absolute locator.

Environment references are substituted before expansion.  DIRECTORY is the
base directory for relative values; malformed substitutions leave VALUE
literal and are expanded in that same base directory."
  (if (or (not (stringp value)) (string-empty-p value))
      value
    (niwa-collapse-leading-slashes
     (expand-file-name
      (condition-case nil
          (substitute-in-file-name value)
        (error value))
      directory))))

(defun niwa-resource-encode-component (value)
  "Return VALUE encoded as one canonical RFC 3986 UTF-8 component."
  (unless (stringp value)
    (signal 'wrong-type-argument (list 'stringp value)))
  (let ((bytes (encode-coding-string value 'utf-8 t))
        (result nil))
    (dotimes (index (length bytes))
      (let ((byte (aref bytes index)))
        (if (string-search (char-to-string byte) niwa-resource--unreserved)
            (push (char-to-string byte) result)
          (push (format "%%%02X" byte) result))))
    (apply #'concat (nreverse result))))

(defun niwa-resource-opaque-component-p (value)
  "Return non-nil if decoded VALUE can name one opaque component."
  (and (stringp value) (not (member value '("" "." "..")))
       (not (niwa-resource--has-control-character-p value))))

(defun niwa-resource--decode-component (raw &optional allow-separator)
  "Decode one RAW component and reject malformed escapes or unsafe names.

Characters outside the unreserved set may appear literally or escaped;
the caller derives the canonical spelling from the decoded value.

When ALLOW-SEPARATOR is non-nil, a decoded slash is data within the
component, as in a backend name, MCP server name, native URI or tool name."
  (let ((index 0)
        (bytes nil))
    (while (< index (length raw))
      (let ((char (aref raw index)))
        (if (= char ?%)
            (progn
              (when (or (> (+ index 2) (1- (length raw)))
                        (not (and (string-match-p
                                   "\\`[0-9A-Fa-f]\\'"
                                   (char-to-string (aref raw (1+ index))))
                                  (string-match-p
                                   "\\`[0-9A-Fa-f]\\'"
                                   (char-to-string (aref raw (+ index 2)))))))
                (signal 'niwa-resource-error
                        (list "Malformed percent escape in resource address")))
              (push (string-to-number (substring raw (1+ index) (+ index 3))
                                      16)
                    bytes)
              (setq index (+ index 3)))
          (dolist (byte (append (encode-coding-string (string char) 'utf-8 t)
                                nil))
            (push byte bytes))
          (setq index (1+ index)))))
    (let ((decoded
           (decode-coding-string
            (apply #'unibyte-string (nreverse bytes)) 'utf-8 t)))
      ;; Emacs preserves malformed UTF-8 as raw-byte characters and can
      ;; decode code points above Unicode's upper bound.
      (when (string-match-p "[^\u0000-\U0010ffff]" decoded)
        (signal 'niwa-resource-error '("Invalid UTF-8 in resource address")))
      (when (or (not (niwa-resource-opaque-component-p decoded))
                (and (not allow-separator) (string-match-p "/" decoded)))
        (signal 'niwa-resource-error
                (list "Unsafe resource path component")))
      decoded)))

(defun niwa-resource--parse-components (tail)
  "Parse slash-separated path TAIL into decoded canonical components."
  (if (string-empty-p tail)
      nil
    (let ((raw-components (split-string tail "/" nil)))
      (when (member "" raw-components)
        (signal 'niwa-resource-error
                (list "Empty resource path component")))
      (mapcar #'niwa-resource--decode-component raw-components))))

(defun niwa-resource--exact-components (tail &optional opaque-catalogs)
  "Parse TAIL as exact names, rejecting wildcards before percent decoding.
Allow encoded slashes below names listed in OPAQUE-CATALOGS, or in every
component if OPAQUE-CATALOGS is t.  Dot segments are never allowed."
  (when (string-match-p "[][{}*]" tail)
    (signal 'niwa-resource-error
            '("Use glob for patterns; percent-encode literal wildcard characters")))
  (unless (string-empty-p tail)
    (let* ((raw (split-string tail "/" nil))
           (all-opaque (eq opaque-catalogs t))
           (head (niwa-resource--decode-component (car raw) all-opaque))
           (opaque (or all-opaque (member head opaque-catalogs))))
      (cons head (mapcar (lambda (part) (niwa-resource--decode-component part opaque))
                         (cdr raw))))))

(defun niwa-resource--canonical-components (components)
  "Return canonical slash-separated encoding for COMPONENTS."
  (mapconcat #'niwa-resource-encode-component components "/"))

(defun niwa-resource--decode-json-pointer (fragment)
  "Validate decoded JSON Pointer FRAGMENT and return its tokens.

FRAGMENT is the decoded URI fragment, not the raw address spelling.  The
empty fragment selects the complete JSON value."
  (when (string-match-p "[^\u0000-\U0010ffff]" fragment)
    (signal 'niwa-resource-error '("Invalid UTF-8 in JSON Pointer")))
  (when (niwa-resource--has-control-character-p fragment)
    (signal 'niwa-resource-error
            (list "JSON Pointer fragment contains a control character")))
  (unless (or (string-empty-p fragment)
              (string-prefix-p "/" fragment))
    (signal 'niwa-resource-error
            (list "JSON Pointer fragment must begin with '/'")))
  (if (string-empty-p fragment)
      nil
    (mapcar
     (lambda (token)
       (let ((index 0)
             (decoded nil))
         (while (< index (length token))
           (let ((character (aref token index)))
             (if (= character ?~)
                 (progn
                   (when (or (= (1+ index) (length token))
                             (not (memq (aref token (1+ index)) '(?0 ?1))))
                     (signal 'niwa-resource-error
                             (list "Invalid JSON Pointer escape")))
                   (push (if (= (aref token (1+ index)) ?0) ?~ ?/)
                         decoded)
                   (setq index (+ index 2)))
               (push character decoded)
               (setq index (1+ index)))))
         (apply #'string (nreverse decoded))))
     (split-string (substring fragment 1) "/" nil))))

(defun niwa-resource--decode-fragment (raw)
  "Decode and canonicalize an agent JSON Pointer RAW fragment.

Return a plist containing decoded `:fragment', canonical `:raw', and pointer
`:tokens'.  URI percent decoding precedes RFC 6901 token decoding."
  (let ((index 0)
        (bytes nil))
    (while (< index (length raw))
      (let ((character (aref raw index)))
        (if (= character ?%)
            (progn
              (when (or (> (+ index 2) (1- (length raw)))
                        (not (and (string-match-p
                                   "\\`[0-9A-Fa-f]\\'"
                                   (char-to-string (aref raw (1+ index))))
                                  (string-match-p
                                   "\\`[0-9A-Fa-f]\\'"
                                   (char-to-string (aref raw (+ index 2)))))))
                (signal 'niwa-resource-error
                        (list "Malformed percent escape in JSON Pointer")))
              (push (string-to-number (substring raw (1+ index) (+ index 3))
                                      16)
                    bytes)
              (setq index (+ index 3)))
          (when (or (>= character 128) (= character ??))
            (signal 'niwa-resource-error
                    (list "JSON Pointer fragment must be canonically encoded")))
          (push character bytes)
          (setq index (1+ index)))))
    (let* ((fragment
            (decode-coding-string
             (apply #'unibyte-string (nreverse bytes)) 'utf-8 t))
           (tokens (niwa-resource--decode-json-pointer fragment))
           (canonical
            (mapconcat
             (lambda (character)
               (if (or (= character ?/)
                       (string-search (char-to-string character)
                                      niwa-resource--unreserved))
                   (char-to-string character)
                 (niwa-resource-encode-component
                  (char-to-string character))))
             (string-to-list fragment) "")))
      (unless (equal raw canonical)
        (signal 'niwa-resource-error
                (list "Noncanonical JSON Pointer fragment")))
      (list :fragment fragment :raw canonical :tokens tokens))))

(defun niwa-resource--parse-skill-tail (tail)
  "Parse the exact skill locator TAIL or the discovery root."
  (if (string-empty-p tail)
      (list :dynamic-p t)
    (let* ((head (car (split-string tail "/")))
           (at (string-search "@" head))
           (digest (and at (substring head (1+ at)))))
      (unless (and at (> at 0) (niwa-resource--lowercase-digest-p digest))
        (signal 'niwa-resource-error
                '("Use an exact skill://NAME@SOURCE-KEY from read skill://")))
      (let ((parts (niwa-resource--exact-components tail)))
        (list :name (substring (car parts) 0 (- (1+ (length digest))))
              :source-key digest :components (cdr parts))))))

(defun niwa-resource--parse-memory-tail (tail)
  "Parse the memory-specific TAIL and return its locator fields."
  (let ((components (niwa-resource--exact-components tail)))
    (cond
     ((null components) (list :components nil :dynamic-p t))
     ((equal (car components) "journal")
      (unless (or (null (cdr components))
                  (and (= (length components) 2)
                       (niwa-journal-store-file-name-p (cadr components))))
        (signal 'niwa-resource-error
                '("Journal addresses use memory://journal/ or name one public entry")))
      (list :components components :dynamic-p (null (cdr components))
            :locator-class (unless (null (cdr components)) 'workspace-relative)))
     ((or (niwa-resource--lowercase-digest-p (car components))
          (member (car components) niwa-resource--memory-alias-keys))
      (list :components components :dynamic-p (null (cdr components))))
     (t
      (signal 'niwa-resource-error
              '("Read memory:// for configured sources and journal access"))))))

(defun niwa-resource--parse-agent-history-components (components)
  "Validate retained-agent COMPONENTS for agent or history resources."
  (if (null components)
      (list :components nil :dynamic-p t)
    (unless (and (> (length components) 1)
                 (equal (car components) "root"))
      (signal 'niwa-resource-error
              (list "Agent and history addresses require a retained /root path")))
    (unless (niwa-agent-path-p
             (concat "/" (string-join components "/")))
      (signal 'niwa-resource-error
              (list "Agent and history addresses require a canonical agent path")))
    (list :components components :dynamic-p nil)))

(defun niwa-resource--session (context)
  "Return the owning session from CONTEXT, or nil."
  (or (plist-get context :session)
      (and (boundp 'niwa--session) niwa--session)))

(defun niwa-resource-inbox-address (connection kind id)
  "Return the exact Inbox link for CONNECTION, KIND and ID."
  (concat "workspace://inbox/" (niwa-resource-encode-component connection) "/" kind "/"
          (niwa-resource-encode-component id)))

(defun niwa-resource-thread-destination (address)
  "Return the (CONNECTION . ID) destination of an exact Inbox thread ADDRESS."
  (let ((locator (niwa-resource-parse-address address)))
    (pcase (and (eq 'workspace (plist-get locator :scheme)) (plist-get locator :components))
      (`("inbox" ,connection "threads" ,id) (cons connection id))
      (_ (user-error "Expected a workspace://inbox/CONNECTION/threads/ID address")))))

(defun niwa-resource-request-address (id)
  "Return the private workspace request address for ID."
  (concat "workspace://requests/" (niwa-resource-encode-component id)))

(defun niwa-resource-caller-context ()
  "Return the current buffer's caller identity for completion and visits."
  (list :invocation niwa--agent-invocation :origin (niwa-current-origin)))

(defun niwa-resource-root-caller-p (context)
  "Return non-nil if CONTEXT represents a root, not a retained agent."
  (and (not (plist-get context :invocation))
       (member (plist-get context :origin) '(nil "/root"))))

(defun niwa-resource-workspace-entries (session root-caller)
  "Return static workspace catalog rows visible to SESSION and ROOT-CALLER."
  (append '(("workspace://worktrees/" . "Git worktrees")
            ("workspace://work/" . "Temporary shared working files and handoffs"))
          (when session
            (append '(("workspace://history/" . "Saved workspace conversations")
                      ("workspace://notes/" . "Marked-code notes")
                      ("workspace://outbox/" . "Outgoing items and receipts"))
                    (when root-caller '(("workspace://requests/" . "Your private delegated requests")))))))

(defun niwa-resource--workspace (context session)
  "Return the workspace represented by CONTEXT and SESSION."
  (or (plist-get context :workspace)
      (and session (niwa-session-workspace session))))

(defun niwa-resource--digest (value)
  "Return the lowercase SHA-256 digest of canonical locator VALUE."
  (secure-hash 'sha256 value))

(defun niwa-resource--skill-source-key (source-file)
  "Return the canonical skill source key for SOURCE-FILE."
  (or (and (fboundp 'niwa-skills-source-key)
           (niwa-skills-source-key source-file))
      (concat "file:" (file-truename source-file))))

(defun niwa-resource-skill-digest (source-file)
  "Return the lowercase address digest for skill SOURCE-FILE."
  (niwa-resource--digest
   (niwa-resource--skill-source-key source-file)))

(defun niwa-resource--memory-root-key (root)
  "Return the stable digest key for memory ROOT metadata."
  (niwa-resource--digest
   (concat "memory:" (or (plist-get root :true-dir)
                         (file-name-as-directory (file-truename (plist-get root :dir)))))))

(defun niwa-resource-memory-root-key (root)
  "Return the stable address key for memory ROOT metadata or directory."
  (niwa-resource--memory-root-key
   (if (listp root)
       root
     (list :dir root))))

(defun niwa-resource--memory-root-address-key (root roots)
  "Return ROOT's readable alias key, or its digest.

The alias is used only when it names exactly one root among ROOTS; the
digest remains the authority a readable key resolves to."
  (let ((alias (plist-get root :alias)))
    (if (and alias
             (member alias niwa-resource--memory-alias-keys)
             (= 1 (cl-count-if
                   (lambda (other) (equal alias (plist-get other :alias)))
                   roots)))
        alias
      (niwa-resource--memory-root-key root))))

(defun niwa-resource--skill-for-digest (digest session)
  "Return the enabled source for DIGEST in SESSION's installed catalog."
  (cl-find-if
   (lambda (skill)
     (and (niwa-skills-skill-enabled-p skill)
          (when-let* ((source (niwa-skill-source-file skill)))
            (equal digest (niwa-resource-skill-digest source)))))
   (and session (niwa-session-skills session))))

(defun niwa-resource--skill-origin (skill)
  "Return SKILL's readable origin, or nil when it has none."
  (pcase (niwa-skill-source skill)
    ('project
     (pcase (niwa-skill-source-family skill)
       ('niwa 'local-niwa)
       ('agents 'local-agents)))
    ('user
     (pcase (niwa-skill-source-family skill)
       ('niwa 'global-niwa)
       ('agents 'global-agents)))
    ((or 'bundled 'managed 'plugin)
     (niwa-skill-source skill))))

(defun niwa-resource--skill-root (skill)
  "Return SKILL's package root, deriving it from its source when needed."
  (or (niwa-skill-source-dir skill)
      (when-let* ((source (niwa-skill-source-file skill)))
        (file-name-directory source))))

(defun niwa-resource--skill-address (skill &optional components)
  "Return the canonical exact address for SKILL and COMPONENTS."
  (concat
   (format "skill://%s@%s"
           (niwa-resource-encode-component
            (niwa-skill-name skill))
           (niwa-resource-skill-digest
            (niwa-skill-source-file skill)))
   (when components
     (concat "/" (niwa-resource--canonical-components components)))))

(defun niwa-resource--memory-roots (context session &optional routes completion)
  "Return curated roots for CONTEXT and SESSION.
COMPLETION skips remote probes even without session ROUTES."
  (let* ((workspace (niwa-resource--workspace context session))
         (roots (niwa-system--memory-roots workspace session routes completion)))
    (delq nil (mapcar (lambda (root)
                        (unless (and completion (file-remote-p (plist-get root :dir)))
                          (niwa-resource-memory-resolve-root workspace root roots)))
                      roots))))

(defun niwa-resource--root-symlink-p (root)
  "Return non-nil if ROOT itself is a symbolic link."
  (file-symlink-p (directory-file-name root)))

(defun niwa-resource-memory-resolve-root (workspace root roots)
  "Resolve ROOT against configured ROOTS in WORKSPACE.
Exclude journal overlaps.  Keep unavailable sources without an address."
  (let* ((dir (plist-get root :dir))
         (project (and workspace (niwa-workspace-root workspace)))
         (remote-file-name-inhibit-cache t)
         (public (and project (equal (file-remote-p project) (file-remote-p dir))
                      (niwa-journal-store-directory project)))
         ;; A symlink cycle signals `error', not `file-error'.
         (reserved (when public
                     (ignore-errors
                       (mapcar (lambda (path) (file-name-as-directory (file-truename path)))
                               (list public (niwa-journal-store-state-directory public))))))
         (true (ignore-errors (file-name-as-directory (file-truename dir)))))
    (cond
     ((or (not true) (and public (not reserved))) root)
     ((seq-some (lambda (path) (or (string-prefix-p path true) (string-prefix-p true path)))
                reserved) nil)
     ;; The root was already resolved above; there is no descendant to check.
     ((condition-case nil (niwa-resource--root-symlink-p dir) (file-error t)) root)
     (t (let* ((resolved `(:true-dir ,true ,@root))
               (key (niwa-resource--memory-root-address-key resolved roots)))
          `(:address-key ,key ,@resolved))))))

(defun niwa-resource-completion-metadata (context &optional scheme)
  "Return resource-owned metadata for completion in CONTEXT and SCHEME.

The returned plist keeps scheme-specific lookup and path safety inside this
module.  Function-valued slots are intentionally opaque operations for the
completion consumer; they do not expose backing roots as candidates.  When
SCHEME is nil, include roster metadata without resolving skill identities."
  (let* ((session (niwa-resource--session context))
         (skills (and (eq scheme 'skill) session
                      (cl-remove-if-not
                       (lambda (skill)
                         (when-let* ((source (niwa-skill-source-file skill)))
                           (and (not (file-remote-p source))
                                (niwa-skills-skill-enabled-p skill))))
                       (niwa-session-skills session))))
         (tail (or (plist-get context :tail) ""))
         (agents (when (and session
                            (or (memq scheme '(nil history))
                                (and (eq scheme 'sessions)
                                     (string-match-p "\\`[^/]+/\\(?:agents\\|history\\)/" tail))))
                   (let ((registry (niwa-session-agent-registry session)))
                     (cons '("/root") (if (eq scheme 'sessions) (seq-take registry 99) registry)))))
         (memory (and (memq scheme '(nil memory)) (niwa-resource--workspace context session)))
         (routes (and memory scheme session (niwa-coordination-completion-metadata session)))
         (memory-roots (and memory (or (and (null session) (eq scheme 'memory)
                                            (not (file-remote-p (niwa-workspace-root memory))))
                                       (and session (or (not scheme) routes)))
                            (niwa-resource--memory-roots context session routes 'completion)))
         (journal-p (and memory (if (and scheme session)
                                    (and routes (not (plist-get routes :allowed)))
                                  (not (niwa-coordination-externally-triggered-p session)))))
         (shared-items (and (memq scheme '(nil artifact))
                            session
                            (niwa-artifact-backend-catalog
                             (niwa-session-workspace session) 'resources)))
         (servers (and (memq scheme '(nil mcp))
                       (fboundp 'mcp-hub-get-servers)
                       (condition-case nil
                           (mcp-hub-get-servers)
                         (error nil)))))
    (list :roots
          (delq nil
                (list
                 (and (memq scheme '(nil sessions))
                      (cons 'sessions (niwa-resource--root 'sessions session)))
                 (and (eq scheme 'sessions) session
                      (cons 'output (niwa-resource--root 'output session)))
                 (and (memq scheme '(nil niwa))
                      (cons 'niwa
                            (niwa-resource--root 'niwa nil)))))
          :shared-root
          (when (memq scheme '(nil workspace))
            (niwa-resource-work-shared-directory
             (niwa-resource--workspace context session)))
          :decode-component #'niwa-resource--decode-component
          :owner (and (eq scheme 'sessions) session (niwa-session-session-id session))
          :turns-p (and session (niwa-session-save-path session) t)
          :output-prefix (when (and (eq scheme 'sessions) session)
                           (if (string-prefix-p "current/" tail)
                               "sessions://current/executions/output/"
                             (niwa-resource-output-prefix session)))
          :session-addresses
          (when (and (eq scheme 'sessions)
                     (string-match-p "\\`[^/]*\\(?:/\\(?:t[^/]*\\|g[^/]*\\)?\\)?\\'" tail))
            (niwa-workspace-resource-completions session context))
          :agent-base
          (when-let* (((eq scheme 'sessions)) (id (and session (niwa-session-session-id session))))
            (concat "sessions://" (niwa-resource-encode-component id) "/agents/"))
          :safe-path #'niwa-resource--safe-path
          :tools (when (eq scheme 'tools)
                   (mapcar (lambda (entry)
                             (cons (niwa-resource--logical-address 'tools (list (car entry)))
                                   (concat " " (cdr entry))))
                           (niwa-tools-resource-entries context)))
          :skills
          (delq nil
                (mapcar
                 (lambda (skill)
                   (when-let* ((address
                               (condition-case nil
                                   (niwa-resource--skill-address skill)
                                 (error nil))))
                     (list :skill skill
                           :address address
                           :origin (niwa-resource--skill-origin skill))))
                 skills))
          :agents
          (mapcar
           (pcase-lambda (`(,path . ,record))
             (list :item (list :path path :role (if record (niwa-agent-record-role record) "default")
                               :activity (when record (symbol-name (niwa-agent-record-activity record))))
                   :record record
                   :history-p (if record
                                  (or (buffer-live-p (niwa-agent-record-conversation-buffer record))
                                      (niwa-agent-record-conversation-location record))
                                (buffer-live-p (niwa-session-root-buffer session)))))
           agents)
          :memory-roots
          (delq nil
                (mapcar (lambda (root)
                          (when-let* ((key (plist-get root :address-key)))
                            (list :root root :key key)))
                        memory-roots))
          :journal-p journal-p
          :journal
          (when journal-p
            (mapcar (lambda (entry) (list :file (plist-get entry :file)))
                    (niwa-journal-index-entries
                     (niwa-resource--workspace context session) scheme)))
          :shared-items shared-items
          :mcp-servers servers)))

(defun niwa-resource--memory-root-for-key (key context session)
  "Return the configured memory root whose digest or alias is KEY."
  (cl-find-if
   (lambda (root)
     (when-let* ((address (plist-get root :address-key)))
       (cond
        ((equal key address) t)
        ((equal key (plist-get root :alias))
         (signal 'niwa-resource-error '("Memory root alias is ambiguous")))
        ((niwa-resource--lowercase-digest-p key)
         (equal key (niwa-resource--memory-root-key root))))))
   (niwa-resource--memory-roots context session)))

(defun niwa-resource--canonical-relative (path root)
  "Return PATH relative to ROOT with canonical slash separators."
  (mapconcat #'identity
             (file-name-split (file-relative-name path root))
             "/"))

(defun niwa-resource--safe-path (root components)
  "Return a contained path below ROOT for decoded COMPONENTS.

The lexical parser rejects traversal.  This second check rejects symlink
escapes and is deliberately performed during preparation, before a handler
or permission callback sees a target."
  (when root
    (let* ((root (file-name-as-directory (expand-file-name root)))
           (path (expand-file-name
                  (mapconcat #'identity components "/") root)))
      (unless (niwa-resource-within-root-p path root)
        (signal 'niwa-resource-error
                (list "Resource address escapes its owning root")))
      ;; Canonical before authorization: handlers open it through a pin that
      ;; refuses symlinks, so a legitimately linked root resolves here.
      (niwa-file-truename path))))

(defun niwa-resource--preview-paths (root limit)
  "Walk ROOT without following directory links, stopping after LIMIT entries."
  (let ((pending (list root)) files)
    (while pending
      (dolist (entry (directory-files-and-attributes (pop pending) t directory-files-no-dot-files-regexp
                                                     t nil (1+ limit)))
        (when (< (cl-decf limit) 0)
          (signal 'niwa-resource-unavailable '("Preview too large; use a narrower address or Read")))
        (if (eq t (file-attribute-type (cdr entry)))
            (push (car entry) pending)
          (push (car entry) files))))
    files))

(defun niwa-resource--file-list (root &optional output-prefix preview-limit)
  "Return regular files beneath ROOT in deterministic relative order.
OUTPUT-PREFIX is the directory within retained output, empty at its root.
PREVIEW-LIMIT bounds synchronous catalog traversal, not tool reads.

Directory traversal never follows symlinks.  Paths whose final target is
outside ROOT are discarded as well, covering symlinked files reported by the
directory walker.  Pending execution spools are private until execution
yield makes them public under `logs/'."
  (let ((root (and root (file-name-as-directory (expand-file-name root)))))
    (if (or (null root)
            (not (file-directory-p root))
            (file-symlink-p (directory-file-name root)))
        nil
      (sort
       (delete-dups (delq nil
             (mapcar
              (lambda (path)
                (when (and (file-regular-p path)
                           (niwa-resource-within-root-p path root))
                  (let ((relative (niwa-resource--canonical-relative
                                   path root)))
                    (unless (and output-prefix (niwa-execution-spool-private-p relative))
                      (if (and output-prefix (string-prefix-p "logs/" (concat output-prefix relative)))
                          (niwa-execution-spool-logical-name relative)
                        relative)))))
              (if preview-limit (niwa-resource--preview-paths root preview-limit)
                (directory-files-recursively root "." nil nil nil)))))
       #'string-lessp))))

(defun niwa-resource--logical-address (scheme components)
  "Return canonical SCHEME address for decoded COMPONENTS."
  (concat (symbol-name scheme) "://"
          (niwa-resource--canonical-components components)))

(defun niwa-resource-output-prefix (session)
  "Return the retained output collection for SESSION."
  (when-let* ((id (niwa-session-session-id session)))
    (concat "sessions://" (niwa-resource-encode-component id) "/executions/output/")))

(defun niwa-resource-output-p (address)
  "Return non-nil for a canonical session output ADDRESS."
  (and (stringp address) (string-match-p "\\`sessions://[^/]+/executions/output/" address)))

(defun niwa-resource-note-uuid-p (value)
  "Return non-nil if VALUE names a workspace note by lowercase UUID."
  (let ((case-fold-search nil))
    (and (stringp value)
         (string-match-p
          "\\`[0-9a-f]\\{8\\}\\(?:-[0-9a-f]\\{4\\}\\)\\{3\\}-[0-9a-f]\\{12\\}\\'" value))))

(defun niwa-resource-parse-address (address)
  "Parse ADDRESS and return a locator plist.

ADDRESS may spell components with literal characters or escapes and may end
a directory with one slash; `:canonical' is the single spelling of its
identity.  The plist contains decoded `:components', canonical `:canonical', and
`:locator-class' (`exact', `session-relative', `workspace-relative',
or `dynamic').
Physical resolution is intentionally not performed here."
  (unless (stringp address)
    (signal 'niwa-resource-error (list "Resource address must be text")))
  (when (string-match-p "\\?" address)
    (signal 'niwa-resource-error
            (list "Resource addresses do not support query strings")))
  (let* ((name (niwa-resource--scheme-prefix address))
         (scheme (and name (niwa-resource-supported-scheme-p name))))
    (unless name
      (signal 'niwa-resource-error
              (list "Resource address must use a supported scheme")))
    (unless scheme
      (signal 'niwa-resource-error
              (list (format "Unsupported resource scheme: %s; Read niwa://docs/tools/resources.md" name))))
    (let* ((prefix (concat name "://"))
           (tail (substring address (length prefix)))
           (directory-p nil)
           (fragment-data nil)
           (fragment-p (and (eq scheme 'sessions)
                            (string-match "#" tail))))
      (when fragment-p
        (setq fragment-data
              (niwa-resource--decode-fragment (substring tail (1+ fragment-p))))
        (setq tail (substring tail 0 fragment-p)))
      ;; Directories are commonly written with a trailing slash; it names
      ;; nothing beyond the directory itself.
      (when (and (> (length tail) 1) (string-suffix-p "/" tail))
        (setq directory-p t tail (substring tail 0 -1)))
      (when (string-match "#" tail)
        (signal 'niwa-resource-error
                (list "Fragments are not supported by this resource scheme")))
      (let* ((specific
              (pcase scheme
                ('sessions
                 (let ((parts (niwa-resource--exact-components tail)))
                   (when (and directory-p (cddr parts) (member (cadr parts) '("agents" "history"))
                              (not (equal (cdr parts) '("history" "turns"))))
                     (signal 'niwa-resource-error '("Select an exact agent result or conversation")))
                   (cond
                    ((and (equal (cadr parts) "agents") (cddr parts))
                     (niwa-resource--parse-agent-history-components (cddr parts))
                     (list :components parts :agent-path (concat "/" (string-join (cddr parts) "/"))
                           :locator-class (if (equal (car parts) "current") 'session-relative 'workspace-relative)))
                    (fragment-p
                     (signal 'niwa-resource-error '("Agent JSON Pointer requires a canonical agent path")))
                    ((equal (cadr parts) "history")
                     (when (cddr parts)
                       (unless (or (member (cddr parts) '(("root") ("turns")))
                                   (and (equal (caddr parts) "turns") (length= parts 4)
                                        (niwa-session-codec-exchange-id-p (nth 3 parts))))
                         (niwa-resource--parse-agent-history-components (cddr parts))))
                     (if (equal (car parts) "current")
                         (list :components parts :dynamic-p t)
                       (list :components parts :locator-class 'workspace-relative)))
                    ((member (cdr parts) '(("agents") ("tasks")))
                     (list :components parts :dynamic-p t))
                    ((equal (cadr parts) "attachments")
                     (unless (or (and directory-p (null (cddr parts)))
                                 (and (not directory-p) (length= parts 3)
                                      (string-match-p "\\`[0-9a-f]\\{32\\}\\'" (caddr parts))))
                       (signal 'niwa-resource-error '("Expected sessions://SID/attachments/ or attachment ID")))
                     (list :components parts :dynamic-p directory-p
                           :locator-class (if (equal (car parts) "current") 'session-relative 'workspace-relative)))
                    ((equal (cadr parts) "schedules")
                     (when (or (cdddr parts) (not (eq (null (cddr parts)) directory-p)))
                       (signal 'niwa-resource-error '("Expected sessions://SID/schedules/ or a wake-up ID")))
                     (list :components parts :dynamic-p directory-p
                           :locator-class (if (equal (car parts) "current") 'session-relative 'workspace-relative)))
                    ((member (cadr parts) '("work" "plans"))
                     (let ((plans (equal (cadr parts) "plans")))
                       (when (and (not plans) (equal (caddr parts) "plans"))
                         (signal 'niwa-resource-error '("Use the session's plans/ collection")))
                       (list :components parts :working (if plans 'plans 'private)
                             :dynamic-p (null (cddr parts)))))
                    ((equal (cadr parts) "executions")
                     (cond
                      ((or (null (cddr parts)) (equal (cddr parts) '("output")))
                       (list :components parts :dynamic-p t))
                      ((or (equal (nth 2 parts) "output")
                           (and (null (cdddr parts)) (not (string-suffix-p "/" address))))
                       (list :components parts :locator-class
                             (if (equal (car parts) "current") 'session-relative 'workspace-relative)))
                      (t (signal 'niwa-resource-error '("Unknown execution resource")))))
                    ((and (not (string-suffix-p "/" address))
                          (or (equal (cdr parts) '("goal"))
                              (and (equal (cadr parts) "tasks") (length= parts 3)
                                   (string-match-p "\\`[1-9][0-9]*\\'" (nth 2 parts)))))
                     (list :components parts :locator-class
                           (if (equal (car parts) "current") 'session-relative 'workspace-relative)))
                    ((or (cdr parts) (and parts (string-suffix-p "/" address)))
                     (signal 'niwa-resource-error '("Unknown session resource; Read sessions://")))
                    ((or (null parts) (equal parts '("current")))
                     (list :components parts :dynamic-p t))
                    (t (list :components parts :locator-class 'workspace-relative)))))
                ('workspace
                 (let ((parts (niwa-resource--exact-components tail '("inbox" "outbox"))))
                   (pcase parts
                     (`("work" . ,_)
                      (list :components parts :working 'shared :dynamic-p (null (cdr parts))))
                     (`("schedules" . ,_)
                      (when (or (cddddr parts) (and (cddr parts) (not (equal (caddr parts) "runs")))
                                (not (eq (cl-oddp (length parts)) directory-p)))
                        (signal 'niwa-resource-error '("Expected a workspace schedule or its runs/ and optional run ID")))
                      (list :components parts :dynamic-p directory-p :locator-class 'workspace-relative))
                     ((or 'nil '("history") '("worktrees") '("notes") '("requests") '("connections") '("inbox") '("outbox")
                          `("inbox" ,_) `("inbox" ,_ ,(or "events" "threads")))
                      (list :components parts :dynamic-p t))
                     (`("notes" . ,_)
                      (unless (and (null (cddr parts)) (not (string-suffix-p "/" address))
                                   (niwa-resource-note-uuid-p (cadr parts)))
                        (signal 'niwa-resource-error '("Use a UUID from workspace://notes/")))
                      (list :components parts :locator-class 'workspace-relative))
                     ((or `("requests" ,_) `("connections" ,_) `("outbox" ,_)
                          `("inbox" ,_ ,(or "events" "threads") ,_)
                          `("inbox" ,_ ,(or "events" "threads") ,_ ,_))
                      (when (string-suffix-p "/" address)
                        (signal 'niwa-resource-error '("Workspace records have no trailing slash")))
                      (list :components parts :locator-class 'workspace-relative))
                     (_ (signal 'niwa-resource-error '("Unknown workspace resource; Read workspace://"))))))
                ('niwa
                 (let ((parts (niwa-resource--exact-components tail '("models" "quotas" "presets"))))
                   (pcase (car parts)
                     ((or 'nil "docs"))
                     ((or "presets" "quotas")
                      (when (or (cddr parts) (and (cdr parts) (string-suffix-p "/" address)))
                        (signal 'niwa-resource-error
                                (if (equal (car parts) "quotas")
                                    '("Expected niwa://quotas/ or niwa://quotas/BACKEND")
                                  '("Expected niwa://presets/ or niwa://presets/NAME")))))
                     ("models"
                      (when (or (cdddr parts) (and (cddr parts) (string-suffix-p "/" address)))
                        (signal 'niwa-resource-error '("Expected a backend or model"))))
                     (_ (signal 'niwa-resource-error '("Unknown catalog; Read niwa://"))))
                   (list :components parts
                         :dynamic-p (or (null (cdr parts))
                                        (and (equal (car parts) "models") (null (cddr parts)))
                                        (string-suffix-p "/" address)))))
                ('info
                 (let ((parts (niwa-resource--exact-components tail t)))
                   (when (or (cddr parts) (and parts (string-search "/" (car parts)))
                             (and (cdr parts) (string-suffix-p "/" address))
                             (equal (cadr parts) "*"))
                     (signal 'niwa-resource-error '("Select an Info manual or node; Read info://")))
                   (list :components parts :dynamic-p (null (cdr parts)))))
                ('tools
                 (let ((parts (niwa-resource--exact-components tail t)))
                   (when (or (cdr parts) (and parts (string-suffix-p "/" address)))
                     (signal 'niwa-resource-error '("Use one encoded name from tools://")))
                   (when (and parts (seq-intersection (split-string (car parts) "/") '("" "." "..") #'equal))
                     (signal 'niwa-resource-error '("Invalid tool name")))
                   (list :components parts :dynamic-p (null parts))))
                ('skill (niwa-resource--parse-skill-tail tail))
                ('artifact
                 (let ((parts (niwa-resource--exact-components tail)))
                   ;; Only this library needs its directory separator to
                   ;; distinguish the listing from the combined preview.
                   (when (and directory-p (equal (cdr parts) '("library" "sheet.png")))
                     (setq parts (append parts '(""))))
                   (list :components parts :dynamic-p (string-empty-p tail))))
                ('memory (niwa-resource--parse-memory-tail tail))
                ('mcp
                 (let ((parts (niwa-resource--exact-components tail t)))
                   (when (or (cddr parts) (and (cdr parts) (string-suffix-p "/" address)))
                     (signal 'niwa-resource-error
                             '("MCP address must name a server and at most one encoded URI")))
                   (list :components parts :dynamic-p (null (cdr parts)))))
                (_ (list :components (niwa-resource--parse-components tail)
                         :dynamic-p (string-empty-p tail)))))
             (components (plist-get specific :components))
             (fragment (plist-get fragment-data :fragment))
             (canonical-tail
              (cond
               ((eq scheme 'skill)
                (cond
                 ((plist-get specific :name)
                    (concat (niwa-resource-encode-component
                             (plist-get specific :name)) "@"
                            (plist-get specific :source-key)
                            (if components
                                (concat "/"
                                        (niwa-resource--canonical-components
                                         components))
                              "")))
                 (t "")))
               ((or (and (eq scheme 'artifact)
                         (member (cdr components) '(("library") ("elements") ("images") ("versions") ("discussions"))))
                    (and (eq scheme 'sessions)
                         (member (cdr components) '(("agents") ("tasks") ("history") ("schedules") ("attachments")
                                                    ("history" "turns")
                                                    ("executions") ("executions" "output"))))
                    (and (or (memq scheme '(niwa workspace memory)) (plist-get specific :working))
                         components (plist-get specific :dynamic-p)))
                (concat (niwa-resource--canonical-components components) "/"))
               (t (niwa-resource--canonical-components components))))
             (canonical (concat prefix canonical-tail
                                (if fragment-p
                                    (concat "#" (plist-get fragment-data :raw))
                                  "")))
             (class
              (or (plist-get specific :locator-class)
                  (cond
                   ((plist-get specific :dynamic-p) 'dynamic)
                   ((and (eq scheme 'sessions) (plist-get specific :working))
                    (if (equal (car components) "current") 'session-relative 'workspace-relative))
                   ((eq scheme 'artifact) 'workspace-relative)
                   (t 'exact)))))
        (list :scheme scheme
              :agent-path (plist-get specific :agent-path)
              :working (plist-get specific :working)
              :components components
              :name (plist-get specific :name)
              :source-key (plist-get specific :source-key)
              :fragment fragment
              :fragment-p fragment-p
              :pointer (and fragment-data
                            (plist-get fragment-data :tokens))
              :canonical canonical
              :locator-class class
              :dynamic-p (eq class 'dynamic))))))

(defun niwa-resource--root (scheme session)
  "Return the physical root for SCHEME and SESSION, without creating it."
  (if (eq scheme 'niwa)
      (file-name-concat niwa-resource--source-dir "docs")
    (let ((save-path (and session (niwa-session-save-path session))))
      (and save-path
           (pcase scheme
             ('sessions (file-name-concat save-path "local"))
             ('output (file-name-concat save-path "tool-results")))))))

(defconst niwa-resource-shared-work-address "workspace://work/"
  "Canonical address of the workspace's shared working files.")

(defun niwa-resource-work-shared-directory (workspace)
  "Return WORKSPACE's shared working directory without creating or probing it.
Resolution for access goes through `niwa-resource--work-location', which
also rejects symlink escapes."
  (when workspace
    (file-name-concat (niwa-workspace-root workspace)
                      ".niwa" "shared")))

(defvar niwa-resource--shared-accesses (make-hash-table :test #'equal)
  "Session tool accesses to shared working files in this Emacs.
Maps an expanded workspace root directory to a table from relative path to
a weak-keyed table of SESSION to its latest access `float-time'.")

(defun niwa-resource--record-shared-access (workspace relative session)
  "Record SESSION's tool access to shared RELATIVE in WORKSPACE.
This is evidence of use for shared-note processing, not an authority."
  (when-let* ((root (and workspace session (niwa-workspace-root workspace))))
    (let* ((key (file-name-as-directory (expand-file-name root)))
           (paths (or (gethash key niwa-resource--shared-accesses)
                      (puthash key (make-hash-table :test #'equal)
                               niwa-resource--shared-accesses)))
           (sessions (or (gethash relative paths)
                         (puthash relative (make-hash-table :test #'eq :weakness 'key)
                                  paths))))
      (puthash session (float-time) sessions))))

(defun niwa-resource-shared-accesses (workspace)
  "Return WORKSPACE's recorded shared-file accesses.
Each element is (RELATIVE . ACCESSES), ACCESSES being (SESSION . TIME) rows."
  (when-let* ((root (and workspace (niwa-workspace-root workspace)))
              (paths (gethash (file-name-as-directory (expand-file-name root))
                              niwa-resource--shared-accesses)))
    (let (rows)
      (maphash (lambda (relative sessions)
                 (let (accesses)
                   (maphash (lambda (session time) (push (cons session time) accesses)) sessions)
                   (when accesses (push (cons relative accesses) rows))))
               paths)
      rows)))

(defun niwa-resource-session-work-p (address)
  "Return non-nil if ADDRESS names a session-owned work descendant."
  (when (and (stringp address) (string-prefix-p "sessions://" address))
    (condition-case nil
        (let ((parsed (niwa-resource-parse-address address)))
          (and (memq (plist-get parsed :working) '(private plans))
               (cddr (plist-get parsed :components))))
      (niwa-resource-error nil))))

(defun niwa-resource--work-location (data)
  "Return the contained working directory and relative components for DATA."
  (let ((parts (plist-get data :components))
        (session (plist-get data :session)))
    (if (eq (plist-get data :working) 'shared)
        (cons (when-let* ((workspace (plist-get data :workspace)))
                (niwa-resource--safe-path (niwa-workspace-root workspace) '(".niwa" "shared")))
              (cdr parts))
      (let* ((plans (eq (plist-get data :working) 'plans))
             (write (eq (plist-get data :operation) 'apply-patch))
             (owner (cond
                     ((and session (equal (car parts) (niwa-session-session-id session))) session)
                     ((and plans session (not write))
                      (niwa-workspace-resource-plan-owner session (car parts)))
                     (t (signal 'niwa-resource-error '("Working files require their owning session")))))
             (save (if (niwa-session-p owner) (niwa-session-save-path owner) (plist-get owner :save-path))))
        (when plans
          (setf (plist-get data :plan-owner) owner)
          (when (and write (caddr parts))
            (niwa-resource--check-plan-draft owner (concat "local/plans/" (string-join (cddr parts) "/")))))
        (cons (niwa-resource--safe-path save (if plans '("local" "plans") '("local")))
              (cddr parts))))))

(defun niwa-resource--plan-state (owner)
  "Return (PUBLICATION . METADATA) for live or saved plan OWNER."
  (if (niwa-session-p owner)
      (cons (niwa-session-publication owner) (niwa-session-plan-metadata owner))
    (let ((publication (plist-get owner :publication)))
      (cons publication (and publication
                             (plist-get (niwa-session-persistence-load-sidecar
                                         (plist-get publication :sidecar))
                                        :plan-metadata))))))

(defun niwa-resource--plan-draft-p (owner logical)
  "Return non-nil when LOGICAL is OWNER's editable plan draft, not a snapshot.
OWNER is a live session or saved plist; LOGICAL is its `local/plans/' path.
Write authority, Emacs visits and saves share this predicate."
  (pcase-let ((`(,publication . ,metadata) (niwa-resource--plan-state owner)))
    (not (or (string-prefix-p "local/plans/accepted-" logical)
             (equal logical (plist-get metadata :accepted-path))
             (and (plist-get metadata :hash) (equal logical (plist-get metadata :path)))
             (assoc logical (plist-get publication :artifacts))))))

(defun niwa-resource--check-plan-draft (owner logical)
  "Signal that LOGICAL is immutable unless it is OWNER's plan draft."
  (unless (niwa-resource--plan-draft-p owner logical)
    (signal 'niwa-resource-error
            '("Managed plan snapshots are immutable; edit sessions://current/plans/draft.md instead"))))

(defun niwa-resource-check-plan-save (address path)
  "Signal like apply-patch when plan ADDRESS, visited as PATH, is a snapshot.
Publication can happen in any session or agent, and a resumed owner is a new
session, so find the live owner by ID or else read its saved publication."
  (let* ((parts (plist-get (niwa-resource-parse-address address) :components))
         (logical (concat "local/plans/" (string-join (cddr parts) "/")))
         (root (niwa-session-control-transfer-root-buffer-for-id (car parts)))
         (live (and root (buffer-local-value 'niwa--session root))))
    (niwa-resource--check-plan-draft
     (or live (list :publication (niwa-session-publication-read (string-remove-suffix logical path))))
     logical)))

(defun niwa-resource--plans (data)
  "List plan state or inspect authorized draft and publication bytes for DATA."
  (let* ((owner (plist-get data :plan-owner))
         (live (niwa-session-p owner))
         (state (niwa-resource--plan-state owner))
         (publication (car state))
         (metadata (cdr state))
         (operation (plist-get data :operation))
         (address (plist-get data :address))
         (relative (cddr (plist-get data :components)))
         (path (plist-get data :physical-path))
         (directory (or (not relative) (and path (file-directory-p path))))
         (prefix (concat "local/plans/" (when (and relative directory)
                                           (concat (string-join relative "/") "/"))))
         (published (append (mapcar #'car (plist-get publication :artifacts))
                            (delq nil (list (plist-get metadata :path) (plist-get metadata :accepted-path)))))
         (files (if directory
                    (sort (delete-dups
                           (append (niwa-resource--file-list path nil (plist-get (plist-get data :context) :preview-limit))
                                   (cl-loop for logical in published
                                            when (string-prefix-p prefix logical)
                                            collect (substring logical (length prefix))))) #'string-lessp)
                  (list (string-join relative "/"))))
         (base (if directory (concat (string-remove-suffix "/" address) "/") (file-name-directory address))))
    (unless (or directory (member (concat prefix (car files)) published) (and path (file-regular-p path)))
      (signal 'niwa-resource-unavailable '("Plan file unavailable")))
    (cl-labels
        ((body (file)
           (let ((logical (concat prefix file)))
             (cond
              ((member logical published)
               (decode-coding-string
                (if live (niwa-session-artifacts-read-artifact owner logical)
                  (niwa-session-artifacts--read-published-artifact publication logical)) 'utf-8-unix))
              (t
               (let ((draft (niwa-resource--safe-path (plist-get data :root)
                                                       (cddr (split-string logical "/" t)))))
                 (unless (and draft (file-regular-p draft))
                   (signal 'niwa-resource-unavailable '("Plan file unavailable")))
                 (with-temp-buffer (insert-file-contents draft) (buffer-string))))))))
      (cond
       ((not (eq operation 'read))
        (let* ((caller (plist-get data :session))
               (id (car (plist-get data :components)))
               (target (niwa-session-execution-target caller))
               (identity (niwa-execution-target-incarnation target)))
          (list :resource-search-base base
                :resource-search-visible-p
                (lambda ()
                  (and (eq target (niwa-session-execution-target caller))
                       (equal identity (niwa-execution-target-incarnation target))
                       (not (niwa-execution-target-incarnation-changed-p target))
                       (if (eq caller owner) (equal id (niwa-session-session-id caller))
                         (let ((now (niwa-workspace-resource-plan-owner caller id)))
                           (if live (eq now owner)
                             (and (not (niwa-session-p now))
                                  (equal (plist-get publication :head)
                                         (plist-get (plist-get now :publication) :head))))))))
                :resource-search-documents
                (mapcar (lambda (file)
                          (cons (if directory file (file-name-nondirectory file))
                                (if (eq operation 'glob) "" (body file)))) files))))
       ((not directory) (body (car files)))
       (t
        (format "%s plans: draft %s; acceptance: %s; execution: %s\n%s"
                (if live "Live" "Saved")
                (if (seq-some (lambda (file)
                                (let ((logical (concat prefix file)))
                                  (not (or (string-prefix-p "local/plans/accepted-" logical)
                                           (member logical published)))))
                              files)
                    "available" "none")
                (or (plist-get metadata :status) 'none)
                (or (plist-get (plist-get metadata :implementation-retry) :step)
                    (when (plist-get metadata :accepted-path)
                      (plist-get (plist-get metadata :selection) :execution)) 'none)
                (mapconcat (lambda (file)
                             (concat base (niwa-resource--canonical-components (split-string file "/" t))))
                           files "\n")))))))

(defun niwa-resource--docs-entries (directory address)
  "Return immediate packaged Markdown and directory links for DIRECTORY at ADDRESS."
  (cl-loop for path in (directory-files directory t directory-files-no-dot-files-regexp)
           for name = (file-name-nondirectory path)
           unless (or (file-symlink-p path) (niwa-resource--has-control-character-p name))
           when (or (file-directory-p path)
                    (and (string-suffix-p ".md" name) (file-regular-p path)))
           collect (concat address (niwa-resource-encode-component name)
                           (when (file-directory-p path) "/"))))

(defun niwa-resource--docs-listing (directory address)
  "List DIRECTORY one level below ADDRESS, promoting the installed index."
  (let ((entries (niwa-resource--docs-entries directory address))
        (index "niwa://docs/index.md"))
    (when (member index entries)
      (setq entries (cons (concat "Start here: " index) (delete index entries))))
    (if entries (string-join entries "\n")
      (format "No documentation entries under %s" address))))

(defconst niwa-resource--shared-identity "\\`[a-zA-Z0-9_-]\\{1,80\\}\\'"
  "Identity of a shared item, element, block or image.")

(defun niwa-resource--shared-shape-p (components)
  "Return non-nil when COMPONENTS name an `artifact://' resource.
Items have `versions/N' and `discussions/ID'.  Structured items also have
`view.png', `history', `elements/' and `images/' indexes and their
`elements/ID' and `images/KEY' leaves; an HTML artifact has `files', listing its
files, and `files/PATH', one file.  A board's `ID/library/' selects its
origin's libraries, sheets and item previews."
  (cl-flet ((id-p (value)
              (and (stringp value)
                   (string-match-p niwa-resource--shared-identity value)))
            (library-p (rest)
              (pcase rest
                ((or 'nil `(,_) '("sheet.png" "") `(,_ "sheet.png") `(,_ ,_ "view.png")) t))))
    (pcase components
      ('nil t)
      (`(,id) (id-p id))
      (`(,id ,(or "view.png" "discussions" "history" "versions" "elements" "images")) (id-p id))
      (`(,id "versions" ,n) (and (id-p id) (string-match-p "\\`[1-9][0-9]*\\'" n)))
      (`(,id "discussions" ,thread) (and (id-p id) (id-p thread)))
      (`(,id "library" . ,rest) (and (id-p id) (library-p rest)))
      (`(,id ,(or "elements" "images") ,name) (and (id-p id) (id-p name)))
      (`(,id "files" . ,path)
       (and (id-p id)
            (cl-every (lambda (part) (not (member part '("" "." ".."))))
                      path))))))

(defun niwa-resource-shared-file-p (components)
  "Return non-nil when `artifact://' COMPONENTS name an authored file."
  (and (equal (cadr components) "files") (cddr components) t))

(defun niwa-resource-remote-file (address)
  "Return (ID . FILE) when ADDRESS is artifact://ID/files/FILE, else nil.
FILE is relative to the artifact's directory.  Shape does not prove origin."
  (when (and (stringp address) (string-prefix-p "artifact://" address))
    (condition-case nil
        (let ((components (plist-get (niwa-resource-parse-address address) :components)))
          (when (and (niwa-resource-shared-file-p components)
                     (niwa-resource--shared-shape-p components))
            (cons (car components) (string-join (cddr components) "/"))))
      (niwa-resource-error nil))))

(defun niwa-resource--shared-available-p (components session)
  "Return non-nil when COMPONENTS resolve in SESSION's artifact catalog."
  (or (null components)
      (when-let* ((workspace (and session (niwa-session-workspace session)))
                  (kind (niwa-artifact-backend-kind workspace (car components))))
        (pcase (cadr components)
          ('nil t)
          ("files" (not (memq kind '(whiteboard document))))
          ((or "versions" "discussions")
           (when (niwa-artifact-backend-registered-p workspace (car components))
             (signal 'niwa-resource-error
                     '("Unsupported: versions and discussions of a remote artifact stay at its origin")))
           t)
          ("library" (eq kind 'whiteboard))
          (_ (memq kind '(whiteboard document)))))))

(defun niwa-resource-artifact-file-address (id file)
  "Return the address of authored FILE in artifact ID."
  (concat "artifact://" id "/files/"
          (mapconcat #'niwa-resource-encode-component (split-string file "/") "/")))

(defun niwa-resource--artifact-rows (session)
  "Return (ADDRESS ID DESCRIPTION KIND) rows for SESSION without probing origins."
  (let* ((workspace (niwa-session-workspace session))
         (print-escape-newlines t)
         (attached (niwa-session-attached-artifacts session)))
    (cl-loop for row in (niwa-artifact-backend-catalog workspace 'resources)
             for id = (plist-get row :id)
             for kind = (plist-get row :kind)
             for address = (concat "artifact://" id)
             collect
             (list address id
                   (format "%s\t%s %S · %s · %s · %s" address kind (plist-get row :title)
                           (cond ((plist-get row :remote)
                                  (format "remote (%s link)" (plist-get row :tier)))
                                 ((plist-get row :shared) "shared") (t "not shared"))
                           (if (member id attached) "attached" "not attached")
                           (if (memq kind '(whiteboard document)) "collaborative"
                             (concat "files: " address "/files"))) kind))))

(defun niwa-resource--mcp-servers ()
  "Return current MCP server metadata, or signal when mcp.el is absent."
  (unless (fboundp 'mcp-hub-get-servers)
    (signal 'niwa-resource-unavailable
            (list "MCP support is unavailable")))
  (or (mcp-hub-get-servers) nil))

(defun niwa-resource--mcp-server (name)
  "Return current MCP metadata for server NAME, or nil."
  (cl-find-if (lambda (server)
                (equal (plist-get server :name) name))
              (niwa-resource--mcp-servers)))

(defun niwa-resource--mcp-connection (name)
  "Return the current MCP connection for NAME, or nil."
  (and (boundp 'mcp-server-connections)
       (hash-table-p mcp-server-connections)
       (gethash name mcp-server-connections)))

(defun niwa-resource--mcp-address (server uri)
  "Return the canonical MCP address for SERVER and native URI URI."
  (concat "mcp://"
          (niwa-resource-encode-component server)
          "/"
          (niwa-resource-encode-component uri)))

(defun niwa-resource-mcp-extract-text (response)
  "Return concatenated text content from an MCP resource RESPONSE."
  (let ((contents (plist-get response :contents)))
    (string-join
     (delq nil
           (mapcar (lambda (content)
                     (let ((text (plist-get content :text)))
                       (and (stringp text) text)))
                   (if (vectorp contents)
                       (append contents nil)
                     contents)))
     "\n")))

(defun niwa-resource-text-document (address text)
  "Return TEXT, read at ADDRESS, as a search document of its read lines."
  (let ((lines (split-string (string-remove-suffix "\n" text) "\n"))
        (bytes 0) (line 0) spans)
    (dolist (value lines)
      (let ((end (+ bytes (string-bytes value) 1)))
        (push (vector bytes end (cl-incf line)) spans)
        (setq bytes end)))
    (list :address address :text text :lines (vconcat lines) :spans (vconcat (nreverse spans)))))

(defun niwa-resource--catalog-result (operation address rows empty-message)
  "Serve OPERATION at ADDRESS over (LINK NAME ...) ROWS, or EMPTY-MESSAGE.
glob matches names.  grep cites read lines but returns links for file hits."
  (if (eq operation 'glob) rows
    (let ((text (mapconcat (lambda (row)
                             (mapconcat (lambda (field)
                                          (replace-regexp-in-string "[[:cntrl:]]+" " " field))
                                        row "\t"))
                           rows "\n")))
      (if (eq operation 'grep)
          (let ((doc (niwa-resource-text-document address text)))
            (list :resource-search-documents (list (cons "catalog/entries" text))
                  :resource-search-maps
                  (list (cons "catalog/entries" (plist-put doc :links (vconcat (mapcar #'car rows)))))))
        (if rows text empty-message)))))

(defun niwa-resource--artifact-text (documents)
  "Search artifact DOCUMENTS, pairs of exact addresses and read text."
  (let (entries maps)
    (cl-loop for (address . text) in documents
             for name = (concat "artifact/" (file-name-nondirectory address))
             do (push (cons name text) entries)
             (push (cons name (niwa-resource-text-document address text)) maps))
    (list :resource-search-documents (nreverse entries) :resource-search-maps (nreverse maps))))

(defun niwa-resource--html-discussions (workspace components operation address)
  "Inspect WORKSPACE's HTML discussions at ADDRESS for COMPONENTS and OPERATION."
  (let* ((thread (caddr components))
         (rows (condition-case nil
                   (niwa-collaboration-discussions-artifact-rows
                    workspace (car components) thread (or thread (eq operation 'grep)))
                 (error (signal 'niwa-resource-unavailable '("Discussions unavailable"))))))
    (when (and thread (not rows))
      (signal 'niwa-resource-unavailable '("Discussion unavailable")))
    (cond
     ((eq operation 'grep)
      (niwa-resource--artifact-text
       (cl-loop for (key _summary text) in rows
                collect (cons (if thread address (concat address key)) text))))
     (thread (caddar rows))
     (t (niwa-resource--catalog-result
         operation address (cl-loop for (key summary) in rows collect (list (concat address key) key summary))
         "No discussions.")))))

(defun niwa-resource--artifact-versions (session components operation address)
  "Inspect SESSION's saved versions at ADDRESS for COMPONENTS and OPERATION."
  (let* ((workspace (niwa-session-workspace session))
         (id (car components))
         (number (caddr components))
         (structured (memq (niwa-artifact-backend-kind workspace id) '(whiteboard document))))
    (cond
     ((and number structured) (list :shared-view components))
     (number
      (let ((text (condition-case nil
                      (niwa-artifact-store-file-text
                       (niwa-session-control-fs-read-file
                        (niwa-artifact-store-version-path workspace id (string-to-number number)) 'no-conversion))
                    (error (signal 'niwa-resource-unavailable '("Saved version unavailable"))))))
        (unless text (signal 'niwa-resource-unavailable '("Saved version is not text")))
        (if (eq operation 'grep) (niwa-resource--artifact-text (list (cons address text))) text)))
     (t
      (let* ((versions (reverse (niwa-artifact-store-versions workspace id)))
             (writers (and (not (eq operation 'glob)) (seq-some (lambda (v) (plist-get v :session)) versions)
                           (plist-get (niwa-workspace-resource-execute 'glob 'sessions nil session nil) :rows))))
        (niwa-resource--catalog-result
         operation address
         (cl-loop for entry in versions
                  for n = (number-to-string (plist-get entry :n))
                  for writer = (plist-get entry :session)
                  for link = (car (cl-find writer writers :key #'cadr :test #'equal))
                  collect (list (concat address n) n (if structured "saved structured state" "saved primary file")
                                (format-time-string "%FT%TZ" (plist-get entry :time) t)
                                (format "%d bytes" (plist-get entry :bytes)) (or link "")))
         "No saved versions."))))))

(defun niwa-resource--mcp-list-result (operation address server-info)
  "Return OPERATION on catalog ADDRESS for SERVER-INFO, or servers if nil."
  (let* ((server (plist-get server-info :name))
         (items (if server (plist-get server-info :resources)
                  (sort (niwa-resource--mcp-servers)
                        :key (lambda (item) (plist-get item :name)) :lessp #'string<)))
         (rows (mapcar
                (lambda (item)
                  (let ((name (or (plist-get item :name) ""))
                        (uri (plist-get item :uri)))
                    (unless (niwa-resource-opaque-component-p (if server uri name))
                      (signal 'niwa-resource-unavailable '("Invalid MCP catalog locator")))
                    (if server
                        (list (niwa-resource--mcp-address server uri) name
                              (or (plist-get item :description) "") uri)
                      (list (concat "mcp://" (niwa-resource-encode-component name)) name
                            (symbol-name (or (plist-get item :status) 'unknown))))))
                items)))
    (niwa-resource--catalog-result
     operation address rows
     (if server (format "No MCP resources advertised by %s" server)
       "No MCP servers configured"))))

(defun niwa-resource--mcp-read (server uri)
  "Read URI from connected MCP SERVER using the mention contract."
  (let ((connection (niwa-resource--mcp-connection server)))
    (unless connection
      (signal 'niwa-resource-unavailable
              (list (format "No active MCP connection to %s" server))))
    (condition-case err
        (let* ((response (mcp-read-resource connection uri))
               (text (niwa-resource-mcp-extract-text response)))
          (if (string-empty-p text)
              (format "%s (%s)"
                      (if (seq-empty-p (plist-get response :contents))
                          "MCP resource returned no content"
                        "MCP resource returned no text; this Read surface exposes text content only")
                      (niwa-resource--mcp-address server uri))
            text))
      (error
       (signal 'niwa-resource-unavailable
               (list (format "MCP resource read failed: %s"
                             (error-message-string err))))))))

(defun niwa-resource--agent-record (path session)
  "Return retained agent record for canonical PATH in SESSION."
  (when session
    (cdr (assoc path (niwa-session-agent-registry session)))))

(defun niwa-resource--history-list-result (session)
  "List SESSION's root and retained conversation histories in path order."
  (let* ((base (niwa-resource--logical-address 'sessions (list (niwa-session-session-id session) "history")))
         (entries
         (cl-loop for entry in
                  (plist-get
                   (niwa-resource-completion-metadata
                    (list :session session) 'history)
                   :agents)
                  for item = (plist-get entry :item)
                  for path = (plist-get item :path)
                  when (plist-get entry :history-p)
                  collect (format "%s%s\t%s\tready" base path (or (plist-get item :role) "default")))))
    (when (niwa-session-save-path session)
      (push (concat base "/turns/\troot exchanges") entries))
    (if entries
        (string-join (sort entries #'string-lessp) "\n")
      "No conversation histories")))

(defconst niwa-resource--json-null
  (make-symbol "niwa-resource-json-null")
  "Sentinel for a parsed JSON null value.")

(defconst niwa-resource--json-false
  (make-symbol "niwa-resource-json-false")
  "Sentinel for a parsed JSON false value.")

(defconst niwa-resource--json-missing
  (make-symbol "niwa-resource-json-missing")
  "Sentinel for a missing JSON Pointer value.")

(defun niwa-resource--json-parse (payload)
  "Parse complete JSON PAYLOAD with sentinels for null, false, and missing."
  (condition-case err
      (json-parse-string
       payload :object-type 'alist :array-type 'array
       :null-object niwa-resource--json-null
       :false-object niwa-resource--json-false)
    (error
     (signal 'niwa-resource-unavailable
             (list (format "Agent result is not valid JSON; Read without a JSON pointer to inspect the full result: %s"
                           (error-message-string err)))))))

(defun niwa-resource--json-pointer-value (value tokens)
  "Return VALUE selected by decoded RFC 6901 TOKENS, or signal missing."
  (let ((current value))
    (dolist (token tokens current)
      (setq current
            (cond
             ((and (listp current)
                   (or (null current)
                       (consp (car current))))
              (let ((entry (or (assoc token current)
                               (and (stringp token)
                                    (assoc (intern-soft token) current)))))
                (if entry (cdr entry) niwa-resource--json-missing)))
             ((vectorp current)
              (if (string-match-p "\\`\\(?:0\\|[1-9][0-9]*\\)\\'" token)
                  (let ((index (string-to-number token)))
                    (if (< index (length current))
                        (aref current index)
                      niwa-resource--json-missing))
                niwa-resource--json-missing))
             (t niwa-resource--json-missing)))
      (when (eq current niwa-resource--json-missing)
        (signal 'niwa-resource-unavailable
                (list (format "JSON Pointer component is missing: %s" token)))))))

(defun niwa-resource--json-render (value &optional nested)
  "Render parsed JSON VALUE as readable scalar or deterministic JSON.
When NESTED in an array or object, retain JSON string quoting."
  (cond
   ((eq value niwa-resource--json-null) "null")
   ((eq value niwa-resource--json-false) "false")
   ((eq value t) "true")
   ((stringp value)
    (if nested (json-serialize value) value))
   ((numberp value) (number-to-string value))
   ((vectorp value)
    (concat "["
            (string-join
             (mapcar (lambda (item) (niwa-resource--json-render item t))
                     (append value nil)) ",")
             "]"))
   ((listp value)
    (concat "{"
            (string-join
             (mapcar (lambda (entry)
                       (format "%s:%s"
                               (json-serialize (symbol-name (car entry)))
                               (niwa-resource--json-render (cdr entry) t)))
                     (sort (copy-sequence value)
                           (lambda (left right)
                             (string-lessp (car left) (car right)))))
             ",")
            "}"))
   (t (json-serialize (format "%s" value)))))

(defun niwa-resource--agent-read (record parsed id)
  "Return settled RECORD payload or active-turn status for PARSED session ID."
  (let ((settled (and record
                      (niwa-agent-control-settled-result record))))
    (cond
     ((and record
           (niwa-agent-control-active-activity-p
            (niwa-agent-record-activity record)))
      (let ((path (substring (plist-get parsed :agent-path) 1))
            (history-p (or (buffer-live-p
                            (niwa-agent-record-conversation-buffer record))
                           (niwa-agent-record-conversation-location record))))
        (list :resource-status 'not-ready
              :result
              (format "NOT READY: sessions://%s/agents/%s has an active turn (%s); wait for completion.\n%s"
                      (niwa-resource-encode-component id) path (niwa-agent-record-activity record)
                      (if history-p
                          (format "Inspect progress with read(file_path=\"sessions://%s/history/%s\")."
                                  (niwa-resource-encode-component id) path)
                        "Conversation history is not yet available.")))))
     ((not settled)
      (signal 'niwa-resource-unavailable
              '("Retained agent has no settled result; its idle record is unavailable")))
     (t
      (let ((payload (plist-get settled :payload)))
        (if (not (plist-get parsed :fragment-p))
            payload
          (let* ((value (niwa-resource--json-parse payload))
                 (selected (niwa-resource--json-pointer-value
                            value (plist-get parsed :pointer))))
            (niwa-resource--json-render selected))))))))

(defun niwa-resource--history-hydrate (record session)
  "Load only RECORD's conversation from SESSION for history inspection.
Use the live root's context when available; otherwise use a temporary read-only
context.  Other retained agents and their activity remain untouched."
  (let* ((live (niwa-session-root-buffer session))
         (temporary (not (buffer-live-p live)))
         (root-buffer (if temporary
                          (generate-new-buffer " *niwa-resource-history-root*")
                        live)))
    (unwind-protect
        (progn
          (when temporary
            (with-current-buffer root-buffer
              (niwa--transcript-org-mode)
              (setq-local niwa--session session)
              (setq-local niwa--workspace (niwa-session-workspace session))))
          (niwa-agent-persistence-ensure-conversation
           session record root-buffer
           (or temporary (buffer-local-value 'niwa-session--read-only-mode root-buffer))))
      (when (and temporary (buffer-live-p root-buffer))
        (kill-buffer root-buffer)))))

(defun niwa-resource--history-read (record session)
  "Return concise Markdown for RECORD, or SESSION's root when RECORD is nil."
  (let ((buffer (if record
                    (niwa-agent-record-conversation-buffer record)
                  (and session (niwa-session-root-buffer session)))))
    (when (and record (not (buffer-live-p buffer)))
      (setq buffer (niwa-resource--history-hydrate record session)))
    (unless (buffer-live-p buffer)
      (signal 'niwa-resource-unavailable
              (list "Root conversation is unavailable")))
    (niwa-agent-conversation-project-history buffer session)))

(defun niwa-resource-conversation-document (address text)
  "Map a conversation's TEXT to its concrete ADDRESS for grep."
  (let ((name "history/conversation"))
    (list :address address :resource-search-documents (list (cons name text))
          :resource-search-maps (list (cons name (niwa-resource-text-document address text))))))

(defun niwa-resource--session-history (session components operation deferred)
  "Inspect SESSION's conversation COMPONENTS for OPERATION.
DEFERRED delivery requires a fresh proof even for an unsaved root."
  (let* ((path (cddr components))
         (own (equal (car components) (niwa-session-session-id session)))
         (address (niwa-resource--logical-address
                   'sessions (if path components (append components '("root"))))))
    (cond
     ((and (not own) (cdr path) (not (equal (car path) "turns")))
      (signal 'niwa-resource-unavailable '("Agent conversation unavailable")))
     ((or (equal (car path) "turns") (not own)
          (and (not (cdr path)) (or path (eq operation 'grep))
               (or (niwa-session-forked-from-session-id session)
                   (and (eq operation 'grep) (niwa-session-save-path session) (niwa-session-prompt-index session))
                   (> (or (niwa-session-current-segment session) 1) 1))))
      (list :history-workspace (or (niwa-session-workspace (niwa-session-audit-target session))
                                   (signal 'niwa-resource-unavailable '("Saved history requires a workspace")))
            :history-components components :history-caller session :history-root address))
     ((and (not path) (eq operation 'read)) (niwa-resource--history-list-result session))
     ((and deferred (not (cdr path)))
      (list :history-workspace (niwa-session-workspace (niwa-session-audit-target session))
            :history-caller session :history-root address :history-live-only t))
     (t
      (let* ((record (when (cdr path)
                       (or (niwa-resource--agent-record (concat "/" (string-join path "/")) session)
                           (signal 'niwa-resource-unavailable '("Agent conversation unavailable")))))
             (text (niwa-resource--history-read record session)))
        (if (eq operation 'grep) (niwa-resource-conversation-document address text) text))))))

(defun niwa-resource--skill-row (skill)
  "Describe SKILL on one searchable catalog line."
  (delq nil
        (list (niwa-resource--skill-address skill) (niwa-skill-name skill)
              (when-let* ((origin (niwa-resource--skill-origin skill)))
                (format "[%s]" origin))
              (niwa-skill-display-name skill)
              (when (niwa-skill-path-patterns skill)
                (if (niwa-skill-active-p skill) "[path-scoped]" "[dormant path-scoped]"))
              (unless (and (niwa-skill-model-invocable-p skill)
                           (niwa-skill-effective-model-invocable-p skill))
                "[read to use]")
              (niwa-skill-description skill))))

(defun niwa-resource--skill-list-result (session operation)
  "Return SESSION's skill catalog for OPERATION."
  (when session
    (niwa-skills-ensure-fresh
     (if (eq session (bound-and-true-p niwa--session))
         (current-buffer)
       (niwa-session-root-buffer session))
     session))
  (let ((seen (make-hash-table :test #'equal)) rows)
    (dolist (skill (and session (niwa-session-skills session)))
      (when-let* ((file (niwa-skill-source-file skill))
                  ((niwa-skills-skill-enabled-p skill))
                  (key (niwa-resource--skill-source-key file))
                  ((not (gethash key seen))))
        (puthash key t seen)
        (push (niwa-resource--skill-row skill) rows)))
    (niwa-resource--catalog-result operation "skill://" (sort rows :key #'car :lessp #'string<)
                                   "No discoverable skills")))

(defun niwa-resource--memory-target (target)
  "Return a canonical relative memory TARGET, or nil for an invalid link."
  (save-match-data
    (condition-case nil
        (niwa-resource--canonical-components
         (niwa-resource--parse-components (string-remove-prefix "./" target)))
      (niwa-resource-error nil))))

(defconst niwa-resource-memory-index-row-regexp
  (rx string-start
      (group "- [" (* (or (seq "\\" nonl) (not (any "]" "\\" "\n")))) "](")
      (group (+ (not (any ")" "\n")))) ")" (or " - " ": ") (+ nonl) string-end)
  "Memory index row with the link prefix in group 1 and target in group 2.
Callers validate destinations separately from the shared row syntax.")

(defun niwa-resource-memory-discovery-links (body)
  "Return the linked titles from index BODY, independent of its root address."
  (let (links)
    (dolist (line (split-string body "\n"))
      (when-let* (((string-match niwa-resource-memory-index-row-regexp line))
                  (raw (match-string 2 line))
                  ((string-match-p "\\`[^#?:]+\\.md\\'" raw))
                  (target (niwa-resource--memory-target raw)))
        (push (concat "\n" (match-string 1 line) target ")") links)))
    (apply #'concat (nreverse links))))

(defun niwa-resource-memory-discovery (root links)
  "Render resolved ROOT with preformatted LINKS or an `unavailable' notice."
  (concat "### " (plist-get root :label)
          (when-let* ((key (plist-get root :address-key)))
            (format ": memory://%s/" key))
          (if (eq links 'unavailable) "\nIndex currently unavailable." links)))

(defun niwa-resource--memory-index (root base)
  "Render ROOT's index with topic links relative to source address BASE."
  (let ((file (plist-get root :file))
        (heading (format "### %s: %s\n" (plist-get root :label) base)))
    (concat
     heading
     (cond
      ((not (niwa-resource-within-root-p file (plist-get root :dir)))
       "Index unavailable.")
      ((not (file-exists-p file)) "No MEMORY.md yet.")
      ((not (and (file-regular-p file) (file-readable-p file))) "Index unavailable.")
      (t
       (with-temp-buffer
         (insert-file-contents file)
         (while (re-search-forward "\\](\\([^)#?:\n]+\\.md\\))" nil t)
           (when-let* ((target (niwa-resource--memory-target (match-string 1))))
             (replace-match (concat base target) t t nil 1)))
         (concat base "MEMORY.md " (niwa-system--memory-updated-header file)
                 "\n" (buffer-string))))))))

(defun niwa-resource--memory-search-roots (roots)
  "Return exact search helper roots for the visible memory ROOTS.

Configured roots whose directory does not exist are excluded, matching
the union index read, which already tolerates missing roots."
  (mapcar
   (lambda (root)
     (list :path (plist-get root :dir)
           :address-prefix
           (concat "memory://" (plist-get root :address-key))
           :label (plist-get root :label)))
   (cl-remove-if-not
    (lambda (root) (and (plist-get root :address-key) (file-directory-p (plist-get root :dir))))
    roots)))

(defun niwa-resource--file-links (address files)
  "List FILES as encoded descendants of ADDRESS."
  (let ((base (concat (string-remove-suffix "/" address) "/")))
    (mapconcat (lambda (file)
                 (concat base (niwa-resource--canonical-components (file-name-split file))))
               files "\n")))

(defun niwa-resource--execute-logical (data options async)
  "Execute virtual resource DATA using OPTIONS, deferring delivery for ASYNC."
  (ignore options)
  (let* ((scheme (plist-get data :scheme))
         (operation (plist-get data :operation))
         (parsed (plist-get data :parsed))
         (components (plist-get data :components))
         (session (plist-get data :session))
         (context (plist-get data :context))
         (root (plist-get data :root)))
    (pcase (if (eq (plist-get data :working) 'shared) 'shared-work (or (plist-get data :working) scheme))
      ('plans (niwa-resource--plans data))
      ((or 'private 'shared-work)
       (let* ((address (plist-get data :address))
              (exists (and root (file-directory-p root)))
              (shared (eq (plist-get data :working) 'shared))
              (empty (if shared
                         "No shared working files yet."
                       (format "No working files found under %s" address))))
         (if (eq operation 'read)
             (cond
              ((not exists) empty)
              (shared (niwa-working-note-files-listing root address))
              ((when-let* ((files (seq-remove (lambda (file) (string-prefix-p "plans/" file))
                                             (niwa-resource--file-list root nil (plist-get context :preview-limit)))))
                 (niwa-resource--file-links address files)))
              (t empty))
           (list :resource-search-roots (and exists (list (list :path root :address address)))
                 :empty-result empty))))
      ((guard (plist-get data :output-p))
       (let ((entries (if (and root (file-remote-p root))
                          (sort (mapcar #'car (niwa-session-output-entries session)) #'string<)
                        (niwa-resource--file-list root "" (plist-get context :preview-limit))))
             (base (plist-get data :address)))
         (cond
          ((not (eq operation 'read))
           (list :resource-search-roots nil :empty-result (format "No persisted tool results found under %s." base)))
          (entries (niwa-resource--file-links base entries))
          (t (format "No persisted tool results found under %s." base)))))
      ('info (niwa-resource-info-result data))
      ('niwa
       (pcase (car components)
         ("quotas" (list :quota (cadr components)))
         ("docs" (niwa-resource--docs-listing (plist-get data :physical-path)
                                              (plist-get data :address)))
         ("models" (niwa-model-resource-execute data options))
         ("presets" (niwa-preset-resource-execute data options))
         (_ (concat "niwa://docs/ - Installed Markdown documentation and packaged manuals, not live tool contracts."
                    "\nniwa://models/ - Configured models, capabilities and observed readiness."
                    "\nniwa://presets/ - Registered presets and prospective chat defaults."
                    (when (and session (niwa-tool-usage-available-p))
                      "\nniwa://quotas/ - Fetch fresh account-wide subscription quotas for all supported backends; append an encoded backend name for one.")))))
      ('skill
       (if (null (plist-get data :source-file))
           (let ((catalog (niwa-resource--skill-list-result session operation)))
             (if (plist-get context :limited-read)
                 (concat "Inspection lists descriptions only; opening skill sources requires ordinary read.\n"
                         catalog)
               catalog))
         (signal 'niwa-resource-unavailable
                 (list "Internal resource error: skill file reached discovery execution"))))
      ((guard (and (eq scheme 'workspace) (equal (car components) "notes")))
       (niwa-note-resource-execute operation (cdr components) session))
      ((and 'workspace (guard (equal components '("history"))))
       (list :history-workspace (niwa-session-workspace (niwa-session-audit-target session))
             :history-caller session :history-allowed-ids (niwa-coordination-external-task-ids session)))
      ((and 'sessions (guard (equal (cadr components) "attachments")))
       (unless (and session (equal (car components) (niwa-session-session-id session))
                    (niwa-resource-root-caller-p context))
         (signal 'niwa-resource-unavailable '("Attachment unavailable")))
       (list :history-workspace (niwa-session-workspace session) :history-components components
             :history-caller session :history-root (plist-get data :address)))
      ((and 'sessions (guard (equal (cadr components) "history")))
       (let ((result (niwa-resource--session-history
                      session components operation (or async (plist-get context :visit)))))
         (if (and (listp result) (plist-get result :history-caller)
                  (niwa-resource-root-caller-p context))
             (plist-put result :attachment-links t)
           result)))
      ((or 'workspace 'sessions)
       (if (plist-get parsed :agent-path)
           (niwa-resource--agent-read (plist-get data :record) parsed (car components))
         (niwa-workspace-resource-execute operation scheme components session context)))
      ('tools
       (let ((entries (niwa-tools-resource-entries context (car components))))
         (cond
          (components
           (or (cdar entries)
               (signal 'niwa-resource-unavailable
                       '("Tool unavailable to this caller; read tools:// for current contracts"))))
          ((eq operation 'glob)
           (cl-loop for (name . _) in entries
                    collect (list (niwa-resource--logical-address 'tools (list name)) name)))
          ((eq operation 'grep)
           (list :resource-search-documents entries
                 :resource-search-visible-p
                 (lambda () (equal entries (niwa-tools-resource-entries context)))))
          (entries
           (concat "Live callable tools; Read a link for its contract.\n"
                   (mapconcat (lambda (entry)
                                (concat (niwa-resource--logical-address 'tools (list (car entry)))
                                        " " (cdr entry)))
                              entries "\n")))
          (t "No callable tools for this caller."))))
      ((and 'memory (guard (equal (car components) "journal")))
       (let* ((components (cdr components))
              (workspace (niwa-resource--workspace context session))
              (workspace-root (and workspace (niwa-workspace-root workspace))))
         (unless workspace-root
           (signal 'niwa-resource-unavailable '("Journal requires a workspace")))
         (condition-case err
             (let ((entries (if components
                                (list (niwa-journal-store-read
                                       workspace-root (car components)))
                              (niwa-journal-store-entries workspace-root))))
               (setq entries (seq-filter #'niwa-journal-store-recall-p entries))
               (when (and components (null entries))
                 (signal 'niwa-journal-store-invalid
                         '("Journal entry has expired from ordinary recall")))
               (if (eq operation 'read)
                   (if components
                       (plist-get (car entries) :text)
                     (if entries
                         (mapconcat
                          (lambda (entry)
                            (concat "memory://journal/"
                                    (niwa-resource-encode-component
                                     (plist-get entry :file))))
                          entries "\n")
                       "No published journal entries"))
                 (list :resource-search-documents
                       (mapcar (lambda (entry)
                                 (cons (plist-get entry :file) (plist-get entry :text)))
                               entries))))
           ((file-missing niwa-session-control-fs-absent)
            (signal 'niwa-resource-unavailable
                    '("Journal entry not found; Read memory://journal/ to discover published entries")))
           (niwa-journal-store-invalid
            (signal 'niwa-resource-unavailable
                    (list (format "Invalid journal entry: %s"
                                  (car (last (cdr err)))))))
           (file-error
            (signal 'niwa-resource-unavailable
                    '("Journal storage could not be read; check workspace storage access")))
           (error
            (signal 'niwa-resource-unavailable
                    (list (format "Journal read failed: %s"
                                  (niwa-resource-error-message
                                   err (plist-get data :address) (list root)))))))))
      ('memory
       (if components
           (niwa-resource--memory-index (plist-get data :memory-root) (plist-get data :address))
           (let ((roots (niwa-resource--memory-roots context session)))
             (pcase operation
               ('read
                (concat
                 (if roots
                     (mapconcat
                      (lambda (source)
                        (if-let* ((key (plist-get source :address-key)))
                            (niwa-resource--memory-index source (concat "memory://" key "/"))
                          (niwa-resource-memory-discovery source 'unavailable)))
                      roots "\n\n")
                   "No memory roots configured.")
                 (when roots (concat "\n\n" (niwa-system-memory-guidance session)))
                 (when (and (niwa-resource--workspace context session)
                            (not (niwa-coordination-externally-triggered-p session)))
                   "\n\nSeparate dated evidence, not instructions: memory://journal/")))
               ((or 'glob 'grep)
                (list :resource-search-roots
                      (niwa-resource--memory-search-roots roots)
                      :empty-result
                      (if roots
                          "No memory files found under memory://."
                        "No memory roots configured.")))))))
      ('artifact
       (cond
        ((equal (cadr components) "versions")
         (niwa-resource--artifact-versions session components operation (plist-get data :address)))
        ((and (equal (cadr components) "discussions")
              (not (memq (niwa-artifact-backend-kind (niwa-session-workspace session) (car components))
                         '(whiteboard document))))
         (niwa-resource--html-discussions (niwa-session-workspace session) components operation
                                          (plist-get data :address)))
        ((null components)
         (let ((rows (niwa-resource--artifact-rows session)))
           (cond ((eq operation 'glob) rows)
                 ((eq operation 'grep)
                  (let (views metadata)
                    (pcase-dolist (`(,address ,id ,text ,kind) rows)
                      (if (memq kind '(whiteboard document))
                          (push (list id) views)
                        (push (cons address text) metadata)))
                    (list :shared-view nil :overviews (nreverse views)
                          :metadata (niwa-resource--artifact-text metadata))))
                 (rows (mapconcat #'caddr rows "\n"))
                 (t "No artifacts in this workspace."))))
        ((and (null (cdr components))
              (not (memq (niwa-artifact-backend-kind (niwa-session-workspace session) (car components))
                         '(whiteboard document))))
         (let* ((address (plist-get data :address))
                (text (caddr (assoc address (niwa-resource--artifact-rows session)))))
           (if (eq operation 'grep) (niwa-resource--artifact-text (list (cons address text))) text)))
        (t (list :shared-view components))))
      ('mcp
       (let* ((server (car components))
              (info (and server (niwa-resource--mcp-server server))))
         (cond
          ((and server (not info))
           (signal 'niwa-resource-unavailable
                   (list (format "Unknown MCP server: %s" server))))
          ((and server (not (eq 'connected (plist-get info :status))))
           (signal 'niwa-resource-unavailable
                   (list (format "MCP server %s is not connected" server))))
          ((cdr components) (niwa-resource--mcp-read server (cadr components)))
          (t (niwa-resource--mcp-list-result operation (plist-get data :address) info)))))
      (_ (signal 'niwa-resource-error
                 (list "Internal resource error: unknown provider"))))))

(defun niwa-resource-within-root-p (path root)
  "Return non-nil when PATH resolves beneath ROOT, including ROOT itself.
This is an authorization answer, so on a remote target every symlink
and truename probe bypasses the TRAMP attribute cache: a stale cached
answer must not admit a path that has since been swapped."
  (when (and (stringp path) (stringp root))
    (let* ((remote-file-name-inhibit-cache t)
           (root (file-name-as-directory (expand-file-name root)))
           (path (expand-file-name path))
           (relative (file-relative-name path root))
           (cursor root)
           (symlink-p (niwa-resource--root-symlink-p root))
           (lexical-p (not (or (equal relative "..")
                               (string-prefix-p
                                (file-name-as-directory "..") relative)))))
      (dolist (component (split-string relative "/" t))
        (setq cursor (expand-file-name component cursor))
        (when (file-symlink-p cursor)
          (setq symlink-p t)))
      (and lexical-p
           (not symlink-p)
           ;; apply-patch may be the first operation that creates the target.
           ;; Keep lexical containment as the authority while it is absent,
           ;; and prove canonical containment whenever both sides exist.
           (or (not (and (file-directory-p root) (file-exists-p path)))
               (let* ((true-root (file-name-as-directory
                                  (file-truename root)))
                      (true-path (file-truename path)))
                 (or (equal (directory-file-name true-root)
                            (directory-file-name true-path))
                     ;; `file-in-directory-p' compares root attributes twice;
                     ;; an unrelated sibling write can change its timestamps.
                     (string-prefix-p true-root true-path))))))))

(defun niwa-resource--skill-physical-path (skill root components)
  "Return the contained source or package path for SKILL.

COMPONENTS are relative to the selected skill package.  The source file is
checked through the same containment seam as package descendants rather
than trusting the discovery record's pathname."
  (if components
      (niwa-resource--safe-path root components)
    (niwa-resource--safe-path
     root
     (split-string (file-relative-name
                    (niwa-skill-source-file skill) root)
                   "/" t))))

(defun niwa-resource--check-memory-access (session components operation)
  "Check SESSION's authority for memory OPERATION on COMPONENTS."
  (cond
   ((equal (car components) "journal")
    (when (eq operation 'apply-patch)
      (signal 'niwa-resource-error '("Journal evidence is read-only")))
    (when (niwa-coordination-externally-triggered-p session)
      (signal 'niwa-resource-error '("Journal unavailable in Inbox-triggered tasks"))))
   ((and (eq operation 'apply-patch) (niwa-coordination-externally-triggered-p session))
    (signal 'niwa-resource-error '("Memory is read-only in Inbox-triggered tasks")))))

(defun niwa-resource--refresh-data (data)
  "Re-resolve DATA's prepared locator against current session authority.

The authored address is not reparsed.  Session-relative roots, selected
skill sources, retained agent records, and memory roots are looked up again
before an authorized handler receives a backing path or virtual record."
  (let* ((scheme (plist-get data :scheme))
         (components (plist-get data :components))
         (session (plist-get data :session))
         (context (plist-get data :context))
         (operation (plist-get data :operation))
         root physical)
    ;; Availability belongs to the current authority, not to the first
    ;; discovery result captured by preparation.
    (setq data (plist-put data :unavailable-p nil))
    (when (eq scheme 'memory)
      (niwa-resource--check-memory-access session components operation))
    (cond
     ((plist-get data :working)
      (pcase-let ((`(,owner . ,relative) (niwa-resource--work-location data)))
        (setq root owner
              physical (niwa-resource--safe-path owner relative))))
     ((plist-get data :output-p)
      (let ((handle (nthcdr 3 components)))
        (if (or (not session) (not (equal (car components) (niwa-session-session-id session)))
                (niwa-execution-spool-private-p (string-join handle "/"))
                (and (equal (car handle) "logs") (string-suffix-p ".log.gz" (car (last handle)))))
            (setq data (plist-put data :unavailable-p t))
          (setq root (niwa-resource--root 'output session)
                physical (niwa-resource--safe-path root handle))
          (when (and handle (not physical)) (setq data (plist-put data :unavailable-p t))))))
     ((eq scheme 'niwa)
      (when (equal (car components) "docs")
        (setq root (niwa-resource--root scheme nil)
              physical (niwa-resource--safe-path root (cdr components)))
        (let ((directory (file-directory-p physical)))
          ;; Accept a missing collection slash only at preparation, before authorization.
          (when (and directory (not (plist-get data :dynamic-p))
                     (not (plist-member data :physical-path)))
            (let ((address (concat (plist-get data :address) "/")))
              (setq data (plist-put data :address address)
                    data (plist-put data :canonical address)
                    data (plist-put data :dynamic-p t)
                    data (plist-put data :locator-class 'dynamic))))
          (unless (if (plist-get data :dynamic-p) directory
                    (and (string-suffix-p ".md" physical) (file-regular-p physical)))
            (setq data (plist-put data :unavailable-p t))))))
     ((eq scheme 'skill)
      (unless (plist-get data :dynamic-p)
        (let ((skill (niwa-resource--skill-for-digest
                      (plist-get data :source-key) session)))
          (if (not skill)
              (setq data (plist-put data :unavailable-p t))
            (let ((source-file (niwa-skill-source-file skill)))
              (setq root (niwa-resource--skill-root skill)
                    data (plist-put data :source-file source-file)
                    physical
                    (if (memq operation '(glob grep))
                        (niwa-resource--safe-path root components)
                      (niwa-resource--skill-physical-path
                       skill root components)))
              (unless (and (file-regular-p source-file)
                           (file-directory-p root)
                           (if (eq operation 'read)
                               (file-regular-p physical)
                             (file-exists-p physical)))
                (setq data (plist-put data :unavailable-p t))))))))
     ((plist-get (plist-get data :parsed) :agent-path)
      (let ((record (and session (equal (niwa-session-session-id session) (car components))
                         (niwa-resource--agent-record
                          (plist-get (plist-get data :parsed) :agent-path) session))))
        (setq data (plist-put data :record record))
        (unless record (setq data (plist-put data :unavailable-p t)))))
     ((and (eq scheme 'memory) (equal (car components) "journal"))
      (if-let* ((workspace (niwa-resource--workspace context session)))
          (progn
            (setq root (niwa-journal-store-directory (niwa-workspace-root workspace)))
            (niwa-resource--safe-path root (cdr components)))
        (setq data (plist-put data :unavailable-p t))))
     ((eq scheme 'memory)
      (when components
        (let ((memory-root
               (niwa-resource--memory-root-for-key
                (car components) context session)))
          (if (not memory-root)
              (setq data (plist-put data :unavailable-p t))
            (setq root (plist-get memory-root :dir)
                  physical (niwa-resource--safe-path
                            root (cdr components))
                  data (plist-put data :memory-root memory-root))))))
     ((eq scheme 'artifact)
      (if (not (niwa-resource--shared-available-p components session))
          (setq data (plist-put data :unavailable-p t))
        (when (and (eq operation 'apply-patch) (plist-get data :root))
          (let ((workspace (niwa-session-workspace session)) (id (car components)))
            (unless (niwa-artifact-backend-registered-p workspace id)
              (setq root (niwa-artifact-store-artifact-directory workspace id)
                    physical (niwa-artifact-store-file-path workspace id (string-join (cddr components) "/")))))))))
    (when (and (eq operation 'apply-patch)
               (or (memq scheme '(memory artifact))
                   (eq (plist-get data :working) 'shared))
               (not (equal root (plist-get data :root))))
      (signal 'niwa-resource-error
              (list (format "Writable resource root changed after preparation: %s; retry the patch against the current workspace"
                            (plist-get data :address)))))
    (setq data (plist-put data :root root))
    (plist-put data :physical-path physical)))

(defun niwa-resource--check-inspection (data)
  "Check the resolved address and live inspection rights in DATA."
  (when-let* ((context (plist-get data :context))
              (limit (plist-get context :limited-read)))
    (let* ((session (plist-get data :session)) (owner (plist-get limit :owner))
           (bridge (eq (plist-get context :call-source) 'eval))
           (parts (plist-get data :components))
           (family (pcase (plist-get data :scheme)
                     ('tools 'tools)
                     ('skill (and (plist-get data :dynamic-p) 'skills))
                     ('info 'info)
                     ('niwa (and (equal (car parts) "quotas") 'quotas))
                     ('workspace (and (equal (car parts) "inbox") (memq (length parts) '(4 5))
                                      (member (nth 2 parts) '("events" "threads")) 'inbox))
                     ('sessions
                      (cond
                       ((null parts) 'agents)
                       ((and session (equal (car parts) (niwa-session-session-id session)))
                        (pcase (cdr parts)
                          (`("agents") 'agents)
                          (`("goal") 'goal)
                          (`("executions") 'executions)
                          (`("tasks" . ,_) 'tasks))))))))
      (unless (and (memq family (plist-get limit (if bridge :bridge :native)))
                   session (eq session (plist-get limit :session))
                   (eq owner (or (plist-get context :invocation) session))
                   (eq 'read (plist-get data :operation))
                   (eq (if bridge 'eval 'native)
                       (niwa-tools-inspection-allowed-p owner (plist-get context :engine) family)))
        (signal 'niwa-resource-error '("Outside this inspection"))))))

(defun niwa-resource-prepare (operation address context)
  "Prepare ADDRESS for OPERATION in CONTEXT without reading its content.

The returned value is opaque to callers.  Ordinary filesystem paths return
nil; malformed addresses and unsupported operation pairs signal validation
errors before any content or handler is reached."
  (when (and (stringp address)
             (niwa-resource-address-like-p address))
    (condition-case err
        (let* ((parsed (niwa-resource-parse-address address))
           (scheme (plist-get parsed :scheme))
           (components (plist-get parsed :components))
           (working (plist-get parsed :working))
           (session (niwa-resource--session context))
           (workspace (niwa-resource--workspace context session))
           (data (list :resource-p t
                       :operation operation
                       :working working
                       :plan-owner nil
                       :address (plist-get parsed :canonical)
                       :canonical (plist-get parsed :canonical)
                       :scheme scheme
                       :components components
                       :source-key (plist-get parsed :source-key)
                       :output-p (and (eq scheme 'sessions) (equal (cadr components) "executions")
                                      (equal (nth 2 components) "output"))
                       :parsed parsed
                       :locator-class (plist-get parsed :locator-class)
                       :dynamic-p (plist-get parsed :dynamic-p)
                       :session session
                       :workspace workspace
                       :context context
                       :args (copy-tree (plist-get context :args))
                       :read-only-p (not (eq operation 'apply-patch))))
           physical root logical-p)
      (when (and (eq scheme 'sessions) session (equal (car components) "current"))
        (let* ((id (or (niwa-session-session-id session)
                       (signal 'niwa-resource-error '("Session has no identity"))))
               (parts (cons id (cdr components)))
               (link (concat (niwa-resource--logical-address scheme (list id))
                             (substring (plist-get data :canonical) (length "sessions://current")))))
          (setf (plist-get data :components) parts
                (plist-get data :canonical) link
                (plist-get data :address) link)))
      (niwa-resource--check-inspection data)
      (unless (or (eq operation 'read)
                  (and (eq scheme 'info)
                       (eq operation (if (cdr components) 'grep 'glob)))
                  (and (eq scheme 'artifact)
                       (or (eq operation 'grep)
                           (and (eq operation 'glob)
                                (or (null components) (equal (cadr components) "files")
                                    (and (equal (cadr components) "library")
                                         (or (equal (cddr components) '("sheet.png" ""))
                                             (and (not (cdddr components))
                                                  (not (equal (caddr components) "sheet.png")))))
                                    (member (cdr components) '(("elements") ("images") ("versions") ("discussions")))))))
                  (and (eq operation 'grep) (eq scheme 'workspace) (equal components '("worktrees")))
                  (and (eq operation 'grep) (eq scheme 'sessions) (equal (cadr components) "history"))
                  (and (memq operation '(glob grep))
                       (or working (memq scheme '(skill memory niwa))
                           (and (eq scheme 'workspace)
                                (member (car components) '("history" "notes" "requests" "connections" "schedules")))
                           (and (eq scheme 'workspace) (equal (car components) "inbox")
                                (not (nth 4 components)))
                           (and (eq scheme 'workspace) (equal (car components) "outbox")
                                (or (eq operation 'grep) (null (cdr components))))
                           (and (eq scheme 'mcp) (null (cdr components)))
                           (and (eq scheme 'sessions)
                                (or (null components) (plist-get data :output-p)
                                    (equal (cadr components) "schedules")
                                    (and (equal (cadr components) "attachments")
                                         (or (eq operation 'grep) (null (cddr components))))
                                    (member (cdr components) '(("agents") ("tasks") ("executions") ("history" "turns")))
                                    (and (eq operation 'grep) (equal (cadr components) "tasks"))))
                           (and (eq scheme 'tools) (null components))))
                  (and (eq operation 'apply-patch)
                       (or working (eq scheme 'memory)
                           (and (eq scheme 'artifact)
                                (niwa-resource-shared-file-p components)))))
        (signal 'niwa-resource-error
                (list (format "%s does not support %s:// resources"
                              (if (eq operation 'apply-patch) "apply-patch"
                                (symbol-name operation)) scheme))))
      (when (eq scheme 'memory)
        (niwa-resource--check-memory-access session components operation))
      ;; A bare directory address names a listing, never a patch endpoint.
      (when (and (null components)
                 (eq operation 'apply-patch))
        (signal 'niwa-resource-error
                (list (format "Bare %s:// is not a patch target"
                              (symbol-name scheme)))))
      (when (and (eq operation 'apply-patch)
                 (or (and (eq scheme 'memory) (< (length components) 2))
                     (and working (plist-get parsed :dynamic-p))))
        (signal 'niwa-resource-error '("Patch targets must name a file descendant")))
      (when (and (eq scheme 'workspace) (equal (car components) "requests")
                 (not (niwa-resource-root-caller-p context)))
        (signal 'niwa-resource-error '("Private requests are available only to /root")))
      (cond
       (working
        (pcase-let ((`(,owner . ,relative) (niwa-resource--work-location data)))
          (setq root owner
                physical (niwa-resource--safe-path owner relative)
                logical-p (or (null relative)
                              (and (eq working 'plans) (not (eq operation 'apply-patch))
                                   ;; Its owner's visit edits a draft in place; others preview it.
                                   (not (and (eq operation 'read) (plist-get context :visit)
                                             physical (file-regular-p physical)
                                             (eq session (plist-get data :plan-owner))
                                             (niwa-resource--plan-draft-p
                                              session (concat "local/plans/" (string-join relative "/")))))))))
        ;; A named shared file touched by a session's tool is in use; folder
        ;; listings and searches are not.  Sub-agents carry their parent session.
        (when (and (eq working 'shared) (cdr components) physical
                   (not (file-directory-p physical)))
          (niwa-resource--record-shared-access
           workspace (string-join (cdr components) "/") session)))
       ((eq scheme 'niwa)
        (when (and (equal (car components) "quotas") (not (eq operation 'read)))
          (signal 'niwa-resource-error '("Subscription quotas support read only")))
        (when (and (null components) (not (eq operation 'read)))
          (signal 'niwa-resource-error
                  '("Bare niwa:// supports read only; search a catalog")))
        (when (and (equal (car components) "models") (caddr components) (eq operation 'glob))
          (signal 'niwa-resource-error '("glob needs a backend or the model catalog")))
        (when (and (equal (car components) "presets") (cdr components) (not (eq operation 'read)))
          (signal 'niwa-resource-error '("Search preset names and descriptions at niwa://presets/")))
        (setq data (niwa-resource--refresh-data data)
              root (plist-get data :root)
              physical (plist-get data :physical-path)
              logical-p (or (member (car components) '("models" "quotas" "presets"))
                            (and (eq operation 'read) (plist-get data :dynamic-p)))))
       ((eq scheme 'skill)
        (if (plist-get parsed :dynamic-p)
            (setq logical-p t)
          (setq data (niwa-resource--refresh-data data)
                root (plist-get data :root)
                physical (plist-get data :physical-path))))
       ((and (eq scheme 'memory) (equal (car components) "journal"))
        (setq logical-p t)
        (when workspace
          (setq root (niwa-journal-store-directory (niwa-workspace-root workspace)))
          (niwa-resource--safe-path root (cdr components))))
       ((eq scheme 'memory)
        (setq logical-p (or (null components)
                            (and (eq operation 'read) (null (cdr components)))))
        (when components
          (let ((memory-root
                 (niwa-resource--memory-root-for-key
                  (car components) context session)))
            (if (not memory-root)
                (setq data (plist-put data :unavailable-p t))
              (setq root (plist-get memory-root :dir)
                    physical (niwa-resource--safe-path
                              root (cdr components))
                    data (plist-put data :memory-root memory-root))))))
       ((eq scheme 'sessions)
        (setq logical-p t)
        (when (plist-get parsed :agent-path)
          (setq data (niwa-resource--refresh-data data)))
        (when (plist-get data :output-p)
          (setq data (niwa-resource--refresh-data data)
                root (plist-get data :root)
                physical (plist-get data :physical-path)
                logical-p (and (null (nthcdr 3 components)) (or (eq operation 'read) (not root))))))
       ((memq scheme '(info workspace tools))
        (setq logical-p t))
       ((eq scheme 'mcp)
        (setq logical-p t))
       ((eq scheme 'artifact)
        (unless (niwa-resource--shared-shape-p components)
          (signal 'niwa-resource-error
                  (list "Unknown artifact:// address; Read artifact:// for this project's items")))
        (unless (niwa-resource--shared-available-p components session)
          (if (eq operation 'apply-patch)
              (signal 'niwa-resource-unavailable '("No authored files at this address; Read artifact://"))
            (setq data (plist-put data :unavailable-p t))))
        (if (and (eq operation 'apply-patch)
                 (not (niwa-artifact-backend-registered-p workspace (car components))))
            (setq root (niwa-artifact-store-artifact-directory workspace (car components))
                  physical (niwa-artifact-store-file-path workspace (car components)
                                                          (string-join (cddr components) "/")))
          (setq logical-p t))))
      (setq data (plist-put data :root root))
      (setq data (plist-put data :physical-path physical))
      (setq data (plist-put data :logical-p logical-p))
      (let ((attempt (make-symbol "niwa-resource-attempt-")))
        (puthash attempt data niwa-resource--attempt-table)
        (when-let* ((cell (or (plist-get context :resource-attempts-cell)
                             niwa-resource-attempts-cell)))
          (when (consp cell)
            (setcar cell (cons attempt (car cell)))))
        attempt))
      (niwa-resource-error
       (signal 'niwa-resource-error
               (list (niwa-resource-error-message err address)))))))

(defun niwa-resource--unavailable-reason (data)
  "Return the actionable availability failure for refreshed DATA, or nil."
  (let ((scheme (plist-get data :scheme))
        (session (plist-get data :session))
        (components (plist-get data :components))
        (root (plist-get data :root))
        (path (plist-get data :physical-path))
        (unavailable (plist-get data :unavailable-p)))
    (cond
     ((plist-get (plist-get data :parsed) :agent-path)
      (cond ((not (and session (equal (niwa-session-session-id session) (car components))))
             "Agent results are private to the owning session")
            (unavailable "Agent not found in this session; Read sessions://current/agents/")))
     ((eq (plist-get data :working) 'shared)
      (unless root "Shared working files require a workspace"))
     ((plist-get data :working)
      (unless (or root (plist-get data :logical-p)) "Session working file unavailable"))
     ((and (eq scheme 'sessions) (equal (cadr components) "history"))
      (unless session "Conversation history requires a session"))
     ((plist-get data :output-p)
      (when unavailable "Session output unavailable or not published; Read sessions://current/executions/output/"))
     ((and (eq scheme 'workspace) (plist-get data :workspace)
           (member components '(nil ("worktrees")))) nil)
     ((memq scheme '(workspace sessions))
      (unless (and session (niwa-session-workspace session))
        "Open this address from its owning conversation"))
     ((and (eq scheme 'artifact) (null session))
      (format "%s resources require a session"
              (capitalize (symbol-name scheme))))
     ((not unavailable) nil)
     ((eq scheme 'niwa)
      (cond
       ((or (null root) (not (file-directory-p root))
            (file-symlink-p (directory-file-name root)))
        "Installed documentation is missing or its root is invalid")
       ((not (file-exists-p path)) "File not found")
       ((plist-get data :dynamic-p) "Not a documentation directory")
       (t "Only packaged Markdown documents are readable; Read niwa://docs/ to discover documents")))
     ((eq scheme 'skill)
      (cond
       ((or (null path) (null (plist-get data :source-file)))
        "Skill not found or disabled; Read skill:// to discover available skills")
       ((not (file-regular-p (plist-get data :source-file)))
        "Skill source file is missing; Read skill:// to discover available skills")
       ((not (file-exists-p path)) "File not found")
       (t "read requires a skill file; use glob or grep for package directories")))
     ((and (eq scheme 'memory) (equal (car components) "journal"))
      "Journal resources require a workspace")
     ((eq scheme 'memory)
      "Memory root is not configured; Read memory:// to discover configured roots")
     ((eq scheme 'artifact)
      "Artifact not found; Read artifact:// to list this workspace’s artifacts")
     (t "Internal resource error: availability failure has no reason"))))

(defun niwa-resource-attempt-address (attempt)
  "Return ATTEMPT's authored address."
  (plist-get (gethash attempt niwa-resource--attempt-table) :address))

(defun niwa-resource-attempt-write-check (attempt)
  "Return a freshness check for ATTEMPT's workspace or memory write target.
The closure survives attempt consumption and is checked through patch review
and commit.  It does not grant authority or read file content.  A remote
artifact's file stays current while the artifact remains attached."
  (let ((data (copy-sequence (gethash attempt niwa-resource--attempt-table))))
    (cond
     ((not (eq (plist-get data :operation) 'apply-patch)) nil)
     ((and (eq (plist-get data :scheme) 'artifact) (plist-get data :logical-p))
      (let ((workspace (plist-get data :workspace))
            (id (car (plist-get data :components))))
        (lambda ()
          (unless (and workspace (niwa-artifact-backend-registered-p workspace id))
            (signal 'niwa-resource-error
                    (list (format "Remote artifact %s was detached during review: %s"
                                  id (plist-get data :address)))))
          t)))
     ((memq (plist-get data :working) '(plans private))
      (lambda () (niwa-resource--refresh-data (copy-sequence data)) t))
     (t
      (let* ((root (plist-get data :root))
             (remote-file-name-inhibit-cache t)
             (identity (and root (file-truename root))))
        (lambda ()
          (let* ((remote-file-name-inhibit-cache t)
                 (fresh (niwa-resource--refresh-data (copy-sequence data))))
            (unless (and root
                         (not (plist-get fresh :unavailable-p))
                         (equal identity (file-truename root)))
              (signal 'niwa-resource-error
                      (list (format "Writable resource target changed during review: %s; review a fresh patch"
                                    (plist-get data :address)))))
            t)))))))

(defun niwa-resource-attempt-write-path (attempt)
  "Return ATTEMPT's prepared backing path for filesystem write policy.
Session-owned scratch keeps its address-based permission treatment.  A
remote artifact's file has no backing path: it is content at its origin,
authorized as an edit like artifact-edit's, not as a local file."
  (let ((data (gethash attempt niwa-resource--attempt-table)))
    (when (and (eq (plist-get data :operation) 'apply-patch)
               (not (and (eq (plist-get data :scheme) 'artifact) (plist-get data :logical-p)))
               (not (memq (plist-get data :working) '(plans private))))
      (or (plist-get data :physical-path)
          (signal 'niwa-resource-unavailable
                  (list (niwa-resource-error-message
                         (list 'niwa-resource-unavailable
                               (or (niwa-resource--unavailable-reason
                                    (niwa-resource--refresh-data (copy-sequence data)))
                                   "Writable resource owner is unavailable"))
                         (plist-get data :address))))))))

(defun niwa-resource--virtual-result (data result)
  "Describe a virtual RESULT from prepared DATA."
  (list :virtual t :result result :address (plist-get data :address)
        :scheme (plist-get data :scheme) :operation (plist-get data :operation)))

(defun niwa-resource--visit-path (data &optional async)
  "Resolve DATA's file or preview, deferring output selection when ASYNC."
  (let* ((path (plist-get data :physical-path))
         (context (plist-get data :context))
         (limit (plist-get context :preview-limit))
         (handle (and (plist-get data :output-p) (string-join (nthcdr 3 (plist-get data :components)) "/")))
         (target (if handle (niwa-session-output-resolve (plist-get data :session) handle path async
                                                         (plist-get context :visit))
                   path)))
    (if (or (consp target)
            (and limit (or handle (eq (plist-get data :working) 'private))
                 (stringp target) (file-directory-p target)))
        (let ((files (if (consp target) target
                       (niwa-resource--file-list target (when handle (concat handle "/")) limit)))
              (address (plist-get data :address)))
          (niwa-resource--virtual-result
           data (if files (niwa-resource--file-links address files) (format "No files under %s" address))))
      target)))

(defun niwa-resource-execute (attempt &optional executor options)
  "Execute authorized opaque ATTEMPT.

For file-backed resources, EXECUTOR receives the private physical path and
authored address.  With :visit in the prepared context (an Emacs visit),
published remote output delivers its read-only inspection buffer instead and
the caller's own plan draft is file-backed.  For virtual
resources, EXECUTOR receives a result descriptor and authored address; the
descriptor has `:virtual', `:result', `:address', and `:scheme'.  Without an
EXECUTOR, virtual resources return that descriptor.  OPTIONS replaces the
prepared operation options for virtual execution and is never reparsed as an
address.  No backing path is returned for a file-backed attempt without an
executor."
  (niwa-resource--execute attempt executor options nil))

(defun niwa-resource--execute (attempt executor options async)
  "Consume ATTEMPT with EXECUTOR and OPTIONS.  ASYNC borrows its own output view."
  (let ((data (gethash attempt niwa-resource--attempt-table)))
    (unwind-protect
        (condition-case err
            (progn
              (unless (plist-get data :resource-p)
                (signal 'niwa-resource-error
                        (list "Internal resource error: invalid execution attempt")))
              (niwa-resource--check-inspection data)
              (setq data (niwa-resource--refresh-data data))
              (when-let* ((reason (niwa-resource--unavailable-reason data)))
                (signal 'niwa-resource-unavailable
                        (list reason)))
              (when (and (plist-get data :logical-p)
                         (or (plist-get data :working) (plist-get data :output-p))
                         (plist-get data :root)
                         (file-exists-p (plist-get data :root))
                         (not (file-directory-p (plist-get data :root))))
                (signal 'niwa-resource-unavailable
                        '("Resource storage root is not a directory")))
              (if (plist-get data :logical-p)
                  (let* ((result (niwa-resource--execute-logical data options async))
                         (descriptor (niwa-resource--virtual-result data result)))
                    (when (and (listp result) (plist-member result :read-hint))
                      (setf (plist-get descriptor :result) (plist-get result :result)
                            (plist-get descriptor :read-hint) (plist-get result :read-hint)))
                    (when (and (listp result) (plist-member result :resource-status))
                      (setq descriptor
                            (plist-put descriptor :result (plist-get result :result)))
                      (setq descriptor
                            (plist-put descriptor :resource-status
                                       (plist-get result :resource-status))))
                    (when (and (listp result)
                               (plist-member result :resource-search-roots))
                      (if (plist-get result :resource-search-roots)
                          (setq descriptor
                                (plist-put descriptor :resource-search-roots
                                           (plist-get result :resource-search-roots)))
                        (setf (plist-get descriptor :result) (plist-get result :empty-result)
                              (plist-get descriptor :render-data) '(:count 0))))
                    (when (and (listp result) (plist-member result :resource-search-documents))
                      (setq descriptor (append descriptor result)))
                    (when (and (listp result)
                               (or (plist-member result :quota)
                                   (plist-member result :inbox-view)
                                   (plist-member result :history-workspace)
                                   (plist-member result :shared-view)))
                      (setq descriptor (append descriptor result)))
                    (if executor
                        (funcall executor descriptor (plist-get data :address))
                      descriptor))
                (unless (functionp executor)
                  (signal 'niwa-resource-error
                          (list "Internal resource error: file-backed resource has no executor")))
                (funcall executor
                         (or (niwa-resource--visit-path data async)
                             (signal 'niwa-resource-unavailable '("Session output unavailable")))
                         (plist-get data :address))))
          (error
           (signal (car err)
                   (list (niwa-resource-error-message
                          err (plist-get data :address)
                          (list (plist-get data :physical-path)
                                (plist-get data :root)
                                (when-let* ((session (plist-get data :session)))
                                  (niwa-session-save-path session))
                                (when-let* (((eq (plist-get data :scheme) 'workspace))
                                            (session (plist-get data :session))
                                            (workspace (niwa-session-workspace session)))
                                  (niwa-workspace-root workspace))
                                (when (eq (plist-get data :working) 'shared)
                                  (niwa-resource-work-shared-directory
                                   (plist-get data :workspace)))))))))
      (remhash attempt niwa-resource--attempt-table))))

(defun niwa-resource-discard-attempts (attempts)
  "Discard opaque resource ATTEMPTS that will not be executed."
  (dolist (attempt attempts)
    (remhash attempt niwa-resource--attempt-table))
  nil)

(defun niwa-resource--execute-memory-search (executor path address deliver)
  "Run EXECUTOR on PATH and ADDRESS, suppressing late calls to DELIVER.
Let queued helper callbacks finish their own snapshot cleanup."
  (let* (cancelled
         (registration (funcall executor path address
                                (lambda (value) (unless cancelled (funcall deliver value)))))
         (cancel (if (functionp registration) registration (plist-get registration :cancel))))
    (if (not (functionp cancel)) registration
      (let ((stop (lambda ()
                    (unless cancelled
                      (setq cancelled t)
                      (funcall cancel)))))
        (if (functionp registration) stop (plist-put registration :cancel stop))))))

(defun niwa-resource-execute-async (attempt callback executor &optional options)
  "Execute authorized ATTEMPT with CALLBACK and asynchronous EXECUTOR.
EXECUTOR receives the ordinary path/descriptor, authored address and final
callback.  Execution spools borrow a disposable logical view owned by
that callback or the returned canceller, not by attempt consumption.  OPTIONS
are the operation's arguments, including any read pagination."
  (let* ((data (gethash attempt niwa-resource--attempt-table))
         (artifact (plist-get data :output-p))
         (handle (nthcdr 3 (plist-get data :components)))
         (operation (plist-get data :operation))
         (session (plist-get data :session))
         ;; Migrated bindings name logs in the older `executions/' folder.
         (execution (or (equal (car handle) "logs")
                        (and session (niwa-session-output-local-proofs session (string-join handle "/")))))
         (resume (niwa-pipeline-handler-resumable
                  (lambda (path address deliver)
                    (let ((niwa--session session))
                      (if (and (eq (plist-get data :scheme) 'memory)
                               (memq operation '(glob grep)))
                          (niwa-resource--execute-memory-search executor path address deliver)
                        (funcall executor path address deliver)))))))
    (niwa-resource--execute
     attempt
     (lambda (path address)
       (cond
        ((or (not artifact) (not (stringp path))) (funcall resume path address callback))
        ((file-remote-p path)
         (niwa-session-output-with-view
          session (string-join handle "/") operation callback
          (lambda (selected deliver) (funcall resume selected address deliver))))
        ((or execution (file-directory-p path))
         (niwa-execution-spool-with-path
          path operation callback
          (lambda (selected deliver) (funcall resume selected address deliver))
          (when (and (eq operation 'read)
                     (not (file-directory-p path))
                     (integerp (plist-get options :limit))
                     (> (plist-get options :limit) 0)
                     (or (null (plist-get options :offset))
                         (and (integerp (plist-get options :offset))
                              (> (plist-get options :offset) 0))))
            (+ (or (plist-get options :offset) 1)
               (plist-get options :limit)))
          (when (or (eq operation 'grep) (and (eq operation 'read) (not (file-directory-p path))))
            (niwa-session-output-local-proofs session (string-join handle "/")))))
        (t (funcall resume path address callback))))
     options t)))

(defun niwa-resource-visit-path (address &optional context)
  "Return the file or directory ADDRESS names in CONTEXT, or nil.
Logical resources -- listings, agents, history, MCP and shared items --
have no backing file and return nil, as does an unavailable owner."
  (let ((attempt (niwa-resource-prepare 'read address context)))
    (unwind-protect
        (let ((data (gethash attempt niwa-resource--attempt-table)))
          (and data
               (not (plist-get data :unavailable-p))
               (not (plist-get data :logical-p))
               (niwa-resource--visit-path data)))
      (when attempt (niwa-resource-discard-attempts (list attempt))))))

(defun niwa-resource-current-attempt (address)
  "Return the dynamically active attempt for authored ADDRESS."
  (cdr (assoc address niwa-resource-current-attempts)))

(defun niwa-resource-artifact-address (path session)
  "Return the logical artifact address for PATH owned by SESSION."
  (when-let* ((root (niwa-resource--root 'output session))
              (path (expand-file-name path))
              ((niwa-resource-within-root-p path root))
              (relative (niwa-resource--canonical-relative path root))
              ((not (niwa-execution-spool-private-p relative)))
              (prefix (niwa-resource-output-prefix session)))
    (concat prefix (niwa-resource--canonical-components (file-name-split relative)))))

(provide 'niwa-resource)
;;; niwa-resource.el ends here
