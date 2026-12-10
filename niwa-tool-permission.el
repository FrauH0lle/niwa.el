;;; niwa-tool-permission.el -- Tool permission pipeline step -*- lexical-binding: t -*-

;;; Commentary:

;; Native tool path integrity and hook denial feedback.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'niwa-execution)
(require 'niwa-hooks)
(require 'niwa-permission-rules)
(require 'niwa-structs)
(require 'niwa-tool-registry)

;; `niwa-agents'
(declare-function niwa-plan-read-only-p "niwa-agents" (&optional session))
(autoload 'niwa-plan-read-only-p "niwa-agents")

;; `niwa-plan-mode'
(declare-function niwa-plan-mode-draft-p "niwa-plan-mode" (session))
(autoload 'niwa-plan-mode-draft-p "niwa-plan-mode")

;; `niwa-resource'
(declare-function niwa-resource-address-like-p "niwa-resource" (value))
(autoload 'niwa-resource-address-like-p "niwa-resource")

;; `niwa-tool-patch'
(declare-function niwa-tool-patch-get-paths-from-proposal
                  "niwa-tool-patch" (proposal))
(declare-function niwa-tool-patch-sanitize-error
                  "niwa-tool-patch" (message proposal))
(autoload 'niwa-tool-patch-get-paths-from-proposal "niwa-tool-patch")
(autoload 'niwa-tool-patch-sanitize-error "niwa-tool-patch")

(defun niwa-tool-permission-deny
    (context fail reason &optional model-reason provenance)
  "Run `PermissionDenied' hooks for CONTEXT, then call FAIL.

FAIL receives REASON, the hook-updated context, and
`permission-denied'.

MODEL-REASON and PROVENANCE are included in the hook event when available."
  (let ((session (plist-get context :session))
        (workspace (plist-get context :workspace)))
    (niwa-hooks-run-tool-event
     'PermissionDenied
     (niwa-hooks-tool-event-plist
      'PermissionDenied context
      :permission-reason (or model-reason reason)
      :permission-provenance provenance)
     (lambda (decision)
       (let* ((updated (niwa-hooks-record-tool-context
                        context decision 'PermissionDenied))
              (updated
               (niwa-hooks-record-tool-audit
                updated
                (niwa-hooks-context-audit-records
                 decision 'PermissionDenied 'tool-context)))
              (final-reason
               (or (plist-get decision :permission-reason)
                   reason)))
         (when-let* ((proposal (plist-get updated :patch-proposal)))
           (setq final-reason (niwa-tool-patch-sanitize-error final-reason proposal)))
         (funcall fail final-reason updated 'permission-denied)))
     context session workspace
     (plist-get context :request)
     (plist-get context :invocation))))

(defun niwa-tool-permission-paths (tool args &optional context)
  "Return every filesystem path declared by TOOL for ARGS.

Addressed resource operands are already authorized by their resource
attempt; a prepared writable resource contributes only the backing path its
proposal records.  Ordinary paths retain the existing path extraction
behavior."
  (let* ((proposal (plist-get context :patch-proposal))
         (paths
          (condition-case nil
              (if proposal
                  (niwa-tool-patch-get-paths-from-proposal proposal)
                (cond
                 ((niwa-tool-get-paths tool)
                  (funcall (niwa-tool-get-paths tool) args))
                 ((niwa-tool-get-path tool)
                  (list (funcall (niwa-tool-get-path tool) args)))))
            (error nil)))
         (attempts (plist-get context :resource-attempts))
         (canonical (plist-get context :canonical-path-map)))
    (delete-dups
     (delq nil
           (mapcar
            (lambda (path)
              (if (and (stringp path) (cdr (assoc path attempts)))
                  nil
                (or (cdr (assoc path canonical)) path)))
            paths)))))

(defun niwa-tool-permission-read-paths (tool args)
  "Return the filesystem paths TOOL's read-access arguments name in ARGS.
These are the values of `path-or-resource' arguments declared `:access read'
(see `niwa-tool-arg-access').  A resource address is authorized by its
prepared attempt, so only ordinary paths are returned."
  (when (listp args)
    (delq nil
          (mapcar
           (lambda (spec)
             (when (and (eq 'path-or-resource (cadr spec))
                        (eq 'read (niwa-tool-arg-access spec)))
               (let ((value (plist-get
                             args (intern (concat ":" (symbol-name (car spec)))))))
                 (and (stringp value)
                      (not (string-empty-p value))
                      (not (niwa-resource-address-like-p value))
                      value))))
           (niwa-tool-args tool)))))

(defun niwa-tool-permission-step (context next fail)
  "Check native mutation integrity in CONTEXT before calling NEXT or FAIL."
  (let* ((tool (plist-get context :tool))
         (session (plist-get context :session))
         (patch (plist-get context :patch-proposal)))
    (cond
     ((and session (not (niwa-tool-read-only-p tool))
           (niwa-execution-mutation-refused-p session))
      (funcall fail niwa-execution-mutation-blocked-message))
     ((and patch (niwa-plan-read-only-p session)
           (not (niwa-plan-mode-draft-p session))
           (not (plist-get patch :session-only-p)))
      (funcall fail "Plan patches must target session-owned work"))
     ((and (not (niwa-tool-read-only-p tool))
           (cl-some (lambda (path)
                      (niwa-permission-rules-path-protected-p
                       path (and session (niwa-session-execution-target session))
                       'write))
                    (niwa-tool-permission-paths tool (plist-get context :args) context)))
      (niwa-tool-permission-deny context fail "Protected state cannot be edited by a native tool"))
     (t (funcall next context)))))

(provide 'niwa-tool-permission)
;;; niwa-tool-permission.el ends here
