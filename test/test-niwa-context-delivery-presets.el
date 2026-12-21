;;; test-niwa-context-delivery-presets.el --- Preset context delivery -*- lexical-binding: t -*-

;;; Commentary:
;; Offline acceptance for what the built-in presets send across turns on
;; both engines, with the provider adapter that replays retained deliveries.

;;; Code:

(require 'niwa-roster-test-support
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-roster-test-support"))
(require 'niwa-skills-invoke)
(require 'niwa-tool-render-data)

(niwa-deftest niwa-context-delivery-presets (:quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply ',preset)
    (niwa-define-preset niwa-test-indexes
      :parents (,preset) :context-components '(workspace-config environment memory))
    (let ((niwa-memory-dirs '(".agents/memory/"))
          (agents (file-name-concat root "AGENTS.md")))
      (write-region "Cite RULE-ONE.\n" nil agents nil 'silent)
      (make-directory (file-name-concat root ".agents/memory") t)
      (write-region "- [PREF-MARK](pref.md) - prefers tabs\n" nil
                    (file-name-concat root ".agents/memory/MEMORY.md") nil 'silent)
      (write-region "PREF-BODY" nil (file-name-concat root ".agents/memory/pref.md") nil 'silent)
      (niwa-skills-test--write-skill (file-name-concat root ".niwa/skills") "fixture"
                                     (concat "name: fixture\ndescription: SKILL-DESC "
                                             (make-string 60 ?界) " hidden-trigger") "Fixture body")
      (niwa-skills-install session buffer)
      (niwa-tool-render-data-install-provider-adapter)
      (unwind-protect
          (cl-flet ((send (prompt) (nth 1 (niwa-roster-test--turn prompt nil)))
                    (count (needle input) (1- (length (split-string input (regexp-quote needle))))))
            (let ((first (send "First DECISION-ONE.")))
              (dolist (text '("RULE-ONE" "<env>" "not proof or permission" "niwa://docs/memory.md"))
                (should (= 1 (count text first))))
              (should (= 1 (count "PREF-MARK" first)))
              (should-not (string-search "PREF-BODY" first))
              (should-not (string-search "prefers tabs" first))
              (should-not (string-search "hidden-trigger" first))
              (dolist (text '("## Skills" "fixture: SKILL-DESC" "use one when it fits the task"
                              "Skills marked [read to use]"))
                (should (= (if (eq ',preset 'niwa-standard) 1 0) (count text first))))
              (dolist (text '("## Persistent memory" "## How to save memories" "### How to use skills"
                              "Fixture body" "## Tools"
                              "## Resources" "## Journal" "## Agent Choices"))
                (should-not (string-search text first))))
            ;; Unchanged observations are retained, not sent again.
            (let ((second (send "Second.")))
              (if (eq engine 'acp)
                  (should-not (string-search "<system-reminder>" second))
                (should (string-search "DECISION-ONE" second))
                (should (= (if (eq ',preset 'niwa-standard) 1 0) (count "SKILL-DESC" second)))
                (should (= 1 (count "<env>" second)))
                (should (= 1 (count "RULE-ONE" second)))
                (should (< (string-search "<env>" second) (string-search "Second." second)))))
            ;; A changed AGENTS.md replaces only its own section.
            (write-region "Cite RULE-TWO.\n" nil agents nil 'silent)
            (let ((third (send "Third.")))
              (should (= 1 (count "RULE-TWO" third)))
              (should (< (string-search "Third." third) (string-search "RULE-TWO" third)))
              (should (= (if (eq engine 'acp) 0 1) (count "<env>" third)))
              (unless (eq engine 'acp)
                (should (< (string-search "<env>" third) (string-search "Third." third)))))
            ;; An explicit index selection sees the new version on either engine.
            (write-region "- [PREF-UPDATED](pref.md) - prefers spaces\n" nil
                          (file-name-concat root ".agents/memory/MEMORY.md") nil 'silent)
            (niwa-preset-apply 'niwa-test-indexes)
            (let ((custom (send "Fourth.")))
              (should (= 1 (count "PREF-UPDATED" custom)))
              ;; Switching presets does not erase gptel's retained history.
              (should (= (if (and (eq ',preset 'niwa-standard) (not (eq engine 'acp))) 1 0)
                         (count "SKILL-DESC" custom)))))
        (niwa-tool-render-data-uninstall-provider-adapter))))
  (preset) niwa-standard niwa-minimal)

(provide 'test-niwa-context-delivery-presets)
;;; test-niwa-context-delivery-presets.el ends here
