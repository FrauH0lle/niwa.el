;;; niwa-tool-skills.el --- Skill tool schemas -*- lexical-binding: t -*-

;;; Commentary:

;; Registers the model-facing Skill tool schema.  Invocation,
;; lookup, and rendering behavior remains owned by `niwa-skills-invoke'.

;;; Code:

(require 'niwa-tool-registry)

(autoload 'niwa-skills--invoke-handler "niwa-skills-invoke")
(autoload 'niwa-skills--render-skill-tool "niwa-skills-invoke")

;; `niwa-skills-invoke'
(declare-function niwa-skills--invoke-handler
                  "niwa-skills-invoke" (callback args))
(declare-function niwa-skills--render-skill-tool
                  "niwa-skills-invoke" (name args result render-data))


;;
;;; Registration

;;;###autoload
(defun niwa-tool-skills--register ()
  "Register the Skill tool."
  (niwa-define-tool
    :name "skill"
    :description "Prepare inline or fork a skill; preparation can run skill-authored shell or Elisp through normal permission checks."
    :prompt-file "prompts/tools/skill.md"
    :handler #'niwa-skills--invoke-handler
    :args ((name string :required
                 "The canonical skill name from skill://.")
           (arguments string :optional
                      "Optional argument string passed to the skill."))
    :async-p t
    :read-only-p t
    :get-name (lambda (args) (plist-get args :name))
    :groups (util)
    :renderer '((success . niwa-skills--render-skill-tool))))

(provide 'niwa-tool-skills)
;;; niwa-tool-skills.el ends here
