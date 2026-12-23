;;; test-niwa-session-seal-facts.el --- Sealed transcript fact readers -*- lexical-binding: t -*-

;;; Commentary:

;; Readers that scan a transcript for hidden audit records must give the
;; same answer after its prefix is sealed, without reading a part on
;; steady-state paths.

;;; Code:

(require 'niwa-session-seal)
(require 'niwa-session-artifacts)
(require 'niwa-coordination)
(require 'niwa-tools)
(require 'niwa-tool-outbox)
(require 'niwa-execution-transcript)
(require 'niwa-collaboration)
(require 'niwa-collaboration-agent)
(require 'niwa-compact-estimation)
(require 'niwa-claude-code-context)
(require 'niwa-context-delivery)
(require 'niwa-workspace-resource)
(require 'niwa-shared-conversation)
(require 'niwa-compact-evidence)
(require 'niwa-compact-run)
(require 'niwa-compact-target)
(require 'niwa-view-audit)
(require 'niwa-session-test-support
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-session-test-support"))

(defun test-niwa-session-seal-facts--records (i)
  "Return turn I's hidden audit records."
  (append
   (list (list :type 'mailbox-receipt :id (format "inbox:m%d" i))
         (list :type 'working-context-edit :edit-id (format "e%d" i))
         (if (cl-evenp i)
             (list :type 'reply-guidance :connection "c" :version (format "v%d" i))
           (list :type 'injected-reminders
                 :items (list (list :type '(reply-guidance . "c") :body (format "b%d ü" i))
                              (list :type 'other :body (format "o%d" i)))))
         (list :type 'execution-breadcrumb :owner "/root" :execution-id (format "x%d" i)
               :tool-use-id (format "t%d" i) :facts (list :state 'completed :n i))
         (list :type 'execution-completion :tool-use-id (format "t%d" i)
               :render-data (list :execution-id (format "x%d" i) :state 'completed
                                  :execution-output (format "out %d — 日本" i))))
   (when (= i 0)
     (list (list :type 'reply-guidance :connection "d" :version "d0")))
   ;; A newer completion of an older execution wins over the sealed one.
   (when (= i 2)
     (list (list :type 'execution-completion :tool-use-id "t0"
                 :render-data (list :execution-id "x0" :state 'interrupted))))))

(defun test-niwa-session-seal-facts--insert (count)
  "Insert a drawer and COUNT multibyte turns with audit records; return prompts."
  (unless niwa--session (setq-local niwa--session (niwa-session--create)))
  (let (prompts)
    (insert ":PROPERTIES:\n:NIWA_SEGMENT_NUMBER: 1\n:END:\n\n")
    (dotimes (i count)
      (when (= i 3)
        (insert (niwa--format-hook-audit-record '(:type fork-point :fork-point-id "f"))))
      (push (point) prompts)
      (insert (format "Frage %d — ü日本\n" i)
              (propertize (format "Antwort %d — ä語\n" i) 'gptel 'response))
      (when (= i 1)
        (insert (niwa-transcript-audit-steering "Lenk ü\n")
                (propertize "Weiter 語\n" 'gptel 'response)))
      (dolist (record (test-niwa-session-seal-facts--records i))
        (insert (niwa--format-hook-audit-record record))))
    (nreverse prompts)))

(defmacro test-niwa-session-seal-facts--with-stubs (&rest body)
  "Run BODY with mailbox and transcript-search dependencies stubbed."
  (declare (indent 0))
  `(cl-letf (((symbol-function 'niwa-agent-control-mail-committed-p) #'ignore)
             ((symbol-function 'niwa-agent-control-context-mailbox)
              (lambda (_context)
                (cl-loop for i in '(0 1 2 3 9) collect (list :id (format "inbox:m%d" i)))))
             ((symbol-function 'niwa-agent-control-acknowledge-mail) #'ignore)
             ((symbol-function 'niwa-execution-list-user) #'ignore)
             ((symbol-function 'niwa-collaboration--project-execution)
              (lambda (_buffer _tool facts) facts))
             ((symbol-function 'niwa-session-artifacts-find-in-transcript)
              (lambda (_session buffer matcher &rest _)
                (with-current-buffer buffer
                  (save-restriction (widen) (funcall matcher nil))))))
     ,@body))

(defun test-niwa-session-seal-facts--steady ()
  "Return the current buffer's steady-state fact answers."
  (let ((buf (current-buffer)))
    (list
     :mail (cl-loop for i to 4 collect (and (niwa-coordination-mail-seen-p buf (format "inbox:m%d" i)) t))
     :fresh (mapcar (lambda (message) (plist-get message :id))
                    (niwa-tools--mailbox-new-messages 'context buf t))
     :guidance (list (niwa-tool-outbox--guidance-seen "c" '(reply-guidance . "c"))
                     (niwa-tool-outbox--guidance-seen "d" '(reply-guidance . "d"))
                     (niwa-tool-outbox--guidance-seen "z" 'other))
     :chars (niwa-compact-estimation-transcript-chars))))

(defun test-niwa-session-seal-facts--executions ()
  "Return the current buffer's execution fact answers."
  (let ((buf (current-buffer)))
    (list
     :completions (cl-loop for i to 4 collect
                           (niwa-execution-transcript-pending-render-data buf (format "t%d" i)))
     :terminal (cl-loop for i to 4 collect
                        (niwa-collaboration--terminal-execution-facts buf (format "x%d" i) nil))
     :breadcrumbs (cl-loop for i to 4 collect
                           (car (niwa-collaboration--local-execution
                                 (list :data-buffer buf) "/root" (format "x%d" i)))))))

(defun test-niwa-session-seal-facts--positions ()
  "Return logical segments, prompt starts and steering ends of the current buffer."
  (let* ((start (niwa-session-artifacts-content-start (current-buffer)))
         (base (niwa-selection-base))
         (logical (lambda (pos) (and pos (+ base (- pos start))))))
    (append
     (cl-loop for (kind from to) in (niwa-transcript-segments start (point-max))
              collect (list 'segment (funcall logical from) kind (funcall logical to)))
     (cl-loop for prompt in (niwa-session-artifacts-collect-prompts (current-buffer) 1)
              collect (list 'prompt (funcall logical (plist-get prompt :pos))))
     (cl-loop for (kind from) in (niwa-transcript-segments start (point-max))
              when (eq kind 'user)
              collect (list 'steering (funcall logical from)
                            (funcall logical (niwa-transcript-audit-steering-end from)))))))

(defun test-niwa-session-seal-facts--install (plan)
  "Replace the current buffer with PLAN's tail and install its frame."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert (plist-get plan :tail))
    (niwa-transcript-restore-properties)
    (setq-local niwa-selection-sealed (plist-get plan :frame))
    ;; A committed seal leaves its part decoded; tests have no published copy.
    (let ((part (copy-sequence (plist-get plan :entry))))
      (setf (niwa-sealed-part-text part) (plist-get plan :part))
      (niwa-session-seal-part-text niwa--session part))))

(niwa-deftest niwa-session-seal-facts ()
  ,test
  (test)
  :doc "every cut answers fact readers like the uncut transcript; steady readers read no part"
  (test-niwa-session-seal-facts--with-stubs
    (let ((niwa-session-seal--cache nil) text)
      (with-temp-buffer
        (org-mode)
        (test-niwa-session-seal-facts--insert 5)
        (setq text (buffer-string)))
      (pcase-dolist (`(,first . ,second) '((1) (2) (3) (4) (1 . 3) (2 . 4)))
        (with-temp-buffer
          (org-mode)
          (setq-local niwa--session (niwa-session--create))
          (insert text)
          (let ((steady (test-niwa-session-seal-facts--steady))
                (executions (test-niwa-session-seal-facts--executions))
                (positions (test-niwa-session-seal-facts--positions)))
            (dolist (index (delq nil (list first second)))
              (let* ((cut (save-excursion
                            (goto-char (point-min))
                            (search-forward (format "Frage %d" index))
                            (match-beginning 0)))
                     (plan (niwa-session-seal-prepare 1 cut nil)))
                (should (consp plan))
                (test-niwa-session-seal-facts--install plan)))
            (let ((base (niwa-selection-base)) (reads niwa-session-seal-reads))
              (should (> base 0))
              (should (equal steady (test-niwa-session-seal-facts--steady)))
              (should (= reads niwa-session-seal-reads))
              (should (equal executions (test-niwa-session-seal-facts--executions)))
              (should (equal (cl-remove-if (lambda (entry) (< (cadr entry) base)) positions)
                             (test-niwa-session-seal-facts--positions))))))))))

(niwa-deftest niwa-session-seal-facts-restore ()
  ,test
  (test)
  :doc "a sealed receipt still deduplicates mail after a cold restore"
  (test-niwa-session-seal-facts--with-stubs
    (cl-destructuring-bind (session . tempdir)
        (test-niwa-session-persistence--make-materialized-session)
      (unwind-protect
          (let ((buf (get-buffer "*test-data-buf*")) (niwa-session-seal-threshold 10))
            (with-current-buffer buf
              (setq-local niwa--session session)
              (let ((inhibit-read-only t))
                (erase-buffer)
                (test-niwa-session-seal-facts--insert 5))
              (let ((niwa-session-seal-threshold most-positive-fixnum))
                (niwa-session-artifacts-save session buf t))
              (let ((steady (test-niwa-session-seal-facts--steady)))
                (should (niwa-session-seal-turn session buf))
                (should (niwa-sealed-frame-mail niwa-selection-sealed))
                (let ((tail (buffer-string)) (frame niwa-selection-sealed))
                  (with-temp-buffer
                    (org-mode)
                    (setq-local niwa--session session)
                    (insert tail)
                    (niwa-transcript-restore-properties)
                    (niwa-session-seal-restore session)
                    (dolist (key niwa-session-seal--facts)
                      (should (equal (cl-struct-slot-value 'niwa-sealed-frame key frame)
                                     (cl-struct-slot-value 'niwa-sealed-frame key niwa-selection-sealed))))
                    (let ((reads niwa-session-seal-reads))
                      (should (equal steady (test-niwa-session-seal-facts--steady)))
                      (should (= reads niwa-session-seal-reads))))))))
        (test-niwa-session-persistence--cleanup tempdir)))))

(niwa-deftest niwa-session-seal-facts-running-archive ()
  ,test
  (test)
  :doc "a running archived execution stays in the tail, so its late completion never rewrites a part"
  (with-temp-buffer
    (org-mode)
    (let ((prompts (test-niwa-session-seal-facts--insert 4)))
      (goto-char (nth 2 prompts))
      (insert (niwa--format-hook-audit-record
               '(:type execution-archive :tool-use-id "t9"
                 :render-data (:execution-id "x9" :state running))))
      (let ((cut (niwa-session-seal--cut (current-buffer))))
        (should (integerp cut))
        (should (<= cut (nth 1 prompts)))))))

(defun test-niwa-session-seal-facts--execution (session buf)
  "Return every explicit lookup of execution x0 in SESSION's BUF."
  (with-temp-buffer
    (setq-local niwa--data-buffer buf)
    (let ((source (niwa-view-audit-locate-source session buf "t0"))
          (record (niwa-view-audit-execution-record session buf "x0")))
      (list :source (integerp (plist-get source :tool-position))
            :record (mapcar (lambda (key) (plist-get record key)) '(:execution-id :tool-use-id :facts))
            :history (mapcar (lambda (call) (list (plist-get call :name) (plist-get call :result)))
                             (niwa-view-audit--history-records "x0"))
            :breadcrumb (and (with-current-buffer buf
                               (niwa-execution-transcript--breadcrumb-present-p
                                '(:type execution-breadcrumb :owner "/root" :execution-id "x0")))
                             t)
            :missing (list (niwa-view-audit-locate-source session buf "t99")
                           (niwa-view-audit-execution-record session buf "x99")
                           (niwa-view-audit--history-records "x99"))))))

(niwa-deftest niwa-session-seal-facts-execution-lookups ()
  ,test
  (test)
  :doc "a sealed execution's row, evidence, history and breadcrumb are found, live and rotated"
  (cl-destructuring-bind (session . tempdir)
      (test-niwa-session-persistence--make-materialized-session)
    (unwind-protect
        (let ((buf (get-buffer "*test-data-buf*")) (niwa-session-seal-threshold most-positive-fixnum))
          (with-current-buffer buf
            (setq-local niwa--session session)
            (erase-buffer)
            (test-niwa-session-seal-facts--item-turns)
            (goto-char (point-min))
            (search-forward "Fertig 0\n")
            (insert (niwa--format-hook-audit-record
                     '(:type execution-breadcrumb :owner "/root" :execution-id "x0" :tool-use-id "t0"
                       :facts (:state completed :n 0))))
            (niwa-session-artifacts-save session buf t)
            (let ((control (test-niwa-session-seal-facts--execution session buf)))
              (should (plist-get control :source))
              (should (plist-get control :history))
              (should (plist-get control :breadcrumb))
              (should (equal '(nil nil nil) (plist-get control :missing)))
              (let ((niwa-session-seal-threshold 10))
                (should (niwa-session-seal-turn session buf)))
              (should-not (string-search "x0" (buffer-string)))
              (setq niwa-session-seal--cache nil)
              (should (equal control (test-niwa-session-seal-facts--execution session buf)))
              (should (plist-get (niwa-view-audit-locate-source session buf "t0") :part))
              (should (niwa-session-artifacts-rotate-segment session buf "Summary."))
              (setf (niwa-session-root-buffer session) buf)
              (setq niwa-session-seal--cache nil)
              (clrhash niwa-execution-transcript--segment-breadcrumbs)
              (should (equal control (test-niwa-session-seal-facts--execution session buf))))))
      (test-niwa-session-persistence--cleanup tempdir))))

(niwa-deftest niwa-session-seal-facts-completion-retry ()
  ,test
  (test)
  :doc "a retried nested completion finds its sealed record"
  (with-temp-buffer
    (org-mode)
    (test-niwa-session-seal-facts--insert 4)
    (let ((record (list :type 'execution-completion :tool-use-id "t1"
                        :render-data (list :execution-id "x1" :state 'completed
                                           :execution-output "out 1 — 日本"))))
      (should (niwa-execution-transcript--completion-record-p "t1" record))
      (test-niwa-session-seal-facts--seal 3)
      (should niwa-selection-sealed)
      (should (niwa-execution-transcript--completion-record-p "t1" record))
      (should-not (niwa-execution-transcript--completion-record-p
                   "t1" (plist-put (copy-sequence record) :render-data nil))))))

(niwa-deftest niwa-session-seal-facts-request-evidence ()
  ,test
  (test)
  :doc "request evidence never reads parts: a sealed receipt is unavailable, like an oversized segment"
  (with-temp-buffer
    (org-mode)
    (insert ":PROPERTIES:\n:END:\n\nHallo\n")
    (insert (niwa--format-hook-audit-record '(:type mailbox-receipt :id "request:r")))
    (setq-local niwa-selection-sealed (niwa-sealed-frame-create :base 10 :mail '((1 . "request:r"))))
    (should-error (niwa-workspace-resource--received "request:r" 'REQUEST "s" "t" "r" 1))))

(defun test-niwa-session-seal-facts--item-turns ()
  "Insert a drawer and seven turns, some about shared items, some running commands."
  (unless niwa--session (setq-local niwa--session (niwa-session--create)))
  (insert ":PROPERTIES:\n:NIWA_SEGMENT_NUMBER: 1\n:END:\n\n")
  (cl-loop for (item question) in '((nil) ("doc" "q1") (nil) ("doc" "q2") (nil) ("doc" "q3") ("board" "q4"))
           for i from 0 do
           (niwa--insert-user-turn (format "Frage %d — ü日本" i))
           (when item
             (insert (niwa--format-hook-audit-record
                      (list :type 'guest-prompt :name "Guest"
                            :shared (list :itemId item :questionId question :title item)))))
           (insert (propertize (format "Antwort %d — ä語\n" i) 'gptel 'response)
                   (propertize "#+begin_tool (bash :command \"true\")\n" 'gptel 'ignore)
                   (propertize (concat "(:name \"bash\" :args (:command \"true\"))\n\nok"
                                       (niwa-tool-render-data-format
                                        (list :execution-id (format "x%d" i) :state 'completed
                                              :execution-output (format "out %d 語" i))
                                        (format "t%d" i)))
                               'gptel (cons 'tool (format "t%d" i)))
                   (propertize "#+end_tool\n" 'gptel 'ignore))
           (when (= i 2)
             (insert (niwa--format-hook-audit-record
                      '(:type execution-archive :tool-use-id "old"
                        :render-data (:execution-id "x-old" :state completed)))))
           (insert (propertize (format "Fertig %d\n" i) 'gptel 'response))))

(defun test-niwa-session-seal-facts--seal (index)
  "Seal the current buffer before turn INDEX's prompt."
  (let ((cut (save-excursion (goto-char (point-min))
                             (search-forward (format "Frage %d" index))
                             (match-beginning 0))))
    (test-niwa-session-seal-facts--install (niwa-session-seal-prepare 1 cut nil))))

(defun test-niwa-session-seal-facts--shared (session)
  "Return logical shared-item ranges, SESSION's item history and question knowledge."
  (let* ((start (niwa-session-artifacts-content-start (current-buffer)))
         (base (niwa-selection-base))
         (buf (current-buffer)))
    (cl-flet ((plain (range) (list (plist-get range :start) (plist-get range :end)
                                   (plist-get range :shared))))
      (list
       :ranges (append (mapcar #'plain (niwa-transcript-audit-facts 'shared))
                       (mapcar (lambda (range)
                                 (list (+ base (- (plist-get range :start) start))
                                       (+ base (- (plist-get range :end) start))
                                       (plist-get range :shared)))
                               (niwa-shared-conversation-ranges)))
       :known (cl-loop for question in '("q1" "q2" "q3" "q4" "q9") collect
                       (and (or (cl-some (lambda (entry)
                                           (equal question (plist-get (plist-get (cdr entry) :shared)
                                                                      :questionId)))
                                         (niwa-transcript-audit-guest-prompts))
                                (niwa-shared-conversation-archived-question-p
                                 session (if (equal question "q4") "board" "doc") question))
                            t))
       :history (mapcar (lambda (turn) (list (plist-get turn :shared)
                                             (substring-no-properties (plist-get turn :text))))
                        (plist-get (niwa-shared-conversation-history
                                    session "doc" :live-buffer buf :limit 100000)
                                   :turns))))))

(defun test-niwa-session-seal-facts--archive ()
  "Return the sorted execution archive plan a rotation of the current buffer takes."
  (let* ((start (niwa-session-artifacts-content-start (current-buffer)))
         (ids (append (niwa-transcript-audit-facts 'archived)
                      (mapcan (lambda (region)
                                (niwa-compact-evidence-archived-tool-use-ids (car region) (cdr region)))
                              (niwa-compact-evidence--regions-without-isolated-turns
                               (list (cons start (point-max)))))))
         (plan (niwa-execution-transcript-prepare-archive (current-buffer) (delete-dups ids))))
    (cl-loop for key in '(:live :completed)
             collect (sort (copy-sequence (plist-get plan key))
                           (lambda (a b) (string< (car a) (car b)))))))

(niwa-deftest niwa-session-seal-facts-shared ()
  ,test
  (test)
  :doc "shared-item ranges, history and delivered questions match the uncut transcript"
  (let ((session (niwa-session--create :current-segment 1)))
    (pcase-dolist (`(,first . ,second) '((1) (2) (4) (6) (2 . 5)))
        (let ((niwa-session-seal--cache nil))
          (with-temp-buffer
            (org-mode)
            (setf (niwa-session-root-buffer session) (current-buffer))
            (test-niwa-session-seal-facts--item-turns)
            (let ((control (test-niwa-session-seal-facts--shared session)))
              (should (= 4 (length (plist-get control :ranges))))
              (dolist (index (delq nil (list first second)))
                (test-niwa-session-seal-facts--seal index))
              (should (> (niwa-selection-base) 0))
              (should (equal control (test-niwa-session-seal-facts--shared session)))
              :doc "a room request and a delivery check read no part"
              (let ((reads niwa-session-seal-reads))
                (niwa-shared-conversation-ranges)
                (niwa-transcript-audit-facts 'shared)
                (niwa-shared-conversation-archived-question-p session "doc" "q9")
                (niwa-shared-conversation-history session "board" :live-buffer (current-buffer))
                (should (= reads niwa-session-seal-reads))))))))
  :doc "a rotation archives the same execution records as an uncut one"
  (pcase-dolist (`(,first . ,second) '((1) (3) (6) (2 . 5)))
    (let ((niwa-session-seal--cache nil))
      (with-temp-buffer
        (org-mode)
        (test-niwa-session-seal-facts--item-turns)
        (let ((control (test-niwa-session-seal-facts--archive)))
          (should (= 4 (length (cadr control))))
          (dolist (index (delq nil (list first second)))
            (test-niwa-session-seal-facts--seal index))
          (let ((reads niwa-session-seal-reads))
            (niwa-session-seal-tool-use-ids)
            (niwa-execution-transcript-prepare-archive (current-buffer) '("t6" "missing"))
            (should (= reads niwa-session-seal-reads)))
          (should (equal control (test-niwa-session-seal-facts--archive))))))))

(defun test-niwa-session-seal-facts--compacted-ids ()
  "Return the sorted tool-use ids a compaction of the current buffer archives."
  (let ((state (niwa-compact-run--state-create
                :aggressive t :purpose 'continuation :target (niwa-compact-target-main-target))))
    (niwa-compact-run--prepare state (point-max) '(:summary-policy policy) nil nil nil nil)
    (sort (copy-sequence (niwa-compact-run--state-archived-tool-use-ids state)) #'string<)))

(niwa-deftest niwa-session-seal-facts-compaction ()
  ,test
  (test)
  :doc "compacting a sealed segment archives the same tool-use ids as the uncut control"
  (pcase-dolist (`(,first . ,second) '((1) (3) (6) (2 . 5)))
    (let ((niwa-session-seal--cache nil))
      (with-temp-buffer
        (niwa--transcript-org-mode)
        (setq-local niwa--session (niwa-session--create :name "main"))
        (test-niwa-session-seal-facts--item-turns)
        (let ((control (test-niwa-session-seal-facts--compacted-ids)))
          (should (equal '("old" "t0" "t2" "t4") control))
          (dolist (index (delq nil (list first second)))
            (test-niwa-session-seal-facts--seal index))
          (should (equal control (test-niwa-session-seal-facts--compacted-ids)))
          ;; Negative control: the tail alone misses the sealed rows.
          (cl-letf (((symbol-function 'niwa-session-seal-tool-use-ids) #'ignore))
            (should-not (equal control (test-niwa-session-seal-facts--compacted-ids)))))))))

;; Sealing moves text only: both engines go on from what they already sent.
(niwa-deftest niwa-session-seal-deliveries ()
  ,test
  (test)
  :doc "acknowledged state outlives each seal and a reload of the frame, on both engines"
  (test-niwa-session-seal-facts--with-stubs
    (with-temp-buffer
      (org-mode)
      (setq-local niwa--session (niwa-session--create))
      (insert ":PROPERTIES:\n:NIWA_SEGMENT_NUMBER: 1\n:END:\n\n")
      (let ((niwa-session-seal--cache nil) (backend (gptel--make-openai)) (messages []))
        (cl-labels
            ((item (type body) (list :type type :body body))
             (deliver (record) (insert (niwa--format-hook-audit-record record)))
             (native (id &rest items) (deliver (list :type 'injected-reminders :native id :items items)))
             (gptel (prefix &rest items)
               (let* ((record (append (list :type 'injected-reminders :items items :recipient "/root")
                                      (and prefix (list :state-prefix prefix))))
                      (state (niwa-context-delivery-state-messages backend record))
                      (slot (if prefix 0 (length messages))))
                 (deliver record)
                 (setq messages (vconcat (unless prefix messages) state))
                 (niwa-context-delivery-admit "/root" slot state record)))
             (state () (list (niwa-context-delivery-native "a") (niwa-context-delivery-native "b")
                             (niwa-context-delivery--previous nil (list :messages messages) "/root")
                             (cl-loop for record in (niwa-context-delivery--records)
                                      when (eq 'native-state-reset (plist-get record :type))
                                      return (plist-get record :generation)))))
          (dotimes (i 6)
            (niwa--insert-user-turn (format "Frage %d — ü" i))
            (pcase i
              (0 (native "a" (item 'context-workspace-config "Alt — ü") (item 'context-goal-policy "Ziel"))
                 (gptel "p0" (item 'context-memory "Ersetzt")))
              (1 (deliver '(:type native-state-reset :native "a" :generation 3))
                 (native "a" (item 'context-workspace-config "Neu — 語") (item 'context-meter "Ereignis"))
                 (gptel "p1" (item 'context-memory "Eins") (item 'context-journal "J")))
              (2 (native "b" (item 'context-memory "B"))
                 (gptel nil (item 'context-memory "Zwei — 語"))))
            (insert (propertize (format "Antwort %d\n" i) 'gptel 'response)))
          (let ((expected (state)))
            (should (equal '(((context-workspace-config . "Neu — 語")) ((context-memory . "B")) 3)
                           (list (nth 0 expected) (nth 1 expected) (nth 3 expected))))
            (should (equal "Zwei — 語" (alist-get 'context-memory (nth 2 expected))))
            (dolist (index '(2 4))
              (test-niwa-session-seal-facts--seal index)
              (should (equal expected (state))))
            ;; Only what a conversation still builds on is stored again.
            (should-not (string-search "Ersetzt" (prin1-to-string (niwa-sealed-frame-deliveries niwa-selection-sealed))))
            (should-not (string-search "Alt" (prin1-to-string (niwa-sealed-frame-deliveries niwa-selection-sealed))))
            (let* ((part (car (last (niwa-selection-sealed-parts))))
                   (index (niwa-session-seal--index-text part niwa-selection-sealed)))
              (cl-letf (((symbol-function 'niwa-session-artifacts-read-artifact)
                         (lambda (&rest _) (encode-coding-string index 'utf-8-unix))))
                (setq-local niwa-selection-sealed (niwa-session-seal-frame niwa--session 1 2)
                            niwa-context-delivery--cache nil)
                (should (equal expected (state)))))))))))

(provide 'test-niwa-session-seal-facts)
;;; test-niwa-session-seal-facts.el ends here
