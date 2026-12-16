;;; niwa-skills-prompt.el -- Skill discovery notices -*- lexical-binding: t -*-

;;; Commentary:

;; Owns the catalog pointer and optional path-discovery notices.
;; Catalog delivery uses retained context observations; path notices use
;; turn events and buffer-local activation hooks.

;;; Code:

(require 'cl-lib)
(require 'niwa-reminders)
(require 'niwa-skills-core)
(require 'niwa-skills-invoke)
(require 'niwa-structs)
(require 'niwa-tool-registry)

;; `gptel'
(declare-function gptel-tool-name "ext:gptel-request" (cl-x) t)
(defvar gptel-tools)

;; `niwa-agents'
(declare-function niwa-agent-invocation-parent-session
                  "niwa-agents" (cl-x) t)

;; `niwa-hooks'
(defvar niwa-post-tool-use-functions)

;; `niwa-tools'
(autoload 'niwa-tools--buffer-context "niwa-tools")

;; `niwa-tool-permission'
(declare-function niwa-tool-permission-paths "niwa-tool-permission"
                  (tool args &optional context))
(autoload 'niwa-tool-permission-paths "niwa-tool-permission")



;;
;;; Catalog discovery

(defun niwa-skills-prompt-section (session &optional buffer)
  "Advertise discovery for SESSION, refreshing dirty roots in BUFFER."
  (when (buffer-live-p buffer)
    (niwa-skills-ensure-fresh buffer session))
  (when (cl-some (lambda (skill)
                   (and (niwa-skill-source-file skill)
                        (niwa-skills-skill-enabled-p skill)))
                 (niwa-session-skills session))
    "## Skills\nRead `skill://` for descriptions and available instructions."))

;;
;;; Conditional activation reminders

(defvar-local niwa-skills--path-notices-seen nil
  "Skill discovery facts delivered to this conversation buffer.
Entries are (NAME SOURCE DESCRIPTION PATH-PATTERNS).  This is a live optional
notice throttle, not skill activation, invocation, or authority state.")

(defun niwa-skills--activation-reminder (path skill)
  "Return an optional discovery notice for SKILL matching PATH."
  (format
   "Optional skill `%s` matches the path `%s` from your tool call: %s\nCall Skill with name \"...\" if its guidance helps; `(niwa-call-tool \"ListSkills\" :query \"...\")` in live Eval gives details. This notice does not invoke the skill."
   (niwa-skill-name skill) path
   (niwa-skills--entry-description skill)))

(defun niwa-skills--commit-path-notice (buffer session fact)
  "Acknowledge delivered skill FACT in BUFFER if it still owns SESSION."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (eq session niwa--session)
        (setq niwa-skills--path-notices-seen
              (cons fact (assoc-delete-all
                          (car fact) niwa-skills--path-notices-seen)))))))

(defun niwa-skills--queue-activation-reminder (buffer session path skills)
  "Queue optional discovery of SKILLS matching PATH in BUFFER's SESSION.
Each skill has its own coalescing key, so observing another path cannot erase
a different skill's notice.  Acknowledgement belongs to BUFFER and commits
only after delivery.  Path notices do not change the catalog pointer."
  (with-current-buffer buffer
    (when (cl-find "Skill" gptel-tools :key #'gptel-tool-name :test #'equal)
      (dolist (skill skills)
        (let ((fact (list (niwa-skill-name skill)
                          (niwa-skill-source-file skill)
                          (niwa-skill-description skill)
                          (niwa-skill-path-patterns skill))))
          (when (and (niwa-skills--model-visible-p skill t)
                     (not (member fact niwa-skills--path-notices-seen)))
            (niwa-reminders-queue-turn-event
             buffer (cons 'skill-activation (niwa-skill-name skill))
             (niwa-skills--activation-reminder path skill)
             (lambda ()
               (niwa-skills--commit-path-notice buffer session fact)))))))))

(defun niwa-skills--post-tool-activate (info)
  "Discover optional path skills after a pipeline tool event INFO.
Catalogue activation is shared.  Notices are evaluated for this recipient
even if another conversation previously activated the same skill.  Post-tool
discovery cannot enforce required pre-action instructions.  Failed path
attempts can also make optional guidance discoverable."
  (when-let* ((session (or niwa--session
                           (when-let* ((inv (niwa-skills--current-invocation)))
                             (niwa-agent-invocation-parent-session inv))))
              (tool-name (plist-get info :tool-name))
              (args (plist-get info :tool-input))
              (tool (niwa-tool-get tool-name (plist-get info :tool-category))))
    (dolist (path (niwa-tool-permission-paths tool args))
      (niwa-skills-maybe-activate session path)
      (niwa-skills--queue-activation-reminder
       (current-buffer) session path
       (cl-remove-if-not
        (lambda (skill)
          (niwa-skills--path-matches-p path (niwa-skill-path-patterns skill)))
        (niwa-session-skills session)))))
  nil)

;;;###autoload
(defun niwa-skills-install-activation-hook ()
  "Install discovery at the shared native/nested post-tool pipeline boundary."
  (add-hook 'niwa-post-tool-use-functions
            #'niwa-skills--post-tool-activate nil t))

(provide 'niwa-skills-prompt)
;;; niwa-skills-prompt.el ends here
