;;; test-niwa-session-seal-child.el --- Sealed child transcripts -*- lexical-binding: t -*-

;;; Commentary:

;; A retained child's transcript seals into parts of its conversation epoch,
;; and readers of the child see the uncut transcript.

;;; Code:

(require 'niwa-journal-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-journal-test-support"))
(require 'niwa-session-seal-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-seal-test-support"))
(require 'niwa-agent-control)
(require 'niwa-agent-conversation)
(require 'niwa-chat)
(require 'niwa-models)
(require 'niwa-recovery)
(require 'niwa-utilities)
(require 'niwa-agent-runtime)
(require 'niwa-session-seal)
(require 'niwa-claude-code-history)
(require 'niwa-collaboration-agent)
(require 'niwa-collaboration-projection)
(require 'niwa-compact-target)
(require 'niwa-execution)
(require 'niwa-file-state)
(require 'niwa-session-fork)
(require 'niwa-session-artifacts)
(require 'niwa-session-publication)
(require 'niwa-session-rewind)
(require 'niwa-session-save-as)

(defun test-niwa-session-seal-child--path (inv)
  "Return INV's live transcript name."
  (niwa-agent-invocation-transcript-relative-path inv))

(defun test-niwa-session-seal-child--name (inv epoch part &optional index)
  "Return INV's sealed PART name in EPOCH, or its INDEX name."
  (niwa-session-artifacts-part-name (cons (test-niwa-session-seal-child--path inv) epoch) part index))

(defun test-niwa-session-seal-child--turns (buffer from to)
  "Append multibyte child turns FROM below TO to BUFFER."
  (with-current-buffer buffer
    (goto-char (point-max))
    (cl-loop for i from from below to do
             (insert (format "Frage %d ü\n" i)
                     (propertize (format "Antwort %d — 日本\n" i) 'gptel 'response)))))

(defun test-niwa-session-seal-child--save (inv)
  "Save INV's transcript without sealing it."
  (let ((niwa-session-seal-threshold most-positive-fixnum))
    (niwa-agent-conversation-save inv)))

(defun test-niwa-session-seal-child--spawn (session parent name turn child)
  "Return child NAME of SESSION's PARENT, spawned in TURN, saved in CHILD.
CHILD holds inherited history, the task and four turns."
  (let ((inv (test-niwa-session-seal-child--open session parent (concat "/root/" name) turn child)))
    (with-current-buffer child
      (goto-char (point-max))
      ;; Inherited history precedes the child's own task.
      (insert "Inherited prompt\n" (propertize "Inherited answer\n" 'gptel 'response)
              (niwa-agent-conversation-task-anchor inv) "Seal the prefix\n")
      (test-niwa-session-seal-child--turns child 0 4)
      (test-niwa-session-seal-child--save inv))
    inv))

(defun test-niwa-session-seal-child--with-agent (function)
  "Call FUNCTION with SESSION, PARENT, CHILD and INV of a saved four-turn child."
  (niwa-test-journal-capture--with-portable-session
   (lambda (session parent)
     (with-current-buffer parent
       (insert "Root conversation\n")
       (niwa-session-artifacts-save session parent t))
     (let ((child (generate-new-buffer " *agent-seal*"))
           (niwa-session-seal-threshold 10)
           inv)
       (unwind-protect
           (progn
             (setq inv (test-niwa-session-seal-child--spawn session parent "seal" 1 child))
             (funcall function session parent child inv))
         (test-niwa-session-seal-child--kill inv child))))))

(defun test-niwa-session-seal-child--projection ()
  "Return the current child's request projection."
  (niwa-session-seal--projection nil (niwa-working-context--begin)))

(defun test-niwa-session-seal-child--artifacts (session)
  "Return SESSION's published artifacts."
  (plist-get (niwa-session-publication session) :artifacts))

(niwa-deftest niwa-session-seal-child-turn (:quiet t)
  ,test
  (test)
  :doc "a settled child turn seals its prefix into its epoch's parts"
  (test-niwa-session-seal-child--with-agent
   (lambda (session _parent child inv)
     (with-current-buffer child
       (let ((uncut (test-niwa-session-seal-child--projection))
             (part (niwa-session-seal-child inv))
             (artifacts (test-niwa-session-seal-child--artifacts session)))
         (should (equal part (test-niwa-session-seal-child--name inv 1 1)))
         (should (assoc (test-niwa-session-seal-child--name inv 1 1 t) artifacts))
         (should (equal (plist-get (plist-get (cdr (assoc (test-niwa-session-seal-child--path inv) artifacts))
                                              :range)
                                   :begin)
                        (niwa-sealed-frame-base niwa-selection-sealed)))
         (should (niwa-transcript-audit-facts 'task))
         (should-not (buffer-modified-p))
         (should-not (string-search "Agent Task" (buffer-string)))
         :doc "the sealed request equals the uncut one, and a repeated send reads no part"
         (should (niwa-session-seal--same-text-p uncut (test-niwa-session-seal-child--projection)))
         (let ((reads niwa-session-seal-reads))
           (test-niwa-session-seal-child--projection)
           (should (= reads niwa-session-seal-reads)))
         :doc "a later save keeps the tail's base"
         (test-niwa-session-seal-child--turns child 4 5)
         (test-niwa-session-seal-child--save inv)
         (should (string-prefix-p (substring-no-properties uncut)
                                  (substring-no-properties (test-niwa-session-seal-child--projection))))
         (should (equal (plist-get (plist-get (cdr (assoc (test-niwa-session-seal-child--path inv)
                                                          (test-niwa-session-seal-child--artifacts session)))
                                              :range)
                                   :begin)
                        (niwa-sealed-frame-base niwa-selection-sealed))))))))

(defun test-niwa-session-seal-child--same-request (control sealed)
  "Assert SEALED request bytes, seed and resolution equal uncut CONTROL.
A sealed resolution lists only its tail's sources."
  (should (equal (take 2 control) (take 2 sealed)))
  (should (equal (nth 3 control) (nth 3 sealed)))
  (should (equal (last (nth 2 control) (length (nth 2 sealed))) (nth 2 sealed))))

(defun test-niwa-session-seal-child--select (items)
  "Append a working-context receipt selecting the child's owned ITEMS."
  (niwa-working-context-insert-audit
   (plist-get (niwa-selection-edit (niwa-working-context-resolve nil (point-max)) items (point-max))
              :record)))

(niwa-deftest niwa-session-seal-child-request (:quiet t)
  ,test
  (test)
  :doc "a sealed gptel and Claude Code child sends the uncut request, its receipt in the tail or sealed"
  (dolist (after '(0 3))
    (test-niwa-session-seal-child--with-agent
     (lambda (session _parent child inv)
       (with-current-buffer child
         (test-niwa-session-seal-child--select (list 1 "Notiz — ü語" 3))
         (test-niwa-session-seal-child--turns child 4 (+ 4 after))
         (let ((control (test-niwa-session-seal-child--request inv))
               (niwa-compact-evidence-tail-turns 1))
           (should (niwa-session-seal-child inv))
           (should (eq (zerop after)
                       (not (niwa-transcript-audit-facts 'receipt))))
           (test-niwa-session-seal-child--same-request control (test-niwa-session-seal-child--request inv))
           (let ((reads niwa-session-seal-reads))
             (should (equal (car control) (car (test-niwa-session-seal-child--request inv))))
             (should (= reads niwa-session-seal-reads)))
           :doc "a second part keeps the request"
           (test-niwa-session-seal-child--turns child 10 13)
           (test-niwa-session-seal-child--save inv)
           (let ((grown (test-niwa-session-seal-child--request inv)))
             (should (niwa-session-seal-child inv))
             (should (= 2 (length (niwa-selection-sealed-parts))))
             (test-niwa-session-seal-child--same-request grown (test-niwa-session-seal-child--request inv)))
           (ignore session)))))))

(defun test-niwa-session-seal-child--frame-keys (frame)
  "Return FRAME's durable facts, its parts as their summaries."
  (let ((persisted (test-niwa-session-seal--persisted frame)))
    (cl-loop for key in '(:base :count :task :receipt :parts) collect (plist-get persisted key))))

(niwa-deftest niwa-session-seal-child-reopen (:quiet t)
  ,test
  (test)
  :doc "a reopened sealed child restores its frame and request, and its history reads the parts"
  (test-niwa-session-seal-child--with-agent
   (lambda (_session parent child inv)
     (with-current-buffer child
       (let ((history (niwa-agent-conversation-project-history child)))
         (should (niwa-session-seal-child inv))
         (should (equal history (niwa-agent-conversation-project-history child)))
         (let* ((frame niwa-selection-sealed)
                (projection (test-niwa-session-seal-child--projection))
                (reopened (copy-sequence inv))
                (restored (niwa-agent-conversation-hydrate
                           reopened parent (test-niwa-session-seal-child--path inv) t)))
           (unwind-protect
               (with-current-buffer restored
                 (should (equal (test-niwa-session-seal-child--frame-keys frame)
                                (test-niwa-session-seal-child--frame-keys niwa-selection-sealed)))
                 (should (niwa-session-seal--same-text-p
                          projection (test-niwa-session-seal-child--projection)))
                 (should (equal history (niwa-agent-conversation-project-history restored))))
             (kill-buffer restored))))))))

(niwa-deftest niwa-session-seal-child-browser (:quiet t)
  ,test
  (test)
  :doc "a room shows a sealed child's uncut records, reading each part once"
  (test-niwa-session-seal-child--with-agent
   (lambda (session parent child inv)
     (let* ((path (niwa-agent-invocation-path inv))
            (room (list :session session :data-buffer parent))
            (fetch (lambda (&optional segment)
                     (niwa-collaboration--agent-fetch-records room child path segment)))
            (uncut (funcall fetch)))
       (should (cl-find "Frage 1 ü" uncut :key (lambda (r) (plist-get r :text)) :test #'equal))
       (should (niwa-session-seal-child inv))
       (should (equal uncut (funcall fetch)))
       (let ((reads niwa-session-seal-reads))
         (should (equal uncut (funcall fetch)))
         (should (= reads niwa-session-seal-reads)))
       :doc "a second part and a cold reopen keep them"
       (test-niwa-session-seal-child--turns child 4 8)
       (test-niwa-session-seal-child--save inv)
       (let ((grown (funcall fetch)))
         (should (niwa-session-seal-child inv))
         (should (equal grown (funcall fetch)))
         (let ((restored (niwa-agent-conversation-hydrate
                          (copy-sequence inv) parent (test-niwa-session-seal-child--path inv) t))
               (reads niwa-session-seal-reads))
           (unwind-protect
               (progn
                 ;; The fixture's child buffer was not made in its directory.
                 (with-current-buffer restored
                   (setq default-directory (buffer-local-value 'default-directory child)))
                 (should (equal grown (niwa-collaboration--agent-fetch-records room restored path nil)))
                 ;; Only the tail is new to the room.
                 (should (= reads niwa-session-seal-reads)))
             (kill-buffer restored)))
         :doc "compaction archives the sealed records and drops the child's cache"
         (with-current-buffer child
           (niwa-compact-target-call (niwa-compact-target-agent-target inv) :apply "Zusammenfassung — ü" nil nil nil))
         (funcall fetch)
         (should-not (assoc path (plist-get room :agent-caches)))
         (should (equal (mapcar (lambda (r) (plist-get r :text)) grown)
                        (mapcar (lambda (r) (plist-get r :text)) (funcall fetch 1)))))))))

(niwa-deftest niwa-session-seal-child-skip (:quiet t)
  ,test
  (test)
  :doc "a skipped child seal is reported once and a later settled turn still seals"
  (test-niwa-session-seal-child--with-agent
   (lambda (_session _parent child inv)
     (with-current-buffer child
       (let ((prepares 0) messages)
         (cl-letf (((symbol-function 'niwa-session-seal-prepare)
                    (lambda (&rest _) (cl-incf prepares) "forced mismatch"))
                   ((symbol-function 'niwa-diagnostic-message)
                    (lambda (_scope format &rest args) (push (apply #'format format args) messages))))
           (should-not (niwa-session-seal-child inv))
           (should-not (niwa-session-seal-child inv)))
         (should (equal (car niwa-session-seal--skipped) 2))
         (should (= 1 prepares))
         (should (= 1 (length messages)))
         (should (string-search "forced mismatch" (car messages)))
         (should-not niwa-selection-sealed)
         (test-niwa-session-seal-child--turns child 4 5)
         (test-niwa-session-seal-child--save inv)
         (should (niwa-session-seal-child inv))
         (should niwa-selection-sealed)
         (should-not niwa-session-seal--skipped))))))

;; A parent's command is its own to settle: the inherited copy of its row says
;; `running' for good, whether the command still runs or has ended.
(niwa-deftest niwa-session-seal-child-inherited-execution (:quiet t)
  (niwa-test-journal-capture--with-portable-session
   (lambda (session parent)
     (let ((child (generate-new-buffer " *agent-seal*")) (niwa-session-seal-threshold 10)
           (live (if ,ended '("x2") '("x1" "x2"))) inv)
       (cl-letf (((symbol-function 'niwa-execution-live-p) (lambda (_ id) (and (member id live) t))))
         (cl-flet ((row (id execution)
                     (test-niwa-session-seal-executions--row
                      id (list :kind 'bash :execution-id execution :state 'running :live-execution-p t)))
                   (archived (kind)
                     (mapcar #'car (plist-get (niwa-execution-transcript-prepare-archive child '("p1" "c1")) kind))))
           (unwind-protect
               (progn
                 (with-current-buffer parent
                   (insert "Root conversation\n" (row "p1" "x1") (propertize "Läuft\n" 'gptel 'response))
                   (test-niwa-session-seal-child--turns parent 0 3))
                 (setq inv (test-niwa-session-seal-child--open session parent "/root/seal" 1 child))
                 (with-current-buffer child
                   (goto-char (point-max))
                   (insert (with-current-buffer parent (niwa-compact-evidence-context-snapshot 'all))
                           (niwa-agent-conversation-task-anchor inv) "Seal the prefix\n")
                   (test-niwa-session-seal-child--turns child 0 2)
                   (insert (row "c1" "x2"))
                   (test-niwa-session-seal-child--turns child 2 8))
                 (when ,ended
                   (should (niwa-tool-render-data-update parent "p1" '(:state completed :live-execution-p nil))))
                 (with-current-buffer child
                   (should (string-search ":execution-id \"x1\" :state running" (buffer-string)))
                   (test-niwa-session-seal-child--save inv)
                   ;; The child's own command holds the cut and stays live.
                   (should (equal '("c1") (archived :live)))
                   (should (equal '("p1") (archived :completed)))
                   (should (niwa-session-seal-child inv))
                   (should-not (string-search "x1" (buffer-string)))
                   (should (string-search ":execution-id \"x2\" :state running" (buffer-string)))
                   (should (equal '("c1") (archived :live)))
                   (should-not (niwa-session-seal-child inv))
                   (should (niwa-tool-render-data-update child "c1" '(:state completed :live-execution-p nil)))
                   (setq live nil)
                   (test-niwa-session-seal-child--save inv)
                   (should (niwa-session-seal-child inv))
                   (should-not (string-search "x2" (buffer-string)))
                   (should-not (archived :live))))
             (test-niwa-session-seal-child--kill inv child)))))))
  (ended)
  nil
  t)

;; Emacs ended with a child's command: nothing reports its end any more, and
;; the lost-execution repair covers the root transcript only.
(niwa-deftest niwa-session-seal-child-lost-execution (:quiet t)
  (cl-destructuring-bind (session . tempdir) (test-niwa-session-persistence--make-materialized-session)
    (let* ((parent (get-buffer "*test-data-buf*")) (directory (niwa-session-save-path session))
           (child (generate-new-buffer " *agent-seal*")) (niwa-session-seal-threshold 10)
           inv root restored)
      (cl-flet ((archived (kind)
                  (mapcar #'car (plist-get (niwa-execution-transcript-prepare-archive (current-buffer) '("c1"))
                                           kind))))
        (unwind-protect
            (progn
              (with-current-buffer parent
                (setq-local niwa--session session)
                (niwa-session-set-root-buffer session parent))
              (setq inv (test-niwa-session-seal-child--spawn session parent "seal" 1 child))
              (test-niwa-session-seal-child--register session inv)
              (with-current-buffer child
                (goto-char (point-max))
                (insert (test-niwa-session-seal-executions--row
                         "c1" (let ((facts '(:kind bash :execution-id "x1" :state running :live-execution-p t)))
                                (if ,nested (list :kind 'eval :calls (list (list :id "c1/1" :render-data facts)))
                                  facts))))
                (test-niwa-session-seal-child--turns child 4 5)
                ;; Reopening finds the row by its saved bounds.
                (niwa-session-artifacts-stabilize-gptel-bounds)
                (test-niwa-session-seal-child--save inv)
                ;; While this Emacs runs it, the child waits for its end.
                (cl-letf (((symbol-function 'niwa-execution-live-p) (lambda (_ id) (equal id "x1"))))
                  (unless ,nested (should (equal '("c1") (archived :live))))))
              (let ((niwa-session-seal-threshold most-positive-fixnum))
                (niwa-session-artifacts-save session parent t))
              (test-niwa-session-seal-child--kill inv child)
              (test-niwa-session-persistence--release-and-kill parent session)
              (setq root (niwa-session-persistence-restore directory)
                    session (buffer-local-value 'niwa--session root)
                    restored (niwa-agent-persistence-ensure-conversation
                              session (cdr (assoc "/root/seal" (niwa-session-agent-registry session))) root))
              (with-current-buffer restored
                (should (rassoc '("x1" . live) (niwa-session-seal-executions (point-min) (point-max))))
                (setq inv niwa--agent-invocation)
                (test-niwa-session-seal-child--turns restored 5 12)
                (test-niwa-session-seal-child--save inv)
                (should-not (archived :live))
                (should (niwa-session-seal-child inv))
                (should-not (string-search "x1" (buffer-string)))))
          (when (buffer-live-p restored) (test-niwa-session-seal-child--kill inv restored))
          (when (buffer-live-p root) (test-niwa-session-persistence--release-and-kill root session))
          (test-niwa-session-persistence--cleanup tempdir)))))
  (nested)
  nil
  t)

(niwa-deftest niwa-session-seal-child-compaction (:quiet t)
  ,test
  (test)
  :doc "compacting a sealed child archives its epoch after the parts and starts the next one unsealed"
  (test-niwa-session-seal-child--with-agent
   (lambda (session _parent child inv)
     (with-current-buffer child
       (let ((control (plist-get (niwa-compact-evidence-select
                                  (niwa-compact-target-agent-target inv) (point-max) t)
                                 :content)))
       (should (niwa-session-seal-child inv))
       (let* ((path (test-niwa-session-seal-child--path inv))
              (archive (concat (string-remove-suffix ".chat.org" path) ".compact-0001.chat.org"))
              (parts (cl-loop for (name . _) in (test-niwa-session-seal-child--artifacts session)
                              when (string-search ".e0001p" name) collect name))
              (base (niwa-sealed-frame-base niwa-selection-sealed))
              (uncut (niwa-agent-conversation-project-history child))
              (target (niwa-compact-target-agent-target inv))
              (content (plist-get (niwa-compact-evidence-select target (point-max) t) :content)))
         (should (= 2 (length parts)))
         :doc "evidence reads the sealed history as the uncut transcript does"
         (should (string-search "Antwort 0" content))
         (should (equal control content))
         (niwa-compact-target-call target :apply "Zusammenfassung — ü" nil nil nil)
         (should-not niwa-selection-sealed)
         (should (niwa-compact-evidence-agent-task-heading inv))
         (should (niwa-agent-conversation-task-offset inv))
         (should-not (string-search "Antwort 0" (buffer-string)))
         :doc "the old epoch keeps its parts, and its archive reads uncut"
         (let ((artifacts (test-niwa-session-seal-child--artifacts session)))
           (dolist (name parts) (should (assoc name artifacts)))
           (should (equal base (plist-get (plist-get (cdr (assoc archive artifacts)) :range) :begin)))
           (should (eql 0 (plist-get (plist-get (cdr (assoc path artifacts)) :range) :begin))))
         (let ((old (niwa-session-artifacts-read-transcript-segment session (list :logical archive))))
           (unwind-protect
               (should (equal uncut (niwa-agent-conversation-project-history old)))
             (kill-buffer old)))
         :doc "the next epoch seals into its own parts"
         (test-niwa-session-seal-child--turns child 20 24)
         (test-niwa-session-seal-child--save inv)
         (let ((projection (test-niwa-session-seal-child--projection)))
           (should (equal (niwa-session-seal-child inv)
                          (test-niwa-session-seal-child--name inv 2 1)))
           (should (niwa-session-seal--same-text-p projection (test-niwa-session-seal-child--projection))))))))))

(defun test-niwa-session-seal-child--compacted (setup seal)
  "Return a child's evidence and compacted transcript after SETUP, sealed by SEAL.
SETUP is called with the child's invocation in its buffer."
  (let (result)
    (test-niwa-session-seal-child--with-agent
     (lambda (_session _parent child inv)
       (with-current-buffer child
         (funcall setup inv)
         (test-niwa-session-seal-child--save inv)
         (when seal
           (should (niwa-session-seal-child inv))
           (should-not (string-search "Antwort 0" (buffer-string))))
         (let* ((target (niwa-compact-target-agent-target inv))
                (content (plist-get (niwa-compact-evidence-select target (point-max) t) :content)))
           (niwa-compact-target-call target :apply "Zusammenfassung — ü" nil nil nil)
           (setq result (list content (buffer-substring-no-properties
                                       (niwa-session-artifacts-content-start child) (point-max))))))))
    result))

(defun test-niwa-session-seal-child--follow-up (child)
  "Append a follow-up assignment, its answer and four turns to CHILD."
  (goto-char (point-max))
  (insert "* Agent Task: seal\nFolgeauftrag — ü日本\n"
          (propertize "Verstanden — 語\n" 'gptel 'response))
  (test-niwa-session-seal-child--turns child 10 14))

(niwa-deftest niwa-session-seal-child-compaction-receipt (:quiet t)
  ,test
  (test)
  :doc "compacting a sealed child never restores history its receipt omitted"
  (let* ((setup (lambda (_inv)
                  (test-niwa-session-seal-child--select '("Nur diese Notiz — ü"))
                  (test-niwa-session-seal-child--turns (current-buffer) 4 8)))
         (control (test-niwa-session-seal-child--compacted setup nil)))
    (should (string-search "Nur diese Notiz" (car control)))
    (should-not (string-search "Antwort 0" (car control)))
    (should (equal control (test-niwa-session-seal-child--compacted setup t))))
  :doc "a sealed follow-up assignment survives compaction with and without a receipt"
  (dolist (receipt '(nil t))
    (ert-info ((format "receipt %s" receipt))
      (let* ((setup (lambda (_inv)
                      (when receipt (test-niwa-session-seal-child--select '(1 "Notiz — ü")))
                      (test-niwa-session-seal-child--follow-up (current-buffer))))
             (control (test-niwa-session-seal-child--compacted setup nil)))
        (should (string-search "Folgeauftrag — ü日本" (cadr control)))
        (should (equal control (test-niwa-session-seal-child--compacted setup t))))))
  :doc "an assignment the receipt already covers is not carried over"
  (let* ((setup (lambda (_inv)
                  (test-niwa-session-seal-child--follow-up (current-buffer))
                  (test-niwa-session-seal-child--select '("Notiz — ü"))
                  (test-niwa-session-seal-child--turns (current-buffer) 20 24)))
         (control (test-niwa-session-seal-child--compacted setup nil)))
    (should-not (string-search "Folgeauftrag" (cadr control)))
    (should (equal control (test-niwa-session-seal-child--compacted setup t)))))

(niwa-deftest niwa-session-seal-child-skill-provenance (:quiet t)
  ,test
  (test)
  :doc "a sealed summary still ends the provenance of skills invoked before it"
  (test-niwa-session-seal-child--with-agent
   (lambda (session _parent child inv)
     (with-current-buffer child
       (setf (niwa-session-turn-count session) 9
             (niwa-session-invoked-skills session)
             (list (niwa-skill-invocation-record--create
                    :name "grill-me" :role 'instruction :origin 'model :agent-path "/root/seal"
                    :turn 1 :source-path "/skills/grill-me/SKILL.md" :prepared-body "ALTER-SKILL-TEXT")))
       (cl-flet ((evidence ()
                   (plist-get (niwa-compact-evidence-select
                               (niwa-compact-target-agent-target inv) (point-max) t)
                              :content)))
         (should (string-search "ALTER-SKILL-TEXT" (evidence)))
         (niwa-compact-target-call (niwa-compact-target-agent-target inv) :apply "Kurz — ü" nil nil nil)
         (test-niwa-session-seal-child--turns child 20 24)
         (test-niwa-session-seal-child--save inv)
         (let ((control (evidence)))
           (should-not (string-search "ALTER-SKILL-TEXT" control))
           (should (niwa-session-seal-child inv))
           (should-not (niwa-compact-evidence-agent-summary-bounds inv))
           (should (equal control (evidence)))))))))

(niwa-deftest niwa-session-seal-child-stale (:quiet t)
  ,test
  (test)
  :doc "a seal aborted by an edit keeps the child's published task offset"
  (test-niwa-session-seal-child--with-agent
   (lambda (session _parent child inv)
     (with-current-buffer child
       (let* ((assert (symbol-function 'niwa-session-artifacts-assert-mutation-authority))
              (entry (lambda () (cdr (assoc (niwa-agent-invocation-agent-id inv)
                                            (niwa-session-agent-transcripts session)))))
              (offset (plist-get (funcall entry) :task-offset)))
         (should (integerp offset))
         (cl-letf (((symbol-function 'niwa-session-artifacts-assert-mutation-authority)
                    (lambda (&rest args)
                      (with-current-buffer child (save-excursion (goto-char (point-max)) (insert "x")))
                      (apply assert args))))
           (should-not (niwa-session-seal-child inv)))
         (should-not niwa-selection-sealed)
         (should (equal offset (plist-get (funcall entry) :task-offset))))))))

(niwa-deftest niwa-agent-conversation-final-response/sealed (:quiet t)
  ,test
  (test)
  :doc "a sealed answer is read back to its prompt, never from an older part"
  (test-niwa-session-seal-child--with-agent
   (lambda (_session _parent child inv)
     (with-current-buffer child
       (cl-flet ((answer ()
                   (test-niwa-session-seal--forget)
                   (let ((before niwa-session-seal-reads))
                     (cons (niwa-agent-conversation-final-response inv) (- niwa-session-seal-reads before)))))
         (should (niwa-session-seal-child inv))
         (let ((part (length (niwa-selection-sealed-parts))) (inhibit-read-only t))
           ;; Only parts hold an answer now.
           (put-text-property (point-min) (point-max) 'gptel 'ignore)
           (should (equal '("Antwort 1 — 日本" . 1) (answer)))
           (goto-char (point-max))
           (insert "* Agent Task: seal\nFolgeauftrag — ü\n")
           (should (equal '(nil . 0) (answer)))
           (test-niwa-session-seal-child--turns child 10 14)
           (test-niwa-session-seal-child--save inv)
           (should (niwa-session-seal-child inv))
           (should (< part (length (niwa-selection-sealed-parts))))
           (put-text-property (point-min) (point-max) 'gptel 'ignore)
           (should (equal '("Antwort 11 — 日本" . 1) (answer)))))))))

(niwa-deftest niwa-agent-conversation--write-idle ()
  ,test
  (test)
  :doc "of several children's saves due together only one seals, however long they take"
  (let ((niwa-agent-conversation-save-debounce 0) (first (niwa-agent-invocation--create))
        (second (niwa-agent-invocation--create)) (third (niwa-agent-invocation--create)) sealed slow refused)
    (cl-letf (((symbol-function 'niwa-agent-conversation--write)
               (lambda (_) (when (eq slow 'write) (accept-process-output nil 0.01)) t))
              ((symbol-function 'niwa-session-seal-child)
               (lambda (inv)
                 (when (eq slow 'seal) (accept-process-output nil 0.01))
                 (unless (eq inv refused) (push inv sealed)))))
      (cl-flet ((run ()
                  (setq sealed nil)
                  (dolist (inv (list first second third))
                    (run-at-time 0 nil #'niwa-agent-conversation--write-idle inv))
                  (with-timeout (5 (ert-fail "The saves did not run"))
                    (while (or (not sealed) niwa-agent-conversation--idle-run)
                      (accept-process-output nil 0.01)))
                  (nreverse sealed)))
        (should (equal (list first) (run)))
        (setq slow 'seal)
        (should (equal (list first) (run)))
        ;; The first save waits while the others' run.
        (setq slow 'write)
        (should (= 1 (length (run))))
        ;; A child without a cut leaves the run to the next one.
        (setq slow nil refused first)
        (should (equal (list second) (run)))))))

(niwa-deftest niwa-session-seal-child-reads (:quiet t)
  ,test
  (test)
  :doc "a seal keeps what the root has read"
  (test-niwa-session-seal-child--with-agent
   (lambda (session parent child inv)
     (let ((file (file-name-concat (niwa-workspace-root (niwa-session-workspace session)) "read.txt")))
       (with-temp-file file (insert "Zeile — ü\n"))
       (with-current-buffer parent (niwa-session-record-file-access session file 'read 1 nil))
       (should (niwa-session-read-is-duplicate-p session file 1 nil))
       (with-current-buffer child (should (niwa-session-seal-child inv)))
       (should (niwa-session-read-is-duplicate-p session file 1 nil))))))

(niwa-deftest niwa-session-seal-child-prune ()
  ,test
  (test)
  :doc "Rewind keeps a surviving child's archives and parts and drops a pruned child's"
  (let* ((staging (make-temp-file "niwa-seal-prune-" t))
         (kept '("agents/a.chat.org" "agents/a.compact-0001.chat.org"
                 "agents/a.e0001p0001.sealed.org" "agents/a.e0001p0001.index.eld"
                 "agents/a.e0002p0001.sealed.org" "agents/a.e0002p0001.index.eld"))
         (dropped '("agents/b.chat.org" "agents/b.e0001p0001.sealed.org"
                    "agents/b.e0001p0001.index.eld"))
         (candidate (niwa-session--create)))
    (unwind-protect
        (progn
          (dolist (name (append kept dropped))
            (make-directory (file-name-directory (file-name-concat staging name)) t)
            (write-region "" nil (file-name-concat staging name) nil 'silent))
          (setf (niwa-session-agent-transcripts candidate)
                (list (list "a" :path "agents/a.chat.org")))
          (niwa-session-rewind--prune-remote-rewind-staging candidate '(:segment 1) staging)
          (dolist (name kept) (should (file-exists-p (file-name-concat staging name))))
          (dolist (name dropped) (should-not (file-exists-p (file-name-concat staging name)))))
      (delete-directory staging t))))

(defun test-niwa-session-seal-child--part-files (session stem)
  "Return STEM's sealed part and index files named by any of SESSION's generations."
  (let ((directory (niwa-session-save-path session)))
    (delete-dups
     (cl-loop for summary in (niwa-session-publication-generation-summaries directory most-positive-fixnum)
              append (cl-loop for (name . entry) in (plist-get (niwa-session-publication-read
                                                                 directory (plist-get summary :head))
                                                                :artifacts)
                              when (and (string-prefix-p stem name)
                                        (string-match-p "\\.e[0-9]+p[0-9]+\\." name))
                              collect (expand-file-name (plist-get entry :published) directory))))))

(defun test-niwa-session-seal-child--read (session logical)
  "Return the uncut history of SESSION's child transcript LOGICAL, decoding every part."
  (let ((niwa-session-seal--cache nil)
        (buffer (niwa-session-artifacts-read-transcript-segment session (list :logical logical))))
    (unwind-protect (niwa-agent-conversation-project-history buffer)
      (kill-buffer buffer))))

(niwa-deftest niwa-session-seal-child-collect (:quiet t)
  ,test
  (test)
  :doc "head GC collects a pruned child's parts and keeps a surviving child's parts of both epochs"
  (test-niwa-session-seal-child--with-agent
   (lambda (session parent child inv)
     (let* ((niwa-session-publication-keep-recent-generations 1)
            (directory (niwa-session-save-path session))
            (path (test-niwa-session-seal-child--path inv))
            (stem (string-remove-suffix ".chat.org" path))
            (archive (concat stem ".compact-0001.chat.org"))
            (other (generate-new-buffer " *agent-pruned*"))
            pruned)
       (unwind-protect
           (progn
             ;; The surviving child seals, compacts and seals its next epoch.
             (with-current-buffer child
               (should (niwa-session-seal-child inv))
               (niwa-compact-target-call (niwa-compact-target-agent-target inv)
                                         :apply "Zusammenfassung — ü" nil nil nil)
               (test-niwa-session-seal-child--turns child 20 24)
               (test-niwa-session-seal-child--save inv)
               (should (niwa-session-seal-child inv)))
             (with-current-buffer parent
               (insert (niwa--format-hook-audit-record
                        (list :type 'fork-point :fork-point-id "fork-1" :cum-turn 1)))
               (setf (niwa-session-turn-count session) 1)
               (niwa-session-artifacts-save session parent t))
             ;; A child of the next turn seals too.
             (setq pruned (test-niwa-session-seal-child--spawn session parent "pruned" 2 other))
             (with-current-buffer other
               (should (niwa-session-seal-child pruned)))
             (with-current-buffer parent
               (setf (niwa-session-turn-count session) 2)
               (niwa-session-artifacts-save session parent t))
             (let* ((pruned-path (test-niwa-session-seal-child--path pruned))
                    (pruned-stem (string-remove-suffix ".chat.org" pruned-path))
                    (dropped (test-niwa-session-seal-child--part-files session pruned-stem))
                    (histories (list (test-niwa-session-seal-child--read session archive)
                                     (test-niwa-session-seal-child--read session path))))
               (should (= 4 (length (test-niwa-session-seal-child--part-files session stem))))
               (should (= 2 (length dropped)))
               (niwa-session-rewind--commit-rewind
                session parent (niwa-session-rewind-resolve-fork-target session '(:fork-point-id "fork-1"))
                'after nil)
               :doc "the Rewind head drops the pruned child and keeps the surviving one"
               (let ((head (test-niwa-session-seal-child--artifacts session)))
                 (should-not (cl-find-if (lambda (entry) (string-prefix-p pruned-stem (car entry))) head))
                 (dolist (name (list path archive (test-niwa-session-seal-child--name inv 1 1)
                                     (test-niwa-session-seal-child--name inv 2 1 t)))
                   (should (assoc name head))))
               ;; A new turn on the rewound branch replaces the abandoned one.
               (with-current-buffer parent
                 (goto-char (point-max))
                 (insert "Neuer Zweig — ü\n")
                 (setf (niwa-session-turn-count session) 2)
                 (niwa-session-artifacts-save session parent t))
               (let ((plan (niwa-session-publication-collection-plan
                            session (niwa-session-publication-generation-summaries
                                     directory most-positive-fixnum))))
                 (while (niwa-session-publication-collect-step session plan))
                 (should (> (plist-get plan :deleted-directories) 0)))
               (dolist (file dropped) (should-not (file-exists-p file)))
               ;; Rewind republished the survivor's parts; the head's copies stay.
               (pcase-dolist (`(,name . ,entry) (test-niwa-session-seal-child--artifacts session))
                 (when (string-prefix-p stem name)
                   (should (file-exists-p (expand-file-name (plist-get entry :published) directory)))))
               :doc "both epochs of the surviving child still read uncut"
               (should (equal histories (list (test-niwa-session-seal-child--read session archive)
                                              (test-niwa-session-seal-child--read session path))))))
         (test-niwa-session-seal-child--kill pruned other))))))

(niwa-deftest niwa-session-seal-child-save-as (:quiet t)
  ,test
  (test)
  :doc "Save As copies a sealed child's parts; the reopened copy's child sends the uncut request"
  (test-niwa-session-seal-child--with-agent
   (lambda (session parent child inv)
     (let* ((path (test-niwa-session-seal-child--path inv))
            (old (niwa-session-save-path session))
            (destination (file-name-concat (file-name-directory (directory-file-name old)) "copy"))
            (control (with-current-buffer child (test-niwa-session-seal-child--request inv)))
            (history (niwa-agent-conversation-project-history child))
            restored reopened)
       (with-current-buffer child
         (should (niwa-session-seal-child inv)))
       (should (eq 'committed (plist-get (niwa-session-save-as-run session parent "copy" "copy" destination)
                                         :status)))
       (test-niwa-session-persistence--release-and-kill parent session)
       ;; Only the copy's directory can serve the parts now.
       (delete-directory old t)
       (unwind-protect
           (let ((niwa-session-seal--cache nil) copy)
             (setq restored (niwa-session-persistence-restore
                             destination nil nil (niwa-session-workspace session))
                   copy (buffer-local-value 'niwa--session restored)
                   reopened (copy-sequence inv))
             (setf (niwa-agent-invocation-parent-session reopened) copy
                   (niwa-agent-invocation-parent-data-buffer reopened) restored)
             (with-current-buffer (niwa-agent-conversation-hydrate reopened restored path)
               (should (niwa-selection-sealed-parts))
               (test-niwa-session-seal-child--same-request
                control (test-niwa-session-seal-child--request reopened))
               (should (equal history (niwa-agent-conversation-project-history (current-buffer))))
               :doc "the parts resolve in the copy's directory"
               (let ((entry (cdr (assoc (test-niwa-session-seal-child--name inv 1 1)
                                        (test-niwa-session-seal-child--artifacts copy)))))
                 (should (string-prefix-p (file-name-as-directory destination)
                                          (expand-file-name (plist-get entry :published) destination)))
                 (delete-file (expand-file-name (plist-get entry :published) destination))
                 (setq niwa-session-seal--cache nil)
                 (should-error (niwa-agent-conversation-project-history (current-buffer))))))
         (when reopened
           (test-niwa-session-seal-child--kill reopened (niwa-agent-invocation-buffer reopened)))
         (test-niwa-session-persistence--release-and-kill
          restored (and (buffer-live-p restored) (buffer-local-value 'niwa--session restored))))))))

(niwa-deftest niwa-session-seal-child-fork (:quiet t)
  ,test
  (test)
  :doc "a Fork copies a sealed child's parts, so the forked child reads uncut"
  (test-niwa-session-seal-child--with-agent
   (lambda (session parent child inv)
     (with-current-buffer parent
       (insert (niwa--format-hook-audit-record
                (list :type 'fork-point :fork-point-id "fork-1" :cum-turn 1)))
       (setf (niwa-session-turn-count session) 1)
       (niwa-session-artifacts-save session parent t))
     (with-current-buffer child
       (should (niwa-session-seal-child inv))
       (let* ((path (test-niwa-session-seal-child--path inv))
              (history (niwa-agent-conversation-project-history child))
              (forked (cl-letf (((symbol-function 'niwa--run-session-start-hooks) #'ignore)
                                ((symbol-function 'niwa-model-apply-session-policy) #'ignore))
                        (niwa-session-fork-create
                         parent (niwa-session-rewind-resolve-fork-target session '(:fork-point-id "fork-1"))
                         'conversation)))
              (copy (buffer-local-value 'niwa--session forked)))
         (unwind-protect
             (let ((artifacts (test-niwa-session-seal-child--artifacts copy)))
               (should (assoc (test-niwa-session-seal-child--name inv 1 1) artifacts))
               (should (assoc (test-niwa-session-seal-child--name inv 1 1 t) artifacts))
               (should (equal (niwa-sealed-frame-base niwa-selection-sealed)
                              (plist-get (plist-get (cdr (assoc path artifacts)) :range) :begin)))
               (let ((read (niwa-session-artifacts-read-transcript-segment copy (list :logical path))))
                 (unwind-protect
                     (should (equal history (niwa-agent-conversation-project-history read)))
                   (kill-buffer read))))
           (test-niwa-session-persistence--release-and-kill forked copy)))))))

(defun test-niwa-session-seal-child--unpublished (session function)
  "Call FUNCTION while SESSION cannot publish, which leaves its batch pending."
  (let* ((publications (file-name-concat (niwa-session-save-path session) ".publications"))
         (directories (cons publications (cl-remove-if-not
                                          #'file-directory-p
                                          (directory-files-recursively publications ".*" t)))))
    (unwind-protect
        (progn
          (mapc (lambda (path) (set-file-modes path #o500)) directories)
          (niwa-test--with-captured-diagnostics nil (funcall function)))
      (mapc (lambda (path) (set-file-modes path #o700)) directories))
    (should (niwa-session-pending-publication session))))

(defun test-niwa-session-seal-child--pending (session inv)
  "Seal INV with SESSION's publication left pending; return the uncut buffer text."
  (let ((uncut (buffer-string)))
    (test-niwa-session-seal-child--unpublished
     session (lambda () (should-not (niwa-session-seal-child inv))))
    (should-not niwa-session-seal--skipped)
    (should niwa-selection-sealed)
    uncut))

(defun test-niwa-session-seal-child--published (session inv)
  "Return INV's published live transcript text in SESSION."
  (decode-coding-string (niwa-session-artifacts-read-artifact
                         session (test-niwa-session-seal-child--path inv) t)
                        'utf-8-unix))

(defun test-niwa-session-seal-child--register (session inv)
  "Register INV's conversation buffer in SESSION's agent registry."
  (setf (niwa-agent-description (niwa-agent-invocation-agent inv)) "Fixture agent")
  (setf (niwa-session-agent-registry session)
        (list (cons (niwa-agent-invocation-path inv)
                    (niwa-agent-record--create
                     :id (niwa-agent-invocation-agent-id inv) :path (niwa-agent-invocation-path inv)
                     :parent-path "/root" :role "default" :activity 'idle
                     :configuration (niwa-agent-invocation-frozen-configuration inv)
                     :conversation-location (test-niwa-session-seal-child--path inv)
                     :conversation-buffer (niwa-agent-invocation-buffer inv))))))

(niwa-deftest niwa-session-seal-child-pending (:quiet t)
  ,test
  (test)
  :doc "abandoning a pending child seal restores the uncut child, which the next save keeps"
  (test-niwa-session-seal-child--with-agent
   (lambda (session _parent child inv)
     (test-niwa-session-seal-child--register session inv)
     (with-current-buffer child
       (let ((uncut (test-niwa-session-seal-child--pending session inv)))
         (cl-letf (((symbol-function 'yes-or-no-p) #'always))
           (niwa-test--with-captured-diagnostics nil
             (should (niwa-session-publication-abandon session))))
         (should-not niwa-selection-sealed)
         (should (equal (substring-no-properties uncut) (buffer-substring-no-properties (point-min) (point-max))))
         (should (niwa-compact-evidence-agent-task-heading inv))
         (should (niwa-agent-conversation-task-offset inv))
         (test-niwa-session-seal-child--turns child 4 5)
         (test-niwa-session-seal-child--save inv)
         (let ((published (test-niwa-session-seal-child--published session inv))
               (body (buffer-substring-no-properties (niwa-session-artifacts-content-start child) (point-max))))
           (should (string-search "Inherited prompt" published))
           (should (string-suffix-p body published)))))))
  :doc "a pending child seal that recovery completes stays sealed"
  (test-niwa-session-seal-child--with-agent
   (lambda (session _parent child inv)
     (test-niwa-session-seal-child--register session inv)
     (with-current-buffer child
       (test-niwa-session-seal-child--pending session inv)
       (let ((frame niwa-selection-sealed))
         (niwa-test--with-captured-diagnostics nil
           (should (niwa-session-publication-retry session)))
         (should-not (niwa-session-pending-publication session))
         (should (equal frame niwa-selection-sealed))
         (should (assoc (test-niwa-session-seal-child--name inv 1 1)
                        (test-niwa-session-seal-child--artifacts session)))
         (should-not (string-search "Inherited prompt" (test-niwa-session-seal-child--published session inv))))))))

(defun test-niwa-session-seal-child--compact (inv &optional plan)
  "Compact INV's transcript, keeping no turn and archiving PLAN's executions."
  (niwa-compact-target-call (plist-put (niwa-compact-target-agent-target inv) :execution-archive-plan plan)
                            :apply "Zusammenfassung — ü" nil nil nil))

(defun test-niwa-session-seal-child--compact-pending (session inv &optional plan)
  "Compact INV with PLAN, leaving only the batch that archives its tail pending in SESSION."
  (let ((publish (symbol-function 'niwa-session-publication-publish)))
    (cl-letf (((symbol-function 'niwa-session-publication-publish)
               (lambda (session artifacts &rest args)
                 (if (cl-some (lambda (artifact) (string-search ".compact-" (plist-get artifact :path)))
                              artifacts)
                     (test-niwa-session-seal-child--unpublished
                      session (lambda () (apply publish session artifacts args)))
                   (apply publish session artifacts args)))))
      (should-error (test-niwa-session-seal-child--compact inv plan)
                    :type 'niwa-session-publication-pending))
    (should (niwa-session-pending-publication session))))

(niwa-deftest niwa-session-seal-child-compaction-recovery (:quiet t)
  ,test
  (test)
  :doc "an edited child replays from the head that a retried compaction publishes"
  (test-niwa-session-seal-child--with-agent
   (lambda (session _parent child inv)
     (test-niwa-session-seal-child--register session inv)
     (with-current-buffer child
       (should (niwa-session-seal-child inv))
       (test-niwa-session-seal-child--select '(1 "Notiz — ü語"))
       (test-niwa-session-seal-child--turns child 4 6)
       (test-niwa-session-seal-child--save inv)
       (test-niwa-session-seal-child--compact-pending session inv)
       (niwa-test--with-captured-diagnostics nil
         (should (niwa-session-publication-retry session)))
       (should-not niwa-selection-sealed)
       (should (string-search "Zusammenfassung" (test-niwa-session-seal-child--published session inv)))
       (should-not (string-search "Antwort 5" (test-niwa-session-seal-child--published session inv)))
       (should (string-search "Zusammenfassung" (format "%S" (take 2 (test-niwa-session-seal-child--request inv)))))
       (test-niwa-session-seal-child--turns child 6 7)
       (test-niwa-session-seal-child--save inv)
       (should (string-search "Antwort 6" (test-niwa-session-seal-child--published session inv))))))
  :doc "abandoning a pending compaction restores the sealed tail and keeps later turns"
  (test-niwa-session-seal-child--with-agent
   (lambda (session _parent child inv)
     (test-niwa-session-seal-child--register session inv)
     (with-current-buffer child
       (should (niwa-session-seal-child inv))
       (let ((frame niwa-selection-sealed) (tail (buffer-string)))
         (test-niwa-session-seal-child--compact-pending session inv)
         (test-niwa-session-seal-child--turns child 4 5)
         (cl-letf (((symbol-function 'yes-or-no-p) #'always))
           (niwa-test--with-captured-diagnostics nil
             (should (niwa-session-publication-abandon session))))
         (should (eq frame niwa-selection-sealed))
         (should (niwa-session-seal--same-text-p tail (substring (buffer-string) 0 (length tail))))
         (should (string-prefix-p "Frage 4" (substring (buffer-string) (length tail))))
         (test-niwa-session-seal-child--save inv)
         (should (string-search "Antwort 4" (test-niwa-session-seal-child--published session inv)))
         (should (test-niwa-session-seal-child--request inv))
         (test-niwa-session-seal-child--compact inv)
         (should-not niwa-selection-sealed)))))
  :doc "a compacted execution is routed to its archive once the batch lands, at once or on retry"
  (dolist (outcome '(immediate retry abandon))
    (test-niwa-session-seal-child--with-agent
     (lambda (session _parent child inv)
       (test-niwa-session-seal-child--register session inv)
       (with-current-buffer child
         (should (niwa-session-seal-child inv))
         (let ((plan '(:live (("c1" :execution-id "e1" :state running)))))
           (if (eq outcome 'immediate) (test-niwa-session-seal-child--compact inv plan)
             (test-niwa-session-seal-child--compact-pending session inv plan)
             (should-not (niwa-execution-transcript--archived-row-p child "c1"))
             (cl-letf (((symbol-function 'yes-or-no-p) #'always))
               (niwa-test--with-captured-diagnostics nil
                 (should (if (eq outcome 'retry) (niwa-session-publication-retry session)
                           (niwa-session-publication-abandon session))))))
           (should (eq (not (eq outcome 'abandon))
                       (and (niwa-execution-transcript--archived-row-p child "c1") t))))))))
  :doc "an unpublished archive file keeps its bytes until a published batch replaces it"
  (test-niwa-session-seal-child--with-agent
   (lambda (session _parent child inv)
     (test-niwa-session-seal-child--register session inv)
     (with-current-buffer child
       (should (niwa-session-seal-child inv))
       (let ((archive (expand-file-name
                       (concat (string-remove-suffix ".chat.org" (test-niwa-session-seal-child--path inv))
                               ".compact-0001.chat.org")
                       (niwa-session-save-path session))))
         (cl-flet ((files () (directory-files (file-name-directory archive) nil "\\.compact-0001"))
                   (text () (with-temp-buffer (insert-file-contents archive) (buffer-string))))
           (write-region "Verwaist — ü" nil archive nil 'silent)
           ;; Nothing outside the fenced batch may touch it.
           (cl-letf (((symbol-function 'niwa-session-seal-archive-child)
                      (lambda (&rest _) (error "Lease taken over"))))
             (should-error (test-niwa-session-seal-child--compact inv)))
           (should (equal "Verwaist — ü" (text)))
           (should (equal archive (test-niwa-session-seal-child--compact inv)))
           (should (equal (list (file-name-nondirectory archive)) (files)))
           (should (string-search "Antwort 3" (text))))
         (test-niwa-session-seal-child--turns child 20 24)
         (test-niwa-session-seal-child--save inv)
         (should (equal (niwa-session-seal-child inv)
                        (test-niwa-session-seal-child--name inv 2 1))))))))

;; `niwa-view'
(require 'niwa-view)

(niwa-deftest niwa-session-seal-child-view (:quiet t)
  ,test
  (test)
  :doc "a sealed child's view pages its parts in exactly like the uncut transcript"
  (test-niwa-session-seal-child--with-agent
   (lambda (_session _parent child inv)
     (let ((view (generate-new-buffer " *child-view*"))
           (niwa-view-render-page-bytes 160))
       (unwind-protect
           (cl-letf (((symbol-function 'niwa-recovery-save) #'ignore))
             (test-niwa-session-seal-child--turns child 4 9)
             (test-niwa-session-seal-child--save inv)
             (niwa-view--setup view child '(:agent-transcript-p t))
             (with-current-buffer view
               (let* ((length (with-current-buffer child
                                (- (point-max) (niwa-session-artifacts-content-start child))))
                      (uncut (test-niwa-session-seal-child--render-all length))
                      reads)
                 (should (string-search "Frage 0 ü" uncut))
                 (with-current-buffer child
                   (should (niwa-session-seal-child inv)))
                 :doc "the tail renders without reading a part"
                 (setq reads niwa-session-seal-reads)
                 (goto-char (point-max))
                 (niwa-view--full-rerender)
                 (should (= reads niwa-session-seal-reads))
                 (should-not (string-search "Frage 0 ü" (buffer-string)))
                 (should (equal uncut (test-niwa-session-seal-child--render-all length))))))
         (kill-buffer view))))))

(provide 'test-niwa-session-seal-child)
;;; test-niwa-session-seal-child.el ends here
