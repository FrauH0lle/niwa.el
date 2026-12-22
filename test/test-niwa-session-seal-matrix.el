;;; test-niwa-session-seal-matrix.el --- Sealed against uncut transcripts -*- lexical-binding: t -*-

;;; Commentary:

;; One transcript is built twice, sealed and uncut, and every reader must
;; answer alike.  A cell names what the transcript holds:
;;
;;   :owner       `root' or `child'
;;   :parts       sealed parts, 1 or 2
;;   :receipt     where the working-context receipt ends up: nil, `tail',
;;                `part-1' or `part-2'
;;   :summary     non-nil for a leading compaction summary
;;   :assignment  non-nil for a sealed follow-up assignment
;;   :skill       non-nil for an invoked skill
;;   :shared      turns attributed to a shared item
;;
;; Dropped combinations: a root has no assignments; `part-2' needs two parts;
;; a receipt retires skill provenance on both sides, so skills vary only with
;; the summary; shared-item turns disable context editing, so they take no
;; receipt.
;;
;; Turn 1 is the one a receipt omits and turn 3 carries the assignment.  With
;; one part the seal cuts before turn 4 of 6; with two it cuts before turn 3
;; of 5 and then before turn 7 of 9.

;;; Code:

(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))
(require 'niwa-journal-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-journal-test-support"))
(require 'niwa-session-seal-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-seal-test-support"))
(require 'niwa-compact-evidence)
(require 'niwa-compact-run)
(require 'niwa-compact-target)
(require 'niwa-prompt-index)
(require 'niwa-session-seal)

(defun test-niwa-seal-matrix--save (session inv)
  "Save the current transcript of SESSION's root or INV without sealing it."
  (let ((niwa-session-seal-threshold most-positive-fixnum))
    (if inv (should (niwa-agent-conversation-save inv))
      (niwa-session-artifacts-save session (current-buffer) t))))

(defun test-niwa-seal-matrix--settle (session inv seal)
  "Save the transcript of SESSION's root or INV, and seal it when SEAL."
  (test-niwa-seal-matrix--save session inv)
  (when seal
    (let ((niwa-session-seal-threshold 10))
      (should (if inv (niwa-session-seal-settled-child inv)
                (niwa-session-seal-turn session (current-buffer)))))))

(defun test-niwa-seal-matrix--compact (inv summary &optional aggressive)
  "Compact the current root or INV with the fixed SUMMARY.
AGGRESSIVE keeps no tail."
  (let (outcome)
    (niwa-compact-run-start :target (and inv (niwa-compact-target-agent-target inv))
                            :aggressive aggressive :prepared-summary (copy-sequence summary)
                            :callback (lambda (err) (setq outcome (list err))))
    (should (equal '(nil) outcome))))

(defun test-niwa-seal-matrix--prompt (inv text &optional description snapshot)
  "Append user TEXT.
With DESCRIPTION it is INV's assignment; SNAPSHOT makes that the first one,
below inherited history."
  (goto-char (point-max))
  (if description
      (let ((niwa-session-seal-threshold most-positive-fixnum))
        (niwa-agent-runtime--insert-prompt inv (current-buffer) description text snapshot (not snapshot)))
    (niwa--insert-user-turn text))
  (goto-char (point-max)))

(defun test-niwa-seal-matrix--select ()
  "Append a receipt that omits turn 1 for a note and keeps every other source."
  (let* ((resolved (niwa-working-context-resolve nil (point-max)))
         (noted nil)
         (items (cl-loop for source across (niwa-selection-sources resolved)
                         if (string-match-p "\\(?:Frage\\|Antwort\\) 1 " (plist-get source :text))
                         unless noted collect (setq noted "Notiz — ü語") end
                         else collect (plist-get source :id))))
    (should noted)
    (niwa-working-context-insert-audit
     (plist-get (niwa-selection-edit resolved items (point-max)) :record))))

(defun test-niwa-seal-matrix--fill (cell session inv seal &optional snapshot)
  "Fill the current transcript of SESSION's root or INV as CELL describes.
A child starts with inherited SNAPSHOT.  Seal it when SEAL."
  (let* ((parts (plist-get cell :parts))
         (receipt (pcase (plist-get cell :receipt)
                    ('part-1 2) ('part-2 4) ('tail (if (= parts 2) 7 4)))))
    (test-niwa-seal-matrix--prompt inv "Erste Frage — ü語" (and inv "Erste Aufgabe — ü") snapshot)
    (insert (propertize "Erste Antwort — 日本\n" 'gptel 'response))
    (when (plist-get cell :summary)
      (test-niwa-seal-matrix--save session inv)
      (test-niwa-seal-matrix--compact inv "Frühere Arbeit — 要約" t))
    (dotimes (turn (if (= parts 2) 9 6))
      (test-niwa-seal-matrix--prompt inv (format "Frage %d — ü日本" turn)
                                     (and (= turn 3) (plist-get cell :assignment) "Folgeauftrag — ü"))
      (when (memq turn (plist-get cell :shared))
        (insert (niwa--format-hook-audit-record
                 (list :type 'guest-prompt :name "Gast"
                       :shared (list :itemId "seite.html" :questionId (format "q%d" turn)
                                     :title "seite.html" :text (format "Frage %d" turn))))))
      (insert (propertize (format "Antwort %d — ä語\n" turn) 'gptel 'response))
      (when (and (= turn 4) (= parts 2))
        (test-niwa-seal-matrix--settle session inv seal))
      (when (eql turn receipt)
        (test-niwa-seal-matrix--select)))
    (when (plist-get cell :skill)
      (setf (niwa-session-turn-count session) 9
            (niwa-session-invoked-skills session)
            (list (niwa-skill-invocation-record--create
                   :name "pruefen" :role 'instruction :origin 'user :turn 0
                   :agent-path (if inv (niwa-agent-invocation-path inv) "/root")
                   :prepared-body "Fertigkeit — ü語"))))
    (test-niwa-seal-matrix--settle session inv seal)))

(defun test-niwa-seal-matrix--place (turn parts)
  "Return where TURN ends up in a transcript sealed into PARTS."
  (cond ((< turn (if (= parts 2) 3 4)) 'part-1)
        ((and (= parts 2) (< turn 7)) 'part-2)
        (t 'tail)))

(defun test-niwa-seal-matrix--check-state (cell inv)
  "Assert that the sealed transcript of the root or INV is what CELL names."
  (let* ((parts (plist-get cell :parts))
         (texts (cl-mapcar #'cons (append (take parts '(part-1 part-2)) '(tail))
                           (append (mapcar (apply-partially #'niwa-session-seal-part-text niwa--session)
                                           (niwa-selection-sealed-parts))
                                   (list (buffer-string)))))
         (leading (niwa-selection-leading-summary inv)))
    (cl-flet ((places (predicate) (cl-loop for (place . text) in texts
                                           when (funcall predicate text) collect place)))
      (should (= parts (length (niwa-selection-sealed-parts))))
      (dotimes (turn (if (= parts 2) 9 6))
        (should (memq (test-niwa-seal-matrix--place turn parts)
                      (places (lambda (text) (string-search (format "Antwort %d — ä語" turn) text))))))
      (should (equal (ensure-list (plist-get cell :receipt))
                     (places (lambda (text) (niwa-transcript-audit-records text 'working-context)))))
      ;; Inherited history can hold a shared turn too.
      (should (cl-subsetp (mapcar (lambda (turn) (test-niwa-seal-matrix--place turn parts))
                                  (plist-get cell :shared))
                          (places (lambda (text) (niwa-transcript-audit-records text 'guest-prompt)))))
      (should (equal (and (plist-get cell :assignment) (list (test-niwa-seal-matrix--place 3 parts)))
                     (places (lambda (text) (string-search "* Agent Task: Folgeauftrag" text)))))
      (should (eq (and (plist-get cell :summary) t) (and leading t)))
      ;; A sealed summary has no position in the buffer.
      (should-not (plist-get leading :bounds)))))

(defun test-niwa-seal-matrix--observe (inv)
  "Return what readers of the current root or INV answer, compacting it last.
Each starts without decoded parts, as after a reopen.  One that signals
answers with its error, so the others still compare."
  (cl-labels ((target () (if inv (niwa-compact-target-agent-target inv) (niwa-compact-target-main-target)))
              (evidence (target aggressive)
                (plist-get (niwa-compact-evidence-select target (point-max) aggressive) :content))
              (answer (reader function)
                (test-niwa-session-seal--forget)
                (cons reader (condition-case err (funcall function)
                               (error (format "ERROR %S" err)))))
              (request () (decode-coding-string (if inv (car (test-niwa-session-seal-child--request inv))
                                                  (test-niwa-seal-request--wire))
                                                'utf-8)))
    (list
     (answer 'request #'request)
     ;; Reading must not change what the next request sends.
     (answer 'repeated-request #'request)
     (answer 'seed
             (lambda () (prin1-to-string (niwa-claude-code-history-content niwa--session inv (point-max)))))
     (answer 'evidence (lambda () (evidence (target) nil)))
     (answer 'whole-evidence (lambda () (evidence (target) t)))
     (answer 'previous-summary
             (lambda () (let ((target (target)))
                          (niwa-compact-evidence-resolution target)
                          (plist-get target :previous-summary))))
     (answer 'successor
             (lambda ()
               (test-niwa-seal-matrix--compact inv "Zusammenfassung — ü要約")
               (should-not niwa-selection-sealed)
               (buffer-substring (niwa-session-artifacts-content-start (current-buffer)) (point-max)))))))

(defun test-niwa-seal-matrix--check-control (cell control)
  "Assert that uncut CONTROL shows what CELL names, so equality means something."
  (cl-flet ((shows (reader text) (and (string-search text (or (alist-get reader control) "")) t)))
    (let ((receipt (plist-get cell :receipt)) (summary (plist-get cell :summary)))
      (pcase-dolist (`(,reader . ,_) control) (should-not (shows reader "ERROR ")))
      (unless (plist-get cell :shared)
        (dolist (reader '(request seed whole-evidence))
          (should (shows reader "Antwort 0 — ä語"))
          (should (eq (not receipt) (shows reader "Antwort 1 — ä語")))
          ;; A nested child also inherits its parent's notes.
          (when receipt (should (shows reader "Notiz — ü語")))
          (when summary (should (or (shows reader "Frühere Arbeit — 要約")
                                    (eq reader 'whole-evidence))))))
      (should (equal (and summary (not receipt) "Frühere Arbeit — 要約") (alist-get 'previous-summary control)))
      (should (eq (and (plist-get cell :skill) (not summary)) (shows 'whole-evidence "Fertigkeit — ü語")))
      (should (shows 'successor "Zusammenfassung — ü要約"))
      ;; A receipt after the assignment covers it: the summary replaces both.
      (when (and (plist-get cell :assignment) (memq receipt '(nil part-1)))
        (should (shows 'successor "* Agent Task: Folgeauftrag"))))))

(defun test-niwa-seal-matrix--differences (control sealed)
  "Return how SEALED readings differ from CONTROL, as (READER . CHANGES).
CHANGES list each differing line as (LINE EXPECTED-COUNT ACTUAL-COUNT), or
the propertized texts around the first difference when every line matches."
  (cl-flet ((lines (text) (split-string (or text "") "\n\\|\\\\n\\|},{" t))
            (around (text at) (substring text (max 0 (- at 20)) (min (length text) (+ at 20)))))
    (cl-loop
     for (reader . expected) in control
     for actual = (alist-get reader sealed)
     unless (niwa-session-seal--same-text-p expected actual)
     collect (cons reader
                   (or (cl-loop with old = (lines expected) with new = (lines actual)
                                for line in (seq-uniq (append old new))
                                for counts = (list (cl-count line old :test #'equal)
                                                   (cl-count line new :test #'equal))
                                unless (apply #'= counts)
                                collect (cons (substring-no-properties line) counts))
                       (let ((at (or (cl-loop for at below (min (length expected) (length actual))
                                              unless (niwa-session-seal--same-text-p
                                                      (substring expected at (1+ at)) (substring actual at (1+ at)))
                                              return at)
                                     (min (length expected) (length actual)))))
                         (list 'expected (around expected at) 'actual (around actual at))))))))

(defun test-niwa-seal-matrix--build (cell session parent path seal)
  "Build CELL's transcript in SESSION, sealed when SEAL, and return its readings.
PARENT is the root buffer of a root cell, else the buffer the child at PATH
inherits from.  The value lists (PATH CELL . READINGS), a nested child first."
  (let* ((buffer (if path (generate-new-buffer " *seal-matrix*") parent))
         (inv (and path (test-niwa-session-seal-child--open session parent path 1 buffer)))
         (nested (plist-get cell :nested)))
    (unwind-protect
        (with-current-buffer buffer
          (test-niwa-seal-matrix--fill
           cell session inv seal
           (and path (with-current-buffer parent (niwa-compact-evidence-context-snapshot 'all))))
          (if seal (test-niwa-seal-matrix--check-state cell inv)
            (should-not niwa-selection-sealed))
          (append (and nested (test-niwa-seal-matrix--build nested session buffer (concat path "/inner") seal))
                  (list (cons path (cons cell (test-niwa-seal-matrix--observe inv))))))
      (when path (test-niwa-session-seal-child--kill inv buffer)))))

(defun test-niwa-seal-matrix--readings (cell seal)
  "Return `test-niwa-seal-matrix--build' for CELL in a new session, with SEAL."
  (niwa-test-journal-capture--with-portable-session
   (lambda (session root)
     (let ((niwa-journal-enabled nil) (niwa-session-seal--cache nil) (ids 0))
       ;; Saved prompts and fork points otherwise carry random ids.
       (cl-letf (((symbol-function 'niwa-prompt-index-new-id)
                  (lambda (&rest _) (format "id-%d" (cl-incf ids)))))
         (with-current-buffer root
           (if (eq 'root (plist-get cell :owner))
               (test-niwa-seal-matrix--build cell session root nil seal)
             (insert "Wurzelfrage — ü\n" (propertize "Wurzelantwort — 日本\n" 'gptel 'response))
             (test-niwa-seal-matrix--save session nil)
             (test-niwa-seal-matrix--build cell session root "/root/seal" seal))))))))

(defun test-niwa-seal-matrix--check (cell)
  "Assert that CELL's sealed transcript reads as its uncut one."
  (ert-info ((format "%S" cell))
    (let ((controls (test-niwa-seal-matrix--readings cell nil)))
      (pcase-dolist (`(,path ,cell . ,control) controls)
        (ert-info ((format "uncut %s" (or path "/root")))
          (test-niwa-seal-matrix--check-control cell control)))
      (let ((differences
             (cl-loop for (path _ . control) in controls
                      for (_ _ . sealed) in (test-niwa-seal-matrix--readings cell t)
                      for found = (test-niwa-seal-matrix--differences control sealed)
                      when found collect (cons (or path "/root") found))))
        ;; ERT abbreviates a form's value, but not its info.
        (ert-info ((pp-to-string differences) :prefix "Sealed differs: ")
          (should-not differences))))))

(niwa-deftest niwa-session-seal-matrix (:quiet t)
  (test-niwa-seal-matrix--check ',cell)
  (cell)
  (:owner root :parts 1)
  (:owner root :parts 1 :receipt tail)
  (:owner root :parts 1 :receipt part-1)
  (:owner root :parts 2)
  (:owner root :parts 2 :receipt tail)
  (:owner root :parts 2 :receipt part-1)
  (:owner root :parts 2 :receipt part-2)
  (:owner root :parts 1 :summary t)
  (:owner root :parts 1 :receipt tail :summary t)
  (:owner root :parts 1 :receipt part-1 :summary t)
  (:owner root :parts 2 :summary t)
  (:owner root :parts 2 :receipt tail :summary t)
  (:owner root :parts 2 :receipt part-1 :summary t)
  (:owner root :parts 2 :receipt part-2 :summary t)
  (:owner child :parts 1)
  (:owner child :parts 1 :receipt tail)
  (:owner child :parts 1 :receipt part-1)
  (:owner child :parts 2)
  (:owner child :parts 2 :receipt tail)
  (:owner child :parts 2 :receipt part-1)
  (:owner child :parts 2 :receipt part-2)
  (:owner child :parts 1 :summary t)
  (:owner child :parts 1 :receipt tail :summary t)
  (:owner child :parts 1 :receipt part-1 :summary t)
  (:owner child :parts 2 :summary t)
  (:owner child :parts 2 :receipt tail :summary t)
  (:owner child :parts 2 :receipt part-1 :summary t)
  (:owner child :parts 2 :receipt part-2 :summary t)
  (:owner child :parts 1 :assignment t)
  (:owner child :parts 1 :receipt tail :assignment t)
  (:owner child :parts 1 :receipt part-1 :assignment t)
  (:owner child :parts 2 :assignment t)
  (:owner child :parts 2 :receipt tail :assignment t)
  (:owner child :parts 2 :receipt part-1 :assignment t)
  (:owner child :parts 2 :receipt part-2 :assignment t)
  (:owner child :parts 1 :summary t :assignment t)
  (:owner child :parts 1 :receipt tail :summary t :assignment t)
  (:owner child :parts 1 :receipt part-1 :summary t :assignment t)
  (:owner child :parts 2 :summary t :assignment t)
  (:owner child :parts 2 :receipt tail :summary t :assignment t)
  (:owner child :parts 2 :receipt part-1 :summary t :assignment t)
  (:owner child :parts 2 :receipt part-2 :summary t :assignment t)
  ;; An invoked skill: only a transcript without a summary cites it.
  (:owner root :parts 1 :skill t)
  (:owner root :parts 1 :summary t :skill t)
  (:owner child :parts 1 :skill t)
  (:owner child :parts 1 :summary t :skill t))

;; A child of a child: it inherits its sealed parent's projected history.
(niwa-deftest niwa-session-seal-matrix-nested (:quiet t)
  (test-niwa-seal-matrix--check ',cell)
  (cell)
  (:owner child :parts 1 :nested (:owner child :parts 1))
  (:owner child :parts 2 :summary t :nested (:owner child :parts 2 :summary t))
  (:owner child :parts 1 :receipt part-1 :nested (:owner child :parts 1))
  (:owner child :parts 1 :nested (:owner child :parts 1 :receipt tail))
  (:owner child :parts 1 :nested (:owner child :parts 1 :receipt part-1 :assignment t)))

;; Collaboration-attributed turns, sealed or in the live tail.
(niwa-deftest niwa-session-seal-matrix-shared (:quiet t)
  (test-niwa-seal-matrix--check ',cell)
  (cell)
  (:owner root :parts 1 :shared (1 4))
  (:owner child :parts 1 :shared (1))
  (:owner child :parts 1 :shared (4))
  (:owner child :parts 1 :shared (1 4))
  (:owner child :parts 2 :shared (0 4) :summary t :assignment t)
  ;; The inner child inherits its parent's shared turn.
  (:owner child :parts 1 :shared (1) :nested (:owner child :parts 1)))

;; Settling rewrites a row's hidden facts.  Only the successor may tell: it
;; archives a running execution and completes a settled one.  An agent's row
;; may be sealed before it settles, and then keeps the facts it had.
(niwa-deftest niwa-transcript-project-evidence/settled-row (:quiet t)
  (cl-flet ((readings (running settled receipt &optional seal)
              (niwa-test-journal-capture--with-portable-session
               (lambda (session root)
                 (let ((niwa-journal-enabled nil) (niwa-session-seal--cache nil) (ids 0))
                   (cl-letf (((symbol-function 'niwa-prompt-index-new-id)
                              (lambda (&rest _) (format "id-%d" (cl-incf ids)))))
                     (with-current-buffer root
                       (test-niwa-seal-matrix--prompt nil "Starte — ü")
                       (insert (propertize
                                (concat "#+begin_tool (bash :command \"true\")\n(:name \"bash\" :args (:command \"true\"))\n\nok ü\n"
                                        (niwa-tool-render-data-format running "s1") "#+end_tool\n")
                                'gptel '(tool . "s1"))
                               (propertize "Gestartet\n" 'gptel 'response))
                       (dotimes (i 6)
                         (test-niwa-seal-matrix--prompt nil (format "Frage %d — ü" i))
                         (insert (propertize (format "Antwort %d\n" i) 'gptel 'response))
                         (when (and receipt (= i 2)) (test-niwa-seal-matrix--select)))
                       (when seal
                         (test-niwa-seal-matrix--settle session nil t)
                         (should-not (string-search "Gestartet" (buffer-string))))
                       (when settled
                         (should (eq (not seal) (and (niwa-tool-render-data-update root "s1" settled) t))))
                       (test-niwa-seal-matrix--save session nil)
                       (assq-delete-all 'successor (test-niwa-seal-matrix--observe nil)))))))))
    (let* ((running ',running) (settled ',settled)
           (control (readings running nil ,receipt)))
      (should (string-search "Starte — ü" (alist-get 'whole-evidence control)))
      (should-not (string-search ":kind" (alist-get 'whole-evidence control)))
      (should (equal control (readings running settled ,receipt)))
      (when (eq 'collaboration-event (plist-get running :kind))
        (should (equal control (readings running settled ,receipt t))))))
  (running settled receipt)
  (:kind bash :execution-id "x1" :state running :live-execution-p t)
  (:state completed :live-execution-p nil :execution-output "fertig ü") nil
  (:kind bash :execution-id "x1" :state running :live-execution-p t)
  (:state completed :live-execution-p nil :execution-output "fertig ü") t
  (:kind collaboration-event :event started :path "/root/a1" :agent-id "a1" :status running)
  (:status completed :calls 7 :elapsed 12.5) nil
  (:kind collaboration-event :event started :path "/root/a1" :agent-id "a1" :status running)
  (:status completed :calls 7 :elapsed 12.5) t)

(provide 'test-niwa-session-seal-matrix)
;;; test-niwa-session-seal-matrix.el ends here
