;;; test-niwa-context-delivery.el --- Retained context tests -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise real context changes and the delivery transaction without a network.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-context-delivery)
(require 'niwa-reminders)
(require 'niwa-agents)
(require 'niwa-goal)
(require 'niwa-skills-prompt)
(require 'niwa-workspace)
(require 'niwa-workspace-identity)
(require 'niwa-journal-index)
(require 'gptel-openai)

(niwa-deftest niwa-context-delivery--record-edit ()
  ,test
  (test)
  :doc "records the character generation observed by normal edit hooks"
  (with-temp-buffer
    (insert "history")
    (niwa-context-delivery--record-edit)
    (should (= niwa-context-delivery--edit-tick (buffer-chars-modified-tick)))))

(niwa-deftest niwa-context-delivery--invalidate ()
  ,test
  (test)
  :doc "append preserves the cursor; an earlier edit discards derived observations"
  (with-temp-buffer
    (insert "history")
    (setq niwa-context-delivery--cache (list (point-marker)))
    (niwa-context-delivery--record-edit)
    (niwa-context-delivery--invalidate (point-max) (point-max))
    (should niwa-context-delivery--cache)
    (niwa-context-delivery--invalidate (point-min) (point-max))
    (should-not niwa-context-delivery--cache)))

(niwa-deftest niwa-context-delivery--previous ()
  ,test
  (test)
  :doc "uses newest trusted deliveries, rejecting user-authored lookalikes"
  (with-temp-buffer
    (let ((old (niwa--format-hook-audit-record
                '(:type injected-reminders :items ((:type context-memory :body "old")))))
          (new (niwa--format-hook-audit-record
                '(:type injected-reminders :items ((:type context-memory :body "new"))))))
      (insert "A summary quotes `" niwa--hook-audit-open "`.\n"
              old (substring-no-properties new))
      (should (equal '((context-memory . "old"))
                     (niwa-context-delivery--previous '(context-memory))))
      (insert new)
      (should (equal '((context-memory . "new"))
                     (niwa-context-delivery--previous '(context-memory))))
      ;; Rewind and control rollback replace text with edit hooks inhibited.
      (let ((inhibit-modification-hooks t))
        (erase-buffer)
        (insert (make-string 2000 ?x)))
      (insert "An ordinary edit follows the silent replacement.")
      (should-not (niwa-context-delivery--previous '(context-memory)))
      (insert old)
      (should (equal '((context-memory . "old"))
                     (niwa-context-delivery--previous '(context-memory)))))))

(niwa-deftest niwa-context-delivery-native ()
  ,test
  (test)
  :doc "derives latest receipts for one native conversation, never isolated or foreign turns"
  (with-temp-buffer
    (cl-flet ((record (native &rest items)
                (insert (niwa--format-hook-audit-record
                         (append (list :type 'injected-reminders :phase 'turn-start :items items)
                                 (when native (list :native native)))))))
      (should-not (niwa-context-delivery-native "X"))
      (record "X" '(:type context-memory :body "M1")
              '(:type context-journal :body "J1")
              '(:type context-journal :body "J2"))
      ;; An isolated turn and another conversation never reached X.
      (record nil '(:type context-memory :body "ISOLATED"))
      (record "Y" '(:type context-memory :body "OTHER"))
      (record "X" '(:type context-memory :body "M2"))
      (should (equal "M2" (alist-get 'context-memory (niwa-context-delivery-native "X"))))
      (should (equal "J2" (alist-get 'context-journal (niwa-context-delivery-native "X"))))
      (should (= 2 (length (niwa-context-delivery-native "X"))))
      (should-not (niwa-context-delivery-native nil))
      ;; Compaction/rewind derives only what the retained segment contains.
      (erase-buffer)
      (should-not (niwa-context-delivery-native "X"))
      (record "X" '(:type context-memory :body "M3"))
      (should (equal '((context-memory . "M3")) (niwa-context-delivery-native "X"))))))

(niwa-deftest niwa-context-delivery--message-text ()
  ,test
  (test)
  :doc "accepts native user text containers but rejects tool results and assistant prose"
  (dolist (message '((:role "user" :content "state")
                     (:role "user" :content [(:type "input_text" :text "state")])
                     (:role "user" :parts [(:text "state")])))
    (should (equal "state" (niwa-context-delivery--message-text message))))
  (should-not (niwa-context-delivery--message-text
               '(:role "assistant" :content "state")))
  (should-not (niwa-context-delivery--message-text
               '(:role "user" :content [(:type "tool_result" :content "state")]))))

(niwa-deftest niwa-context-delivery--previous/selection ()
  ,test
  (test)
  :doc "acknowledges actual selected order rather than full-source state or substrings"
  (with-temp-buffer
    (let ((backend (gptel--make-openai)) messages)
      (dolist (body '("A" "B" "A"))
        (let ((record (list :type 'injected-reminders :state-prefix (unless messages "live")
                            :items (list (list :type 'context-memory :body body)))))
          (insert (niwa--format-hook-audit-record record))
          (let ((state (niwa-context-delivery-state-messages backend record)))
            (niwa-context-delivery-admit "/root" (if (= (length messages) 2) 3 (length messages))
                                         state record)
            (push (car state) messages))))
      (let* ((a (car (last messages))) (b (cadr messages))
             (data (list :messages (vector a b (copy-tree a t)))))
        ;; A quote at slot 2 cannot stand in for the missing update at slot 3.
        (should-not (niwa-context-delivery--previous '(context-memory) data))
        (should (equal '((context-memory . "A"))
                       (niwa-context-delivery--previous
                        '(context-memory) (list :messages (vector a b (copy-tree a t) a)))))
        (should-not (niwa-context-delivery--previous
                     '(context-memory) '(:messages [(:role "user" :content "new task")])))
        (should-not (niwa-context-delivery--previous
                     '(context-memory) (list :messages (vector b))))))))

(niwa-deftest niwa-context-delivery-updates ()
  ,test
  (test)
  :doc "reconstruct sparse scoped list replacements and reject a severed chain"
  (let* ((stable (make-string 800 ?λ))
         (prefix (concat stable "\n### Local: memory://local-niwa/\n- [Same](topic.md)\n"
                         "### Global: memory://global-niwa/\n"))
         (a (concat prefix "- [Same](topic.md)"))
         (b (concat prefix "- [New](topic.md)"))
         (first (list (cons 'context-memory a)))
         (second (list (cons 'context-memory b)))
         (change (lambda (to from)
                   (niwa-context-delivery-updates (niwa-context-delivery-entries to from) from)))
         (ab (funcall change second first))
         (ba (funcall change first second))
         (body (plist-get (car ab) :body)))
    (should (plist-get (car ab) :edits))
    (should (string-search "memory://global-niwa/" body))
    (should-not (string-search "local-niwa" body))
    (should (string-search "[Same]" body))
    (should (string-search "[New]" body))
    (should-not (string-search stable (prin1-to-string ab)))
    (should (equal second (niwa-context-delivery-effective ab first)))
    (should (equal first (niwa-context-delivery-effective ba second)))
    (should-not (funcall change second (niwa-context-delivery-effective ab first)))
    (dolist (broken (list (niwa-context-delivery-effective ba nil)
                          (niwa-context-delivery-effective ba first)
                          (niwa-context-delivery-effective
                           (list (plist-put (copy-sequence (car ab)) :body "damaged")) first)))
      (should (equal a (plist-get (car (funcall change first broken)) :body))))
    (with-temp-buffer
      (dolist (entries (list (funcall change first nil) ab ba))
        (insert (niwa--format-hook-audit-record
                 (list :type 'injected-reminders :native "x" :items entries))))
      (should (equal first (niwa-context-delivery-native "x")))
      (should (equal first (niwa-context-delivery--previous nil)))))

  :doc "scope agent changes to named roles or tiers even when the keys coincide"
  (let* ((prefix (concat (make-string 800 ?x) "\nNamed roles:\n- same: role\nTiers:\n"))
         (old (list (cons 'context-agent-choices (concat prefix "- same: old"))))
         (new (list (cons 'context-agent-choices (concat prefix "- same: new"))))
         (change (niwa-context-delivery-updates (niwa-context-delivery-entries new old) old))
         (body (plist-get (car change) :body)))
    (should (string-search "Tiers:" body))
    (should-not (string-search "Named roles:" body))
    (should (equal new (niwa-context-delivery-effective change old))))

  :doc "compare the rendered note including labels at exactly half, and clear explicitly"
  (let ((change (lambda (n)
                  (let* ((prefix (concat (make-string n ?x) "\nnear\n"))
                         (before (list (cons 'context-environment (concat prefix "old"))))
                         (after (list (cons 'context-environment (concat prefix "new")))))
                    (car (niwa-context-delivery-updates
                          (niwa-context-delivery-entries after before) before))))))
    (let* ((probe (funcall change 800))
           (edge (- (* 2 (length (plist-get probe :body))) (length "\nnear\nnew"))))
      (should (plist-get probe :edits))
      (should-not (plist-get (funcall change (1- edge)) :edits))
      (should (plist-get (funcall change edge) :edits))
      (should (plist-get (funcall change (1+ edge)) :edits))))
  (let* ((empty (niwa-context-delivery--format 'memory niwa-context-delivery--empty-body))
         (old '((context-memory . "prior")))
         (entries (niwa-context-delivery-entries (list (cons 'context-memory empty)) old)))
    (should (string-search "Cleared" (plist-get (car entries) :body)))
    (should (equal empty (alist-get 'context-memory (niwa-context-delivery-effective entries old))))))

(niwa-deftest niwa-context-delivery-updates/receipts ()
  ,test
  (test)
  :doc "a damaged cleared note does not acknowledge the empty state"
  (let* ((empty (niwa-context-delivery--empty 'context-journal))
         (old '((context-journal . "old")))
         (entry (car (niwa-context-delivery-updates
                      (niwa-context-delivery-entries (list (cons 'context-journal empty)) old) old))))
    (should (plist-get entry :cleared))
    (plist-put entry :body "Not cleared")
    (should (eq 'unknown (cdar (niwa-context-delivery-effective (list entry) old)))))

  :doc "bound patch chains and fold appended receipts only once"
  (with-temp-buffer
    (let ((full 0) previous (calls 0) (apply-entry (symbol-function 'niwa-context-delivery--apply)))
      (dotimes (i 108)
        (let* ((body (format "%s\nnear\n%d" (make-string 500 ?x) i))
               (items (niwa-context-delivery-updates
                       (list (list :type 'context-environment :body body)) previous)))
          (unless (plist-get (car items) :edits) (cl-incf full))
          (insert (niwa--format-hook-audit-record
                   (list :type 'injected-reminders :native "x" :items items)))
          (setq previous (niwa-context-delivery-effective items previous))))
      (should (> full 1))
      (cl-letf (((symbol-function 'niwa-context-delivery--apply)
                 (lambda (&rest args) (cl-incf calls) (apply apply-entry args))))
        (should (equal previous (niwa-context-delivery-native "x")))
        ;; Cold reconstruction starts at the last full copy, then warm reads do no work.
        (should (= calls 9)) ; One full copy followed by eight patches.
        (setq calls 0)
        (should (equal previous (niwa-context-delivery-native "x")))
        (should (zerop calls))
        (insert (niwa--format-hook-audit-record
                 '(:type injected-reminders :native "x" :items ((:type context-memory :body "one")))))
        (should (equal "one" (alist-get 'context-memory (niwa-context-delivery-native "x"))))
        (should (= calls 1)))))

  :doc "an SDK reset retires just that conversation even without any new items"
  (with-temp-buffer
    (insert (niwa--format-hook-audit-record
             '(:type injected-reminders :native "x" :items ((:type context-memory :body "prior")))))
    (should (niwa-context-delivery-native "x"))
    (insert (niwa--format-hook-audit-record
             '(:type native-state-reset :native "x" :generation 1)))
    (should-not (niwa-context-delivery-native "x")))

  :doc "repeated authored headings cannot mislabel the changed file"
  (let* ((root (make-temp-file "niwa-guidance" t))
         (workspace (niwa-workspace--create :root (file-name-as-directory root)))
         (context (niwa-system--make-context workspace root nil (current-buffer)))
         (first (file-name-concat root "AGENTS.md"))
         (second (file-name-concat root "AGENTS.local.md"))
         (observe (lambda (old)
                    (niwa-context-delivery-updates
                     (niwa-context-delivery-entries
                      (niwa-context-delivery--observations '(workspace-config) context) old) old))))
    (unwind-protect
        (progn
          (dolist (file (list first second))
            (with-temp-file file (insert (make-string 600 ?x) "\n### Build\nnear\nold")))
          (let ((old (niwa-context-delivery-effective (funcall observe nil) nil)))
            (with-temp-file second (insert (make-string 600 ?x) "\n### Build\nnear\nchanged"))
            (let* ((items (funcall observe old)) (body (plist-get (car items) :body)))
              (should (plist-get (car items) :edits))
              (should (string-search second body))
              (should-not (string-search first body))
              (should (equal (niwa-context-delivery-effective (funcall observe nil) nil)
                             (niwa-context-delivery-effective items old))))))
      (delete-directory root t))))

(niwa-deftest niwa-context-delivery--observations (:quiet t)
  ,test
  (test)
  :doc "an empty selection creates no retained context"
  (should-not (niwa-context-delivery--observations nil nil))

  :doc "instruction-only selections do not create fact updates"
  (let* ((root (make-temp-file "niwa-instruction-context-" t))
         (workspace (niwa-workspace--create :root (file-name-as-directory root)
                                               :id root :type 'project :name "rules"))
         (session (niwa-session-create "rules" workspace)))
    (unwind-protect
        (with-temp-buffer
          (with-temp-file (file-name-concat root "AGENTS.md")
            (insert "# Repository rules\nInclude RULE-MARKER in reports.\n"))
          (let ((observations
                 (niwa-context-delivery--observations
                  '(workspace-config)
                  (niwa-system--make-context workspace root session (current-buffer)))))
            (should (equal '(context-workspace-config) (mapcar #'car observations)))
            (should (string-search "RULE-MARKER" (cdar observations)))
            (should-not (string-search "Current session state." (cdar observations)))))
      (delete-directory root t))))

(niwa-deftest niwa-context-delivery-stage (:quiet t)
  ,test
  (test)
  :doc "retains changes, retries abandoned staging, and rehydrates after context loss"
  (let* ((niwa-journal-max-age-days nil)
         (root (make-temp-file "niwa-context-" t))
         (default-directory (file-name-as-directory root))
         (workspace (niwa-workspace--create :root default-directory :id root
                                               :type 'project :name "context"))
         (session (niwa-session-create "context" workspace))
         (niwa-memory-dirs '(".agents/memory/"))
         (niwa-skills-include-bundled nil)
         (niwa-skill-dirs '(".agents/skills/"))
         (gptel--known-backends nil)
         (backend (gptel-make-openai "context-test" :key "test" :host "example.test" :models '(test))))
    (unwind-protect
        (with-temp-buffer
          (make-directory (file-name-concat root ".agents/memory") t)
          (make-directory (file-name-concat root ".agents/skills/fixture") t)
          (with-temp-file (file-name-concat root ".agents/skills/fixture/SKILL.md")
            (insert "---\nname: fixture\ndescription: Inspect fixture state.\n---\nFixture guidance.\n"))
          (setf (niwa-session-skills session)
                (niwa-skills-scan root nil workspace))
          (setq-local niwa--session session)
          (insert "Current user task\n")
          (let* ((digest (niwa-journal-store-publish-digest
                          root
                          (list :capture-id (make-string 64 ?a) :session "context-session"
                                :session-name "Context" :workspace (make-string 64 ?b)
                                :trigger 'session-end :segment 1 :source-revision (make-string 64 ?c)
                                :turns '(1) :turn-ids (list (make-string 64 ?d))
                                :created "2026-09-07T12:00:00Z" :model "provider:model")
                          "## Done\n- none\n## Learned\n- Observed: journal lesson.\n## Surprised\n- none\n## Unfinished\n- none"))
                 (data (list :messages [(:role "user" :content "Current user task")]))
                 (fsm (gptel-make-fsm :info (list :buffer (current-buffer)
                                                  :backend backend :data data
                                                  :tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "read")))
                                                  :position (point-marker))))
                 (system (niwa-system-build-prompt 'standard :retained t
                                                      :session session)))
            (niwa-context-delivery-stage fsm)
            ;; Workspace instructions, Goals, and memory are empty on first delivery.
            (should (= 5 (length (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries))))
            ;; Retrying undelivered staging neither acknowledges nor duplicates it.
            (niwa-context-delivery-stage fsm)
            (should (= 5 (length (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries))))
            (niwa-reminders--handle-inject fsm)
            (let ((body (plist-get (aref (plist-get data :messages) 0)
                                   :content)))
              (should-not (string-search "Fixture guidance." body))
              (should (string-search "## Skills\n" body))
              (dolist (text '("## Environment\n" "## Tools\n"
                              "## Journal\n" "## Resources\n" "`sessions://`" "<env>"
                              "Unreviewed digests: 1" "journal lesson"
                              "fixture: Inspect fixture state."))
                (should (string-search text body)))
              (should-not (string-match-p "## [^\n]+\n+## " body))
              (should-not (string-search "## Memory" body)))
            (let ((prefix (copy-tree (plist-get data :messages) t)))
              (niwa-context-delivery-stage fsm)
              (should-not (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries))
              (make-directory (expand-file-name ".agents/memory" root) t)
              (with-temp-file (expand-file-name ".agents/memory/MEMORY.md" root)
                (insert "- [new remembered context](fact.md) - summary\n"))
              (niwa-context-delivery-stage fsm)
              ;; A change before delivery replaces the pending section.
              (with-temp-file (file-name-concat root ".agents/memory/MEMORY.md")
                (insert "- [latest pending memory state](fact.md) - summary\n"))
              (niwa-context-delivery-stage fsm)
              (let ((entries (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries)))
                (should (equal '(context-memory)
                               (mapcar (lambda (entry) (plist-get entry :type)) entries))))
              (niwa-reminders--handle-inject fsm)
              (let ((body (plist-get (car (last (append (plist-get data :messages) nil)))
                                     :content)))
                (dolist (text '("## Memory\n" "This updates only Memory;"
                                "all other previously supplied state remains applicable."
                                "(fact.md)" "latest pending memory state"))
                  (should (string-search text body)))
                (dolist (text '("## Environment\n" "## Active Goal\n"
                                "## Skills\n" "## Resources\n"
                                "new remembered context" "## Memory context"))
                  (should-not (string-search text body)))
                (should (string-search "Topics in precedence order" body)))
              (should (equal prefix (cl-subseq (plist-get data :messages) 0 (length prefix))))
              (should (equal system (niwa-system-build-prompt 'standard :retained t
                                                               :session session))))
            ;; Filtering the latest delivery breaks the chain, even though its
            ;; audit record remains.  Refresh all six sections once.
            (let ((messages (plist-get data :messages)))
              (setf (plist-get data :messages)
                    (cl-subseq messages 0 (1- (length messages)))))
            (niwa-context-delivery-stage fsm)
            (should (plist-get (gptel-fsm-info fsm) :niwa-state-prefix))
            (should (equal '(context-environment context-tools context-skills
                             context-memory context-journal context-resources)
                           (mapcar (lambda (entry) (plist-get entry :type))
                                   (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries))))
            (niwa-reminders--handle-inject fsm)
            (should (= 2 (length (plist-get data :messages))))
            ;; Removing an index reports its absence while preserving prior context.
            (delete-file (expand-file-name ".agents/memory/MEMORY.md" root))
            (niwa-context-delivery-stage fsm)
            (let ((entry (cl-find 'context-memory
                                  (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries)
                                  :key (lambda (item) (plist-get item :type)))))
              (should entry)
              (should (string-search "None currently available or active." (plist-get entry :body)))
              (should-not (string-search "[Fact]" (plist-get entry :body))))
            (niwa-reminders--handle-inject fsm)
            ;; Repository changes neither rewrite history nor repeat current facts.
            (with-temp-file (file-name-concat root "AGENTS.md")
              (insert "# Repository rules\nInclude UPDATED-RULE in reports.\n"))
            (niwa-context-delivery-stage fsm)
            (let ((entries (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries)))
              (should (equal '(context-workspace-config)
                             (mapcar (lambda (entry) (plist-get entry :type)) entries)))
              (should (string-search "UPDATED-RULE" (plist-get (car entries) :body))))
            (niwa-reminders--handle-inject fsm)
            ;; Coverage changes update only journal, without rewriting the system.
            (niwa-journal-store-publish-review
             root (list :pass-id (make-string 64 ?e) :workspace (make-string 64 ?b)
                        :created "2026-09-08T12:00:00Z" :model "provider:model"
                        :focus "" :digests (list (plist-get digest :id))
                        :proposals nil :references nil))
            (setf (niwa-workspace-journal-observation workspace) nil)
            (niwa-context-delivery-stage fsm)
            (let ((entries (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries)))
              (should (equal '(context-journal)
                             (mapcar (lambda (entry) (plist-get entry :type)) entries)))
              (should (string-search "Unreviewed digests: 0" (plist-get (car entries) :body)))
              (should (string-search "journal lesson" (plist-get (car entries) :body))))
            (niwa-reminders--handle-inject fsm)
            (niwa-context-delivery-stage fsm)
            (should-not (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries))
            (should (equal system (niwa-system-build-prompt 'standard :retained t
                                                             :session session)))
            ;; Loss of the map explicitly clears the previous journal observation.
            (delete-file (file-name-concat (niwa-journal-store-directory root)
                                          (plist-get digest :file)))
            (setf (niwa-workspace-journal-observation workspace) nil)
            (niwa-context-delivery-stage fsm)
            (let ((entries (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries)))
              (should (equal '(context-journal)
                             (mapcar (lambda (entry) (plist-get entry :type)) entries)))
              (should (string-search "None currently available or active."
                                     (plist-get (car entries) :body))))
            (niwa-reminders--handle-inject fsm)
            ;; Completing a delivered Goal explicitly retires its facts and policy.
            (setf (niwa-session-goal session)
                  (niwa-goal--create :id "context-goal" :objective "Inspect the fixture"
                                       :status 'active :tokens-used 100 :turns-run 1))
            (niwa-context-delivery-stage fsm)
            (niwa-reminders--handle-inject fsm)
            ;; Usage and the turn count move with every charge or turn and
            ;; re-send nothing.
            (cl-incf (niwa-goal-tokens-used (niwa-session-goal session)))
            (niwa-context-delivery-stage fsm)
            (should-not (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries))
            (cl-incf (niwa-goal-turns-run (niwa-session-goal session)))
            (niwa-context-delivery-stage fsm)
            (should-not (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries))
            (setf (niwa-goal-status (niwa-session-goal session)) 'complete)
            (niwa-context-delivery-stage fsm)
            (dolist (type '(context-active-goal context-goal-policy))
              (let ((entry (cl-find type
                                    (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries)
                                    :key (lambda (item) (plist-get item :type)))))
                (should entry)
                (should (string-search
                         "None currently available or active."
                         (plist-get entry :body)))
                (should-not (string-search "Inspect the fixture" (plist-get entry :body)))))
            (niwa-reminders--handle-inject fsm)
            ;; A restored transcript needs no process-local delivery state.
            (let ((text (buffer-string)))
              (with-temp-buffer
                (insert text)
                (should (= 9 (length (niwa-context-delivery--previous
                                      '(context-workspace-config context-goal-policy context-environment
                                        context-active-goal context-tools context-skills context-memory
                                        context-journal context-resources)))))))
            ;; Filtering payload history rearms delivery even if source is intact.
            (setf (plist-get data :messages) [(:role "user" :content "Selected new task")])
            (niwa-context-delivery-stage fsm)
            ;; Empty observations are not resent after their earlier state is filtered.
            (should (= 5 (length (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries))))
            (niwa-reminders--handle-inject fsm)
            (with-temp-file (file-name-concat root ".agents/memory/MEMORY.md")
              (insert "- [restore remembered context](fact.md) - summary\n"))
            (niwa-context-delivery-stage fsm)
            (niwa-reminders--handle-inject fsm)
            ;; Removing the retained observations (compaction or rewind) rearms delivery.
            (erase-buffer)
            (set-marker (plist-get (gptel-fsm-info fsm) :position) (point-max))
            (niwa-context-delivery-stage fsm)
            (let* ((entries (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries))
                   (memory (cl-find 'context-memory entries :key (lambda (item) (plist-get item :type)))))
              (should (= 6 (length entries)))
              (should (string-search "restore remembered context" (plist-get memory :body))))))
      (delete-directory root t)))

  :doc "an empty first delivery skips workspace-config, Goal, memory, journal and resources"
  (let* ((root (make-temp-file "niwa-empty-first-" t))
         (niwa-memory-dirs '(".agents/memory/"))
         (workspace (niwa-workspace--create :root (file-name-as-directory root)
                                               :id root :type 'project :name "empty"))
         (session (niwa-session-create "empty" workspace)))
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--session session)
          (let* ((fsm (gptel-make-fsm :info (list :buffer (current-buffer)
                                                  :data (list :messages [(:role "user" :content "Task")]))))
                 (types (progn
                          (niwa-context-delivery-stage fsm)
                          (mapcar (lambda (entry) (plist-get entry :type))
                                  (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries)))))
            (should (memq 'context-environment types))
            (dolist (type '(context-workspace-config context-goal-policy
                            context-active-goal context-memory context-journal context-resources))
              (should-not (memq type types)))
            ;; Negative control: real guidance that ends with the empty
            ;; sentence is not empty and must still reach the model.
            (with-temp-file (file-name-concat root "AGENTS.md")
              (insert "Always run make check.\nNone currently available or active."))
            (setf (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries) nil)
            (niwa-context-delivery-stage fsm)
            (let ((entry (cl-find 'context-workspace-config
                                  (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries)
                                  :key (lambda (e) (plist-get e :type)))))
              (should entry)
              (should (string-search "Always run make check." (plist-get entry :body))))))
      (delete-directory root t)))

  :doc "inspection-only Read skips initial Resources but clears a delivered roster once"
  (let* ((root (make-temp-file "niwa-context-resources-" t))
         (workspace (niwa-workspace--create :root root))
         (session (niwa-session--create :workspace workspace :working-directory root
                                        :tool-inspections '((:inspect tools))))
         (niwa-context-components '(resources))
         (gptel--known-backends nil)
         (backend (gptel-make-openai "context-resources" :key "test"
                                     :host "example.test" :models '(test))))
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--session session)
          (niwa-session-set-root-buffer session (current-buffer))
          (insert "Task\n")
          (let* ((limit (list :owner session :session session :native '(tools)))
                 (info (list :buffer (current-buffer) :backend backend :position (point-marker)
                             :data (list :messages [(:role "user" :content "Task")])
                             :tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "read")))
                             :niwa-limited-read limit))
                 (fsm (gptel-make-fsm :info info)))
            (should (eq 'native (niwa-tools-inspection-allowed-p session fsm 'tools)))
            (niwa-context-delivery-stage fsm)
            (should-not (plist-get info :niwa-reminder-entries))
            (plist-put info :niwa-limited-read nil)
            (niwa-context-delivery-stage fsm)
            (should (string-search "sessions://current/attachments/"
                                   (plist-get (car (plist-get info :niwa-reminder-entries)) :body)))
            (niwa-reminders--handle-inject fsm)
            (plist-put info :niwa-limited-read limit)
            (niwa-context-delivery-stage fsm)
            (let ((entries (plist-get info :niwa-reminder-entries)))
              (should (length= entries 1))
              (should (eq 'context-resources (plist-get (car entries) :type)))
              (should (string-search "None currently available or active." (plist-get (car entries) :body))))
            (niwa-reminders--handle-inject fsm)
            (niwa-context-delivery-stage fsm)
            (should-not (plist-get info :niwa-reminder-entries))))
      (delete-directory root t)))

  :doc "expiry replaces a delivered journal observation even with a warm journal cache"
  (let* ((root (make-temp-file "niwa-context-expiry-" t))
         (workspace (niwa-workspace--create :root root))
         (session (niwa-session--create :workspace workspace :working-directory root))
         (niwa-journal-max-age-days 14)
         (niwa-system-retained-components '(journal))
         (gptel--known-backends nil)
         (backend (gptel-make-openai "context-expiry-test" :key "test"
                                     :host "example.test" :models '(test)))
         (deadline (+ (float-time (date-to-time "2026-09-01T12:00:00Z")) (* 14 86400)))
         (now (1- deadline))
         (real-time (symbol-function 'float-time)))
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--session session)
          (insert "Current task\n")
          (let* ((entry (niwa-journal-store-publish-digest
                         root
                         (list :capture-id (make-string 64 ?a) :session "expiry-session"
                               :session-name "Expiry" :workspace (niwa-workspace-identity-ensure root)
                               :trigger 'session-end :segment 1 :source-revision (make-string 64 ?b)
                               :turns '(1) :turn-ids (list (make-string 64 ?c))
                               :created "2026-09-01T12:00:00Z" :model "test:model")
                         "## Done\n- none\n## Learned\n- Observed: RETAINED-JOURNAL-CANARY.\n## Surprised\n- none\n## Unfinished\n- none"))
                 (data (list :messages [(:role "user" :content "Current task")]))
                 (fsm (gptel-make-fsm :info (list :buffer (current-buffer) :backend backend
                                                  :data data :position (point-marker)))))
            (cl-letf (((symbol-function 'float-time)
                       (lambda (&optional time) (if time (funcall real-time time) now))))
              (niwa-context-delivery-stage fsm)
              (should (string-search "RETAINED-JOURNAL-CANARY"
                                     (plist-get (car (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries)) :body)))
              (niwa-reminders--handle-inject fsm)
              (niwa-context-delivery-stage fsm)
              (should-not (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries))
              (let ((observation (niwa-workspace-journal-observation workspace)))
                (setq now deadline)
                (niwa-context-delivery-stage fsm)
                (should (eq observation (niwa-workspace-journal-observation workspace)))
                (let ((updates (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries)))
                  (should (equal '(context-journal) (mapcar (lambda (row) (plist-get row :type)) updates)))
                  (should (string-search "Cleared. None currently available or active." (plist-get (car updates) :body)))
                  (should-not (string-search "RETAINED-JOURNAL-CANARY" (plist-get (car updates) :body)))))
              (niwa-reminders--handle-inject fsm)
              (niwa-context-delivery-stage fsm)
              (should-not (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries))
              (should (equal entry (niwa-journal-store-read root (plist-get entry :file)))))))
      (delete-directory root t)))

  :doc "agent delivery respects frozen component selection"
  (let* ((root (make-temp-file "niwa-agent-context-" t))
         (workspace (niwa-workspace--create :root (file-name-as-directory root)
                                               :id root :type 'project :name "scope"))
         (session (niwa-session-create "scope" workspace)))
    (unwind-protect
        (with-temp-buffer
          (setf (niwa-session-goal session)
                (niwa-goal--create :id "root-goal" :objective "ROOT-ONLY-OBJECTIVE"
                                     :status 'active :tokens-used 100 :turns-run 1))
          (setq-local niwa--session session
                      niwa--agent-invocation
                      (niwa-agent-invocation--create
                       :agent (niwa-agent--create :name "readonly"
                                                     :context-components '(environment))))
          (let ((fsm (gptel-make-fsm :info (list :buffer (current-buffer)))))
            (niwa-context-delivery-stage fsm)
            (should (equal '(context-environment)
                           (mapcar (lambda (entry) (plist-get entry :type))
                                   (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries))))
            (let ((body (plist-get (car (plist-get (gptel-fsm-info fsm)
                                                  :niwa-reminder-entries)) :body)))
              (should (string-search "## Environment\n" body))
              (dolist (excluded '("## Active Goal\n" "ROOT-ONLY-OBJECTIVE"
                                  "## Skills\n" "## Memory\n" "## Resources\n"))
                (should-not (string-search excluded body))))))
      (delete-directory root t)))

  :doc "a default agent inherits root context, minus Goal and journal, with its own tools"
  (let* ((root (make-temp-file "niwa-agent-tools-" t))
         (workspace (niwa-workspace--create :root (file-name-as-directory root)
                                               :id root :type 'project :name "tools"))
         (session (niwa-session-create "tools" workspace)))
    (unwind-protect
        (with-temp-buffer
          (niwa-tools-register)
          (write-region "PROJECT-RULE-7731" nil (file-name-concat root "AGENTS.md") nil 'silent)
          (setf (niwa-session-goal session)
                (niwa-goal--create :id "root-goal" :objective "ROOT-ONLY-OBJECTIVE"
                                     :status 'active :tokens-used 100 :turns-run 1))
          (setf (niwa-session-tool-catalog session)
                '((("niwa" "task-write") . "Track a plan")))
          (setq-local niwa--session session)
          ;; Freezing in the root's buffer resolves the delegator, as dispatch does.
          (let ((agent (niwa-agent-freeze (niwa-agent-default))))
            (setq-local niwa--agent-invocation
                        (niwa-agent-invocation--create
                         :agent agent :parent-session session :path "/root/worker"
                         :tool-catalog '((("niwa" "imenu") . "Outline")
                                         (("niwa" "read") . "Read files")))))
          (setq-local gptel-tools
                      (list (niwa-tool-gptel-tool (niwa-tool-get "eval"))))
          (let ((fsm (gptel-make-fsm :info (list :buffer (current-buffer)
                                                :tools gptel-tools))))
            (niwa-context-delivery-stage fsm)
            (let* ((entries (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries))
                   (types (mapcar (lambda (entry) (plist-get entry :type)) entries))
                   (body (mapconcat (lambda (entry) (plist-get entry :body)) entries "\n"))
                   (tools (plist-get (cl-find 'context-tools entries
                                              :key (lambda (entry) (plist-get entry :type)))
                                     :body)))
              (dolist (type '(context-workspace-config context-environment
                              context-tools context-resources))
                (should (memq type types)))
              (dolist (type '(context-active-goal context-goal-policy context-journal))
                (should-not (memq type types)))
              (should (string-search "PROJECT-RULE-7731" body))
              (should (string-search "<env>" body))
              (should (string-search "`sessions://`" body))
              (should-not (string-search "sessions://current/attachments/" body))
              (should-not (string-search "ROOT-ONLY-OBJECTIVE" body))
              (should (string-search "imenu" tools))
              (should-not (string-search "task-write" tools)))))
      (delete-directory root t)))

  :doc "unacknowledged root path instructions reach the root request"
  (let* ((root (make-temp-file "niwa-root-instructions-" t))
         (workspace (niwa-workspace--create :root (file-name-as-directory root)
                                               :id root :type 'project :name "scope"))
         (session (niwa-session-create "scope" workspace))
         (file (file-name-concat root "lib" "AGENTS.md")))
    (unwind-protect
        (with-temp-buffer
          (make-directory (file-name-directory file))
          (write-region "ROOT-PATH-6631" nil file nil 'silent)
          (setf (niwa-session-workspace-instruction-hashes session)
                (list (cons (list "/root" file) nil)))
          (setq-local niwa--session session)
          (let ((fsm (gptel-make-fsm :info (list :buffer (current-buffer)))))
            (niwa-context-delivery-stage fsm)
            (should (seq-find (lambda (entry)
                                (equal (cons 'workspace-instructions file)
                                       (plist-get entry :type)))
                              (plist-get (gptel-fsm-info fsm) :niwa-reminder-entries)))))
      (delete-directory root t))))

(provide 'test-niwa-context-delivery)
;;; test-niwa-context-delivery.el ends here
