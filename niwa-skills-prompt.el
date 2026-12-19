;;; niwa-skills-prompt.el -- Skill discovery notices -*- lexical-binding: t -*-

;;; Commentary:

;; Owns the compact catalog and optional path-discovery notices.
;; Catalog delivery uses retained context observations; path notices use
;; turn events and buffer-local activation hooks.

;;; Code:

(require 'cl-lib)
(require 'niwa-reminders)
(require 'niwa-skills-core)
(require 'niwa-skills-invoke)
(require 'niwa-structs)
(require 'niwa-tool-registry)

;; `niwa-agents'
(declare-function niwa-agent-invocation-parent-session
                  "niwa-agents" (cl-x) t)

;; `niwa-hooks'
(defvar niwa-post-tool-use-functions)

;; `niwa-tool-permission'
(declare-function niwa-tool-permission-paths "niwa-tool-permission"
                  (tool args &optional context))
(autoload 'niwa-tool-permission-paths "niwa-tool-permission")

;; `niwa-tools'
(autoload 'niwa-tools-resource-route "niwa-tools")


;;
;;; Catalog discovery

(defun niwa-skills-prompt-section (session &optional buffer)
  "List available skills for SESSION, refreshing dirty roots in BUFFER."
  (when (buffer-live-p buffer)
    (niwa-skills-ensure-fresh buffer session))
  (when-let* ((skills (seq-filter (lambda (skill)
                                    (and (niwa-skill-source-file skill)
                                         (niwa-skills-skill-enabled-p skill)))
                                  (niwa-session-skills session))))
    (concat
     "## Skills\nAvailable skills are optional unless requested. Details: `skill://`.\n"
     "Follow prepared `$SkillName` instructions. Unknown, quoted, escaped or code mentions are literal.\n"
     "To invoke by name see `tools://skill`. Only users can start user-only skills.\n"
     (mapconcat
      (lambda (skill)
        (format "- %s%s: %s"
                (niwa-skill-name skill)
                (cond ((niwa-skills--model-visible-p skill) "")
                      ((niwa-skill-user-invocable-p skill) " [user-only]")
                      (t " [no model invocation]"))
                (niwa-skills--truncate-text
                 (string-join (split-string (or (niwa-skill-description skill) "")) " ") 160)))
      skills "\n"))))

;;
;;; Conditional activation reminders

(defvar-local niwa-skills--path-notices-seen nil
  "Skill discovery facts delivered to this conversation buffer.
Entries are (NAME SOURCE DESCRIPTION PATH-PATTERNS).  This is a live optional
notice throttle, not skill activation, invocation, or authority state.")

(defun niwa-skills--activation-reminder (path skill)
  "Return an optional discovery notice for SKILL matching PATH."
  (format
   "Optional skill `%s` matches the path `%s` from your tool call: %s\nThis notice does not invoke the skill."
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
only after delivery.  Path notices do not change the catalog."
  (with-current-buffer buffer
    (when (and skills (niwa-tools-resource-route "skill"))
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
