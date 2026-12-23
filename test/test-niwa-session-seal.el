;;; test-niwa-session-seal.el --- Sealed transcript part tests -*- lexical-binding: t -*-

;;; Commentary:

;; Tests for `niwa-session-seal'.

;;; Code:

(require 'niwa-selection)
(require 'niwa-compact-estimation)
(require 'niwa-compact-evidence)
(require 'niwa-session-seal)
(require 'niwa-chat)
(require 'niwa-journal-capture)
(require 'niwa-models)
(require 'niwa-session-artifacts)
(require 'niwa-session-publication)
(require 'niwa-utilities)
(require 'niwa-session-test-support
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-session-test-support"))

(defun test-niwa-session-seal--transcript ()
  "Return a two-turn transcript with multibyte responses and inherited metadata."
  (with-temp-buffer
    (org-mode)
    (insert ":PROPERTIES:\n:NIWA_SEGMENT_NUMBER: 2\n:NIWA_INHERITED: 3 abc\n"
            ":NIWA_SEGMENT_TAIL_PROMPTS: 1\n:END:\n\n")
    (insert "Prompt one ü\n" (propertize "Antwort eins — ä\n" 'gptel 'response))
    (insert "Prompt two 日本\n" (propertize "Answer two 語\n" 'gptel 'response))
    (niwa-session-artifacts-stabilize-gptel-bounds)
    (buffer-string)))

(defun test-niwa-session-seal--restored (text)
  "Return TEXT's body after its drawer, with persisted properties restored."
  (with-temp-buffer
    (insert text)
    (org-mode)
    (niwa-transcript-restore-properties)
    (buffer-substring (niwa-session-artifacts-content-start (current-buffer)) (point-max))))

(defun test-niwa-session-seal--runs (text)
  "Return TEXT's `gptel' property runs."
  (let (runs (at 0))
    (while (< at (length text))
      (let ((next (next-single-property-change at 'gptel text (length text))))
        (push (list at next (get-text-property at 'gptel text)) runs)
        (setq at next)))
    (nreverse runs)))

(niwa-deftest niwa-session-seal--same-text-p ()
  ,test
  (test)
  :doc "tells apart equal characters in different roles, ignoring display and blank edges"
  (let ((answer (propertize "One\n\nTwo" 'gptel 'response)))
    (should (niwa-session-seal--same-text-p nil nil))
    (should (niwa-session-seal--same-text-p answer (propertize answer 'rear-nonsticky t 'fontified nil)))
    (should (niwa-session-seal--same-text-p (concat answer (propertize "\n" 'gptel 'niwa-hook-audit))
                                            (concat answer "\n")))
    (should-not (niwa-session-seal--same-text-p answer nil))
    ;; A live update leaves its hidden block in the tool's role; a restore does not.
    (let* ((block (niwa-tool-render-data-format '(:kind bash) "id"))
           (row (concat (propertize "ok\n" 'gptel '(tool . "id")) block)))
      (cl-flet ((with (role) (let ((copy (copy-sequence row)))
                               (put-text-property 3 (length copy) 'gptel role copy)
                               copy)))
        (should (niwa-session-seal--same-text-p (with '(tool . "id")) (with 'niwa-render-data)))
        (should-not (niwa-session-seal--same-text-p (with 'response) (with 'niwa-render-data)))))
    (dolist (role '(nil ignore (tool . "id")))
      (should-not (niwa-session-seal--same-text-p answer (propertize answer 'gptel role)))
      ;; A gap would split one answer into two messages.
      (let ((split (copy-sequence answer)))
        (put-text-property 3 5 'gptel role split)
        (should-not (niwa-session-seal--same-text-p answer split))))))

(niwa-deftest niwa-session-seal-split ()
  ,test
  (test)
  :doc "tiles the body at a multibyte character cut and keeps response runs"
  (let* ((text (test-niwa-session-seal--transcript))
         (body (test-niwa-session-seal--restored text))
         (cut (string-search "Prompt two" body))
         (split (niwa-session-seal-split text 'utf-8-unix cut 1))
         (part (test-niwa-session-seal--restored (car split)))
         (tail (test-niwa-session-seal--restored (cdr split))))
    (should (equal (substring-no-properties body)
                   (concat (substring-no-properties part) (substring-no-properties tail))))
    (should (equal (test-niwa-session-seal--runs body)
                   (test-niwa-session-seal--runs (concat part tail))))
    (should (string-prefix-p "Prompt two" tail)))
  :doc "moves inherited prefix metadata into the part and numbers it"
  (let* ((split (niwa-session-seal-split (test-niwa-session-seal--transcript)
                                         'utf-8-unix 30 3)))
    (with-temp-buffer
      (insert (car split))
      (org-mode)
      (should (equal "3" (org-entry-get (point-min) "NIWA_SEALED_PART")))
      (should (equal "3 abc" (org-entry-get (point-min) "NIWA_INHERITED"))))
    (with-temp-buffer
      (insert (cdr split))
      (org-mode)
      (should (equal "2" (org-entry-get (point-min) "NIWA_SEGMENT_NUMBER")))
      (dolist (name '("NIWA_INHERITED" "NIWA_SEGMENT_TAIL_PROMPTS" "NIWA_SEALED_PART"))
        (should-not (org-entry-get (point-min) name)))))
  :doc "rejects a cut outside the body"
  (should-error (niwa-session-seal-split (test-niwa-session-seal--transcript)
                                         'utf-8-unix 100000 1)))

(defun test-niwa-session-seal--insert-turns (count)
  "Insert a segment drawer and COUNT settled multibyte turns; return prompt starts."
  (unless niwa--session (setq-local niwa--session (niwa-session--create)))
  (let (prompts)
    (insert ":PROPERTIES:\n:NIWA_SEGMENT_NUMBER: 1\n:END:\n\n")
    (dotimes (i count)
      (push (point) prompts)
      (insert (format "Frage %d — ü日本\n" i)
              (propertize (format "Antwort %d — ä語 %s\n" i (make-string (* 3 i) ?x))
                          'gptel 'response)))
    (nreverse prompts)))

(defun test-niwa-session-seal--install (plan)
  "Replace the current buffer with PLAN's tail and install its frame."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert (plist-get plan :tail))
    (niwa-transcript-restore-properties)
    (setq-local niwa-selection-sealed (plist-get plan :frame))))

(defun test-niwa-session-seal--view (record)
  "Return the projection under RECORD and the current buffer's logical sources."
  (list (niwa-session-seal--projection record)
        (mapcar #'niwa-selection-proof
                (niwa-selection-sources (niwa-selection-resolve (point-min) (point-max) nil nil t)))))

(defun test-niwa-session-seal--same-view (expected actual)
  "Assert that view ACTUAL reproduces EXPECTED."
  (should (niwa-session-seal--same-text-p (car expected) (car actual)))
  (should (equal (cadr expected) (cadr actual))))

(niwa-deftest niwa-session-seal-prepare ()
  ,test
  (test)
  :doc "every prompt cut reproduces the uncut sources and projection"
  (let ((niwa-session-seal--cache nil))
    (with-temp-buffer
      (org-mode)
      (let* ((prompts (test-niwa-session-seal--insert-turns 4))
             (control (test-niwa-session-seal--view nil)))
        (dolist (cut (cdr prompts))
          (let ((copy (buffer-string)))
            (with-temp-buffer
              (org-mode)
              (setq-local niwa--session (niwa-session--create))
              (insert copy)
              (let ((plan (niwa-session-seal-prepare 1 cut nil)))
                (should (consp plan))
                (should (= (niwa-sealed-part-end (plist-get plan :entry))
                           (- cut (niwa-session-artifacts-content-start (current-buffer)))))
                (test-niwa-session-seal--install plan)
                (test-niwa-session-seal--same-view control (test-niwa-session-seal--view nil)))))))))
  :doc "a second seal chains its proofs after the first"
  (let ((niwa-session-seal--cache nil))
    (with-temp-buffer
      (org-mode)
      (let* ((prompts (test-niwa-session-seal--insert-turns 5))
             (control (test-niwa-session-seal--view nil)))
        (test-niwa-session-seal--install (niwa-session-seal-prepare 1 (nth 2 prompts) nil))
        (let* ((cut (save-excursion (goto-char (point-min)) (search-forward "Frage 3") (match-beginning 0)))
               (plan (niwa-session-seal-prepare 1 cut nil)))
          (should (consp plan))
          (should (= 2 (length (niwa-sealed-frame-parts (plist-get plan :frame)))))
          (should (equal "segment-0001.p0002.sealed.org" (niwa-sealed-part-logical (plist-get plan :entry))))
          (test-niwa-session-seal--install plan)
          (test-niwa-session-seal--same-view control (test-niwa-session-seal--view nil))))))
  :doc "an uncut receipt still resolves and projects after sealing; repeated sends read no part"
  (let ((niwa-session-seal--cache nil))
    (with-temp-buffer
      (org-mode)
      (let* ((prompts (test-niwa-session-seal--insert-turns 4))
             (resolved (niwa-selection-resolve (point-min) (point-max) nil nil t))
             (record (plist-get (niwa-selection-edit resolved (list 1 "Kürzer ü" 4 6) (point-max)) :record))
             (control (niwa-session-seal--projection record))
             (plan (niwa-session-seal-prepare 1 (nth 2 prompts) record)))
        (should (consp plan))
        (test-niwa-session-seal--install plan)
        (should (niwa-session-seal--same-text-p control (niwa-session-seal--projection record)))
        (let ((reads niwa-session-seal-reads))
          (dotimes (_ 3) (niwa-session-seal--projection record))
          (should (= reads niwa-session-seal-reads)))
        ;; A new receipt names the sealed proofs compactly.
        (let* ((edit (niwa-selection-edit (niwa-selection-resolve (point-min) (point-max) record nil t)
                                          (list 2 5) (point-max)))
               (fresh (plist-get edit :record)))
          (should (equal (plist-get fresh :sealed) (car (last (niwa-selection--marks)))))
          (should (= (length (plist-get fresh :sources)) (- 8 (niwa-selection--sealed-count))))
          (should (string-search "Antwort 0" (substring-no-properties
                                              (niwa-session-seal--projection fresh))))
          (should-not (string-search "Frage 0" (substring-no-properties
                                                (niwa-session-seal--projection fresh)))))
        ;; The first edit after a seal applies before its receipt is stored.
        (let ((edit (niwa-selection-edit (niwa-selection-resolve (point-min) (point-max) nil nil t)
                                         (list 2 5) (point-max))))
          (should (niwa-session-seal--same-text-p
                   (niwa-session-seal--projection (plist-get edit :record))
                   (substring (niwa-selection-project (point-min) (point-max) edit)
                              (- (niwa-session-artifacts-content-start (current-buffer)) (point-min))))))))))

(niwa-deftest niwa-session-seal--batch-cut ()
  ,test
  (test)
  :doc "the newest batch end that leaves enough live, never past a limit or the last batch"
  (with-temp-buffer
    (insert (make-string 40 ?x))
    (cl-letf (((symbol-function 'niwa-selection-groups)
               (lambda (&rest _) '((a 0 10) (b 10 20) (c 20 30)))))
      (pcase-dolist (`(,live ,limits ,cut)
                     '((12 nil 21) (25 nil 11) (100 nil 21) (12 (15) 11) (12 (11) 11) (12 (5) nil)))
        (let ((niwa-session-seal--live-bytes live))
          (should (equal cut (niwa-session-seal--batch-cut 1 limits))))))))

(defun test-niwa-session-seal--turns (buffer from to)
  "Append multibyte turns FROM below TO to BUFFER."
  (with-current-buffer buffer
    (goto-char (point-max))
    (cl-loop for i from from below to do
             (insert (format "Frage %d ü\n" i)
                     (propertize (format "Antwort %d — 日本\n" i) 'gptel 'response)))))

(defmacro test-niwa-session-seal--with-session (&rest body)
  "Run BODY with `session' and `buf' bound to a saved four-turn session."
  (declare (indent 0))
  `(cl-destructuring-bind (session . tempdir)
       (test-niwa-session-persistence--make-materialized-session)
     (unwind-protect
         (let ((buf (get-buffer "*test-data-buf*")) (niwa-session-seal-threshold 10))
           (with-current-buffer buf
             (setq-local niwa--session session)
             (delete-region (niwa-session-artifacts-content-start buf) (point-max))
             (test-niwa-session-seal--turns buf 0 4)
             (let ((niwa-session-seal-threshold most-positive-fixnum))
               (niwa-session-artifacts-save session buf t))
             ,@body))
       (test-niwa-session-persistence--cleanup tempdir))))

(niwa-deftest niwa-session-seal-turn ()
  ,test
  (test)
  :doc "a settled turn seals the prefix before compaction's preserved turns in one head that a reopened buffer restores"
  (test-niwa-session-seal--with-session
    (let* ((uncut (niwa-session-seal--projection nil))
           (base (- (save-excursion (goto-char (point-min)) (search-forward "Frage 2") (match-beginning 0))
                    (niwa-session-artifacts-content-start buf)))
           (part (niwa-session-seal-turn session buf))
           (artifacts (plist-get (niwa-session-publication session) :artifacts)))
      (should (equal part "segment-0001.p0001.sealed.org"))
      (should (= base (niwa-sealed-frame-base niwa-selection-sealed)))
      (should (string-prefix-p "Frage 2" (buffer-substring (niwa-session-artifacts-content-start buf)
                                                         (point-max))))
      (should-not (buffer-modified-p))
      (should (equal (plist-get (plist-get (cdr (assoc part artifacts)) :range) :end) base))
      (should (equal (plist-get (plist-get (cdr (assoc "segment-0001.chat.org" artifacts)) :range) :begin)
                     base))
      (should (assoc "segment-0001.p0001.index.eld" artifacts))
      :doc "the sealed request equals the uncut one, and a repeated send reads no part"
      (should (niwa-session-seal--same-text-p uncut (niwa-session-seal--projection nil)))
      (let ((reads niwa-session-seal-reads))
        (niwa-session-seal--projection nil)
        (should (= reads niwa-session-seal-reads)))
      :doc "reopening reads the newest index into the same frame"
      (let ((frame niwa-selection-sealed))
        (with-temp-buffer
          (niwa-session-seal-restore session)
          (should (equal (test-niwa-session-seal--persisted niwa-selection-sealed)
                         (test-niwa-session-seal--persisted frame))))))))

(niwa-deftest niwa-session-seal-journal (:quiet t)
  ,test
  (test)
  :doc "the journal captures and seals turns that moved into a sealed part"
  (test-niwa-session-seal--with-session
    (niwa-session-set-root-buffer session buf)
    ;; Only a turn's own save records the fork point that identifies it.
    (cl-loop for turn from 5 to 8 do
             (setf (niwa-session-turn-count session) turn)
             (test-niwa-session-seal--settle session buf (1- turn) turn))
    (should (niwa-session-seal-turn session buf))
    (let* ((niwa-journal-enabled t)
           (workspace (niwa-session-workspace session))
           (capture (niwa-journal-capture-checkpoint session buf))
           (id (plist-get capture :id)))
      (should (member "segment-0001.p0001.sealed.org"
                      (mapcar (lambda (source) (plist-get source :logical))
                              (plist-get capture :sources))))
      (should (niwa-journal-capture-marked-p workspace id "ready"))
      (should (equal (list id) (mapcar (lambda (ready) (plist-get ready :id))
                                       (niwa-journal-capture-list workspace))))
      (let ((evidence (niwa-journal-capture-evidence workspace capture)))
        (should (string-search "Antwort 4" evidence))
        (should (string-search "Antwort 7" evidence)))
      (niwa-journal-capture-seal session buf 'session-end)
      (should (niwa-journal-capture-trigger workspace capture)))))

(niwa-deftest niwa-session-seal-skip ()
  ,test
  (test)
  :doc "a skipped seal is reported once and a later settled turn still seals"
  (test-niwa-session-seal--with-session
    (let ((prepares 0) messages)
      (cl-letf (((symbol-function 'niwa-session-seal-prepare)
                 (lambda (&rest _) (cl-incf prepares) "forced mismatch"))
                ((symbol-function 'niwa-diagnostic-message)
                 (lambda (_scope format &rest args) (push (apply #'format format args) messages))))
        (should-not (niwa-session-seal-turn session buf))
        (should-not (niwa-session-seal-turn session buf)))
      (should (equal (car niwa-session-seal--skipped) 2))
      :doc "a refused cut is not projected again until a settled turn moves it"
      (should (= 1 prepares))
      (should (= 1 (length messages)))
      (should (string-search "forced mismatch" (car messages)))
      (should-not niwa-selection-sealed)
      (test-niwa-session-seal--turns buf 4 5)
      (niwa-session-artifacts-save session buf t)
      (should (niwa-session-seal-settled session buf))
      (should niwa-selection-sealed)
      (should-not niwa-session-seal--skipped))))

(niwa-deftest niwa-session-seal-stale-prefix ()
  ,test
  (test)
  :doc "an edit before the cut while authority is awaited aborts the seal"
  (dolist (edit (list (lambda (at) (put-text-property at (1+ at) 'gptel 'response))
                      (lambda (at) (goto-char at) (insert "x"))))
    (test-niwa-session-seal--with-session
      (let ((assert (symbol-function 'niwa-session-artifacts-assert-mutation-authority))
            (at (1+ (niwa-session-artifacts-content-start buf))))
        (cl-letf (((symbol-function 'niwa-session-artifacts-assert-mutation-authority)
                   (lambda (&rest args)
                     (with-current-buffer buf (save-excursion (funcall edit at)))
                     (apply assert args))))
          (should-error (niwa-session-seal-turn session buf)))
        (should-not niwa-selection-sealed)
        (should (string-search "rage 0 ü" (buffer-string)))
        (should-not (cl-find-if (lambda (name) (niwa-session-artifacts-part-number name))
                                (mapcar #'car (plist-get (niwa-session-publication session)
                                                         :artifacts))))))))

(niwa-deftest niwa-session-seal-save ()
  ,test
  (test)
  :doc "a save alone never seals an oversized tail"
  (test-niwa-session-seal--with-session
    (test-niwa-session-seal--turns buf 4 5)
    (niwa-session-artifacts-save session buf t)
    (should-not niwa-selection-sealed)
    (niwa-session-seal-settled session buf)
    (should (equal "segment-0001.p0001.sealed.org"
                   (niwa-sealed-part-logical (car (niwa-selection-sealed-parts))))))
  :doc "a chat too short to seal is reported only when that repeats"
  (test-niwa-session-seal--with-session
    (let (messages)
      (cl-letf (((symbol-function 'niwa-diagnostic-message)
                 (lambda (_scope format &rest args) (push (apply #'format format args) messages))))
        (niwa-session-seal--skip session niwa-session-seal--no-turn)
        (should-not messages)
        (dotimes (_ 2) (niwa-session-seal--skip session niwa-session-seal--no-turn))
        (should (= 1 (length messages))))))
  :doc "a sealing error is recorded without reaching the turn"
  (test-niwa-session-seal--with-session
    (test-niwa-session-seal--turns buf 4 5)
    (cl-letf (((symbol-function 'niwa-session-seal-prepare) (lambda (&rest _) (error "Seal broke")))
              ((symbol-function 'niwa-diagnostic-message) #'ignore))
      (niwa-session-artifacts-save session buf t)
      (should-not (niwa-session-seal-settled session buf)))
    (should-not niwa-selection-sealed)
    (should (equal 1 (car niwa-session-seal--skipped)))
    (should-not (buffer-modified-p))))

(defun test-niwa-session-seal--settle (session buf from to)
  "Append turns FROM below TO to BUF and save SESSION settled, unsealed.
Return the prompt index of the uncut transcript."
  (test-niwa-session-seal--turns buf from to)
  (let ((niwa-session-seal-threshold most-positive-fixnum))
    (niwa-session-artifacts-save session buf t))
  (copy-tree (niwa-session-prompt-index session)))

(defun test-niwa-session-seal--without-positions (index)
  "Return prompt INDEX without the positions that sealing rebases."
  (mapcar (lambda (cell)
            (cons (car cell)
                  (mapcar (lambda (prompt)
                            (cl-loop for (key value) on prompt by #'cddr
                                     unless (memq key '(:pos :transcript-cutoff :part))
                                     append (list key value)))
                          (cdr cell))))
          index))

(defun test-niwa-session-seal--check-positions (session)
  "Assert that SESSION's indexed prompts and fork points lie where they say."
  (dolist (prompt (cdr (assoc 1 (niwa-session-prompt-index session))))
    (let* ((name (plist-get prompt :part))
           (text (if name
                     (niwa-session-seal-part-text
                      session (cl-find name (niwa-selection-sealed-parts)
                               :key #'niwa-sealed-part-logical :test #'equal))
                   (buffer-string)))
           (points (with-temp-buffer
                     (insert text)
                     (org-mode)
                     (niwa-session-artifacts-fork-point-spans (current-buffer)))))
      (should (string-prefix-p (format "Frage %d" (1- (plist-get prompt :turn)))
                               (substring-no-properties text (1- (plist-get prompt :pos)))))
      (when-let* ((cutoff (plist-get prompt :transcript-cutoff)))
        (should (cl-find cutoff points :key (lambda (point) (plist-get point :transcript-cutoff))))))))

(niwa-deftest niwa-session-seal-prompt-index ()
  ,test
  (test)
  :doc "each seal keeps the sealed prompts in their parts and numbers the tail after them"
  (test-niwa-session-seal--with-session
    (dolist (turns '((4 . 6) (6 . 9) (9 . 10)))
      (let ((uncut (test-niwa-session-seal--settle session buf (car turns) (cdr turns))))
        (should (niwa-session-seal-turn session buf))
        (should (equal (test-niwa-session-seal--without-positions uncut)
                       (test-niwa-session-seal--without-positions (niwa-session-prompt-index session))))
        (should (= (- (cdr turns) niwa-compact-evidence-tail-turns)
                   (cl-count-if (lambda (prompt) (plist-get prompt :part))
                                (cdr (assoc 1 (niwa-session-prompt-index session))))))
        (test-niwa-session-seal--check-positions session)))
    :doc "a later settled save numbers new prompts after the sealed ones without reading a part"
    (let* ((reads niwa-session-seal-reads)
           (uncut (test-niwa-session-seal--settle session buf 10 11)))
      (should (= reads niwa-session-seal-reads))
      (should (equal '(11 11 11) (cl-loop with last = (car (last (cdr (assoc 1 uncut))))
                                          for key in '(:turn :file-turn :cum-turn)
                                          collect (plist-get last key))))
      (test-niwa-session-seal--check-positions session))))

;; Queued input holds text, not transcript positions, so a seal needs no
;; pending-input condition.
(niwa-deftest niwa-session-seal-queued-input ()
  ,test
  (test)
  :doc "a seal leaves queued follow-ups and steering as they are"
  (test-niwa-session-seal--with-session
    (dolist (category '(follow-up steering))
      (niwa-session-enqueue-pending-input session category (list :input (format "Später %s — ü" category))))
    (let ((queued (copy-tree (list (niwa-session-pending-inputs session 'follow-up)
                                   (niwa-session-pending-inputs session 'steering)))))
      (should (car queued))
      (should (niwa-session-seal-turn session buf))
      (should (equal queued (list (niwa-session-pending-inputs session 'follow-up)
                                  (niwa-session-pending-inputs session 'steering)))))))

(niwa-deftest niwa-session-seal-guest-cut ()
  ,test
  (test)
  :doc "a tail may start at an attributed prompt that follows a fork point"
  (test-niwa-session-seal--with-session
    (delete-region (niwa-session-artifacts-content-start buf) (point-max))
    (dotimes (i 4)
      (goto-char (point-max))
      (niwa--insert-user-turn (format "Frage %d — ü" i))
      (goto-char (point-max))
      (insert (niwa--format-hook-audit-record (list :type 'guest-prompt :name "Gast"))
              (propertize (format "Antwort %d — 日本\n" i) 'gptel 'response)
              (niwa--format-hook-audit-record (list :type 'fork-point :fork-point-id (format "f%d" i)))))
    (let ((niwa-session-seal-threshold most-positive-fixnum))
      (niwa-session-artifacts-save session buf t))
    (let ((uncut (niwa-session-seal--projection nil)))
      (should (niwa-session-seal-turn session buf))
      (should (niwa-session-seal--same-text-p uncut (niwa-session-seal--projection nil))))))

(niwa-deftest niwa-session-seal-text ()
  ,test
  (test)
  :doc "logical text of a part that is no longer decoded is read through the session"
  (test-niwa-session-seal--with-session
    (let ((uncut (buffer-substring-no-properties (niwa-session-artifacts-content-start buf) (point-max))))
      (should (niwa-session-seal-turn session buf))
      (setq niwa-session-seal--cache nil)
      (should (equal (substring uncut 2 (- (length uncut) 2))
                     (substring-no-properties (niwa-session-seal-text 2 (- (length uncut) 2))))))))

;; The seal's own check must not grow with the segment's history.
(niwa-deftest niwa-session-seal-check-cost ()
  ,test
  (test)
  :doc "each seal checks only the text it moves, however many parts exist"
  (test-niwa-session-seal--with-session
    (let ((prepare (symbol-function 'niwa-session-seal-prepare)) reads)
      (cl-letf (((symbol-function 'niwa-session-seal-prepare)
                 (lambda (&rest args)
                   (let ((before niwa-session-seal-reads))
                     (prog1 (apply prepare args)
                       (push (- niwa-session-seal-reads before) reads))))))
        (should (niwa-session-seal-turn session buf))
        (dolist (turns '((4 . 6) (6 . 8) (8 . 10)))
          (test-niwa-session-seal--settle session buf (car turns) (cdr turns))
          (should (niwa-session-seal-turn session buf))))
      (should (= 4 (length (niwa-selection-sealed-parts))))
      (should (equal '(1 1 1 1) reads)))))

(require 'niwa-session-control-transfer)

(niwa-deftest niwa-session-seal-part-text ()
  ,test
  (test)
  :doc "an oversized part is readable without being retained"
  (test-niwa-session-seal--with-session
    (should (niwa-session-seal-turn session buf))
    (let ((niwa-session-seal--cache nil)
          (niwa-session-seal--cache-bytes 1))
      (should (string-search "Frage 0" (niwa-session-seal-part-text
                                        session (car (niwa-selection-sealed-parts)))))
      (should (zerop (niwa-session-seal-cache-bytes))))))

(niwa-deftest niwa-session-seal-follow ()
  ,test
  (test)
  :doc "following a sealed publication installs the frame with the new tail"
  (test-niwa-session-seal--with-session
    (let ((reader (copy-niwa-session session))
          (uncut (niwa-session-seal--projection nil)))
      (should (niwa-session-seal-turn session buf))
      (let ((base (niwa-selection-base)))
        (with-temp-buffer
          (niwa--transcript-org-mode)
          (setq-local niwa--session reader buffer-read-only t)
          (should (niwa-session-control-transfer--follow-published reader (current-buffer) t))
          (should (= base (niwa-selection-base)))
          (should (string-search "Frage 0" (niwa-session-seal--projection nil)))
          (should (equal uncut (niwa-session-seal--projection nil))))))))

(niwa-deftest niwa-session-seal-reopen ()
  ,test
  (test)
  :doc "a cold reopen restores the frame, request and prompt index of the sealed session"
  (test-niwa-session-seal--with-session
    (test-niwa-session-seal--settle session buf 4 6)
    (should (niwa-session-seal-turn session buf))
    (test-niwa-session-seal--settle session buf 6 8)
    (should (niwa-session-seal-turn session buf))
    (let ((frame niwa-selection-sealed) (projection (niwa-session-seal--projection nil))
          (index (copy-tree (niwa-session-prompt-index session)))
          (directory (niwa-session-save-path session)) restored)
      (test-niwa-session-persistence--release-and-kill buf session)
      (unwind-protect
          (progn
            (setq restored (niwa-session-persistence-restore
                            directory nil nil (niwa-session-workspace session)))
            (with-current-buffer restored
              (should (equal (test-niwa-session-seal--persisted niwa-selection-sealed)
                             (test-niwa-session-seal--persisted frame)))
              (should (niwa-session-seal--same-text-p projection (niwa-session-seal--projection nil)))
              (should (equal index (niwa-session-prompt-index niwa--session)))))
        (test-niwa-session-persistence--release-and-kill
         restored (and (buffer-live-p restored) (buffer-local-value 'niwa--session restored)))))))

(require 'niwa-history-search)

(defun test-niwa-session-seal--body ()
  "Return the current buffer's body with its live properties."
  (buffer-substring (niwa-session-artifacts-content-start (current-buffer)) (point-max)))

(niwa-deftest niwa-session-seal-transcript-text ()
  ,test
  (test)
  :doc "the full transcript joins the parts and the tail at their logical addresses"
  (test-niwa-session-seal--with-session
    (test-niwa-session-seal--settle session buf 4 6)
    (let ((uncut (test-niwa-session-seal--body)))
      (should (niwa-session-seal-turn session buf))
      (test-niwa-session-seal--settle session buf 6 8)
      (setq uncut (concat (substring uncut 0 (niwa-selection-base)) (test-niwa-session-seal--body)))
      (should (niwa-session-seal-turn session buf))
      (let ((full (test-niwa-session-seal--restored (niwa-session-seal-transcript-text session))))
        (should (equal (substring-no-properties uncut) (substring-no-properties full)))
        (should (equal (test-niwa-session-seal--runs uncut) (test-niwa-session-seal--runs full)))
        (should (equal (substring-no-properties full (niwa-selection-base))
                       (buffer-substring-no-properties
                        (niwa-session-artifacts-content-start buf) (point-max)))))
      :doc "history search restores the same uncut segment from the publication"
      (with-temp-buffer
        (niwa-history-search-restore-artifact (niwa-session-publication session) "segment-0001.chat.org")
        (let ((full (buffer-substring (niwa-session-artifacts-content-start (current-buffer)) (point-max))))
          (should (equal (substring-no-properties uncut) (substring-no-properties full)))
          (should (equal (test-niwa-session-seal--runs uncut) (test-niwa-session-seal--runs full)))))
      :doc "searching the live root projects it uncut"
      (should (equal (substring-no-properties uncut)
                     (niwa-history-search--call-live
                      buf session (lambda () (substring-no-properties (test-niwa-session-seal--body)))))))))

;; `niwa-journal-capture'
(require 'niwa-journal-capture)
(require 'niwa-prompt-index)
(require 'niwa-journal-evidence)
(require 'niwa-shared-conversation)
(require 'niwa-collaboration-discussions)

(niwa-deftest niwa-session-seal-rotation ()
  ,test
  (test)
  :doc "rotating a sealed segment keeps its parts, starts unsealed and rolls back the frame"
  (test-niwa-session-seal--with-session
    (test-niwa-session-seal--settle session buf 4 6)
    (should (niwa-session-seal-turn session buf))
    (let ((frame niwa-selection-sealed) (text (buffer-string)) (base (niwa-selection-base)))
      (should (> base 0))
      (cl-letf (((symbol-function 'niwa-session-publication-publish)
                 (lambda (&rest _) (error "Publication unavailable"))))
        (should-error (niwa-session-artifacts-rotate-segment session buf "Summary.")))
      (should (equal frame niwa-selection-sealed))
      (should (equal text (buffer-string)))
      (should (= 1 (niwa-session-current-segment session)))
      (should (niwa-session-artifacts-rotate-segment session buf "Summary."))
      (should-not niwa-selection-sealed)
      (should (= 0 (niwa-selection-base)))
      (let ((artifacts (plist-get (niwa-session-publication session) :artifacts)))
        (should (= base (plist-get (plist-get (cdr (assoc "segment-0001.chat.org" artifacts)) :range)
                                   :begin)))
        (should (assoc (niwa-session-artifacts-part-name 1 1) artifacts))
        (should (assoc (niwa-session-artifacts-part-name 1 1 t) artifacts))))))

(defun test-niwa-session-seal--tails (seal &optional silent)
  "Return where compaction's tail starts for several limits, as (ADDRESS . READS).
The segment holds ten short turns, the seventh one shared.  SEAL puts all but
the last into a part of its own each.  SILENT hides the answers in them."
  (test-niwa-session-seal--with-session
    (dotimes (n 4)
      (when (= n 1)
        (goto-char (point-max))
        ;; Right after an answer, the range begins before the prompt.
        (test-niwa-session-seal--turns buf 90 91)
        (insert "\n\n")
        (niwa--insert-user-turn "Geteilt ü")
        (insert (niwa--format-hook-audit-record
                 (list :type 'guest-prompt :name "Guest"
                       :shared (list :itemId "doc" :questionId "q" :title "doc")))
                (propertize "Antwort — 日本\n" 'gptel 'response)))
      (test-niwa-session-seal--settle session buf (+ 4 n) (+ 5 n))
      (when seal (should (niwa-session-seal-turn session buf))))
    (when seal (should (= 4 (length (niwa-selection-sealed-parts)))))
    (cl-letf* (((symbol-function 'niwa-compact-estimation-usable-tokens) (lambda () 10000))
               (part-text (symbol-function 'niwa-session-seal-part-text))
               ((symbol-function 'niwa-session-seal-part-text)
                (lambda (&rest args)
                  (let ((text (copy-sequence (apply part-text args))))
                    (when silent (remove-text-properties 0 (length text) '(gptel nil) text))
                    text))))
      (cl-loop
       for (turns chars) in '((9 40) (1 300) (9 600) (4 1200) (20 4000))
       collect
       (let ((niwa-compact-evidence-tail-turns turns)
             (niwa-compact-evidence-tail-budget (/ chars 40000.0))
             (reads niwa-session-seal-reads))
         (test-niwa-session-seal--forget)
         (cons (- (niwa-compact-evidence-tail-start (point-max) nil) (niwa-compact-evidence-shift))
               (- niwa-session-seal-reads reads)))))))

(niwa-deftest niwa-compact-evidence-tail-start/sealed ()
  ,test
  (test)
  :doc "the tail starts where the uncut one does, reading no part before its budget"
  (let* ((niwa-compact-evidence-tail-turns 1)
         (control (test-niwa-session-seal--tails nil)) (sealed (test-niwa-session-seal--tails t)))
    (should (equal (mapcar #'car control) (mapcar #'car sealed)))
    (should (= 5 (length (delete-dups (mapcar #'car control)))))
    (should (equal '(0 1 2 3 4) (mapcar #'cdr sealed)))
    :doc "looking for an earlier answer reads each part once"
    (should (equal '(0 4 4 4 4) (mapcar #'cdr (test-niwa-session-seal--tails t t))))))

(defun test-niwa-session-seal--rotated-shared (seal)
  "Rotate a segment holding two same-item turns, sealed when SEAL; return its readings."
  (test-niwa-session-seal--with-session
    (dolist (question '("q1" "q2"))
      (goto-char (point-max))
      (niwa--insert-user-turn (format "Frage %s ü" question))
      (insert (niwa--format-hook-audit-record
               (list :type 'guest-prompt :name "Guest"
                     :shared (list :itemId "doc" :questionId question :title "doc")))
              (propertize (format "Antwort %s 日本\n" question) 'gptel 'response)))
    (test-niwa-session-seal--turns buf 4 6)
    (let ((niwa-session-seal-threshold most-positive-fixnum))
      (niwa-session-artifacts-save session buf t))
    (when seal
      (should (niwa-session-seal-turn session buf))
      (should (> (niwa-selection-base) 0)))
    (should (niwa-session-artifacts-rotate-segment session buf "Summary."))
    (setf (niwa-session-root-buffer session) buf)
    (list (mapcar (lambda (turn) (substring-no-properties (plist-get turn :text)))
                  (plist-get (niwa-shared-conversation-history session "doc" :live-buffer buf)
                             :turns))
          (niwa-shared-conversation-archived-question-p session "doc" "q1")
          (niwa-collaboration-discussions--question-known-p
           buf "doc" "q1"))))

(niwa-deftest niwa-session-seal-rotated-shared ()
  ,test
  (test)
  :doc "a rotated sealed segment keeps its same-item turns and delivered questions"
  (let ((control (test-niwa-session-seal--rotated-shared nil)))
    (should (= 2 (length (car control))))
    (should (nth 1 control))
    (should (equal control (test-niwa-session-seal--rotated-shared t)))))

(defun test-niwa-session-seal--evidence (session)
  "Return SESSION's journal evidence text without its source names."
  (replace-regexp-in-string
   "source: [^;\n]+" "source: X"
   (plist-get (niwa-journal-evidence-turns session (niwa-journal-capture--turns session)) :text)))

(niwa-deftest niwa-session-seal-journal-evidence ()
  ,test
  (test)
  :doc "journal evidence reads sealed turns from their parts like the uncut segment"
  (test-niwa-session-seal--with-session
    (test-niwa-session-seal--settle session buf 4 6)
    (setf (niwa-session-turn-count session) 6)
    ;; gptel's save hook writes the bounds the committed control is read with.
    (niwa-session-artifacts-stabilize-gptel-bounds)
    (let ((niwa-session-seal-threshold most-positive-fixnum))
      (niwa-session-artifacts-save session buf t))
    (let ((uncut (test-niwa-session-seal--evidence session)))
      (should (niwa-session-seal-turn session buf))
      (should (cl-some (lambda (turn) (plist-get turn :part)) (niwa-journal-capture--turns session)))
      (should (equal uncut (test-niwa-session-seal--evidence session))))))

(require 'niwa-session-rewind)
(require 'niwa-session-fork)
(require 'niwa-session-save-as)

(require 'niwa-session-seal-test-support
         (file-name-concat (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
                           "niwa-session-seal-test-support"))

(defvar test-niwa-session-seal--receipt nil
  "When non-nil, (TURN . PLACEMENT) of the receipt `forked-turns' writes.
PLACEMENT is `prompt' for directly before TURN's prompt, or `audits' for
after TURN's response and before its audits.")

(defun test-niwa-session-seal--forked-turns (buffer from to)
  "Append turns FROM below TO to BUFFER, each settled with mail and a fork point."
  (cl-flet ((receipt (turn placement)
              (when (equal test-niwa-session-seal--receipt (cons turn placement))
                (with-current-buffer buffer
                  (test-niwa-seal-request--select (list 1 "Notiz — ü語" 3))))))
    (cl-loop for i from from below to do
             (receipt i 'prompt)
             (test-niwa-session-seal--turns buffer i (1+ i))
             (receipt i 'audits)
             (with-current-buffer buffer
               (insert (niwa--format-hook-audit-record
                        (list :type 'mailbox-receipt :id (format "request:r%d" i)))
                       (niwa--format-hook-audit-record
                        (list :type 'fork-point :fork-point-id (format "fork-%d" i) :cum-turn (1+ i))))))))

(defun test-niwa-session-seal--operate (cuts operation)
  "Return OPERATION's result for a session of ten settled turns.
The session seals after each turn count in CUTS.  OPERATION receives the
session and its root buffer, with no decoded parts, as after a reopen."
  (test-niwa-session-seal--with-session
    (delete-region (niwa-session-artifacts-content-start buf) (point-max))
    (let ((from 0))
      (dolist (to (append cuts '(10)))
        (test-niwa-session-seal--forked-turns buf from to)
        (setf (niwa-session-turn-count session) to)
        ;; gptel's save hook writes the bounds a reload restores records from.
        (niwa-session-artifacts-stabilize-gptel-bounds)
        (let ((niwa-session-seal-threshold most-positive-fixnum))
          (niwa-session-artifacts-save session buf t))
        (when (< to 10) (should (niwa-session-seal-turn session buf)))
        (setq from to)))
    (should (= (length cuts) (length (niwa-selection-sealed-parts))))
    (test-niwa-session-seal--forget)
    (funcall operation session buf)))

(defun test-niwa-session-seal--state (session buffer)
  "Return SESSION's request, prompts and receipts in its root BUFFER."
  (with-current-buffer buffer
    (test-niwa-session-seal--check-positions session)
    (list (niwa-session-seal--projection nil)
          (test-niwa-session-seal--without-positions (niwa-session-prompt-index session))
          (niwa-session-turn-count session)
          (let ((sidecar (niwa-session-codec-read
                          (plist-get (niwa-session-publication-read (niwa-session-save-path session)) :sidecar))))
            (list (plist-get sidecar :first-user-message) (plist-get sidecar :coordination-receipts)))
          (niwa-working-context-record))))

(defun test-niwa-session-seal--same-state (expected actual)
  "Assert that state ACTUAL equals EXPECTED."
  (should (niwa-session-seal--same-text-p (car expected) (car actual)))
  (should (equal (cdr expected) (cdr actual))))

(defun test-niwa-session-seal--rewind (session buffer id boundary)
  "Rewind SESSION's BUFFER to fork point ID on BOUNDARY's side."
  (niwa-session-rewind--commit-rewind
   session buffer (niwa-session-rewind-resolve-fork-target session (list :fork-point-id id))
   boundary nil))

(niwa-deftest niwa-session-seal-rewind ()
  ,test
  (test)
  :doc "Rewind into a part, at a part's start or into the tail matches the uncut control"
  ;; Cuts after four and seven turns seal turns 1-3 and 4-6; the tail holds 7-10.
  (pcase-dolist (`(,id ,boundary ,parts) '(("fork-0" nil 0) ("fork-1" after 0) ("fork-3" nil 1)
                                           ("fork-4" nil 1) ("fork-8" nil 2) ("fork-8" after 2)))
    (ert-info ((format "%s %s" id boundary))
      (cl-flet ((rewind (session buffer)
                  (test-niwa-session-seal--rewind session buffer id boundary)
                  (test-niwa-session-seal--state session buffer)))
        (test-niwa-session-seal--same-state
         (test-niwa-session-seal--operate nil #'rewind)
         (test-niwa-session-seal--operate
          '(4 7)
          (lambda (session buffer)
            (let ((reads niwa-session-seal-reads))
              (test-niwa-session-seal--rewind session buffer id boundary)
              ;; A Rewind inside the tail reads no part.
              (when (= parts 2) (should (= reads niwa-session-seal-reads))))
            (with-current-buffer buffer
              (should (= parts (length (niwa-selection-sealed-parts)))))
            (test-niwa-session-seal--state session buffer)))))))
  :doc "Rewind brings a turn continued into the unsealed part back into the tail"
  (test-niwa-session-seal--with-session
    (cl-flet ((save () (niwa-session-artifacts-stabilize-gptel-bounds)
                (let ((niwa-session-seal-threshold most-positive-fixnum))
                  (niwa-session-artifacts-save session buf t))))
      (delete-region (niwa-session-artifacts-content-start buf) (point-max))
      (test-niwa-session-seal--forked-turns buf 0 1)
      (insert "Frage 1 ü\n" (propertize "Teil 1 — 日本\n" 'gptel 'response))
      (setf (niwa-session-turn-count session) 2)
      (niwa-session-artifacts-save session buf)
      (should (niwa-session-artifacts-rotate-segment session buf "Summary."))
      (goto-char (point-max))
      (insert (propertize "Fortsetzung — 日本\n" 'gptel 'response)
              (niwa--format-hook-audit-record
               (list :type 'fork-point :fork-point-id "fork-1" :segment 2 :cum-turn 2)))
      (save)
      (test-niwa-session-seal--forked-turns buf 2 8)
      (setf (niwa-session-turn-count session) 8)
      (save)
      (cl-flet ((continued ()
                  (plist-get (cl-find 2 (cdr (assoc 1 (niwa-session-prompt-index session)))
                                      :key (lambda (prompt) (plist-get prompt :cum-turn)))
                             :continuation))
                (evidence ()
                  (plist-get (niwa-journal-evidence-turns
                              session (cl-remove 2 (niwa-journal-capture--turns session)
                                                 :key (lambda (turn) (plist-get turn :number)) :test-not #'eql))
                             :text)))
        (let ((uncut (evidence)))
          (should (string-search "Fortsetzung" uncut))
          (should (niwa-session-seal-turn session buf))
          (should (plist-get (continued) :part))
          (test-niwa-session-seal--rewind session buf "fork-3" nil)
          (should-not niwa-selection-sealed)
          (should-not (plist-get (continued) :part))
          (should (equal uncut (evidence)))
          (should (= (plist-get (continued) :start) (niwa-session-artifacts--continuation-start buf)))
          ;; A later save does not look for an unmoved continuation again.
          (let ((before (copy-tree (continued))))
            (cl-letf (((symbol-function 'niwa-session-artifacts--continuation-start)
                       (lambda (&rest _) (error "Searched for the continuation again"))))
              (niwa-session-artifacts-update-prompt-index session buf))
            (should (equal before (continued))))
          (should (cl-find (plist-get (continued) :transcript-cutoff)
                           (niwa-session-artifacts-fork-point-spans buf)
                           :key (lambda (point) (plist-get point :transcript-cutoff))))))))
  :doc "Redo restores the sealed head the Rewind replaced"
  (test-niwa-session-seal--operate
   '(4 7)
   (lambda (session buffer)
     (let ((head (plist-get (niwa-session-publication session) :head))
           (before (test-niwa-session-seal--state session buffer)))
       (test-niwa-session-seal--rewind session buffer "fork-1" nil)
       (should (niwa-session-rewind-restore-head session buffer head))
       (test-niwa-session-seal--same-state before (test-niwa-session-seal--state session buffer))
       (with-current-buffer buffer
         (should (= 2 (length (niwa-selection-sealed-parts)))))))))

(defun test-niwa-session-seal--fork (session buffer id observe)
  "Fork SESSION's BUFFER at fork point ID; return OBSERVE's result for the child."
  (let ((child (cl-letf (((symbol-function 'niwa--run-session-start-hooks) #'ignore)
                         ((symbol-function 'niwa-model-apply-session-policy) #'ignore))
                 (niwa-session-fork-create
                  buffer (niwa-session-rewind-resolve-fork-target session (list :fork-point-id id))
                  'conversation))))
    (unwind-protect
        (funcall observe (buffer-local-value 'niwa--session child) child)
      (test-niwa-session-persistence--release-and-kill
       child (buffer-local-value 'niwa--session child)))))

(niwa-deftest niwa-session-seal-fork ()
  ,test
  (test)
  :doc "a Fork of a sealed session carries the full logical prefix to its cutoff"
  (dolist (id '("fork-1" "fork-4" "fork-8"))
    (ert-info (id)
      (cl-flet ((fork (session buffer)
                  (test-niwa-session-seal--fork session buffer id #'test-niwa-session-seal--state)))
        (test-niwa-session-seal--same-state
         (test-niwa-session-seal--operate nil #'fork)
         (test-niwa-session-seal--operate '(4 7) #'fork))))))

(defun test-niwa-session-seal--receipt-state (_session buffer)
  "Return the resolved working-context receipt and request bytes of BUFFER."
  (with-current-buffer buffer
    (let ((resolved (niwa-working-context-resolve)))
      ;; :sealed marks the frame's own sources, so only its presence is comparable.
      (should (eq (and (niwa-selection-sealed-parts) t)
                  (and (plist-get resolved :sealed) t)))
      ;; A receipt written after a seal records a compact mark and fewer source
      ;; proofs, so compare what it selects: frontier, selection, and each source's
      ;; role and text, sealed or not.
      (let ((record (plist-get resolved :record)))
        (list (plist-get record :frontier) (plist-get record :selection)
              (cl-loop for part across (and record (niwa-selection-sources resolved))
                       collect (list (plist-get part :role) (plist-get part :text)))
              (test-niwa-seal-request--wire))))))

;; `niwa-selection'
(niwa-deftest niwa-selection-project/sealed-lookup (:quiet t)
  ,test
  (test)
  :doc "looks the sealed sources up once, however many the receipt retains"
  (test-niwa-session-seal--with-session
    (test-niwa-session-seal--turns buf 4 12)
    (test-niwa-seal-request--select (number-sequence 1 16))
    (test-niwa-session-seal--turns buf 12 16)
    (let ((niwa-session-seal-threshold most-positive-fixnum))
      (niwa-session-artifacts-save session buf t))
    (let ((uncut (niwa-selection-project (niwa-session-artifacts-content-start buf) (point-max))))
      (should (niwa-session-seal-turn session buf))
      (should (>= (niwa-sealed-frame-count niwa-selection-sealed) 16))
      (let ((resolved (niwa-working-context-resolve)) (digest (symbol-function 'niwa-selection-digest)) (calls 0))
        (cl-letf (((symbol-function 'niwa-selection-digest)
                   (lambda (&rest args) (cl-incf calls) (apply digest args))))
          (should (equal (substring-no-properties uncut)
                         (substring-no-properties
                          (niwa-selection-project (niwa-session-artifacts-content-start buf) (point-max) resolved)))))
        (should (= calls 1))))))

(niwa-deftest niwa-session-seal-receipt ()
  ,test
  (test)
  :doc "Rewind, Redo and Fork across a receipt keep its resolution and the request bytes"
  (dolist (placement '(prompt audits))
    (dolist (turn '(2 5))
      (ert-info ((format "%s %d" placement turn))
        (let ((test-niwa-session-seal--receipt (cons turn placement)))
          (dolist (cut '(("fork-3" nil) ("fork-4" nil) ("fork-8" nil) ("fork-8" after)))
            (pcase-let ((`(,id ,boundary) cut))
              (ert-info ((format "%s %s" id boundary))
                (let ((observe #'test-niwa-session-seal--receipt-state))
                  (cl-flet ((rewind (session buffer)
                              (test-niwa-session-seal--rewind session buffer id boundary)
                              (funcall observe session buffer))
                            (fork (session buffer)
                              (test-niwa-session-seal--fork session buffer id observe)))
                    (should (equal (test-niwa-session-seal--operate nil #'rewind)
                                   (test-niwa-session-seal--operate '(4 7) #'rewind)))
                    (should (equal (test-niwa-session-seal--operate nil #'fork)
                                   (test-niwa-session-seal--operate '(4 7) #'fork))))))))
          (should (cadr (test-niwa-session-seal--operate
                         nil #'test-niwa-session-seal--receipt-state)))
          (should (equal (test-niwa-session-seal--operate nil #'test-niwa-session-seal--receipt-state)
                         (test-niwa-session-seal--operate
                          '(4 7)
                          (lambda (session buffer)
                            (let ((head (plist-get (niwa-session-publication session) :head)))
                              (test-niwa-session-seal--rewind session buffer "fork-1" nil)
                              (should (niwa-session-rewind-restore-head session buffer head))
                              (test-niwa-session-seal--receipt-state session buffer)))))))))))

(niwa-deftest niwa-session-seal-fork-digest ()
  ,test
  (test)
  :doc "the copy-boundary digest of a Fork from the tail equals the uncut control's"
  (cl-flet ((digest (session buffer)
              (test-niwa-session-seal--fork
               session buffer "fork-8"
               (lambda (child _buffer)
                 ;; The first element is the child's own id.
                 (cdr (niwa-session-history-copy-boundary child))))))
    (let ((expected (test-niwa-session-seal--operate nil #'digest)))
      (should (cdr expected))
      (should (equal expected (test-niwa-session-seal--operate '(4 7) #'digest))))))

(defun test-niwa-session-seal--worktree-state (session buffer id)
  "Return request bytes and prompt index of a Worktree Fork of SESSION at ID.
BUFFER is SESSION's data buffer."
  (let ((root (file-name-as-directory (niwa-session-working-directory session))))
    (dolist (args '(("init") ("config" "user.email" "niwa@example.invalid")
                    ("config" "user.name" "Niwa Test") ("add" ".") ("commit" "--allow-empty" "-m" "base")))
      (apply #'test-niwa-session-persistence--git root args))
    (let ((child (cl-letf (((symbol-function 'niwa--run-session-start-hooks) #'ignore)
                           ((symbol-function 'niwa-model-apply-session-policy) #'ignore))
                   (niwa-session-fork-create
                    buffer (append (niwa-session-rewind-resolve-fork-target session (list :fork-point-id id))
                                   (list :worktree-reservation (niwa-worktree-fork-reservation session)))
                    'worktree))))
      (unwind-protect
          (with-current-buffer child
            (let ((child-session niwa--session))
              (should (eq 'worktree (niwa-session-fork-type child-session)))
              (list (test-niwa-seal-request--wire)
                    (test-niwa-session-seal--without-positions (niwa-session-prompt-index child-session)))))
        (test-niwa-session-persistence--release-and-kill
         child (buffer-local-value 'niwa--session child))))))

(niwa-deftest niwa-session-seal-worktree-fork ()
  ,test
  (test)
  :doc "a Worktree Fork with its cutoff inside a sealed part matches the uncut control"
  (cl-flet ((fork (session buffer) (test-niwa-session-seal--worktree-state session buffer "fork-3")))
    (let ((expected (test-niwa-session-seal--operate nil #'fork)))
      (should (car expected))
      (should (equal expected (test-niwa-session-seal--operate '(4 7) #'fork))))))

(niwa-deftest niwa-session-seal-save-as ()
  ,test
  (test)
  :doc "Save As copies every part and index, so a cold reopen of the copy restores the frame"
  (test-niwa-session-seal--operate
   '(4 7)
   (lambda (session buffer)
     (let* ((before (test-niwa-session-seal--state session buffer))
            (frame (buffer-local-value 'niwa-selection-sealed buffer))
            (destination (file-name-concat (file-name-directory
                                            (directory-file-name (niwa-session-save-path session)))
                                           "copy"))
            (result (progn (test-niwa-session-seal--forget)
                           (niwa-session-save-as-run session buffer "copy" "copy" destination)))
            (copy (plist-get result :session)) restored)
       (should (eq 'committed (plist-get result :status)))
       (test-niwa-session-persistence--release-and-kill buffer copy)
       (unwind-protect
           (progn
             (setq restored (niwa-session-persistence-restore
                             destination nil nil (niwa-session-workspace copy)))
             (with-current-buffer restored
               (should (equal (plist-get (test-niwa-session-seal--persisted niwa-selection-sealed) :parts)
                              (plist-get (test-niwa-session-seal--persisted frame) :parts)))
               (should (= (niwa-sealed-frame-base niwa-selection-sealed) (niwa-sealed-frame-base frame))))
             (test-niwa-session-seal--same-state
              before (test-niwa-session-seal--state (buffer-local-value 'niwa--session restored) restored)))
         (test-niwa-session-persistence--release-and-kill
          restored (and (buffer-live-p restored) (buffer-local-value 'niwa--session restored))))))))

(niwa-deftest niwa-session-seal-cleanup ()
  ,test
  (test)
  :doc "parts live only in publications and are collected with the generations that name them"
  (test-niwa-session-seal--operate
   '(4 7)
   (lambda (session buffer)
     (let* ((directory (niwa-session-save-path session))
            (head (plist-get (niwa-session-publication session) :head))
            (niwa-session-publication-keep-recent-generations 1)
            (fixed (lambda () (directory-files directory nil "\\.p[0-9]+\\.")))
            (published (lambda ()
                         (delete-dups
                          (cl-loop for summary in (niwa-session-publication-generation-summaries
                                                   directory most-positive-fixnum)
                                   append (cl-loop for (name . entry) in (plist-get (niwa-session-publication-read
                                                                                      directory (plist-get summary :head))
                                                                                     :artifacts)
                                                   when (string-match-p "\\.p[0-9]+\\." name)
                                                   collect (plist-get entry :published))))))
            named)
       (should-not (funcall fixed))
       (test-niwa-session-seal--rewind session buffer "fork-1" 'after)
       (should-not (funcall fixed))
       (setq named (funcall published))
       (let ((plan (niwa-session-publication-collection-plan
                    session (niwa-session-publication-generation-summaries directory most-positive-fixnum))))
         (while (niwa-session-publication-collect-step session plan))
         (should (> (plist-get plan :deleted-directories) 0)))
       (let ((retained (funcall published)))
         (should retained)
         (dolist (file named)
           (should (eq (file-exists-p file) (and (member file retained) t)))))
       :doc "the sealed head that Rewind replaced stays restorable"
       (should (niwa-session-rewind-restore-head session buffer head))
       (with-current-buffer buffer
         (should (= 2 (length (niwa-selection-sealed-parts)))))))))

(defun test-niwa-session-seal--pending (session buf)
  "Seal SESSION's BUF with the publication left pending; return the uncut body."
  (let* ((uncut (test-niwa-session-seal--body))
         (publications (file-name-concat (niwa-session-save-path session) ".publications"))
         (directories (cons publications (cl-remove-if-not
                                          #'file-directory-p
                                          (directory-files-recursively publications ".*" t)))))
    (unwind-protect
        (progn
          (mapc (lambda (path) (set-file-modes path #o500)) directories)
          (niwa-test--with-captured-diagnostics nil
            (should-error (niwa-session-seal-turn session buf)
                          :type 'niwa-session-publication-pending)))
      (mapc (lambda (path) (set-file-modes path #o700)) directories))
    (should (niwa-session-pending-publication session))
    (should niwa-selection-sealed)
    uncut))

(defun test-niwa-session-seal--published-body (session)
  "Return the body of SESSION's published root segment, uncut."
  (with-temp-buffer
    (niwa-history-search-restore-artifact (niwa-session-publication session) "segment-0001.chat.org")
    (test-niwa-session-seal--body)))

(defun test-niwa-session-seal--abandon (session)
  "Abandon SESSION's pending publication."
  (cl-letf (((symbol-function 'yes-or-no-p) #'always))
    (niwa-test--with-captured-diagnostics nil
      (should (niwa-session-publication-abandon session)))))

(niwa-deftest niwa-session-seal-pending ()
  ,test
  (test)
  :doc "abandoning a pending seal restores the uncut transcript, which the next save keeps"
  (test-niwa-session-seal--with-session
    (let* ((index (test-niwa-session-seal--settle session buf 4 6))
           (uncut (test-niwa-session-seal--pending session buf)))
      (test-niwa-session-seal--abandon session)
      (should-not niwa-selection-sealed)
      (should (equal (substring-no-properties uncut)
                     (substring-no-properties (test-niwa-session-seal--body))))
      (should (equal (test-niwa-session-seal--runs uncut)
                     (test-niwa-session-seal--runs (test-niwa-session-seal--body))))
      (should (equal index (niwa-session-prompt-index session)))
      (test-niwa-session-seal--settle session buf 6 7)
      (should (string-prefix-p (substring-no-properties uncut)
                               (substring-no-properties (test-niwa-session-seal--published-body session))))
      (should (equal (substring-no-properties (test-niwa-session-seal--body))
                     (substring-no-properties (test-niwa-session-seal--published-body session))))))
  :doc "a pending seal that recovery completes stays sealed"
  (test-niwa-session-seal--with-session
    (test-niwa-session-seal--settle session buf 4 6)
    (let ((uncut (test-niwa-session-seal--pending session buf)) (frame niwa-selection-sealed))
      (niwa-test--with-captured-diagnostics nil
        (should (niwa-session-publication-retry session)))
      (should-not (niwa-session-pending-publication session))
      (should (equal frame niwa-selection-sealed))
      (test-niwa-session-seal--settle session buf 6 7)
      (should (equal frame niwa-selection-sealed))
      (should (assoc "segment-0001.p0001.sealed.org"
                     (plist-get (niwa-session-publication session) :artifacts)))
      (should (string-prefix-p (substring-no-properties uncut)
                               (substring-no-properties (test-niwa-session-seal--published-body session))))))
  :doc "a tail whose base disagrees with the head is rejected, not published"
  (test-niwa-session-seal--with-session
    (test-niwa-session-seal--settle session buf 4 6)
    (test-niwa-session-seal--pending session buf)
    (cl-letf (((symbol-function 'niwa-session-seal-reconcile) #'ignore))
      (test-niwa-session-seal--abandon session))
    (let ((published (test-niwa-session-seal--published-body session)))
      (test-niwa-session-seal--turns buf 6 7)
      (niwa-test--with-captured-diagnostics nil
        (let ((niwa-session-seal-threshold most-positive-fixnum))
          (should-error (niwa-session-artifacts-save session buf t))))
      (should (equal published (test-niwa-session-seal--published-body session))))))

(provide 'test-niwa-session-seal)
;;; test-niwa-session-seal.el ends here
