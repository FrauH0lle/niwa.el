;;; niwa-session-seal-test-support.el --- Shared sealed-transcript test helpers -*- lexical-binding: t -*-

;;; Commentary:

;; Receipt and request helpers shared by the seal tests, which compare a
;; sealed transcript's request bytes and receipts with its uncut control, and
;; the execution transcripts that the lost-execution repair's tests also use.

;;; Code:

(require 'gptel)
(require 'gptel-openai)
(require 'gptel-org)
(require 'niwa-agent-control)
(require 'niwa-agent-runtime)
(require 'niwa-chat)
(require 'niwa-claude-code-history)
(require 'niwa-history)
(require 'niwa-selection)
(require 'niwa-session-seal)
(require 'niwa-shared-conversation)
(require 'niwa-tool-render-data)
(require 'niwa-working-context)
(require 'niwa-session-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-test-support"))

(defun test-niwa-session-seal--forget ()
  "Drop everything decoded from the current transcript's sealed parts.
The next reader starts cold, as after a reopen or a full cache."
  (setq niwa-session-seal--cache nil)
  (when niwa-selection-sealed
    (setf (niwa-sealed-frame-verified niwa-selection-sealed) nil
          (niwa-sealed-frame-prefix niwa-selection-sealed) nil))
  (dolist (part (niwa-selection-sealed-parts))
    (setf (niwa-sealed-part-proofs part) nil)))

(defun test-niwa-seal-request--wire ()
  "Return the serialized gptel request for the whole current transcript.
As a room request it leaves out shared-item turns."
  (save-excursion
    (goto-char (point-max))
    (niwa-session-set-root-buffer niwa--session (current-buffer))
    (let ((backend gptel-backend) (source (current-buffer))
          (prompt (niwa-history--prepare-buffer-advice #'gptel--create-prompt-buffer (point-max))))
      (unwind-protect
          (with-current-buffer prompt
            (niwa-shared-conversation-transform (gptel-make-fsm :info (list :buffer source)))
            (goto-char (point-max))
            (encode-coding-string
             (gptel--json-encode
              (list :messages (vconcat (niwa-history--parse-buffer-advice #'gptel--parse-buffer backend))))
             'utf-8))
        (kill-buffer prompt)))))

(defun test-niwa-seal-request--select (items)
  "Append a working-context receipt selecting ITEMS of the current sources."
  (let ((resolved (niwa-selection-resolve (point-min) (point-max) (niwa-working-context-record) nil t)))
    (niwa-working-context-insert-audit
     (plist-get (niwa-selection-edit resolved items (point-max)) :record))))

(defun test-niwa-session-seal-child--open (session parent path turn child)
  "Return SESSION's child at agent PATH below PARENT, spawned in TURN.
CHILD becomes its empty, configured conversation buffer."
  (let ((inv (niwa-agent-invocation--create
              :agent (niwa-agent--create :name "default")
              :agent-id (concat "default--" (file-name-nondirectory path)) :path path
              :parent-session session :parent-data-buffer parent
              :buffer child :parent-turn turn)))
    (setf (niwa-agent-invocation-frozen-configuration inv)
          (with-current-buffer parent
            (niwa-agent-exec-freeze-configuration
             "default" inv (list :backend gptel-backend :model gptel-model))))
    (with-current-buffer child
      (org-mode)
      (setq-local niwa--session session niwa--agent-invocation inv)
      (niwa-agent-conversation-configure inv child)
      (niwa-agent-runtime--setup-transcript inv child))
    inv))

(defun test-niwa-session-seal-child--kill (inv child)
  "Stop INV's saves and kill its conversation buffer CHILD unsaved."
  (when inv (niwa-agent-conversation--cancel-save inv))
  ;; A view or a Rewind over the child can kill it first.
  (when (buffer-live-p child)
    (with-current-buffer child
      (setq-local kill-buffer-hook nil)
      (set-buffer-modified-p nil))
    (kill-buffer child)))

(defun test-niwa-session-seal-child--request (inv)
  "Return INV's gptel request bytes, Claude Code seed and owned resolution."
  (save-excursion
    (goto-char (point-max))
    (let ((backend gptel-backend) (source (current-buffer))
          (prompt (niwa-history--prepare-buffer-advice #'gptel--create-prompt-buffer (point-max)))
          (resolved (niwa-working-context-resolve)))
      (list
       (unwind-protect
           (with-current-buffer prompt
             (niwa-shared-conversation-transform (gptel-make-fsm :info (list :buffer source)))
             (encode-coding-string
              (gptel--json-encode
               (list :messages (vconcat (niwa-history--parse-buffer-advice #'gptel--parse-buffer backend))))
              'utf-8))
         (kill-buffer prompt))
       (prin1-to-string (niwa-claude-code-history-content niwa--session inv (point-max)))
       (mapcar (lambda (source) (niwa-session-seal--proof source)) (plist-get resolved :sources))
       (plist-get resolved :covered)))))

;; shortcut: compares what an index persists, not caches; extend if a cache must survive restore.
(defun test-niwa-session-seal--persisted (frame)
  "Return FRAME's persisted fields, its parts as their index plists."
  (append (niwa-session-seal--plist 'niwa-sealed-frame (cons 'base niwa-session-seal--facts) frame)
          (list :count (niwa-sealed-frame-count frame)
                :parts (mapcar (lambda (part)
                                 (niwa-session-seal--plist 'niwa-sealed-part niwa-session-seal--part-slots part))
                               (niwa-sealed-frame-parts frame)))))

(defun test-niwa-session-seal-executions--row (id facts)
  "Return a tool row ID holding render data FACTS."
  (concat (propertize "#+begin_tool (bash :command \"true\")\n" 'gptel 'ignore)
          (propertize (concat "(:name \"bash\" :args (:command \"true\"))\n\nok ü\n"
                              (niwa-tool-render-data-format facts id))
                      'gptel (cons 'tool id))
          (propertize "#+end_tool\n" 'gptel 'ignore)))

(defun test-niwa-session-seal-executions--turns (from to)
  "Append settled turns FROM below TO, each with its fork point.
One turn precedes turn 0."
  (goto-char (point-max))
  (cl-loop for i from from below to do
           (niwa--insert-user-turn (format "Frage %d — ü日本" i))
           (insert (propertize (format "Antwort %d — ä語\n" i) 'gptel 'response)
                   (niwa--format-hook-audit-record
                    (list :type 'fork-point :fork-point-id (format "fork-%d" i) :cum-turn (+ i 2))))))

(defun test-niwa-session-seal-executions--with-root (function)
  "Call FUNCTION with a saved session and its emptied root buffer."
  (cl-destructuring-bind (session . tempdir) (test-niwa-session-persistence--make-materialized-session)
    (unwind-protect
        (let ((buffer (get-buffer "*test-data-buf*")) (niwa-session-seal-threshold most-positive-fixnum)
              (niwa-session-seal--cache nil))
          (with-current-buffer buffer
            (setq-local niwa--session session)
            (niwa-session-set-root-buffer session buffer)
            (delete-region (niwa-session-artifacts-content-start buffer) (point-max))
            (funcall function session buffer)))
      (test-niwa-session-persistence--cleanup tempdir))))

(defun test-niwa-session-seal-executions--settle (session buffer &optional seal)
  "Save SESSION's root BUFFER, sealing its settled turns when SEAL.
The sealed part is then not decoded, as after a reopen."
  ;; gptel's save hook writes the bounds a reload restores records from.
  (niwa-session-artifacts-stabilize-gptel-bounds)
  (niwa-session-artifacts-save session buffer t)
  (when seal
    (let ((niwa-session-seal-threshold 10)) (should (niwa-session-seal-turn session buffer)))
    (test-niwa-session-seal--forget)))

(defun test-niwa-session-seal-executions--succeeded (session buffer &optional seal nested)
  "Fill SESSION's BUFFER with a monitor of segment 1 that finishes in segment 2.
Seal the completion when SEAL.  With NESTED, eval calls started the monitor
and polled its end."
  (niwa--insert-user-turn "Überwache — ü")
  (insert (test-niwa-session-seal-executions--row
           "t0" (let ((facts '(:kind monitor :execution-id "x0" :state running :live-execution-p t)))
                  (if nested (list :kind 'eval :calls (list (list :id "t0/1" :render-data facts))) facts)))
          (propertize "Läuft\n" 'gptel 'response))
  (setf (niwa-session-turn-count session) 1)
  (test-niwa-session-seal-executions--settle session buffer nil)
  (should (niwa-session-artifacts-rotate-segment session buffer "Zusammenfassung — ü"))
  (test-niwa-session-seal-executions--turns 0 2)
  (let ((facts '(:kind monitor :execution-id "x0" :state completed)))
    (insert (if nested
                (test-niwa-session-seal-executions--row
                 "t1" (list :kind 'eval :calls (list (list :id "t1/1" :render-data facts))))
              (niwa--format-hook-audit-record
               (list :type 'execution-completion :tool-use-id "t0" :render-data facts)))))
  (test-niwa-session-seal-executions--turns 2 7)
  (setf (niwa-session-turn-count session) 8)
  (test-niwa-session-seal-executions--settle session buffer seal)
  (should (eq seal (and (niwa-selection-sealed-parts) (not (string-search "completed" (buffer-string)))))))

(defun test-niwa-session-seal-executions--state (text)
  "Return the monitor's state recorded in segment TEXT."
  (and (string-match ":state \\([a-z]+\\)" text) (match-string 1 text)))

(defun test-niwa-seal-matrix--save (session inv)
  "Save the current transcript of SESSION's root or INV without sealing it."
  (let ((niwa-session-seal-threshold most-positive-fixnum))
    (if inv (should (niwa-agent-conversation-save inv))
      (niwa-session-artifacts-save session (current-buffer) t))))

(defun test-niwa-seal-matrix--compact (inv summary &optional aggressive)
  "Compact the current root or INV with the fixed SUMMARY.
AGGRESSIVE keeps no tail."
  (let (outcome)
    (niwa-compact-run-start :target (and inv (niwa-compact-target-agent-target inv))
                            :aggressive aggressive :prepared-summary (copy-sequence summary)
                            :callback (lambda (err) (setq outcome (list err))))
    (should (equal '(nil) outcome))))

(defun test-niwa-seal-matrix--observe (inv &optional aggressive readers)
  "Return what readers of the current root or INV answer, compacting it last.
AGGRESSIVE lets that compaction keep no tail.  READERS names the readers to
ask, or all of them when nil.
Each starts without decoded parts, as after a reopen.  One that signals
answers with its error, so the others still compare."
  (cl-labels ((target () (if inv (niwa-compact-target-agent-target inv) (niwa-compact-target-main-target)))
              (evidence (target aggressive)
                (plist-get (niwa-compact-evidence-select target (point-max) aggressive) :content))
              (answer (reader function)
                (when (or (null readers) (memq reader readers))
                  (test-niwa-session-seal--forget)
                  (list (cons reader (condition-case err (funcall function)
                                       (error (format "ERROR %S" err)))))))
              (request () (decode-coding-string (if inv (car (test-niwa-session-seal-child--request inv))
                                                  (test-niwa-seal-request--wire))
                                                'utf-8)))
    (append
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
               (test-niwa-seal-matrix--compact inv "Zusammenfassung — ü要約" aggressive)
               (should-not niwa-selection-sealed)
               (buffer-substring (niwa-session-artifacts-content-start (current-buffer)) (point-max)))))))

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

(defun test-niwa-session-seal-child--render-all (length)
  "Show every page of the current child view's LENGTH characters; return its text."
  (goto-char (point-max))
  (niwa-view--full-rerender)
  (let* ((origin (plist-get niwa-view-render--pages :origin))
         (niwa-view-render--search-pages
          (mapcar (lambda (offset) (list (+ origin offset)))
                  (number-sequence 0 (1- length) 8))))
    (niwa-view--full-rerender)
    (should-not (text-property-not-all (point-min) (point-max) 'niwa-view-page-gap nil))
    (buffer-substring-no-properties (point-min) (point-max))))

(provide 'niwa-session-seal-test-support)
;;; niwa-session-seal-test-support.el ends here
