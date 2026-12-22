;;; test-niwa-session-seal-request.el --- Sealed transcripts on the model path -*- lexical-binding: t -*-

;;; Commentary:

;; Every request and receipt consumer must answer on a sealed transcript as
;; it did on the uncut one.  Each test seals copies of one transcript at
;; several prompts and compares the serialized result with the uncut control.

;;; Code:

(require 'niwa-compact-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-compact-test-support"))
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))
(require 'niwa-session-seal-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-seal-test-support"))
(require 'gptel)
(require 'gptel-openai)
(require 'gptel-org)
(require 'niwa-claude-code-history)
(require 'niwa-compact-evidence)
(require 'niwa-compact-target)
(require 'niwa-history)
(require 'niwa-selection)
(require 'niwa-session-seal)
(require 'niwa-shared-conversation)
(require 'niwa-transcript-restore)
(require 'niwa-working-context)

(defun test-niwa-seal-request--batch (id)
  "Record a completed provider tool batch ID after the current prompt."
  (let ((info (list :buffer (current-buffer) :position (point-max-marker)
                    :backend gptel-backend :model 'fixture
                    :data (list :messages (vector '(:role "user" :content "Frage")))
                    :tool-use (list (list :id id)))))
    (plist-put info :niwa-history-start (copy-marker (point-max)))
    (plist-put info :niwa-history-count 1)
    (goto-char (point-max))
    (insert (propertize (format "#+begin_tool read\n(:name \"read\" :args (:path \"ü-%s\"))\n\nInhalt — 日本 %s\n#+end_tool\n" id id)
                        'gptel (cons 'tool id)))
    (set-marker (plist-get info :position) (point-max))
    (plist-put (plist-get info :data) :messages
               (vector '(:role "user" :content "Frage")
                       (list :role "assistant" :content :null
                             :tool_calls (vector (list :id id :type "function"
                                                       :function (list :name "read" :arguments "{\"path\":\"ü\"}"))))
                       (list :role "tool" :tool_call_id id :content (format "Inhalt — 日本 %s" id))))
    (niwa-history-record-tool-batch info)
    (goto-char (point-max))))

(defun test-niwa-seal-request--fill (&optional summary dispatch shared)
  "Insert multibyte turns, a provider batch, and optionally SUMMARY and DISPATCH.
SHARED attributes turns 1 and 3, or the listed turns, to a shared item.
Return the prompt starts."
  (let (prompts)
    (insert ":PROPERTIES:\n:NIWA_SEGMENT_NUMBER: 1\n:END:\n\n")
    (when summary (insert (niwa-session-artifacts-summary-block "Frühere Arbeit — 要約")))
    (dotimes (i 5)
      (goto-char (point-max))
      (let ((start (niwa--insert-user-turn (format "Frage %d — ü日本" i))))
        (push start prompts)
        (when (and dispatch (= i 1))
          (niwa-selection-dispatch start (point) (format "Umgeschrieben %d — 語" i))))
      (goto-char (point-max))
      (when (memq i (if (consp shared) shared (and shared '(1 3))))
        (insert (niwa--format-hook-audit-record
                 (list :type 'guest-prompt :name "Gast"
                       :shared (list :itemId "seite.html" :questionId (format "q%d" i)
                                     :title "seite.html" :text (format "Frage %d" i))))))
      (when (= i 2) (test-niwa-seal-request--batch (format "call_%d" i)))
      (insert (propertize (format "Antwort %d — ä語 %s\n" i (make-string (* 3 i) ?x))
                          'gptel 'response)))
    (niwa-transcript-normalize-properties)
    (nreverse prompts)))

(defmacro test-niwa-seal-request--with-buffer (&rest body)
  "Run BODY in a gptel Org transcript of a context-editing root session."
  (declare (indent 0))
  `(with-temp-buffer
     (niwa--transcript-org-mode)
     (setq-local gptel-mode t gptel-backend (gptel--make-openai) gptel-model 'fixture
                 niwa-compaction t niwa--session (niwa-session--create))
     ,@body))

(defun test-niwa-seal-request--copy (text)
  "Make the current buffer an equal copy of transcript TEXT."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert text)
    (setq-local niwa-selection-sealed nil)))

(defun test-niwa-seal-request--seal (cut)
  "Seal the current buffer before CUT as `niwa-session-seal-turn' would."
  (let ((plan (niwa-session-seal-prepare 1 cut (niwa-working-context-record))))
    (should (consp plan))
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert (plist-get plan :tail))
      (niwa-transcript-restore-properties)
      (setq-local niwa-selection-sealed (plist-get plan :frame)))))

(defun test-niwa-seal-request--each-cut (setup check)
  "Build a transcript with SETUP, then CHECK the uncut and each sealed copy.
CHECK receives the uncut result, or nil, and returns the current result."
  (test-niwa-seal-request--with-buffer
    (let* ((niwa-session-seal--cache nil)
           (prompts (funcall setup))
           (text (buffer-string))
           (control (funcall check nil)))
      (dotimes (index (1- (length prompts)))
        (ert-info ((format "cut before prompt %d" (1+ index)))
          (test-niwa-seal-request--copy text)
          (test-niwa-seal-request--seal (nth (1+ index) prompts))
          (funcall check control)))
      ;; Seal twice: the second part chains after the first.
      (ert-info ("two parts")
        (test-niwa-seal-request--copy text)
        (test-niwa-seal-request--seal (nth 1 prompts))
        (test-niwa-seal-request--seal
         (save-excursion (goto-char (point-min)) (search-forward "Frage 3") (match-beginning 0)))
        (should (= 2 (length (niwa-selection-sealed-parts))))
        (funcall check control)))))

(defun test-niwa-seal-request--same-wire (control)
  "Assert the sealed request equals CONTROL and a repeated send reads no part."
  (let ((wire (test-niwa-seal-request--wire)))
    (when control
      (should (equal control wire))
      (let ((reads niwa-session-seal-reads))
        (should (equal control (test-niwa-seal-request--wire)))
        (should (= reads niwa-session-seal-reads))))
    wire))

(defun test-niwa-seal-request--audits (turn)
  "Insert the mailbox-receipt and fork-point audits that end every real TURN."
  (goto-char (point-max))
  (insert (niwa--format-hook-audit-record (list :type 'mailbox-receipt :id (format "request:r%d" turn)))
          (niwa--format-hook-audit-record
           (list :type 'fork-point :fork-point-id (format "fork-%d" turn) :cum-turn (1+ turn)))))

(defun test-niwa-seal-request--selected ()
  "Fill a transcript whose receipt selects early ids and notes, then continue.
The receipt's turn ends with its audits, so text follows the covered source
before the next prompt.  Return the prompt starts, including two later turns."
  (let ((prompts (test-niwa-seal-request--fill t t)))
    (test-niwa-seal-request--select (list 1 "Notiz — ü語" 3 7))
    (test-niwa-seal-request--audits 4)
    (append prompts
            (cl-loop for turn from 5 to 6
                     collect (prog1 (niwa--insert-user-turn (format "Frage %d — 後" turn))
                               (insert (propertize (format "Antwort %d — ö\n" turn) 'gptel 'response))
                               (test-niwa-seal-request--audits turn))))))

(defun test-niwa-seal-request--selected-shared ()
  "Fill a transcript with an early receipt and two later shared-item turns.
Return the prompt starts."
  (let ((prompts (test-niwa-seal-request--selected)))
    (append prompts
            (cl-loop for turn from 7 to 10
                     collect
                     (prog1 (niwa--insert-user-turn (format "Frage %d — 後" turn))
                       (when (cl-oddp turn)
                         (insert (niwa--format-hook-audit-record
                                  (list :type 'guest-prompt :name "Gast"
                                        :shared (list :itemId "seite.html" :questionId (format "q%d" turn)
                                                      :title "seite.html" :text "Frage")))))
                       (insert (propertize (format "Antwort %d — ö\n" turn) 'gptel 'response)))))))

(niwa-deftest niwa-session-seal-request/gptel (:quiet t)
  ,test
  (test)
  :doc "a plain transcript sends the same bytes after sealing"
  (test-niwa-seal-request--each-cut #'test-niwa-seal-request--fill
                                    #'test-niwa-seal-request--same-wire)
  :doc "with a leading summary and a transformed dispatch"
  (test-niwa-seal-request--each-cut (lambda () (test-niwa-seal-request--fill t t))
                                    #'test-niwa-seal-request--same-wire)
  :doc "a receipt selecting early ids and notes, in the tail or itself sealed"
  (test-niwa-seal-request--each-cut #'test-niwa-seal-request--selected
                                    #'test-niwa-seal-request--same-wire)
  :doc "two parts, the first ending at the receipt's frontier before its audits"
  (test-niwa-seal-request--with-buffer
    (let* ((niwa-session-seal--cache nil) (prompts (test-niwa-seal-request--selected))
           (control (test-niwa-seal-request--same-wire nil)))
      (test-niwa-seal-request--seal (nth 5 prompts))
      (test-niwa-seal-request--seal
       (save-excursion (goto-char (point-min)) (search-forward "Frage 6") (match-beginning 0)))
      (should (= 2 (length (niwa-selection-sealed-parts))))
      (test-niwa-seal-request--same-wire control))))

(defun test-niwa-seal-request--same-seed (control)
  "Assert the Claude Code seed equals CONTROL; return it."
  (let ((seed (prin1-to-string (niwa-claude-code-history-content niwa--session nil (point-max)))))
    (when control (should (equal control seed)))
    seed))

(niwa-deftest niwa-session-seal-request/claude-code (:quiet t)
  ,test
  (test)
  :doc "the excerpt keeps the summary and every turn after sealing"
  (test-niwa-seal-request--each-cut (lambda () (test-niwa-seal-request--fill t))
                                    #'test-niwa-seal-request--same-seed)
  :doc "with a transformed dispatch the projected seed is unchanged"
  (test-niwa-seal-request--each-cut (lambda () (test-niwa-seal-request--fill t t))
                                    #'test-niwa-seal-request--same-seed)
  :doc "a selected seed quotes sealed ids and notes as before"
  (test-niwa-seal-request--each-cut #'test-niwa-seal-request--selected
                                    #'test-niwa-seal-request--same-seed))

(defun test-niwa-seal-request--same-evidence (control)
  "Assert compaction evidence, previous summary and child snapshots equal CONTROL.
Snapshots compare after the copied drawer, whose bounds are positional."
  (let* ((target (niwa-compact-target-main-target))
         (body (lambda (text) (substring text (+ (string-search ":END:\n" text) 6))))
         (result (list (plist-get (niwa-compact-evidence-select target (point-max) t) :content)
                       (plist-get target :previous-summary)
                       (funcall body (niwa-compact-evidence-context-snapshot 2))
                       (funcall body (niwa-compact-evidence-context-snapshot 'all)))))
    (when control
      (cl-mapc (lambda (expected actual) (should (niwa-session-seal--same-text-p expected actual)))
               control result))
    result))

(niwa-deftest niwa-session-seal-request/compaction (:quiet t)
  ,test
  (test)
  :doc "aggressive evidence sees the whole logical transcript after its summary"
  (test-niwa-seal-request--each-cut (lambda () (test-niwa-seal-request--fill t))
                                    #'test-niwa-seal-request--same-evidence)
  :doc "with a transformed dispatch"
  (test-niwa-seal-request--each-cut (lambda () (test-niwa-seal-request--fill t t))
                                    #'test-niwa-seal-request--same-evidence)
  :doc "a sealed receipt still covers the selected prefix"
  (test-niwa-seal-request--each-cut #'test-niwa-seal-request--selected
                                    #'test-niwa-seal-request--same-evidence))

(defun test-niwa-seal-request--successor (control)
  "Return default compaction's summary evidence and preserved tail; match CONTROL.
The tail is what the successor segment starts with, and computing it must
read no sealed part."
  (let* ((target (niwa-compact-target-main-target))
         (selection (niwa-compact-evidence-select target (point-max) nil))
         (reads niwa-session-seal-reads)
         (tail (niwa-compact-evidence-region-with-tool-output-cap
                (plist-get selection :tail-start) (point-max)
                niwa-compact-evidence-tail-tool-output-max))
         ;; The sealed copy's live buffer keeps its own property drawer.
         (tail (string-trim-left
                (substring-no-properties
                 tail (if (string-prefix-p ":PROPERTIES:" tail)
                          (+ (string-search ":END:\n" tail) 6) 0))))
         (result (list (plist-get selection :content) tail
                       (plist-get selection :preserved-tail-turns))))
    (should (= reads niwa-session-seal-reads))
    (should (string-search "Frage 4 — ü日本" tail))
    (when control
      (should (niwa-session-seal--same-text-p (nth 0 control) (nth 0 result)))
      (should (equal (nth 1 control) (nth 1 result)))
      (should (equal (nth 2 control) (nth 2 result))))
    result))

(niwa-deftest niwa-session-seal-request/compaction-successor (:quiet t)
  ,test
  (test)
  :doc "sealed at the real cut, compaction sends and keeps what the uncut transcript does"
  (dolist (turns '(2 3))
    (dolist (args '((t nil) (t t)))
      (ert-info ((format "tail turns %d, dispatch %s" turns (cadr args)))
        (test-niwa-seal-request--with-buffer
          (let ((niwa-session-seal--cache nil)
                (niwa-compact-evidence-tail-turns turns))
            (apply #'test-niwa-seal-request--fill args)
            (let* ((control (test-niwa-seal-request--successor nil))
                   (cut (niwa-session-seal--cut (current-buffer))))
              (should (integerp cut))
              (should (= turns (cl-count-if (lambda (p) (>= (plist-get p :pos) cut))
                                            (niwa-session-artifacts-collect-prompts
                                             (current-buffer) 1))))
              (test-niwa-seal-request--seal cut)
              (should (= 1 (length (niwa-selection-sealed-parts))))
              (test-niwa-seal-request--successor control))))))))

(defun test-niwa-seal-request--same-view (control)
  "Assert the working and original context buffers equal CONTROL.
A frozen edit also verifies against the sealed transcript."
  (let* ((niwa-working-context--eval
          (list :info (list :buffer (current-buffer) :niwa-history-start (point-max-marker))))
         (views (mapcar (lambda (originals)
                          (with-current-buffer (niwa-context-buffer originals)
                            (prog1 (prin1-to-string (buffer-string)) (kill-buffer))))
                        '(nil t))))
    (should (niwa-working-context--verify niwa-working-context--eval (point-max)))
    (when control (should (equal control views)))
    views))

(niwa-deftest niwa-session-seal-request/context-buffer (:quiet t)
  ,test
  (test)
  :doc "every source stays visible and numbered, sealed ones decoded"
  (test-niwa-seal-request--each-cut (lambda () (test-niwa-seal-request--fill t t))
                                    #'test-niwa-seal-request--same-view)
  :doc "the current selection reopens with sealed ids and notes"
  (test-niwa-seal-request--each-cut #'test-niwa-seal-request--selected
                                    #'test-niwa-seal-request--same-view))

(niwa-deftest niwa-session-seal-request/shared-turns (:quiet t)
  ,test
  (test)
  :doc "shared turns split the history: the seed and evidence leave them out as before"
  :doc "a shared first turn right after the summary leaves no range between them"
  (dolist (check (list #'test-niwa-seal-request--same-seed #'test-niwa-seal-request--same-evidence
                       #'test-niwa-seal-request--same-wire))
    (test-niwa-seal-request--each-cut (lambda () (test-niwa-seal-request--fill t nil '(0 3))) check))
  (test-niwa-seal-request--each-cut (lambda () (test-niwa-seal-request--fill t nil t))
                                    #'test-niwa-seal-request--same-seed)
  (test-niwa-seal-request--each-cut (lambda () (test-niwa-seal-request--fill t nil t))
                                    #'test-niwa-seal-request--same-evidence)
  :doc "with a transformed dispatch the projected seed and evidence agree too"
  (test-niwa-seal-request--each-cut (lambda () (test-niwa-seal-request--fill t t t))
                                    #'test-niwa-seal-request--same-seed)
  (test-niwa-seal-request--each-cut (lambda () (test-niwa-seal-request--fill t t t))
                                    #'test-niwa-seal-request--same-evidence)
  :doc "shared turns after a receipt split only what follows its selection"
  (dolist (check (list #'test-niwa-seal-request--same-seed #'test-niwa-seal-request--same-evidence))
    (test-niwa-seal-request--each-cut #'test-niwa-seal-request--selected-shared check))
  :doc "a steady send reads no part"
  (test-niwa-seal-request--each-cut (lambda () (test-niwa-seal-request--fill t nil t))
                                    #'test-niwa-seal-request--same-wire)
  :doc "context editing stays off while a shared turn is sealed, reading no part"
  (dolist (shared '(nil t))
    (test-niwa-seal-request--each-cut
     (lambda () (test-niwa-seal-request--fill nil nil shared))
     (lambda (control)
       (let* ((reads niwa-session-seal-reads)
              (enabled (if (niwa-working-context-enabled-p) 'enabled 'disabled)))
         (should (= reads niwa-session-seal-reads))
         (should (eq enabled (if shared 'disabled 'enabled)))
         (when control (should (eq control enabled)))
         enabled)))))

(provide 'test-niwa-session-seal-request)
;;; test-niwa-session-seal-request.el ends here
