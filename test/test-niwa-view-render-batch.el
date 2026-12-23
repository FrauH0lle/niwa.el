;;; test-niwa-view-render-batch.el --- Batched history projection -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise callback ownership and live reader state during complete rebuilds.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-prompt-index)
(require 'niwa-view)
(require 'niwa-session-artifacts)
(require 'niwa-session-catalog)
(require 'niwa-session-seal)
(require 'niwa-session-test-support
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-session-test-support"))
(require 'niwa-view-markdown)
(require 'niwa-view-redraw)
(require 'niwa-view-render)
(require 'niwa-view-audit)
(require 'niwa-view-table)

(defmacro niwa-batch-test--with-history (&rest body)
  "Run BODY with six exchanges and a multiline composer draft."
  (declare (indent 0))
  `(niwa-view-test--with-buffers
     (dotimes (index 6)
       (niwa-view-test--insert-data data-buf (format "Prompt %d\n" index) nil)
       (niwa-view-test--insert-data data-buf (format "Response %d with target text.\n" index) 'response))
     (with-current-buffer view-buf
       (niwa-view--full-rerender)
       (niwa-view-test--insert-composer-draft "> draft\nsecond line" 4)
       ,@body)))

(defun niwa-batch-test--start-projection (view)
  "Start a settled batch and advance VIEW through source preparation."
  (niwa-view-render-batched-full)
  (cl-loop repeat 100 while (and niwa-view-render--batch
                                 (eq 'prepare (plist-get niwa-view-render--batch :phase)))
           do (niwa-view-render--batch-step view niwa-view-render--batch))
  (should (eq 'project (plist-get niwa-view-render--batch :phase))))

(defun niwa-batch-test--start-projection-showing (view text)
  "Start a batch in VIEW while its window shows only through TEXT.
Turns below TEXT stay offscreen, so they remain pending placeholders."
  (let ((end (save-excursion
               (goto-char (point-min)) (search-forward text) (point))))
    (cl-letf (((symbol-function 'window-end) (lambda (&rest _) end)))
      (niwa-batch-test--start-projection view))))

(niwa-deftest niwa-view-render-batched-full ()
  ,test
  (test)
  :doc "cache collection waits for the complete staged projection"
  (niwa-batch-test--with-history
    (puthash 'obsolete 'obsolete niwa-view--tool-rendering-cache)
    (niwa-batch-test--start-projection view-buf)
    (should (gethash 'obsolete niwa-view--tool-rendering-cache))
    (cl-loop repeat 30 while niwa-view-render--batch do
      (niwa-view-render--batch-step view-buf niwa-view-render--batch))
    (should-not niwa-view-render--batch)
    (should-not (gethash 'obsolete niwa-view--tool-rendering-cache))
    (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t))))
  :doc "projects current history first and converges to synchronous output"
  (niwa-batch-test--with-history
    (goto-char (point-max))
    (let ((expected (buffer-substring-no-properties (point-min) (point-max))))
      (niwa-batch-test--start-projection view-buf)
      (should niwa-view-render--batch)
      (should (string-search "Response 5" (buffer-string)))
      (should (string-search "Loading conversation turn" (buffer-string)))
      (cl-loop repeat 30 while niwa-view-render--batch do
        (niwa-view-render--batch-step view-buf niwa-view-render--batch))
      (should (equal expected (buffer-substring-no-properties (point-min) (point-max))))))
  :doc "new draft edits and selection survive every callback"
  (niwa-batch-test--with-history
    (niwa-batch-test--start-projection view-buf)
    (niwa-view-composer-insert "\nnew typing")
    (let* ((composer (niwa-view-composer-buffer))
           (offset (with-current-buffer composer
                     (set-mark (- (point) 6)) (setq mark-active t)
                     (- (point) (niwa-view-composer-draft-start view-buf)))))
      (cl-loop repeat 30 while niwa-view-render--batch do
        (niwa-view-render--batch-step view-buf niwa-view-render--batch)
        (should (equal "> draft\nsecond line\nnew typing" (niwa-view-composer-draft-text nil t)))
        (with-current-buffer composer
          (should (= (- (point) (niwa-view-composer-draft-start view-buf)) offset))
          (should mark-active)
          (should (= (- (point) (mark)) 6))))))
  :doc "selected history and its window start are rendered before restoration"
  (niwa-batch-test--with-history
    (save-window-excursion
      (set-window-buffer (selected-window) view-buf)
      (goto-char (point-min)) (search-forward "Response 2 with target text")
      (set-mark (- (point) 11)) (setq mark-active t)
      (let ((start (line-beginning-position)))
        (set-window-start (selected-window) start t))
      (niwa-batch-test--start-projection view-buf)
      (cl-loop repeat 30 while niwa-view-render--batch do
        (should (equal "target text" (buffer-substring-no-properties (region-beginning) (region-end))))
        (should (save-excursion (goto-char (window-start)) (looking-at "Response 2")))
        (niwa-view-render--batch-step view-buf niwa-view-render--batch))
      (should (equal "target text" (buffer-substring-no-properties (region-beginning) (region-end))))))
  :doc "a reader's pinned prompt survives before deferred turns are rendered"
  (niwa-batch-test--with-history
    (save-window-excursion
      (set-window-buffer (selected-window) view-buf)
      (goto-char (point-min))
      (search-forward "Response 2 with target text")
      (set-window-start nil (line-beginning-position) t)
      (should (equal "Prompt 2" (cdr (niwa-view--pinned-prompt
                                      (selected-window)))))
      (niwa-batch-test--start-projection view-buf)
      (should niwa-view-render--batch)
      (should (equal "Prompt 2" (cdr (niwa-view--pinned-prompt
                                      (selected-window)))))
      (should (string-search "Prompt 2" (niwa-view--sticky-prompt-line)))
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))
      (cl-loop repeat 30 while niwa-view-render--batch do
        (niwa-view-render--batch-step view-buf niwa-view-render--batch)
        (should (equal "Prompt 2" (cdr (niwa-view--pinned-prompt
                                        (selected-window))))))))
  :doc "moving to another rendered response during a batch pins its own prompt"
  (niwa-batch-test--with-history
    (save-window-excursion
      (set-window-buffer (selected-window) view-buf)
      (goto-char (point-min))
      (search-forward "Response 0 with target text")
      (set-window-start nil (line-beginning-position) t)
      (search-forward "Response 4 with target text")
      (niwa-batch-test--start-projection-showing view-buf "Response 0")
      (should niwa-view-render--batch)
      (goto-char (point-min))
      (search-forward "Response 4 with target text")
      (set-window-start nil (line-beginning-position) t)
      (should (equal "Prompt 4" (cdr (niwa-view--pinned-prompt
                                      (selected-window)))))
      (should (string-search "Prompt 4" (niwa-view--sticky-prompt-line)))
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))
      (cl-loop repeat 30 while niwa-view-render--batch do
        (niwa-view-render--batch-step view-buf niwa-view-render--batch)
        (should (equal "Prompt 4" (cdr (niwa-view--pinned-prompt
                                        (selected-window)))))
        (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t))))))
  :doc "scrolling onto a pending response still pins and reveals its own prompt"
  (niwa-batch-test--with-history
    (save-window-excursion
      (set-window-buffer (selected-window) view-buf)
      (goto-char (point-min))
      (search-forward "Response 0 with target text")
      (set-window-start nil (line-beginning-position) t)
      (niwa-batch-test--start-projection-showing view-buf "Response 0")
      (let ((entry (cl-find-if
                    (lambda (entry)
                      (and (eq 'assistant (plist-get (car entry) :role))
                           (with-current-buffer data-buf
                             (string-search
                              "Response 4"
                              (buffer-substring-no-properties
                               (plist-get (car entry) :start)
                               (plist-get (car entry) :end))))))
                    (plist-get niwa-view-render--batch :pending))))
        (should entry)
        (set-window-start nil (nth 1 entry) t)
        (should (equal "Prompt 4" (cdr (niwa-view--pinned-prompt
                                        (selected-window)))))
        (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))
        (niwa-view--jump-to-pinned-prompt
         (car (niwa-view--pinned-prompt (selected-window))))
        (should (looking-at "You"))
        (should (save-excursion (forward-line 1) (looking-at "Prompt 4")))
        (should niwa-view-render--batch)
        (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t))))))
  :doc "both windows keep their own pinned prompt during deferred rendering"
  (niwa-batch-test--with-history
    (save-window-excursion
      (let ((left (selected-window))
            (right (split-window-right)))
        (set-window-buffer left view-buf)
        (set-window-buffer right view-buf)
        (goto-char (point-min))
        (search-forward "Response 1 with target text")
        (set-window-start left (line-beginning-position) t)
        (search-forward "Response 4 with target text")
        (set-window-start right (line-beginning-position) t)
        (niwa-batch-test--start-projection view-buf)
        (should (equal "Prompt 1" (cdr (niwa-view--pinned-prompt left))))
        (should (equal "Prompt 4" (cdr (niwa-view--pinned-prompt right))))
        (should (string-search "Prompt 1"
                               (with-selected-window left
                                 (niwa-view--sticky-prompt-line))))
        (should (string-search "Prompt 4"
                               (with-selected-window right
                                 (niwa-view--sticky-prompt-line)))))))
  :doc "in-flight history uses the existing synchronous reconciliation"
  (niwa-batch-test--with-history
    (niwa-view-stream-begin-turn
     (niwa-view--history-insertion-marker)
     (with-current-buffer data-buf (copy-marker (point-max))))
    (niwa-view-render-batched-full)
    (should-not niwa-view-render--batch)
    (should-not (string-search "Loading conversation turn" (buffer-string)))
    (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))))

(niwa-deftest niwa-view-render--plan-fontify-step/disclosure ()
  ,test
  (test)
  :doc "tool preparation records a mutation guard without capturing the view"
  (with-temp-buffer
    (insert "old view")
    (let ((job (list :turns nil :fontify nil :fontify-turns nil
                     :fontify-segments nil :tools-turns nil :tool-state-tick nil :tool-states nil
                     :prepare-stage 'fontify)))
      (cl-letf (((symbol-function 'niwa-view-disclosure-capture-state)
                 (lambda (&rest _) (ert-fail "Unexpected preparation capture"))))
        (niwa-view-render--plan-fontify-step job))
      (should (eq 'tools (plist-get job :prepare-stage)))
      (should (eql (buffer-modified-tick) (plist-get job :tool-state-tick)))
      (put-text-property 1 2 'niwa-view-collapsed t)
      (should-not (eql (buffer-modified-tick) (plist-get job :tool-state-tick)))))
  :doc "only transcript mutations invalidate prepared tools; newer draft edits survive"
  (dolist (change-view '(nil t))
    (niwa-batch-test--with-history
      (niwa-view-render-batched-full)
      (cl-loop repeat 100
               until (eq 'finish (plist-get niwa-view-render--batch :prepare-stage))
               do (niwa-view-render--batch-step view-buf niwa-view-render--batch))
      (let* ((job niwa-view-render--batch)
             (cache (plist-get job :tool-cache)))
        (puthash 'sentinel t cache)
        (niwa-view-composer-insert " newer")
        (when change-view
          (with-silent-modifications
            (put-text-property (point-min) (1+ (point-min)) 'niwa-view-collapsed t)))
        (niwa-view-render--batch-step view-buf job)
        (should (eq (not change-view) (gethash 'sentinel cache)))
        (should (equal "> draft\nsecond line newer" (niwa-view-composer-draft-text nil t)))
        (cl-loop repeat 30 while niwa-view-render--batch do
                 (niwa-view-render--batch-step view-buf niwa-view-render--batch))))))

(niwa-deftest niwa-view-render-batched-full/other-writers ()
  ,test
  (test)
  :doc "queued status and interaction updates leave unfinished history batched"
  (niwa-batch-test--with-history
    (let ((session (niwa-session--create :name "batch chrome")))
      (setq-local niwa--session session)
      (with-current-buffer data-buf (setq-local niwa--session session))
      (niwa-batch-test--start-projection view-buf)
      (let ((batch niwa-view-render--batch))
        (niwa-view-render-mutate
         'full-batch
         (lambda ()
           (setf (niwa-session-recovery-issues session)
                 '((:message "Visible batched status" :blocking t)))
           (niwa-view--render-status data-buf)
           (niwa-view--interaction-register
            '(:id batched-request :kind request :body "Visible batched interaction"))))
        (should (eq batch niwa-view-render--batch))
        (should (string-search "Loading conversation turn" (buffer-string)))
        (should (string-search "Visible batched status" (buffer-string)))
        (should (string-search "Visible batched interaction" (buffer-string)))
        (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))
        (should (= (+ (niwa-view-composer-draft-start) 4)
                   (with-current-buffer (niwa-view-composer-buffer) (point)))))))

  :doc "a synchronous full projection retires the old batch"
  (niwa-batch-test--with-history
    (let ((expected (buffer-substring-no-properties (point-min) (point-max))))
      (niwa-batch-test--start-projection view-buf)
      (let ((old niwa-view-render--batch))
        (niwa-view--full-rerender)
        (should-not niwa-view-render--batch)
        (niwa-view-render--batch-step view-buf old)
        (should (equal expected (buffer-substring-no-properties (point-min) (point-max)))))))
  :doc "other writers see a complete projection and retain newer draft edits"
  (niwa-batch-test--with-history
    (niwa-batch-test--start-projection view-buf)
    (niwa-view-composer-insert " new edit")
    (niwa-view-render-mutate
     'test-reader
     (lambda ()
       (should-not niwa-view-render--batch)
       (should-not (string-search "Loading conversation turn" (buffer-string)))
       (should (string-search "Response 0" (buffer-string)))))
    (should (equal "> draft\nsecond line new edit" (niwa-view-composer-draft-text nil t)))))

(niwa-deftest niwa-view--flush-scheduled-render/batched ()
  ,test
  (test)
  :doc "the normal scheduler starts a batch and explicit immediate work finishes"
  (niwa-batch-test--with-history
    (let ((niwa-view-rerender-debounce 60))
      (niwa-view-rerender view-buf)
      (cancel-timer niwa-view--render-timer)
      (niwa-view--flush-scheduled-render view-buf)
      (should niwa-view-render--batch)
      (niwa-view--schedule-render 'full data-buf 0)
      (should-not niwa-view-render--batch)
      (should-not (string-search "Loading conversation turn" (buffer-string)))
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t))))))

(niwa-deftest niwa-view-render--priority-turns ()
  ,test
  (test)
  :doc "selects the turn under point"
  (niwa-batch-test--with-history
    (goto-char (point-min)) (search-forward "Response 2")
    (let* ((plan (niwa-view--full-rerender-plan data-buf data-buf view-buf nil))
           (turns (niwa-view-render--priority-turns (plist-get plan :turns))))
      (should (= (length turns) 1))
      (should (eq (plist-get (car turns) :role) 'assistant))
      (should (with-current-buffer data-buf
                (string-search "Response 2" (buffer-substring-no-properties
                                             (plist-get (car turns) :start)
                                             (plist-get (car turns) :end)))))))
  :doc "selects the reply under point when its recorded start drifted into the prompt"
  (niwa-batch-test--with-history
    (goto-char (point-min)) (search-forward "Response 2")
    ;; Prompt text written at the reply's recorded start regroups into the
    ;; prompt, leaving the rendered reply's source starting inside it.
    (with-current-buffer data-buf
      (goto-char (point-min))
      (search-forward "Response 2")
      (goto-char (match-beginning 0))
      (insert "Late prompt line\n"))
    (let* ((plan (niwa-view--full-rerender-plan data-buf data-buf view-buf nil))
           (reply (seq-find (lambda (turn)
                              (with-current-buffer data-buf
                                (string-search "Response 2"
                                               (buffer-substring-no-properties
                                                (plist-get turn :start)
                                                (plist-get turn :end)))))
                            (plist-get plan :turns)))
           (source (get-text-property (point) 'niwa-view-source)))
      (should (< (niwa-view-disclosure-source-start source) (plist-get reply :start)))
      (should (memq reply (niwa-view-render--priority-turns (plist-get plan :turns))))
      (should (memq reply (niwa-view-render--priority-turns
                           (plist-get plan :turns) t))))))

(niwa-deftest niwa-view--group-into-turns/slices ()
  ,test
  (test)
  :doc "a slice boundary preserves lookahead and assistant grouping"
  (niwa-view-test--with-buffers
    (dolist (entry '(("Prompt\n" . nil)
                     ("First response\n" . response)
                     ("\n" . nil)
                     ("Second response\n" . response)
                     ("Next prompt\n" . nil)
                     ("Final response\n" . response)))
      (niwa-view-test--insert-data data-buf (car entry) (cdr entry)))
    (let* ((segments (with-current-buffer data-buf
                       (niwa-transcript-segments (point-min) (point-max))))
           (expected (niwa-view--group-into-turns segments data-buf))
           (state nil)
           (rest segments))
      (while (cdr rest)
        (setq state (niwa-view--group-into-turns
                     (list (car rest)) data-buf state (cadr rest))
              rest (cdr rest)))
      (should (equal expected (niwa-view--group-into-turns rest data-buf state))))))

(niwa-deftest niwa-view-render-batched-full/preparation ()
  ,test
  (test)
  :doc "a scheduled rebuild retains the old display until canonical preparation finishes"
  (niwa-batch-test--with-history
    (let ((before (buffer-substring-no-properties (point-min) (point-max))))
      (niwa-view-render-batched-full)
      (should niwa-view-render--batch)
      (should (eq 'prepare (plist-get niwa-view-render--batch :phase)))
      (should (equal before (buffer-substring-no-properties (point-min) (point-max))))
      (cl-loop repeat 100 while (and niwa-view-render--batch
                                     (eq 'prepare (plist-get niwa-view-render--batch :phase)))
               do (niwa-view-render--batch-step view-buf niwa-view-render--batch))
      (should (eq 'project (plist-get niwa-view-render--batch :phase)))
      (cl-loop repeat 100 while niwa-view-render--batch do
        (niwa-view-render--batch-step view-buf niwa-view-render--batch))
      (should-not niwa-view-render--batch)
      (should (equal before (buffer-substring-no-properties (point-min) (point-max)))))))

(niwa-deftest niwa-view-render-batched-full/fontify-preparation ()
  ,test
  (test)
  :doc "whole-response Markdown work yields before publication and releases its job"
  (niwa-batch-test--with-history
    ;; Fixture rendering may already have populated the real Markdown cache.
    (clrhash niwa-view--response-fontify-cache)
    (setq niwa-view--response-cache-entries 0)
    (let ((before (buffer-substring-no-properties (point-min) (point-max)))
          (started 0) (steps 0) (cancelled 0))
      (cl-letf (((symbol-function 'niwa-view--markdown-fontify-mode)
                 (lambda () 'markdown-ts-mode))
                ((symbol-function 'niwa-view--markdown-fontify-job-start)
                 (lambda (text) (cl-incf started) (cons text 0)))
                ((symbol-function 'niwa-view--markdown-fontify-job-step)
                 (lambda (job _size)
                   (cl-incf steps)
                   (setcdr job (1+ (cdr job)))
                   (>= (cdr job) 2)))
                ((symbol-function 'niwa-view--markdown-fontify-job-result)
                 (lambda (job)
                   (propertize (car job) 'font-lock-face 'bold)))
                ((symbol-function 'niwa-view--markdown-fontify-job-cancel)
                 (lambda (_job) (cl-incf cancelled))))
        (niwa-view-render-batched-full)
        (cl-loop repeat 100 while (and niwa-view-render--batch
                                       (eq 'prepare (plist-get niwa-view-render--batch :phase)))
                 do (progn
                      (should (equal before (buffer-substring-no-properties (point-min) (point-max)))))
                      (niwa-view-render--batch-step view-buf niwa-view-render--batch)))
        (should (eq 'project (plist-get niwa-view-render--batch :phase)))
        (should (> started 0))
        (should (>= steps (* 2 started)))
        (should (= started cancelled))
        (should (> (hash-table-count (plist-get niwa-view-render--batch :fontified)) 0))
        (cl-loop repeat 100 while niwa-view-render--batch do
          (niwa-view-render--batch-step view-buf niwa-view-render--batch))
        (should (equal before (buffer-substring-no-properties (point-min) (point-max))))))
  :doc "a source edit cancels an unfinished private Markdown job"
  (niwa-batch-test--with-history
    (clrhash niwa-view--response-fontify-cache)
    (setq niwa-view--response-cache-entries 0)
    (let (cancelled)
      (cl-letf (((symbol-function 'niwa-view--markdown-fontify-mode)
                 (lambda () 'markdown-ts-mode))
                ((symbol-function 'niwa-view--markdown-fontify-job-start)
                 (lambda (text) (list text)))
                ((symbol-function 'niwa-view--markdown-fontify-job-step)
                 (lambda (&rest _) nil))
                ((symbol-function 'niwa-view--markdown-fontify-job-cancel)
                 (lambda (job) (setq cancelled job))))
        (niwa-view-render-batched-full)
        (cl-loop repeat 100 until (plist-get niwa-view-render--batch :fontify)
                 do (niwa-view-render--batch-step view-buf niwa-view-render--batch))
        (should (plist-get niwa-view-render--batch :fontify))
        (should (zerop (hash-table-count niwa-view--response-fontify-cache)))
        (with-current-buffer data-buf
          (goto-char (point-max)) (insert "edited"))
        (niwa-view-render--batch-step view-buf niwa-view-render--batch)
        (should cancelled)
        (should (zerop (hash-table-count niwa-view--response-fontify-cache)))
        (should (eq 'prepare (plist-get niwa-view-render--batch :phase)))))))

(niwa-deftest niwa-view-render-batched-full/markdown-snapshot ()
  ,test
  (test)
  :doc "sync and batch probe grammars once and a new projection sees installation"
  (dolist (batched '(nil t))
    (niwa-batch-test--with-history
      ;; Each availability scenario starts cold, regardless of host grammars.
      (clrhash niwa-view--response-fontify-cache)
      (setq niwa-view--response-cache-entries 0)
      (let ((available nil) (probes 0) (starts 0)
            (start (symbol-function 'niwa-view--markdown-fontify-job-start)))
        (cl-letf (((symbol-function 'treesit-language-available-p)
                   (lambda (_language &rest _) (cl-incf probes) available))
                  ((symbol-function 'niwa-view--fontify-as)
                   (lambda (text _mode) text))
                  ((symbol-function 'niwa-view--markdown-fontify-setup)
                   (lambda (buffer _mode)
                     (with-current-buffer buffer (fundamental-mode))))
                  ((symbol-function 'niwa-view--markdown-fontify-job-start)
                   (lambda (text) (cl-incf starts) (funcall start text))))
          (dotimes (round 2)
            (setq probes 0)
            (if batched
                (progn
                  (niwa-view-render-batched-full)
                  ;; Availability changes between preparation callbacks must not
                  ;; change this job's key or publication mode mid-projection.
                  (setq available t)
                  (cl-loop repeat 150 while niwa-view-render--batch do
                           (niwa-view-render--batch-step view-buf niwa-view-render--batch))
                  (should-not niwa-view-render--batch))
              (niwa-view--full-rerender))
            (should (= probes (if (zerop round) 1 2)))
            (when (and batched (zerop round)) (should (zerop starts)))
            (setq available t))
          (when batched (should (= starts 6)))
          (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))
          (should (= (+ (niwa-view-composer-draft-start) 4)
                     (with-current-buffer (niwa-view-composer-buffer) (point)))))))))

(niwa-deftest niwa-view-render-batched-full/fork-index ()
  ,test
  (test)
  :doc "sync and deferred batch headers share one restricted fork-point scan"
  (dolist (batched '(nil t))
    (niwa-batch-test--with-history
      (let ((session (niwa-session--create :session-id "source" :save-path "/tmp/source/"))
            (calls 0)
            (discover (symbol-function 'niwa-session-artifacts-fork-point-spans)))
        (with-current-buffer data-buf
          (setq-local niwa--session session)
          (goto-char (point-max))
          (insert (niwa--format-hook-audit-record
                   '(:type fork-point :fork-point-id "last-response"))))
        (setq-local niwa--session session)
        (cl-letf (((symbol-function 'niwa-session-artifacts-fork-point-spans)
                   (lambda (data) (cl-incf calls) (funcall discover data)))
                  ((symbol-function 'niwa-session-persistence-conversation-variants)
                   (lambda (_session id &optional _sessions)
                     (should (equal "last-response" id))
                     '((:variant-origin source :summary (:session-id "source"))
                       (:variant-origin conversation :summary (:session-id "child"))))))
          (if batched
              (progn
                (niwa-view-render-batched-full)
                (cl-loop repeat 150 while niwa-view-render--batch do
                         (niwa-view-render--batch-step view-buf niwa-view-render--batch))
                (should-not niwa-view-render--batch))
            (niwa-view--full-rerender))
          (should (= calls 1))
          (should (string-search "[⇆ Source · 2 variants]" (buffer-string)))
          (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))
          (should (= (+ (niwa-view-composer-draft-start) 4)
                     (with-current-buffer (niwa-view-composer-buffer) (point)))))))))

(niwa-deftest niwa-view-render-batched-full/response-promotion ()
  ,test
  (test)
  :doc "cold batch-only Markdown output survives the job and skips the next preparation"
  (dolist (capacity '(256 2))
    (niwa-batch-test--with-history
      (let ((starts 0) (niwa-view-render-cache-max-entries capacity))
        (clrhash niwa-view--response-fontify-cache)
        (setq niwa-view--response-cache-entries 0)
        (cl-letf (((symbol-function 'niwa-view--markdown-fontify-mode)
                   (lambda () 'markdown-ts-mode))
                  ((symbol-function 'niwa-view--markdown-fontify-job-start)
                   (lambda (text) (cl-incf starts) (list text)))
                  ((symbol-function 'niwa-view--markdown-fontify-job-step)
                   (lambda (&rest _) t))
                  ((symbol-function 'niwa-view--markdown-fontify-job-result)
                   (lambda (job) (propertize (car job) 'font-lock-face 'bold)))
                  ((symbol-function 'niwa-view--markdown-fontify-job-cancel) #'ignore))
          (dotimes (_ (if (= capacity 256) 2 1))
            (niwa-view-render-batched-full)
            (cl-loop repeat 150 while niwa-view-render--batch do
                     (niwa-view-render--batch-step view-buf niwa-view-render--batch)
                     (should (<= (hash-table-count niwa-view--response-fontify-cache) capacity))
                     (should (<= niwa-view--response-cache-entries capacity)))
            (should-not niwa-view-render--batch)
            (should (= starts 6))
            (should (= (hash-table-count niwa-view--response-fontify-cache)
                       niwa-view--response-cache-entries))
            (save-excursion
              (goto-char (point-min)) (search-forward "Response 5")
              (should (eq 'bold (get-text-property (1- (point)) 'font-lock-face))))
            (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))
            (should (= (+ (niwa-view-composer-draft-start) 4)
                       (with-current-buffer (niwa-view-composer-buffer) (point))))))))))

(niwa-deftest niwa-view-render--plan-tool-step ()
  ,test
  (test)
  :doc "preparation and publication request the same merged tool-audit tuple"
  (niwa-view-test--with-buffers
    (niwa-view-test--insert-data data-buf "Prompt\n" nil)
    (niwa-view-test--insert-data
     data-buf "(:name \"Unknown\" :args nil)\nFirst result.\n" '(tool . "one"))
    (niwa-view-test--insert-data
     data-buf (niwa--format-hook-audit-record
               '(:type tool-hook :phase post-tool :message "Audit"))
     'niwa-hook-audit)
    (niwa-view-test--insert-data data-buf "Remaining result.\n" '(tool . "one"))
    (niwa-view-test--insert-data data-buf "Done.\n" 'response)
    (with-current-buffer view-buf
      (niwa-view--full-rerender)
      (niwa-view-test--insert-composer-draft "> draft\nsecond line" 4)
      (let ((original (symbol-function 'niwa-view--tool-segment-entry))
            prepared published (phase 'prepare))
        (cl-letf (((symbol-function 'niwa-view--tool-segment-entry)
                   (lambda (segment data)
                     (if (eq phase 'prepare) (push segment prepared) (push segment published))
                     (funcall original segment data))))
          (niwa-view-render-batched-full)
          (cl-loop repeat 150
                   until (eq 'finish (plist-get niwa-view-render--batch :prepare-stage))
                   do (niwa-view-render--batch-step view-buf niwa-view-render--batch))
          (setq phase 'publish)
          (cl-loop repeat 150 while niwa-view-render--batch do
                   (niwa-view-render--batch-step view-buf niwa-view-render--batch))
          (should (= (length prepared) 1))
          (should published)
          (should (cl-every (lambda (segment) (equal (car prepared) segment)) published))
          (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))))))
  :doc "an interrupted entry resumes without repeating previously committed entries"
  (niwa-view-test--with-buffers
    (with-current-buffer data-buf (insert (make-string 30 ?x)))
    (let* ((segments '((tool 1 10) (tool 10 20) (tool 20 31)))
           (job (list :data data-buf :view view-buf :plan '(:start 1 :end 31)
                      :tools-turns (list (list :segments segments)) :tools-segments nil
                      :tool-cache (make-hash-table :test 'equal) :prepare-stage 'tools))
           calls)
      (cl-letf (((symbol-function 'niwa-view--tool-segment-entry)
                 (lambda (segment _data)
                   (push segment calls)
                   (when (= (cadr segment) 10) (throw 'interrupt nil)))))
        (catch 'interrupt (niwa-view-render--plan-tool-step job)))
      (should (equal (cdr segments) (plist-get job :tools-segments)))
      (setq calls nil)
      (cl-letf (((symbol-function 'niwa-view--tool-segment-entry)
                 (lambda (segment _data) (push segment calls))))
        (niwa-view-render--plan-tool-step job))
      (should (equal (cdr segments) (nreverse calls)))
      (should (eq 'finish (plist-get job :prepare-stage))))))

(niwa-deftest niwa-view-render-batched-full/newly-remembered-fold ()
  ,test
  (test)
  :doc "publication capture cannot mark a prepared summary-only row as fully expanded"
  (niwa-view-test--with-buffers
    (niwa-view-test--insert-data data-buf "Prompt\n" nil)
    (niwa-view-test--insert-data
     data-buf
     (concat "(:name \"read\" :args (:file_path \"/tmp/remembered.el\"))\n\n"
             (make-string 800 ?x) "\nUntruncated last body line.\n")
     '(tool . "remembered"))
    (niwa-view-test--insert-data data-buf "Done.\n" 'response)
    (with-current-buffer view-buf
      (niwa-view--full-rerender)
      (goto-char (point-min)) (search-forward "read:")
      (niwa-view-toggle-section)
      (should (string-search "Untruncated last body line." (buffer-string)))
      (niwa-view-test--insert-composer-draft "> draft\nsecond line" 4)
      ;; The old view still displays an expanded row.  Only publication's fresh
      ;; capture will remember it, after cold tool preparation chose a summary.
      (niwa-view-disclosure-reset-state)
      (niwa-view-render-batched-full)
      (cl-loop repeat 150 while niwa-view-render--batch do
               (niwa-view-render--batch-step view-buf niwa-view-render--batch))
      (should-not niwa-view-render--batch)
      (should (string-search "Untruncated last body line." (buffer-string)))
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))
      (should (= (+ (niwa-view-composer-draft-start) 4)
                 (with-current-buffer (niwa-view-composer-buffer) (point)))))))

(niwa-deftest niwa-view-render-batched-full/tool-preparation ()
  ,test
  (test)
  :doc "scheduled projection prepares source-backed tool entries before rendering"
  (niwa-batch-test--with-history
    (niwa-view-test--insert-data
     data-buf "(:name \"Unknown\" :args nil)\nTool result.\n" '(tool . "one"))
    (niwa-view--full-rerender)
    (let ((before (buffer-substring-no-properties (point-min) (point-max)))
          (calls 0)
          (entry (symbol-function 'niwa-view--tool-segment-entry)))
      (cl-letf (((symbol-function 'niwa-view--tool-segment-entry)
                 (lambda (&rest args)
                   (cl-incf calls)
                   (apply entry args))))
        (niwa-batch-test--start-projection view-buf)
        (should (> calls 0))
        (should (> (hash-table-count
                    (plist-get niwa-view-render--batch :tool-cache)) 0))
        (cl-loop repeat 100 while niwa-view-render--batch do
          (niwa-view-render--batch-step view-buf niwa-view-render--batch))
        (should (equal before (buffer-substring-no-properties
                               (point-min) (point-max))))))))

(niwa-deftest niwa-view-render--batch-turn ()
  (niwa-batch-test--with-history
    (niwa-batch-test--start-projection view-buf)
    (let* ((job niwa-view-render--batch)
           (entry (car (plist-get job :pending))))
      (niwa-view-render--batch-turn job entry)
      (should (< (nth 1 entry) (nth 2 entry)))
      (should-not (string-search "Loading conversation turn"
                                (buffer-substring (nth 1 entry) (nth 2 entry)))))))

(niwa-deftest niwa-view-render--batch-step ()
  ,test
  (test)
  :doc "one callback consumes exactly one pending turn"
  (niwa-batch-test--with-history
    (niwa-batch-test--start-projection view-buf)
    (let* ((job niwa-view-render--batch)
           (count (length (plist-get job :pending))))
      (niwa-view-render--batch-step view-buf job)
      (should (eq job niwa-view-render--batch))
      (should (= (length (plist-get job :pending)) (1- count)))))
  :doc "obsolete callbacks cannot consume a newer job"
  (niwa-batch-test--with-history
    (niwa-batch-test--start-projection view-buf)
    (let ((old niwa-view-render--batch))
      (niwa-batch-test--start-projection view-buf)
      (let ((current niwa-view-render--batch)
            (before (buffer-string)))
        (niwa-view-render--batch-step view-buf old)
        (should (eq current niwa-view-render--batch))
        (should (equal before (buffer-string))))))
  :doc "source changes retire the plan and eventually project current text"
  (niwa-batch-test--with-history
    (niwa-batch-test--start-projection view-buf)
    (let ((old niwa-view-render--batch))
      (with-current-buffer data-buf
        (goto-char (point-max)) (insert (propertize "Changed source.\n" 'gptel 'response)))
      (niwa-view-render--batch-step view-buf old)
      (should-not (eq old niwa-view-render--batch))
      (cl-loop repeat 30 while niwa-view-render--batch do
        (niwa-view-render--batch-step view-buf niwa-view-render--batch))
      (should (string-search "Changed source." (buffer-string)))
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))))
  :doc "failed batch rolls back its partial insertion and recovers canonically"
  (niwa-batch-test--with-history
    (let ((expected (buffer-substring-no-properties (point-min) (point-max)))
          (render (symbol-function 'niwa-view--render-turn)) failed)
      (niwa-batch-test--start-projection view-buf)
      (cl-letf (((symbol-function 'niwa-view--render-turn)
                 (lambda (&rest args)
                   (if failed (apply render args)
                     (setq failed t)
                     (insert "Partial failed turn")
                     (error "Injected batch failure")))))
        (niwa-view-render--batch-step view-buf niwa-view-render--batch))
      (should-not niwa-view-render--batch)
      (should (equal expected (buffer-substring-no-properties (point-min) (point-max)))))))

(niwa-deftest niwa-view-render-cancel-batch ()
  ,test
  (test)
  :doc "cancellation releases timer and pending source markers"
  (niwa-batch-test--with-history
    (niwa-batch-test--start-projection view-buf)
    (let* ((job niwa-view-render--batch)
           (timer (plist-get job :timer))
           (start (nth 1 (car (plist-get job :pending)))))
      (should (memq timer timer-list))
      (niwa-view-render-cancel-batch)
      (should-not niwa-view-render--batch)
      (should-not (marker-buffer start))
      (should-not (memq timer timer-list))))
  :doc "view death cancels pending callbacks"
  (niwa-batch-test--with-history
    (niwa-batch-test--start-projection view-buf)
    (let ((timer (plist-get niwa-view-render--batch :timer)))
      (kill-buffer view-buf)
      (should-not (memq timer timer-list)))))

(niwa-deftest niwa-view-render-resume-batch ()
  ,test
  (test)
  :doc "focus loss pauses callbacks; focus recovery arms exactly one timer"
  (niwa-batch-test--with-history
    (niwa-batch-test--start-projection view-buf)
    (let* ((job niwa-view-render--batch)
           (pending (length (plist-get job :pending))))
      (cl-letf (((symbol-function 'niwa-view--unattended-p) (lambda (&rest _) t)))
        (niwa-view-render--batch-step view-buf job)
        (niwa-view-render-resume-batch)
        (should-not (plist-get job :timer))
        (should (= pending (length (plist-get job :pending)))))
      (niwa-view-composer-insert " while paused")
      (niwa-view--resume-render-if-attended view-buf)
      (let ((timer (plist-get job :timer)))
        (should (memq timer timer-list))
        (niwa-view-render-resume-batch)
        (should (eq timer (plist-get job :timer))))
      (cl-loop repeat 30 while niwa-view-render--batch do
        (niwa-view-render--batch-step view-buf niwa-view-render--batch))
      (should-not niwa-view-render--batch)
      (should (equal "> draft\nsecond line while paused" (niwa-view-composer-draft-text nil t))))
  :doc "a paused job releases its collection hold until it resumes"
  (niwa-batch-test--with-history
    (let ((holds (make-hash-table :test #'eq)))
      (cl-letf (((symbol-function 'niwa--gc-hold)
                 (lambda (key predicate) (puthash key predicate holds)))
                ((symbol-function 'niwa--gc-release)
                 (lambda (key) (remhash key holds))))
        (niwa-batch-test--start-projection view-buf)
        (let ((job niwa-view-render--batch))
          (should (gethash job holds))
          (cl-letf (((symbol-function 'niwa-view--unattended-p) (lambda (&rest _) t)))
            (niwa-view-render--batch-step view-buf job))
          (should-not (gethash job holds))
          (niwa-view--resume-render-if-attended view-buf)
          (should (gethash job holds))
          (should (funcall (gethash job holds)))
          (niwa-view-render-cancel-batch))))))
  :doc "transport contention postpones a turn without consuming its source"
  (niwa-batch-test--with-history
    (niwa-batch-test--start-projection view-buf)
    (let* ((job niwa-view-render--batch)
           (pending (length (plist-get job :pending))))
      (cl-letf (((symbol-function 'niwa-transport-busy-p) (lambda (&rest _) t)))
        (niwa-view-render--batch-step view-buf job)
        (should (= pending (length (plist-get job :pending))))
        (should (memq (plist-get job :timer) timer-list)))
      (niwa-view-render--batch-step view-buf job)
      (should (= (1- pending) (length (plist-get job :pending)))))))

(niwa-deftest niwa-view-render--start-batch ()
  ,test
  (test)
  :doc "a nested request installs its plan only after the owning writer exits"
  (niwa-batch-test--with-history
    (niwa-view-render-mutate
     'outer
     (lambda ()
       (niwa-view-render-batched-full)
       (should-not niwa-view-render--batch)
       (niwa-view-composer-insert " latest edit")))
    (should niwa-view-render--batch)
    (cl-loop repeat 30 while niwa-view-render--batch do
      (niwa-view-render--batch-step view-buf niwa-view-render--batch))
    (should-not niwa-view-render--batch)
    (should (equal "> draft\nsecond line latest edit" (niwa-view-composer-draft-text nil t))))
  :doc "defers collection during the job and a short grace after it"
  (niwa-batch-test--with-history
    (let (live-p)
      (cl-letf (((symbol-function 'niwa--gc-hold)
                 (lambda (_key predicate) (setq live-p predicate))))
        (niwa-view-render-batched-full))
      (should (funcall live-p))
      (let ((job niwa-view-render--batch))
        (niwa-view-render-cancel-batch)
        ;; The finished job keeps its hold through the grace period.
        (should (funcall live-p))
        (setf (plist-get job :settled-until) (1- (float-time)))
        (should-not (funcall live-p)))))
  :doc "a queued writer after batch installation sees complete history"
  (niwa-batch-test--with-history
    (niwa-view-render-mutate
     'outer
     (lambda ()
       (niwa-view-render-batched-full)
       (niwa-view-render-mutate
        'later
        (lambda ()
          (should-not niwa-view-render--batch)
          (should-not (string-search "Loading conversation turn" (buffer-string)))
          (should (string-search "Response 0" (buffer-string)))))))
    (should-not niwa-view-render--batch))
  :doc "mouse release of a held elapsed tick does not finish staged history"
  (niwa-batch-test--with-history
    (niwa-batch-test--start-projection view-buf)
    (let* ((job niwa-view-render--batch)
           (pending (length (plist-get job :pending)))
           ticked)
      (let ((track-mouse 'drag-tracking))
        (niwa-view-render-mutate 'elapsed-tick (lambda () (setq ticked t)))
        (should-not ticked))
      (let ((track-mouse nil))
        (niwa-view-render--resume-after-mouse view-buf))
      (should ticked)
      (should (eq job niwa-view-render--batch))
      (should (= pending (length (plist-get job :pending))))))
  :doc "failure while installing priority turns releases work and restores the view"
  (niwa-batch-test--with-history
    (let ((before (buffer-substring-no-properties (point-min) (point-max))) job)
      (cl-letf (((symbol-function 'niwa-view-render--batch-turn)
                 (lambda (current _entry)
                   (setq job current)
                   (error "Injected initial failure"))))
        (niwa-view-render-batched-full)
        (cl-loop repeat 100 while niwa-view-render--batch do
          (niwa-view-render--batch-step view-buf niwa-view-render--batch)))
      (should job)
      (should-not niwa-view-render--batch)
      (dolist (entry (plist-get job :pending))
        (should-not (marker-buffer (nth 1 entry)))
        (should-not (marker-buffer (nth 2 entry))))
      (should (equal before (buffer-substring-no-properties (point-min) (point-max)))))))

(niwa-deftest niwa-view-render-batched-full/disclosures ()
  ,test
  (test)
  :doc "expanded tool bodies and manually folded turns survive all callbacks"
  (niwa-view-test--with-buffers
    (niwa-view-test--insert-data data-buf "Prompt\n" nil)
    (niwa-view-test--insert-data
     data-buf "(:name \"Unknown\" :args nil)\nBody retained on expansion.\n" '(tool . "one"))
    (dotimes (index 4)
      (niwa-view-test--insert-data data-buf (format "Prompt %d\n" index) nil)
      (niwa-view-test--insert-data data-buf (format "Response %d\n" index) 'response))
    (with-current-buffer view-buf
      (niwa-view--full-rerender)
      (goto-char (point-min)) (search-forward "Unknown")
      (niwa-view-toggle-section)
      (should (string-search "Body retained on expansion" (buffer-string)))
      (goto-char (point-min)) (search-forward "Response 1")
      (search-backward "Assistant")
      (niwa-view-toggle-section)
      (let ((expected (buffer-substring-no-properties (point-min) (point-max))))
        (goto-char (point-max))
        (niwa-batch-test--start-projection view-buf)
        (cl-loop repeat 30 while niwa-view-render--batch do
          (niwa-view-render--batch-step view-buf niwa-view-render--batch))
        (should-not niwa-view-render--batch)
        (should (equal expected (buffer-substring-no-properties (point-min) (point-max))))))))

(niwa-deftest niwa-view-render--batch-step/reentry
  (:doc "a timer queued inside a writer consumes its entry only after ownership transfers")
  (niwa-batch-test--with-history
    (niwa-batch-test--start-projection view-buf)
    (let* ((job niwa-view-render--batch)
           (count (length (plist-get job :pending))))
      (niwa-view-render-mutate
       'full-batch
       (lambda ()
         (niwa-view-render--batch-step view-buf job)
         (should (= count (length (plist-get job :pending))))))
      (should (= (1- count) (length (plist-get job :pending)))))))

(niwa-deftest niwa-view-render--priority-turns/visible-queue
  (:doc "renders prompts, reader anchors and every visible response at publication")
  (niwa-batch-test--with-history
    (save-window-excursion
      (set-window-buffer (selected-window) view-buf)
      (goto-char (point-min)) (search-forward "Response 1")
      (set-window-start (selected-window) (line-beginning-position) t)
      (let ((end (save-excursion (search-forward "Response 4") (point))))
        (cl-letf (((symbol-function 'window-end) (lambda (&rest _) end)))
          (let* ((plan (niwa-view--full-rerender-plan data-buf data-buf view-buf nil))
                 (turns (plist-get plan :turns)))
            (should (> (length (niwa-view-render--priority-turns turns))
                       (length (niwa-view-render--priority-turns turns t)))))
          (niwa-view-render-batched-full)))
      (cl-loop repeat 100 while (and niwa-view-render--batch
                                     (eq 'prepare (plist-get niwa-view-render--batch :phase)))
               do (niwa-view-render--batch-step view-buf niwa-view-render--batch))
      (should niwa-view-render--batch)
      (dolist (visible '("Response 1" "Response 2" "Response 3" "Response 4"))
        (should (string-search visible (buffer-string))))
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))
      (dolist (entry (plist-get niwa-view-render--batch :pending))
        (should-not (with-current-buffer data-buf
                      (string-match-p
                       "Response [1-4]"
                       (buffer-substring-no-properties
                        (plist-get (car entry) :start)
                        (plist-get (car entry) :end)))))))))

(defun niwa-batch-test--turn-ids ()
  "Return rendered turn ids before the prompt boundary, in buffer order."
  (let ((pos (point-min)) (limit (niwa-view-transcript-tail)) ids)
    (while (< pos limit)
      (when-let* ((id (get-text-property pos 'niwa-view-turn-id)))
        (unless (eq id (car ids)) (push id ids)))
      (setq pos (or (next-single-property-change pos 'niwa-view-turn-id nil limit)
                    limit)))
    (nreverse ids)))

(defun niwa-batch-test--append-fork-record (data-buf)
  "Append a settled fork-point record to DATA-BUF as a save does."
  (with-current-buffer data-buf
    (save-excursion
      (goto-char (point-max))
      (insert (niwa--format-hook-audit-record
               (list :type 'fork-point :fork-point-id "fp-test" :segment 1
                     :turn 6 :file-turn 6 :cum-turn 6 :captured-file-turn 6))))))

(defun niwa-batch-test--stream-background-turn (data-buf view-buf prompt reply)
  "Stream a background turn for PROMPT answered by REPLY.
The prompt enters DATA-BUF and VIEW-BUF the way a wake's does: the view
echoes it as a live prompt block without a turn context."
  (let ((data-turn-start
         (with-current-buffer data-buf
           (goto-char (point-max))
           (niwa--insert-user-turn prompt)
           (copy-marker (point) nil))))
    (with-current-buffer view-buf
      (niwa-view--begin-external-turn prompt data-turn-start))
    (niwa-view-test--insert-data data-buf reply 'response)
    (niwa-view-render-live-update data-buf)
    (with-current-buffer view-buf
      (niwa-view-stream-stop))))

(defun niwa-batch-test--insert-summary (data-buf body)
  "Insert a compaction summary with BODY into DATA-BUF."
  (with-current-buffer data-buf
    (goto-char (point-max))
    (let ((start (point)))
      (insert "#+begin_summary niwa-role=compaction-summary\n")
      (put-text-property start (point) 'gptel 'ignore))
    (insert body)
    (let ((start (point)))
      (insert "#+end_summary\n")
      (put-text-property start (point) 'gptel 'ignore))))

(defun niwa-batch-test--rewrite-summary-end (data-buf text)
  "Rewrite DATA-BUF's summary end with TEXT before its closing line.
Markers at the old end stay where the deletion began."
  (with-current-buffer data-buf
    (goto-char (point-min))
    (search-forward "#+end_summary\n")
    (let ((end-start (match-beginning 0)))
      (delete-region end-start (point))
      (goto-char end-start)
      (insert text)
      (let ((start (point)))
        (insert "#+end_summary\n")
        (put-text-property start (point) 'gptel 'ignore)))))

(defun niwa-batch-test--refresh-compacted-reply (data-buf view-buf change)
  "Refresh VIEW-BUF's compacted first reply after CHANGE; return non-nil on fallback.
DATA-BUF holds a summary, a turn-start hook audit and the reply.  CHANGE
runs after the full projection.  An accepted refresh must equal a full
projection."
  (with-current-buffer data-buf
    (goto-char (point-max))
    (insert (niwa--format-hook-audit-record
             '(:type injected-reminders :phase turn-start
               :items ((:type context-environment :body "Context"))))))
  (niwa-view-test--insert-data data-buf "Reply 0.\n" 'response)
  (with-current-buffer view-buf
    (niwa-view--full-rerender)
    (niwa-view-test--insert-composer-draft "> draft\nsecond line" 4)
    (funcall change)
    (let (full)
      (niwa-batch-test--append-fork-record data-buf)
      (cl-letf (((symbol-function 'niwa-view-rerender)
                 (lambda (&rest _) (setq full t))))
        (niwa-view-render-refresh-latest-turn data-buf))
      (let ((refreshed (buffer-substring-no-properties (point-min) (point-max))))
        (should (string-search "Reply 0." refreshed))
        (unless full
          (niwa-view--full-rerender)
          (should (equal (buffer-substring-no-properties (point-min) (point-max))
                         refreshed))))
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))
      full)))

(niwa-deftest niwa-view-render-refresh-latest-turn ()
  ,test
  (test)
  :doc "re-renders only the newest turn so its source covers appended metadata"
  (niwa-batch-test--with-history
    (let ((text (buffer-substring-no-properties (point-min) (point-max)))
          (ids (niwa-batch-test--turn-ids))
          full)
      (niwa-batch-test--append-fork-record data-buf)
      (cl-letf (((symbol-function 'niwa-view-rerender)
                 (lambda (&rest _) (setq full t))))
        (niwa-view-render-refresh-latest-turn data-buf))
      (should-not full)
      (should-not niwa-view-render--batch)
      (should (equal text (buffer-substring-no-properties (point-min) (point-max))))
      ;; Earlier turns keep their rendered text; the newest keeps its identity.
      (should (equal ids (niwa-batch-test--turn-ids)))
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))
      (should (= (+ (niwa-view-composer-draft-start) 4)
                 (with-current-buffer (niwa-view-composer-buffer) (point))))
      (goto-char (point-min))
      (search-forward "Response 5")
      (let* ((turn-start (car (niwa-view-disclosure-section-bounds
                               'niwa-view-turn-id)))
             (source (get-text-property turn-start 'niwa-view-source)))
        (should (= (cdr source) (with-current-buffer data-buf (point-max)))))))
  :doc "redraws the prompt when its context was written at the reply's recorded start"
  (niwa-batch-test--with-history
    (let (full)
      ;; Claude Code writes acknowledged prompt context where the view
      ;; already recorded the reply's start.
      (with-current-buffer data-buf
        ;; A real prompt follows the previous reply after a blank line.
        (save-excursion
          (goto-char (point-max))
          (search-backward "Prompt 5")
          (insert "\n"))
        (let ((reply (save-excursion
                       (goto-char (point-max))
                       (search-backward "Response 5")
                       (copy-marker (point)))))
          (niwa--insert-user-role-block-at-marker
           (niwa--format-hook-audit-record
            '(:type injected-reminders :phase turn-start
              :items ((:type context-environment :body "Late context"))))
           reply)
          (set-marker reply nil)))
      (niwa-batch-test--append-fork-record data-buf)
      (cl-letf (((symbol-function 'niwa-view-rerender)
                 (lambda (&rest _) (setq full t))))
        (niwa-view-render-refresh-latest-turn data-buf))
      (should-not full)
      (should-not niwa-view-render--batch)
      (let ((refreshed (buffer-substring-no-properties (point-min) (point-max))))
        (niwa-view--full-rerender)
        (should (equal (buffer-substring-no-properties (point-min) (point-max))
                       refreshed)))
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))))
  :doc "redraws earlier turns when a record was appended before the newest prompt"
  (niwa-batch-test--with-history
    (let (full)
      ;; The previous reply's fork-point record can land after the next
      ;; prompt was rendered, shifting that prompt and its reply.
      (with-current-buffer data-buf
        (save-excursion
          (goto-char (point-max))
          (search-backward "Prompt 5")
          (insert (niwa--format-hook-audit-record
                   (list :type 'fork-point :fork-point-id "fp-late" :segment 1
                         :turn 5 :file-turn 5 :cum-turn 5 :captured-file-turn 5)))))
      (niwa-batch-test--append-fork-record data-buf)
      (cl-letf (((symbol-function 'niwa-view-rerender)
                 (lambda (&rest _) (setq full t))))
        (niwa-view-render-refresh-latest-turn data-buf))
      (should-not full)
      (let ((refreshed (buffer-substring-no-properties (point-min) (point-max))))
        (niwa-view--full-rerender)
        (should (equal (buffer-substring-no-properties (point-min) (point-max))
                       refreshed)))
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))))
  :doc "follows the newest turn when earlier history grew after rendering"
  (niwa-batch-test--with-history
    (let (full)
      ;; A record written into earlier history moves every later turn.
      (with-current-buffer data-buf
        (save-excursion
          (goto-char (point-min))
          (search-forward "Response 2 with target text.")
          (insert (niwa--format-hook-audit-record
                   (list :type 'fork-point :fork-point-id "fp-early" :segment 1
                         :turn 2 :file-turn 2 :cum-turn 2 :captured-file-turn 2)))))
      (niwa-batch-test--append-fork-record data-buf)
      (cl-letf (((symbol-function 'niwa-view-rerender)
                 (lambda (&rest _) (setq full t))))
        (niwa-view-render-refresh-latest-turn data-buf))
      (should-not full)
      (let ((refreshed (buffer-substring-no-properties
                        (niwa-view-render--last-turn-position) (point-max))))
        (niwa-view--full-rerender)
        (should (equal (buffer-substring-no-properties
                        (niwa-view-render--last-turn-position) (point-max))
                       refreshed)))
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))))
  :doc "adds the turns that regrouping found after the newest rendered turn"
  (niwa-batch-test--with-history
    (let ((id (progn (goto-char (point-min))
                     (search-forward "Response 5")
                     (get-text-property (point) 'niwa-view-turn-id)))
          full)
      ;; A message that starts a turn on its own, and the reply to it.
      (niwa-view-test--insert-data data-buf "\nPrompt 6\n" nil)
      (niwa-view-test--insert-data data-buf "Response 6.\n" 'response)
      (cl-letf (((symbol-function 'niwa-view-rerender)
                 (lambda (&rest _) (setq full t))))
        (niwa-view-render-refresh-latest-turn data-buf))
      (should-not full)
      (goto-char (point-min))
      (search-forward "Response 5")
      (should (eq id (get-text-property (point) 'niwa-view-turn-id)))
      (search-forward "Prompt 6")
      (should-not (eq id (get-text-property (point) 'niwa-view-turn-id)))
      (let ((refreshed (buffer-substring-no-properties (point-min) (point-max))))
        (niwa-view--full-rerender)
        (should (equal (buffer-substring-no-properties (point-min) (point-max))
                       refreshed)))
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))))
  :doc "splits a background-started turn whose prompt context arrived later"
  (niwa-batch-test--with-history
    (let (full roles)
      ;; A background message starts a streamed turn of its own.
      (niwa-view-stream-begin-turn
       (niwa-view-transcript-tail-marker)
       (with-current-buffer data-buf (copy-marker (point-max))))
      (niwa-view-test--insert-data
       data-buf
       "<agent-message type=\"MONITOR\" sender=\"/root\" recipient=\"/root\">\nevent\n</agent-message>\n"
       nil)
      (niwa-view-test--insert-data data-buf "Wake reply.\n" 'response)
      (niwa-view-render-live-update data-buf)
      (niwa-view-stream-stop)
      (setq roles (mapcar (lambda (pos)
                            (plist-get (plist-get (get-text-property
                                                   pos 'niwa-view-turn-context)
                                                  :turn)
                                       :role))
                          (niwa-view-render--last-turn-positions 2)))
      (should (equal '(assistant assistant) roles))
      ;; The engine then writes the wake's prompt context at that turn's
      ;; start, which regroups it into a prompt of its own.
      (with-current-buffer data-buf
        (let ((wake (save-excursion
                      (goto-char (point-max))
                      (search-backward "<agent-message")
                      (copy-marker (point)))))
          (niwa--insert-user-role-block-at-marker
           (concat "Background work has reported.\n"
                   (niwa--format-hook-audit-record
                    '(:type injected-reminders :phase turn-start
                      :items ((:type context-environment :body "Wake context")))))
           wake)
          (set-marker wake nil)))
      (niwa-batch-test--append-fork-record data-buf)
      (cl-letf (((symbol-function 'niwa-view-rerender)
                 (lambda (&rest _) (setq full t))))
        (niwa-view-render-refresh-latest-turn data-buf))
      (should-not full)
      (let ((refreshed (buffer-substring-no-properties (point-min) (point-max))))
        (should (string-search "Background work has reported." refreshed))
        (niwa-view--full-rerender)
        (should (equal (buffer-substring-no-properties (point-min) (point-max))
                       refreshed)))
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))))
  :doc "redraws stacked background turns whose prompts the view echoed live"
  (niwa-batch-test--with-history
    (let (full)
      (niwa-batch-test--stream-background-turn
       data-buf view-buf "Background work has reported." "Wake reply 1.\n")
      ;; The first wake's turn end appended metadata the view never redrew.
      (niwa-batch-test--append-fork-record data-buf)
      (niwa-batch-test--stream-background-turn
       data-buf view-buf "Background work has reported again." "Wake reply 2.\n")
      (niwa-batch-test--append-fork-record data-buf)
      (cl-letf (((symbol-function 'niwa-view-rerender)
                 (lambda (&rest _) (setq full t))))
        (niwa-view-render-refresh-latest-turn data-buf))
      (should-not full)
      (let ((refreshed (buffer-substring-no-properties (point-min) (point-max))))
        (should (string-search "Wake reply 2." refreshed))
        (niwa-view--full-rerender)
        (should (equal (buffer-substring-no-properties (point-min) (point-max))
                       refreshed)))
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))))
  :doc "keeps the status and interaction zones below the redrawn history"
  (niwa-batch-test--with-history
    (let (full)
      (niwa-batch-test--stream-background-turn
       data-buf view-buf "Background work has reported." "Wake reply.\n")
      ;; Tasks and a pending approval are on display when the turn ends.
      (niwa-view-zone-reconcile
       'status niwa-view--status-marker niwa-view--interaction-marker
       (list (list :namespace 'status :id 'tasks :body "STATUS-ROW")))
      (niwa-view-zone-reconcile
       'interaction niwa-view--interaction-marker (niwa-view-transcript-tail-marker)
       (list (list :namespace 'interaction :id 'card :body "INTERACTION-CARD")))
      (niwa-batch-test--append-fork-record data-buf)
      (cl-letf (((symbol-function 'niwa-view-rerender)
                 (lambda (&rest _) (setq full t))))
        (niwa-view-render-refresh-latest-turn data-buf))
      (should-not full)
      (let ((text (buffer-substring-no-properties (point-min) (point-max))))
        (should (string-search "STATUS-ROW" text))
        (should (string-search "INTERACTION-CARD" text))
        ;; The redrawn history stays above both zones.
        (should (< (string-search "Wake reply." text)
                   (string-search "STATUS-ROW" text)
                   (string-search "INTERACTION-CARD" text))))
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))))
  :doc "falls back when the history boundary lies inside the newest turn"
  (niwa-batch-test--with-history
    (let ((before (buffer-substring-no-properties (point-min) (point-max)))
          full)
      (niwa-batch-test--append-fork-record data-buf)
      (save-excursion
        (goto-char (point-min))
        (search-forward "Response 5")
        (set-marker niwa-view--status-marker (point)))
      (cl-letf (((symbol-function 'niwa-view-rerender)
                 (lambda (&rest _) (setq full t))))
        (niwa-view-render-refresh-latest-turn data-buf))
      (should full)
      (should (equal before (buffer-substring-no-properties (point-min) (point-max))))))
  :doc "redraws a conversation whose only rendered turns are live replies"
  (niwa-view-test--with-buffers
    (with-current-buffer view-buf
      (niwa-view--full-rerender)
      (niwa-view-test--insert-composer-draft "> draft\nsecond line" 4)
      (let (full)
        (dolist (index '(1 2))
          (niwa-batch-test--stream-background-turn
           data-buf view-buf (format "Prompt %d" index)
           (format "Reply %d.\n" index))
          (niwa-batch-test--append-fork-record data-buf)
          (cl-letf (((symbol-function 'niwa-view-rerender)
                     (lambda (&rest _) (setq full t))))
            (niwa-view-render-refresh-latest-turn data-buf))
          (should-not full))
        (let ((refreshed (buffer-substring-no-properties (point-min) (point-max))))
          (niwa-view--full-rerender)
          (should (equal (buffer-substring-no-properties (point-min) (point-max))
                         refreshed)))
        (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t))))))
  :doc "keeps the compaction row above a live prompt it redraws"
  (niwa-view-test--with-buffers
    (with-current-buffer data-buf
      (let ((start (point)))
        (insert "#+begin_summary niwa-role=compaction-summary\n")
        (put-text-property start (point) 'gptel 'ignore))
      (insert "Earlier work, summarized.\n")
      (let ((start (point)))
        (insert "#+end_summary\n\n")
        (put-text-property start (point) 'gptel 'ignore)))
    (with-current-buffer view-buf
      (niwa-view--full-rerender)
      (niwa-view-test--insert-composer-draft "> draft\nsecond line" 4)
      (let (full)
        (niwa-batch-test--stream-background-turn
         data-buf view-buf "Prompt 1" "Reply 1.\n")
        (niwa-batch-test--append-fork-record data-buf)
        (cl-letf (((symbol-function 'niwa-view-rerender)
                   (lambda (&rest _) (setq full t))))
          (niwa-view-render-refresh-latest-turn data-buf))
        (should-not full)
        (let ((refreshed (buffer-substring-no-properties (point-min) (point-max))))
          (should (string-search "conversation compacted" refreshed))
          (niwa-view--full-rerender)
          (should (equal (buffer-substring-no-properties (point-min) (point-max))
                         refreshed)))
        (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t))))))
  :doc "leaves history before the view's transcript start out of the redraw"
  (niwa-view-test--with-buffers
    (niwa-view-test--insert-data data-buf "Inherited prompt\n" nil)
    (with-current-buffer view-buf
      (setq-local niwa-view--transcript-start
                  (with-current-buffer data-buf (copy-marker (point-max) nil)))
      (niwa-view--full-rerender)
      (niwa-view-test--insert-composer-draft "> draft\nsecond line" 4)
      (let (full)
        (niwa-batch-test--stream-background-turn
         data-buf view-buf "Prompt 1" "Reply 1.\n")
        (niwa-batch-test--append-fork-record data-buf)
        (cl-letf (((symbol-function 'niwa-view-rerender)
                   (lambda (&rest _) (setq full t))))
          (niwa-view-render-refresh-latest-turn data-buf))
        (let ((refreshed (buffer-substring-no-properties (point-min) (point-max))))
          (should-not (string-search "Inherited prompt" refreshed))
          (unless full
            (niwa-view--full-rerender)
            (should (equal (buffer-substring-no-properties (point-min) (point-max))
                           refreshed))))
        (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t))))))
  :doc "redraws a compacted conversation whose transcript starts with a reply"
  (niwa-view-test--with-buffers
    ;; Compaction leaves a summary that regroups into no prompt of its own.
    (niwa-view-test--insert-data data-buf "Reply 0.\n" 'response)
    (with-current-buffer view-buf
      (niwa-view--full-rerender)
      (niwa-view-test--insert-composer-draft "> draft\nsecond line" 4)
      (let (full)
        (niwa-batch-test--append-fork-record data-buf)
        (cl-letf (((symbol-function 'niwa-view-rerender)
                   (lambda (&rest _) (setq full t))))
          (niwa-view-render-refresh-latest-turn data-buf))
        (should-not full)
        (let ((refreshed (buffer-substring-no-properties (point-min) (point-max))))
          (should (string-search "Reply 0." refreshed))
          (niwa-view--full-rerender)
          (should (equal (buffer-substring-no-properties (point-min) (point-max))
                         refreshed)))
        (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t))))))
  :doc "redraws a first reply whose prompt grew at the reply's recorded start"
  (niwa-view-test--with-buffers
    (with-current-buffer view-buf
      (niwa-view--full-rerender)
      (niwa-view-test--insert-composer-draft "> draft\nsecond line" 4)
      (let (full)
        (niwa-batch-test--stream-background-turn
         data-buf view-buf "Prompt 1" "Reply 1.\n")
        ;; Codex grows the prompt where the view recorded the reply's start,
        ;; so the only rendered turn's start now lies inside the prompt.
        (with-current-buffer data-buf
          (let ((reply (save-excursion
                         (goto-char (point-max))
                         (search-backward "Reply 1.")
                         (copy-marker (point)))))
            (niwa--insert-user-role-block-at-marker
             (niwa--format-hook-audit-record
              '(:type injected-reminders :phase turn-start
                :items ((:type context-environment :body "Late context"))))
             reply)
            (set-marker reply nil)))
        (niwa-batch-test--append-fork-record data-buf)
        (cl-letf (((symbol-function 'niwa-view-rerender)
                   (lambda (&rest _) (setq full t))))
          (niwa-view-render-refresh-latest-turn data-buf))
        (should-not full)
        (let ((refreshed (buffer-substring-no-properties (point-min) (point-max))))
          (niwa-view--full-rerender)
          (should (equal (buffer-substring-no-properties (point-min) (point-max))
                         refreshed)))
        (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t))))))
  :doc "redraws a compacted first reply whose start fell into the summary"
  ;; The summary's end is rewritten after the reply was drawn.  The reply's
  ;; start marker stays where the deletion began, inside the summary that a
  ;; full projection skips; the collapsed row shows only its header.
  (niwa-view-test--with-buffers
    (niwa-batch-test--insert-summary data-buf "Earlier work, summarized.\n\n")
    (niwa-view-test--insert-data data-buf "Reply 0.\n" 'response)
    (with-current-buffer view-buf
      (niwa-view--full-rerender)
      (niwa-view-test--insert-composer-draft "> draft\nsecond line" 4)
      (let (full)
        (niwa-batch-test--rewrite-summary-end data-buf "Resume from the board.\n")
        (niwa-batch-test--append-fork-record data-buf)
        (cl-letf (((symbol-function 'niwa-view-rerender)
                   (lambda (&rest _) (setq full t))))
          (niwa-view-render-refresh-latest-turn data-buf))
        (should-not full)
        (let ((refreshed (buffer-substring-no-properties (point-min) (point-max))))
          (should (string-search "Reply 0." refreshed))
          (niwa-view--full-rerender)
          (should (equal (buffer-substring-no-properties (point-min) (point-max))
                         refreshed)))
        (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t))))))
  :doc "falls back when the summary's end was rewritten under an expanded row"
  (niwa-view-test--with-buffers
    (niwa-batch-test--insert-summary data-buf "Earlier work, summarized.\n")
    (should (niwa-batch-test--refresh-compacted-reply
             data-buf view-buf
             (lambda ()
               (save-excursion
                 (goto-char (point-min))
                 (search-forward "conversation compacted")
                 (niwa-view-toggle-section))
               (niwa-batch-test--rewrite-summary-end
                data-buf "Resume from the board.\n")))))
  :doc "falls back when a hook audit was written at the summary's end"
  (niwa-view-test--with-buffers
    (niwa-batch-test--insert-summary data-buf "Earlier work, summarized.\n")
    (should (niwa-batch-test--refresh-compacted-reply
             data-buf view-buf
             (lambda ()
               (niwa-batch-test--rewrite-summary-end
                data-buf
                (concat (niwa--format-hook-audit-record
                         '(:type injected-reminders :phase turn-start
                           :items ((:type context-environment :body "Late context"))))
                        "\n"))))))
  :doc "redraws from an earlier turn when text was written inside the closest one"
  (niwa-batch-test--with-history
    (let (full)
      (with-current-buffer data-buf
        (save-excursion
          (goto-char (point-min))
          (search-forward "Prompt 5")
          (insert " revised")))
      (niwa-batch-test--append-fork-record data-buf)
      (cl-letf (((symbol-function 'niwa-view-rerender)
                 (lambda (&rest _) (setq full t))))
        (niwa-view-render-refresh-latest-turn data-buf))
      (should-not full)
      (let ((refreshed (buffer-substring-no-properties (point-min) (point-max))))
        (should (string-search "Prompt 5 revised" refreshed))
        (niwa-view--full-rerender)
        (should (equal (buffer-substring-no-properties (point-min) (point-max))
                       refreshed)))
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))))
  :doc "schedules a full projection when many turns followed the newest rendered one"
  (niwa-batch-test--with-history
    (let (full)
      (dotimes (index 3)
        (niwa-view-test--insert-data data-buf (format "\nPrompt %d\n" (+ 6 index)) nil)
        (niwa-view-test--insert-data data-buf (format "Response %d.\n" (+ 6 index)) 'response))
      (cl-letf (((symbol-function 'niwa-view-rerender)
                 (lambda (&rest _) (setq full t))))
        (niwa-view-render-refresh-latest-turn data-buf))
      (should full)
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))))
  :doc "leaves an in-progress history job to revalidate the changed source"
  (niwa-batch-test--with-history
    (let (full)
      (niwa-batch-test--start-projection view-buf)
      (niwa-batch-test--append-fork-record data-buf)
      (cl-letf (((symbol-function 'niwa-view-rerender)
                 (lambda (&rest _) (setq full t))))
        (niwa-view-render-refresh-latest-turn data-buf))
      (should-not full)
      (should niwa-view-render--batch)
      (cl-loop repeat 100 while niwa-view-render--batch do
        (niwa-view-render--batch-step view-buf niwa-view-render--batch))
      (should-not (string-search "Loading conversation turn" (buffer-string))))))

(niwa-deftest niwa-view-render/batch-rail-isolation ()
  ,test
  (test)
  :doc "filling transcript placeholders leaves the idle rail and draft unchanged"
  (niwa-batch-test--with-history
    (save-window-excursion
      (set-window-buffer (selected-window) view-buf)
      (let ((expected (buffer-substring-no-properties (point-min) (point-max)))
            (rail (niwa-view-test--rail-text)))
        (goto-char (point-min))
        (search-forward "Response 0 with target text")
        (set-window-start nil (line-beginning-position) t)
        (with-current-buffer (niwa-view-composer-buffer)
          (goto-char (+ (niwa-view-composer-draft-start view-buf) 4)))
        ;; The newest reply is offscreen, so publication ends in a placeholder.
        (niwa-batch-test--start-projection-showing view-buf "Response 0")
        (should (string-search "Loading conversation turn"
                               (buffer-substring-no-properties
                                (- (niwa-view-transcript-tail) 80)
                                (niwa-view-transcript-tail))))
        (cl-loop repeat 30 while niwa-view-render--batch do
          (niwa-view-render--batch-step view-buf niwa-view-render--batch))
        (should (equal expected
                       (buffer-substring-no-properties (point-min) (point-max))))
        (should (equal rail (niwa-view-test--rail-text)))
        (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))
        (should (= (+ (niwa-view-composer-draft-start) 4)
                   (with-current-buffer (niwa-view-composer-buffer) (point))))))))

(defun niwa-batch-test--page-union ()
  "Visit every source page and concatenate its rendered units exactly once."
  (let ((origin (plist-get niwa-view-render--pages :origin)) text)
    (dolist (page (plist-get niwa-view-render--pages :ranges))
      (let* ((begin (plist-get (plist-get page :address) :begin))
             (niwa-view-render-page-target (list (+ origin begin)))
             (pos (point-min)))
        (niwa-view--full-rerender)
        (while (< pos (point-max))
          (let* ((context (get-text-property pos 'niwa-view-turn-context))
                 (next (next-single-property-change pos 'niwa-view-turn-context nil (point-max))))
            ;; A split turn still has one header and closing separator.
            ;; Take each from its owning edge, and each actual rendered
            ;; response run from its page (not a repeated live tip).
            (dolist (unit (plist-get page :turns))
              (cond
               ((eq (plist-get context :turn) unit)
                (push (buffer-substring-no-properties pos next) text))
               ((and context (eq (plist-get context :turn) (plist-get unit :owner)))
                (let* ((slice (car (plist-get unit :segments)))
                       (start (text-property-any pos next 'niwa-view-type 'response)))
                  (while (and start (/= (cadr slice) (car (get-text-property start 'niwa-view-source))))
                    (setq start (text-property-any (next-single-property-change start 'niwa-view-source nil next)
                                                   next 'niwa-view-type 'response)))
                  (should start)
                  (push (buffer-substring-no-properties
                         (if (nth 3 slice) start pos)
                         (if (nth 4 slice) (next-single-property-change start 'niwa-view-source nil next) next))
                        text)))))
            (setq pos next)))))
    (apply #'concat (nreverse text))))

(niwa-deftest niwa-view-render-batched-full/pages ()
  ,test
  (test)
  :doc "root and agent render the tip, not an idle fill; search visits every reply"
  (dolist (agent '(nil t))
    (niwa-view-test--with-buffers
      (dotimes (n 32)
        (niwa-view-test--insert-data data-buf (format "Ask %02d\n" n) nil)
        (niwa-view-test--insert-data data-buf (format "Reply %02d with details.\n" n) 'response))
      (with-current-buffer view-buf
        (setq niwa-view--agent-transcript-p agent)
        (niwa-view--full-rerender)
        (let ((expected (buffer-string)) (niwa-view-render-page-bytes 96)
              (isearch-forward nil) seen)
          (goto-char (point-max))
          (niwa-view-render-batched-full)
          (cl-loop repeat 200 while niwa-view-render--batch do
                   (niwa-view-render--batch-step view-buf niwa-view-render--batch))
          (should-not niwa-view-render--batch)
          (should (string-search "Reply 31" (buffer-string)))
          (should-not (string-search "Reply 12" (buffer-string)))
          (should (equal (niwa-batch-test--page-union)
                         (substring expected (text-property-not-all
                                              0 (length expected) 'niwa-view-turn-context nil expected))))
          (goto-char (point-max))
          (dotimes (n 32)
            (let ((reply (format "Reply %02d" (- 31 n))))
              (should (funcall (isearch-search-fun) reply nil t))
              (push (match-string-no-properties 0) seen)
              (should (< (buffer-size) (length expected)))))
          (should (equal seen (seq-filter (lambda (line) (string-prefix-p "Reply" line))
                                          (mapcar (lambda (line) (substring line 0 (min 8 (length line))))
                                                  (split-string expected "\n")))))))))
  :doc "settling the first oversized response switches to a bounded projection"
  (niwa-batch-test--with-history
    (let ((niwa-view-render-page-bytes 512))
      (niwa-batch-test--stream-background-turn
       data-buf view-buf "Large" (concat "Beginning\n" (make-string 5000 ?x) "Finished.\n"))
      (niwa-batch-test--append-fork-record data-buf)
      (goto-char (point-max))
      (niwa-view-render-refresh-latest-turn data-buf)
      (should (eq niwa-view--pending-render-kind 'full))
      (cancel-timer niwa-view--render-timer)
      (niwa-view--flush-scheduled-render view-buf)
      (cl-loop repeat 200 while niwa-view-render--batch do
               (niwa-view-render--batch-step view-buf niwa-view-render--batch))
      (should niwa-view-render--pages)
      (should (string-search "Finished." (buffer-string)))
      (should-not (string-search "Beginning" (buffer-string)))
      (should (equal "> draft\nsecond line" (niwa-view-composer-draft-text nil t)))))
  :doc "the native Isearch entry crosses multiple gaps in both directions"
  (niwa-batch-test--with-history
    (let ((niwa-view-render-page-bytes 48) (isearch-forward nil))
      (goto-char (point-max))
      (niwa-view--full-rerender)
      (goto-char (point-max))
      (should (isearch-search-string "Response 0" nil t))
      (should (looking-at "Response 0"))
      (setq isearch-forward t)
      (should (isearch-search-string "Response 3" nil t))
      (should (equal "Response 3" (match-string-no-properties 0)))))
  :doc "Isearch pop restores the pages holding its numeric search state"
  (niwa-batch-test--with-history
    (let ((niwa-view-render-page-bytes 48) (isearch-forward nil) isearch-cmds)
      (goto-char (point-max))
      (niwa-view--full-rerender)
      (goto-char (point-max)) (search-backward "Response 5")
      (let ((before (buffer-string)))
        (isearch-push-state)
        (should (isearch-search-string "Response 1" nil t))
        (isearch-push-state)
        (isearch-pop-state)
        (should (looking-at "Response 5"))
        (should (equal before (buffer-string))))))
  :doc "a region spanning distant readers pins only materialized pages"
  (niwa-batch-test--with-history
    (let ((niwa-view-render-page-bytes 48) (niwa-view-render-page-target '(1)))
      (goto-char (point-max))
      (niwa-view--full-rerender)
      (goto-char (point-min)) (search-forward "Response 0")
      (set-mark (point)) (setq mark-active t)
      (search-forward "Response 5")
      (let ((niwa-view-render-page-target nil) (before (buffer-string)))
        (dotimes (_ 3) (niwa-view--full-rerender))
        (should (equal before (buffer-string)))
        (should (and mark-active (> (point) (mark)))))))
  :doc "one huge response spans pages and a source search crosses its middle"
  (niwa-view-test--with-buffers
    (niwa-view-test--insert-data data-buf "Long question\n" nil)
    (niwa-view-test--insert-data
     data-buf (mapconcat (lambda (n) (format "Unicode λ line %04d." n))
                         (number-sequence 0 999) "\n") 'response)
    (with-current-buffer view-buf
      (niwa-view--full-rerender)
      (let ((niwa-view-render-page-bytes 1024) (isearch-forward nil)
            (expected (buffer-substring-no-properties
                       (text-property-not-all (point-min) (point-max) 'niwa-view-turn-context nil)
                       (point-max))))
        (goto-char (point-max))
        (niwa-view--full-rerender)
        (should (equal expected (niwa-batch-test--page-union)))
        (should (string-search "line 0999" (buffer-string)))
        (should-not (string-search "line 0500" (buffer-string)))
        (goto-char (point-max))
        (should (funcall (isearch-search-fun) "line 0500" nil t))
        (should (looking-at "line 0500"))
        (should-not (string-search "line 0800" (buffer-string)))
        (should (string-search "Long question" (buffer-string)))))))

(defmacro niwa-batch-test--paged-reply (text &rest body)
  "Render TEXT as a settled, paged reply and run BODY at the tip."
  (declare (indent 1))
  `(niwa-view-test--with-buffers
     (niwa-view-test--insert-data data-buf "Question\n" nil)
     (niwa-view-test--insert-data data-buf ,text 'response)
     (with-current-buffer view-buf
       (let ((niwa-view-render-page-bytes 64) (isearch-forward nil))
         (niwa-view--full-rerender)
         (goto-char (point-max))
         ,@body))))

(niwa-deftest niwa-view-render-batched-full/canonical-pages ()
  ,test
  (test)
  :doc "a redraw cannot split a live writer or duplicate its next update"
  (niwa-view-test--with-buffers
    (with-current-buffer view-buf
      (let ((niwa-view-render-page-bytes 64))
        (niwa-view-stream-begin-turn niwa-view--status-marker
                                     (with-current-buffer data-buf (copy-marker (point-min))))
        (niwa-view-test--insert-data data-buf (concat "FIRST" (make-string 210 ?x) "LAST") 'response)
        (niwa-view-render-live-update data-buf)
        (goto-char (point-min)) (search-forward "FIRST")
        (niwa-view--full-rerender)
        (niwa-view-test--insert-data data-buf "END" 'response)
        (niwa-view-render-live-update data-buf)
        (should (= 1 (niwa-view-test--count-substring "FIRST" (buffer-string))))
        (should (= 1 (niwa-view-test--count-substring "Assistant" (buffer-string))))
        (should (string-search "LASTEND" (buffer-string))))))
  :doc "the first paged projection pins both ends of a live selection"
  (niwa-batch-test--with-history
    (let ((niwa-view-render-page-bytes 64))
      (niwa-batch-test--stream-background-turn
       data-buf view-buf "Choose" (concat (make-string 130 ?x) "MIDDLE" (make-string 150 ?y)))
      (goto-char (point-min)) (search-forward "MIDDLE")
      (set-mark (- (point) 6)) (setq mark-active t)
      (niwa-view-render-batched-full)
      (cl-loop repeat 100 while niwa-view-render--batch do
               (niwa-view-render--batch-step view-buf niwa-view-render--batch))
      (should mark-active)
      (should (equal "MIDDLE" (buffer-substring-no-properties (point) (mark))))))
  :doc "a partial response is one foldable turn with its complete fork point"
  (niwa-batch-test--paged-reply (concat (make-string 220 ?x) "LAST\n")
    (niwa-batch-test--append-fork-record data-buf)
    (niwa-view--full-rerender)
    (goto-char (point-max)) (search-backward "LAST")
    (should (equal "fp-test" (plist-get (niwa-view-fork-point-at-point) :fork-point-id)))
    (let ((id (get-text-property (point) 'niwa-view-turn-id)))
      (search-backward "Assistant")
      (should (eq id (get-text-property (point) 'niwa-view-turn-id)))
      (niwa-view-toggle-section)
      (should-not (text-property-any (point-min) (point-max) 'niwa-view-type 'response))))
  :doc "cuts inside complete plan protocol never expose hidden content"
  (niwa-batch-test--paged-reply
      (concat "Review:\n<proposed_plan>\n" (make-string 140 ?x) "SECRET-PLAN\n</proposed_plan>\nAfter")
    (should (string-search "After" (buffer-string)))
    (should-not (isearch-search-string "SECRET-PLAN" nil t))
    (should (isearch-search-string "Review:" nil t)))
  :doc "adjacent reasoning and activity groups can be paged separately"
  (niwa-view-test--with-buffers
    (dotimes (i 32)
      (niwa-view-test--insert-data
       data-buf (format "(:name \"read\" :args (:file_path \"f%d.el\"))\n\ncontent %d\n" i i)
       `(tool . ,(format "call_%d" i)))
      (niwa-view-test--insert-data
       data-buf (format "#+begin_reasoning\nNext file %02d\n#+end_reasoning\n" i) 'ignore))
    (with-current-buffer view-buf
      (let ((niwa-view-render-page-bytes 512))
        (niwa-view--full-rerender)
        (should-not (string-search "Next file 15" (buffer-string)))
        (should (string-search "Next file 31" (buffer-string)))
        (should (> (length (plist-get niwa-view-render--pages :ranges)) 4)))))
  :doc "forward visits start after transcript properties"
  (niwa-batch-test--with-history
    (with-current-buffer data-buf
      (goto-char (point-min)) (insert ":PROPERTIES:\n:ID: foo\n:END:\n"))
    (let ((niwa-view-render-page-bytes 48))
      (niwa-view-render-project-segment data-buf nil 'forward)
      (should (string-search "Prompt 0" (buffer-string)))
      (should-not (get-text-property (point) 'niwa-view-page-gap))))
  :doc "folded turns are restored by identity, not page ordinals"
  (niwa-batch-test--with-history
    (let ((niwa-view-render-page-bytes 48))
      (let ((niwa-view-render-page-target '(1))) (niwa-view--full-rerender))
      (goto-char (point-min)) (search-forward "Assistant") (beginning-of-line)
      (niwa-view-toggle-section)
      (goto-char (point-max)) (search-backward "Response 5")
      (niwa-view-render-project-segment data-buf (niwa-view-render-capture-segment-state) nil)
      (should (looking-at "Response 5"))
      (let ((niwa-view-render-page-target '(1))) (niwa-view--full-rerender))
      (goto-char (point-min)) (search-forward "Assistant") (beginning-of-line)
      (should (eq 'turn-summary (get-text-property (point) 'niwa-view-type)))))
  :doc "response fold survives eviction and rematerialization"
  (niwa-view-test--with-buffers
    (dotimes (n 8)
      (niwa-view-test--insert-data data-buf (format "Ask %d\n" n) nil)
      (niwa-view-test--insert-data data-buf (format "Reply %d\nA\nB\nC\n" n) 'response))
    (with-current-buffer view-buf
      (let ((niwa-view-render-page-bytes 80))
        (let ((niwa-view-render-page-target '(1))) (niwa-view--full-rerender))
        (goto-char (point-min)) (search-forward "Reply 0") (niwa-view-toggle-section)
        (goto-char (point-max)) (niwa-view--full-rerender)
        (should-not (string-search "Reply 0" (buffer-string)))
        (let ((niwa-view-render-page-target '(1))) (niwa-view--full-rerender))
        (should (get-text-property (text-property-any (point-min) (point-max) 'niwa-view-type 'response)
                                   'niwa-view-collapsed)))))
  :doc "one transformed response is folded and re-expanded as one disclosure"
  (niwa-batch-test--paged-reply
      (concat "Review:\n<proposed_plan>\n" (make-string 140 ?x) "SECRET-PLAN\n</proposed_plan>\n"
              (make-string 320 ?y) "After")
    (let ((run (car (plist-get niwa-view-render--pages :transforms))))
      (should (> (string-bytes (plist-get run :text)) 320)))
    (should (isearch-search-string "Review:" nil t))
    (niwa-view-toggle-section)
    (should-not (plist-get (car (plist-get niwa-view-render--pages :transforms)) :text))
    (let ((niwa-view-render--segment-folds (niwa-view-disclosure-state-snapshot)))
      (niwa-view-disclosure-reset-state)
      (niwa-view--full-rerender data-buf t))
    (should-not (string-search "After" (buffer-string)))
    (should-not (string-search "SECRET-PLAN" (buffer-string)))
    (goto-char (text-property-any (point-min) (point-max) 'niwa-view-type 'response))
    (niwa-view-toggle-section)
    (should (string-search "After" (buffer-string)))
    (should-not (string-search "SECRET-PLAN" (buffer-string)))
    (should (string-search "Load history" (buffer-string))))
  :doc "forward and backward Isearch match words and lines straddling a cut"
  (dolist (needle '("MARKER" "MAR\nKER"))
    (dolist (direction '(nil t))
      (niwa-batch-test--paged-reply (concat (make-string 61 ?x) needle (make-string 240 ?y))
        (setq isearch-forward direction)
        (when direction (goto-char (point-min)))
        (should (isearch-search-string needle nil t))
        (should (equal needle (match-string-no-properties 0))))))
  :doc "C-r incremental extension rebases the original point and barrier"
  (niwa-batch-test--paged-reply (concat (make-string 110 ?x) "Zebra" (make-string 106 ?y))
    (save-window-excursion
      (switch-to-buffer view-buf)
      (goto-char (point-max))
      (let ((old-ring search-ring))
        (let ((search-ring nil) (inhibit-message t) (message-log-max nil))
          (isearch-mode nil nil nil nil)
          (unwind-protect
              (progn
                (isearch-process-search-string "Z" "Z")
                (should isearch-success)
                (isearch-process-search-string "e" "e")
                (should isearch-success)
                (should (looking-at "Zebra")))
            (isearch-done)))
        (should (equal old-ring search-ring)))))
  :doc "reverse Isearch can start inside a gap"
  (niwa-batch-test--with-history
    (let ((niwa-view-render-page-bytes 48) (isearch-forward nil))
      (goto-char (point-max)) (niwa-view--full-rerender)
      (goto-char (point-min)) (search-forward "Load history")
      (should (isearch-search-string "Response 0" nil t)))))

(niwa-deftest niwa-view-render-batched-full/reader-projection ()
  ,test (test)
  :doc "a Markdown contraction before the first split preserves the selected source"
  (niwa-batch-test--with-history
    (let ((niwa-view-render-page-bytes 256)
          (lines (apply #'concat (make-list 32 (concat (make-string 80 ?x) "\n")))))
      (niwa-batch-test--stream-background-turn
       data-buf view-buf "Choose" (concat "[Text](https://example.com)\n" lines "MIDDLE\n" lines))
      (goto-char (point-min)) (search-forward "MIDDLE")
      (set-mark (- (point) 6)) (setq mark-active t)
      (niwa-view-render-batched-full)
      (cl-loop repeat 200 while niwa-view-render--batch do
               (niwa-view-render--batch-step view-buf niwa-view-render--batch))
      (should mark-active)
      (should (equal "MIDDLE" (buffer-substring-no-properties (point) (mark))))))
  :doc "a paged fold leaves point on the disclosure for an immediate second toggle"
  (niwa-batch-test--paged-reply (concat (make-string 220 ?x) "LAST")
    (search-backward "LAST")
    (niwa-view-toggle-section)
    (should (get-text-property (point) 'niwa-view-collapsed))
    (niwa-view-toggle-section)
    (should (string-search "LAST" (buffer-string))))
  :doc "an unchanged live index expires at interruption and settlement"
  (dolist (interrupt '(t nil))
    (niwa-view-test--with-buffers
      (with-current-buffer view-buf
        (let ((niwa-view-render-page-bytes 64))
          (niwa-view-stream-begin-turn niwa-view--status-marker
                                       (with-current-buffer data-buf (copy-marker (point-min))))
          (niwa-view-test--insert-data data-buf (make-string 295 ?x) 'response)
          (niwa-view-render-live-update data-buf)
          (niwa-view--full-rerender)
          (should (niwa-view-render--cache-current-p data-buf))
          (if interrupt (niwa-view-stream-stop)
            (with-current-buffer data-buf (niwa-view-stream-render-response (point-min) (point-max))))
          (should-not (niwa-view-render--cache-current-p data-buf))
          (goto-char (point-max))
          (niwa-view-render-batched-full)
          (cl-loop repeat 100 while niwa-view-render--batch do
                   (niwa-view-render--batch-step view-buf niwa-view-render--batch))
          (should (> (length (plist-get niwa-view-render--pages :ranges)) 3))))))
  :doc "a fence crossing a page cut still has a working copy action"
  (niwa-batch-test--paged-reply
      (concat (make-string 49 ?x) "\n```elisp\n(message \"code\")\n```\nThe end!")
    (niwa-view-render-ensure-source 10)
    (should-not (string-search "```" (buffer-string)))
    (let ((pos (text-property-not-all (point-min) (point-max) 'niwa-view-code-block-range nil))
          (kill-ring nil) (inhibit-message t) (interprogram-cut-function nil))
      (should pos)
      (button-activate (button-at pos))
      (should (equal (car kill-ring) "(message \"code\")"))))
  :doc "regexp matches can consume more than the pattern length across a cut"
  (dolist (pattern '("MARKER.*END" "MARKER.*\n.*END"))
    (dolist (forward '(nil t))
      (niwa-batch-test--paged-reply
          (concat (make-string 110 ?x) "MARKER" (make-string 49 ?a)
                  (and (string-search "\n" pattern) "\n") "END" (make-string 120 ?y))
        (let ((isearch-forward forward) (isearch-regexp t))
          (when forward (goto-char (point-min)))
          (should (isearch-search-string pattern nil t))
          (should (string-prefix-p "MARKER" (match-string-no-properties 0)))))))
  :doc "reverse search past an activity separator resumes after the loaded response"
  (niwa-view-test--with-buffers
    (niwa-view-test--insert-data data-buf "Prompt\n" nil)
    (niwa-view-test--insert-data data-buf (concat "FIRST" (make-string 187 ?a) "\n") 'response)
    (niwa-view-test--insert-data data-buf "#+begin_tool\n(:name \"read\" :args nil)\n\nhello\n#+end_tool\n"
                                 '(tool . "read-1"))
    (niwa-view-test--insert-data data-buf "The end!" 'response)
    (with-current-buffer view-buf
      (let ((niwa-view-render-page-bytes 64) (isearch-forward nil))
        (niwa-view--full-rerender) (goto-char (point-max))
        (should (isearch-search-string "FIRST" nil t)))))
  :doc "whole-turn summaries include the first response line and all lines"
  (niwa-batch-test--paged-reply
      (concat "FIRST\n" (mapconcat (lambda (n) (format "detailed line %04d" n)) (number-sequence 1 200) "\n")
              "\nFINAL")
    (search-backward "Assistant") (niwa-view-toggle-section)
    (should (string-search "Assistant — FIRST (205 lines)" (buffer-string))))
  :doc "a folded response before a reasoning block remains reachable at the tip"
  (niwa-view-test--with-buffers
    (niwa-view-test--insert-data data-buf (concat "FIRST" (make-string 283 ?a) "\n") 'response)
    (niwa-view-test--insert-data data-buf "#+begin_reasoning\nNext\n#+end_reasoning\n" 'ignore)
    (niwa-view-test--insert-data data-buf "The end!" 'response)
    (with-current-buffer view-buf
      (let ((niwa-view-render-page-bytes 96))
        (niwa-view--full-rerender)
        (niwa-view-render-ensure-source 1)
        (goto-char (point-min)) (search-forward "FIRST") (niwa-view-toggle-section)
        (goto-char (point-max)) (niwa-view--full-rerender)
        (should (or (string-search "FIRST" (buffer-string))
                    (string-search "Load history" (buffer-string)))))))
  :doc "a match across separate responses in one turn crosses an omitted activity group"
  (dolist (forward '(nil t))
    (niwa-view-test--with-buffers
      (niwa-view-test--insert-data data-buf (concat "FIRST" (make-string 183 ?a) "\n") 'response)
      (niwa-view-test--insert-data data-buf "#+begin_reasoning\nNext\n#+end_reasoning\n" 'ignore)
      (niwa-view-test--insert-data data-buf (concat (make-string 178 ?b) "END") 'response)
      (with-current-buffer view-buf
        (let ((isearch-forward forward) (isearch-regexp t))
          (dolist (niwa-view-render-page-bytes '(1024 64))
            (goto-char (point-max))
            (niwa-view--full-rerender)
            (goto-char (if forward (point-min) (point-max)))
            (should (isearch-search-string "FIRST\\(?:.\\|\n\\)*END" nil t))
            (should-not (string-search "Load history" (match-string-no-properties 0))))))))
  :doc "restoring a whole-turn stash leaves code copy working"
  (niwa-batch-test--paged-reply
      (concat (make-string 49 ?x) "\n```elisp\n(message \"code\")\n```\nThe end!")
    (niwa-view-render-ensure-source 10)
    (goto-char (point-min)) (search-forward "Assistant")
    (niwa-view-toggle-section)
    (niwa-view-toggle-section)
    (let ((pos (text-property-not-all (point-min) (point-max) 'niwa-view-code-block-range nil))
          (kill-ring nil) (inhibit-message t) (interprogram-cut-function nil))
      (should pos)
      (button-activate (button-at pos))
      (should (equal (car kill-ring) "(message \"code\")"))))
  :doc "a resident prefix cannot truncate a greedy regexp before the gap"
  (niwa-batch-test--paged-reply (concat "FIRST" (make-string 256 ?x) "LAST")
    (niwa-view-render-ensure-source 10)
    (goto-char (point-min))
    (let ((isearch-forward t) (isearch-regexp t))
      (should (isearch-search-string "FIRST.*" nil t))
      (should (string-suffix-p "LAST" (match-string-no-properties 0)))))
  :doc "a rewritten response does not retain both cleaned and decorated text"
  (niwa-batch-test--paged-reply
      (concat "Review:\n<proposed_plan>\nsecret\n</proposed_plan>\n" (make-string 256 ?x) "After")
    (let ((run (car (plist-get niwa-view-render--pages :transforms))))
      (should (string-suffix-p "After\n" (plist-get run :text)))
      (should-not (plist-get run :clean))))
  :doc "a split turn can match from its response into an expanded body"
  (dolist (forward '(nil t))
    (niwa-view-test--with-buffers
      (niwa-view-test--insert-data data-buf (concat "FIRST" (make-string 210 ?x) "\n") 'response)
      (niwa-view-test--insert-data data-buf
                                   (concat "#+begin_tool\n(:name \"read\" :args nil)\n\n"
                                           (make-string 175 ?y) "TARGET\n#+end_tool\n") '(tool . "one"))
      (with-current-buffer view-buf
        (let ((niwa-view-render-page-bytes 64) (isearch-forward forward) (isearch-regexp t))
          (niwa-view--full-rerender)
          (goto-char (text-property-any (point-min) (point-max) 'niwa-view-type 'tool-summary))
          (niwa-view-toggle-section)
          (goto-char (if forward (point-min) (point-max)))
          (should (isearch-search-string "FIRST\\(?:.\\|\n\\)*TARGET" nil t))
          (should-not (string-search "Load history" (match-string-no-properties 0)))))))
  :doc "a giant turn with no top-level gaps still reports its internal gap"
  (niwa-batch-test--paged-reply (make-string 224 ?x)
    (should (= 1 (niwa-view-render-gap-count)))))

(niwa-deftest niwa-view-render-batched-full/decoration-map ()
  ,test (test)
  :doc "the canonical end is a valid selection endpoint after streaming"
  (niwa-batch-test--with-history
    (let ((niwa-view-render-page-bytes 256))
      (niwa-batch-test--stream-background-turn
       data-buf view-buf "Choose" (concat (apply #'concat (make-list 70 (concat (make-string 80 ?x) "\n"))) "LAST"))
      (goto-char (point-min)) (search-forward "LAST")
      (set-mark (- (point) 4)) (setq mark-active t)
      (niwa-view-render-batched-full)
      (cl-loop repeat 200 while niwa-view-render--batch do
               (niwa-view-render--batch-step view-buf niwa-view-render--batch))
      (should mark-active)
      (should (equal "LAST" (buffer-substring-no-properties (point) (mark))))))
  :doc "table contraction cannot move the last page past the decorated text"
  (niwa-batch-test--paged-reply
      (concat "| Header | Column |\n|---|---|\n"
              (apply #'concat (make-list 30 "| very long text here in my test column                | ok |\n"))
              "\nFINAL")
    (should (search-backward "FINAL" nil t))
    ;; The page owns its layout; idle realignment cannot change the map.
    (niwa-view-render-ensure-source 100) (goto-char (point-max))
    (should (search-backward "ok" nil t))
    (save-window-excursion
      (set-window-buffer (selected-window) (current-buffer))
      (set-window-start (selected-window) (line-beginning-position))
      (let ((before (buffer-string)))
        (should-not (niwa-view-table-rerender (selected-window)))
        (should (equal before (buffer-string)))))
    (should-not (get-text-property (point) 'niwa-view-table-source)))
  :doc "wide split tables wrap cells like ordinary ones and keep selection and later text"
  (let* ((row (concat (apply #'concat (make-list 24 "xxxx ")) "LAST"))
         (text (concat "| Left | Right |\n|---|---|\n| " row " | TOKEN |\n\n" (make-string 180 ?y))))
    (cl-letf (((symbol-function 'niwa-view-table--usable-columns) (lambda (&rest _) 60)))
      (with-temp-buffer
        (insert text)
        (niwa-view-render-decorate (point-min) (copy-marker (point-max) t))
        (should (string-search "│" (buffer-string)))
        (should-not (string-search row (buffer-string))))
      (niwa-batch-test--paged-reply text
        (should (isearch-search-string "TOKEN" nil t))
        (should (string-search "│" (buffer-string)))
        (should-not (string-search "|---|" (buffer-string)))
        (unless isearch-forward (goto-char (match-end 0)))
        (set-mark (- (point) 5)) (setq mark-active t)
        (niwa-view--full-rerender)
        (should (equal "TOKEN" (buffer-substring-no-properties (point) (mark)))))))
  :doc "a resize lays out a paged table again for its view's window, not the selected one"
  (niwa-batch-test--paged-reply
      (concat "| Left | Right |\n|---|---|\n| " (apply #'concat (make-list 24 "xxxx ")) "| TOKEN |\n\n" (make-string 120 ?y))
    (save-window-excursion
      (delete-other-windows)
      (cl-flet ((table-width ()
                  (save-excursion
                    (goto-char (point-min))
                    (search-forward "│ Left")
                    (- (line-end-position) (line-beginning-position)))))
        (let ((other (split-window-right 20)) (view (current-buffer)) before)
          (set-window-buffer other view)
          (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
          (with-current-buffer view
            (set-window-point other (point-min))
            (niwa-view--full-rerender)
            (setq before (table-width))
            (should (< 20 before (window-body-width other)))
            (window-resize other -20 t)
            (cl-letf (((symbol-function 'niwa-view-render-batched-full) #'niwa-view--full-rerender)
                      ((symbol-function 'niwa-view--unattended-p) #'ignore))
              (niwa-view-render-page-update view))
            (should (< (table-width) before))
            (should (< (table-width) (window-body-width other))))))))
  :doc "padding after a removal retains the first surviving source character"
  (with-temp-buffer
    (insert "A    B")
    (put-text-property 1 2 'niwa-view-source-offset 4)
    (put-text-property 6 7 'niwa-view-source-offset 10)
    (let ((map (niwa-view-response-map 1 7)))
      (should (equal '(4 4 4 4 4 10)
                     (mapcar (lambda (pos) (niwa-view-response-translate map pos t))
                             (number-sequence 0 5))))
      (should (= 0 (niwa-view-response-translate map 4)))
      (should (= 5 (niwa-view-response-translate map 10)))))
  :doc "a projection error preserves the previous transcript and composer boundaries"
  (niwa-batch-test--paged-reply (concat (make-string 210 ?x) "LAST")
    (search-backward "LAST") (set-mark (+ 4 (point))) (setq mark-active t)
    (let ((before (buffer-string)) (tail (niwa-view-transcript-tail)))
      (cl-letf (((symbol-function 'niwa-view-render--insert-response-page)
                 (lambda (&rest _) (error "Projection failed"))))
        (should-error (niwa-view--full-rerender)))
      (should (equal before (buffer-string)))
      (should (= tail (niwa-view-transcript-tail)))
      (should (equal "LAST" (buffer-substring-no-properties (point) (mark))))
      (niwa-view--full-rerender)
      (should (equal before (buffer-string)))))
  :doc "the decoration environment resolves session-relative paths on every page"
  (niwa-view-test--with-buffers
    (niwa-view-test--insert-data data-buf (concat (make-string 210 ?x) "\nSee niwa-view.el:24") 'response)
    (with-current-buffer view-buf
      (let* ((root (file-name-directory (locate-library "niwa-view")))
             (niwa--session (niwa-session--create :workspace (niwa-workspace--create :root root))))
        (dolist (niwa-view-render-page-bytes '(1500 64))
          (niwa-view--full-rerender)
          (goto-char (point-max)) (search-backward "niwa-view.el")
          (should (equal (expand-file-name "niwa-view.el" root) (get-text-property (point) 'niwa-view-path)))))))
  :doc "folded code copy survives later appends to the same transcript"
  (niwa-batch-test--paged-reply
      (concat (make-string 49 ?x) "\n```elisp\n(message \"code\")\n```\nThe end!")
    (niwa-view-render-ensure-source 10)
    (goto-char (point-min)) (search-forward "Assistant")
    (niwa-view-toggle-section) (niwa-view-toggle-section)
    (niwa-batch-test--stream-background-turn data-buf view-buf "New" "reply")
    (let ((pos (text-property-not-all (point-min) (point-max) 'niwa-view-code-block-range nil))
          (kill-ring nil) (inhibit-message t) (interprogram-cut-function nil))
      (should pos)
      (button-activate (button-at pos))
      (should (equal (car kill-ring) "(message \"code\")"))))
  :doc "invisible link destinations do not strand a gap on an empty page"
  (niwa-batch-test--paged-reply
      (concat "FIRST\n[Text](https://example.com/" (make-string 300 ?q) ")\nMISSING\n" (make-string 140 ?x) "END")
    (niwa-view-render-ensure-source 10)
    (goto-char (point-min)) (search-forward "FIRST")
    (cl-loop repeat 10 until (string-search "MISSING" (buffer-string)) do
             (goto-char (point-min)) (search-forward "Load history")
             (button-activate (button-at (point))))
    (should (string-search "MISSING" (buffer-string)))))

(niwa-deftest niwa-view-render-batched-full/generated-runs ()
  ,test (test)
  :doc "plain decoration has one interval, not one per source character"
  (dolist (body '(nil t))
    (with-temp-buffer
      (insert (apply #'concat (make-list 3000 (concat (make-string 80 ?x) "\n"))))
      (let ((decorate (symbol-function 'niwa-view--decorate-markdown-in-range)))
        (cl-letf (((symbol-function 'niwa-view--decorate-markdown-in-range)
                   (lambda (start end)
                     (should-not (next-single-property-change start 'niwa-view-source-offset))
                     (funcall decorate start end))))
          (should-not (niwa-view-render-decorate (point-min) (copy-marker (point-max) t) body))))))
  :doc "table source and its idle layout do not retain temporary stamps"
  (niwa-view-test--with-buffers
    (niwa-view-test--insert-data data-buf (concat "| A | B |\n|---|---|\n" (apply #'concat (make-list 500 "| alpha   | beta   |\n"))) 'response)
    (with-current-buffer view-buf
      (niwa-view--full-rerender) (goto-char (point-min)) (search-forward "alpha")
      (let ((source (get-text-property (point) 'niwa-view-table-source)))
        (should source)
        (let ((stamp (text-property-not-all 0 (length source) 'niwa-view-source-offset nil source))) (should-not stamp)))
      (save-window-excursion
        (set-window-buffer (selected-window) view-buf)
        (set-window-start (selected-window) (point-min))
        (niwa-view-table-rerender (selected-window))
        (should-not (text-property-not-all (point-min) (point-max) 'niwa-view-source-offset nil)))))
  :doc "idle layout and a cached full redraw agree on offsets after the table"
  (niwa-view-test--with-buffers
    (niwa-view-test--insert-data data-buf (concat "| Left | Right |\n|---|---|\n| " (make-string 148 ?x) "LAST | TOKEN |\n\nEND") 'response)
    (with-current-buffer view-buf
      (save-window-excursion
        (set-window-buffer (selected-window) view-buf)
        (niwa-view--full-rerender)
        (set-window-start (selected-window) (point-min))
        (should (niwa-view-table-rerender (selected-window)))
        (goto-char (point-min)) (search-forward "END") (set-mark (- (point) 3)) (setq mark-active t)
        (niwa-view--full-rerender)
        (should (equal "END" (buffer-substring-no-properties (point) (mark)))))))
  :doc "failed materializations never populate invisible runs in the installed index"
  (niwa-view-test--with-buffers
    (dotimes (i 5)
      (niwa-view-test--insert-data data-buf (format "Ask %d\n" i) nil)
      (niwa-view-test--insert-data data-buf (concat (apply #'concat (make-list 35 (concat (make-string 80 ?x) "\n"))) "LAST\n") 'response))
    (with-current-buffer view-buf
      (let ((niwa-view-render-page-bytes 256))
        (niwa-view--full-rerender)
        (let ((index niwa-view-render--pages) (before (buffer-string)))
          (cl-letf (((symbol-function 'niwa-view-render--insert-response-page) (lambda (&rest _) (error "Projection failed"))))
            (dolist (pos '(10 2860 5710)) (should-error (niwa-view-render-ensure-source pos))))
          (should (equal before (buffer-string)))
          (should (eq index niwa-view-render--pages))
          (should (= 1 (cl-count-if (lambda (run) (plist-get run :text)) (plist-get index :transforms))))))))
  :doc "panel copy survives a layout change while the turn is folded"
  (dolist (from '(33 80))
    (let ((width from))
      (cl-letf (((symbol-function 'niwa-view-table--usable-columns) (lambda (&rest _) width)))
        (niwa-batch-test--paged-reply
            (concat "| Left | Right |\n|---|---|\n| " (make-string 40 ?x) " | TOKEN |\n\n```elisp\n(message \"code\")\n```\n")
          (niwa-view-render-ensure-source 95)
          (goto-char (point-min)) (search-forward "Assistant") (niwa-view-toggle-section)
          (setq width (- 113 width))
          (niwa-view-toggle-section)
          (let ((pos (text-property-not-all (point-min) (point-max) 'niwa-view-code-block-range nil))
                (kill-ring nil) (inhibit-message t) (interprogram-cut-function nil))
            (should pos) (button-activate (button-at pos))
            (should (equal (car kill-ring) "(message \"code\")"))))))))

(niwa-deftest niwa-view-render-batched-full/panel-search
  (:doc "native search finds an unloaded generated panel label")
  (niwa-batch-test--paged-reply
      (concat (make-string 90 ?x) "\n```elisp\n(message \"code\")\n```\nThe end!" (make-string 120 ?x))
    (let ((isearch-forward ,forward))
      (goto-char (if isearch-forward (point-min) (point-max)))
      (should (isearch-search-string "elisp" nil t))
      (should (equal "elisp" (match-string-no-properties 0)))))
  (forward) t nil)

(niwa-deftest niwa-view-render-batched-full/generated-selection
  (:doc "selection on generated text survives full redraw")
  (niwa-batch-test--paged-reply
      (if (equal ,cell "elisp") "```elisp\n(message \"code\")\n```\n"
        (concat (make-string 128 ?x) "\n| Foo | Bar |\n|---|---|\n| One | Two |\n\n" (make-string 120 ?y)))
    (niwa-view-render-ensure-source 150)
    (goto-char (point-min)) (search-forward ,cell) (set-mark (match-beginning 0)) (setq mark-active t)
    (niwa-view--full-rerender)
    (should (equal ,cell (buffer-substring-no-properties (mark) (point)))))
  (cell) "One" "Two" "elisp")

(niwa-deftest niwa-view-render-batched-full/resized-selection
  (:doc "a changed table layout keeps a nonempty selection with both table boundaries")
  (let ((width 80))
    (cl-letf (((symbol-function 'niwa-view-table--usable-columns) (lambda (&rest _) width)))
      (niwa-batch-test--paged-reply
          (concat "| Left | Right |\n|---|---|\n| " (apply #'concat (make-list 8 "xxxx ")) "| TOKEN |\n\n" (make-string 120 ?y))
        (niwa-view-render-ensure-source 10)
        (niwa-view-render-ensure-source 80)
        (goto-char (point-min)) (search-forward "TOKEN")
        (set-mark (- (point) 5)) (setq mark-active t width 33)
        (niwa-view--full-rerender)
        (should mark-active)
        (let ((selection (buffer-substring-no-properties (point) (mark))))
          (should (string-search "Left" selection))
          (should (string-search "TOKEN" selection)))))))

(niwa-deftest niwa-view-render-ensure-source/legal-prompt
  (:doc "a legalized page that starts on a new question carries that question alone")
  (niwa-view-test--with-buffers
    (pcase-dolist (`(,name ,lines ,width ,prefix) ,exchanges)
      (niwa-view-test--insert-data data-buf (format "Ask %s\n" name) nil)
      (niwa-view-test--insert-data
       data-buf (concat prefix "```text\n"
                        (mapconcat (lambda (n) (format "c%s%02d %s" name n (make-string width ?x)))
                                   (number-sequence 1 lines) "\n")
                        "\n```\n") 'response))
    (with-current-buffer view-buf
      (let ((niwa-view-render-page-bytes 300))
        (niwa-view--full-rerender)
        (niwa-view-render-ensure-source
         (with-current-buffer data-buf (goto-char (point-min)) (search-forward "cB12")))
        (should (string-search "cB12" (buffer-string)))
        (should (string-search "Ask B" (buffer-string)))
        (should-not (string-search "Ask A" (buffer-string))))))
  (exchanges)
  '((A 14 24 "") (B 12 4 "") (C 14 24 ""))
  ;; B's second slice pulls the earlier page containing A's tentative tail.
  '((A 10 24 "") (B 14 43 "x\n") (C 14 24 "")))

(niwa-deftest niwa-view-render-batched-full/whole-blocks ()
  ,test (test)
  :doc "a streamed table and its selected row stay together at settlement"
  (niwa-batch-test--with-history
    (let ((niwa-view-render-page-bytes 256))
      (niwa-batch-test--stream-background-turn
       data-buf view-buf "Choose"
       (concat "| Left | Right |\n|---|---|\n"
               (mapconcat (lambda (n) (format "| row-%d | %s|" n (apply #'concat (make-list 24 "xxxx ")))) (number-sequence 1 32) "\n")
               "\n\n" (make-string 1200 ?z)))
      (goto-char (point-min)) (search-forward "row-20")
      (set-mark (match-beginning 0)) (setq mark-active t)
      (niwa-view-render-batched-full)
      (cl-loop repeat 200 while niwa-view-render--batch do (niwa-view-render--batch-step view-buf niwa-view-render--batch))
      ;; Settling lays out the raw table, so its selection grows to the table.
      (should (string-search "row-20" (buffer-substring-no-properties (point) (mark))))
      (should (string-search "row-1 " (buffer-string)))
      (should (string-search "row-32 " (buffer-string)))))
  :doc "a link is loaded with its full button, never just a prefix"
  (let ((label (make-string 211 ?z)))
    (niwa-batch-test--paged-reply (concat "[" label "](https://example.com)\n" (make-string 170 ?y))
      (niwa-view-render-ensure-source 10)
      (goto-char (point-min)) (search-forward "zzz")
      (should (equal label (button-label (button-at (point)))))))
  :doc "an oversized code panel loads and evicts whole, and scrolling past it advances"
  (let ((code (concat "BEG\n" (make-string 800 ?x) "\nFIN")))
    (niwa-batch-test--paged-reply (concat (make-string 350 ?a) "\n```text\n" code "\n```\nNEXT\n" (make-string 530 ?z))
      (niwa-view-render-ensure-source 520)
      (should (string-search (concat "text ⧉\n" code "\n\n") (buffer-string)))
      (goto-char (point-min)) (search-forward "FIN")
      (unless (search-forward "NEXT" nil t)
        (search-forward "Load history") (button-activate (button-at (point))))
      (should (string-search "NEXT" (buffer-string)))
      (goto-char (point-max)) (niwa-view--full-rerender)
      (should-not (string-search "text ⧉" (buffer-string)))
      (should-not (string-search "FIN" (buffer-string)))))
  :doc "multibyte code copies after a fold without referring to a cache or byte offset"
  (niwa-batch-test--paged-reply (concat "Héllo\n```elisp\n(message \"ñ\")\n```\n" (make-string 200 ?y))
    (niwa-view-render-ensure-source 11)
    (goto-char (point-min)) (search-forward "Assistant") (niwa-view-toggle-section) (niwa-view-toggle-section)
    (let ((kill-ring nil) (inhibit-message t) (interprogram-cut-function nil))
      (goto-char (point-min)) (search-forward "elisp") (button-activate (button-at (point)))
      (should (equal '("(message \"ñ\")") kill-ring))))
  :doc "the closing newline belongs to the panel, not the following page"
  (dolist (forward '(nil t))
    (niwa-batch-test--paged-reply (concat (make-string 90 ?x) "\n```elisp\n(message \"code\")\n```\nThe end!" (make-string 120 ?y))
      (let ((isearch-forward forward))
        (goto-char (if forward (point-min) (point-max)))
        (should (isearch-search-string "\nThe end!" nil t))
        (goto-char (point-min)) (search-forward "(message \"code\")\n")
        (set-mark (match-beginning 0)) (setq mark-active t)
        (niwa-view--full-rerender)
        (should (equal "(message \"code\")\n" (buffer-substring-no-properties (mark) (point))))))))

(niwa-deftest niwa-view-render-page-update
  (:doc "a deferred viewport check validates its source and prepares private decorations exactly once")
  (niwa-view-test--with-buffers
    (dotimes (i 5)
      (niwa-view-test--insert-data data-buf (format "Ask %d\n" i) nil)
      (niwa-view-test--insert-data data-buf (concat (apply #'concat (make-list 35 (concat (make-string 80 ?x) "\n"))) "LAST\n") 'response))
    (with-current-buffer view-buf
      (let ((niwa-view-render-page-bytes 256) (calls 0) (decorate (symbol-function 'niwa-view-render-decoration)))
        (niwa-view--full-rerender)
        (save-window-excursion
          (set-window-buffer (selected-window) view-buf)
          (goto-char (point-min)) (set-window-start (selected-window) (point-min))
          (let ((index niwa-view-render--pages) (before (buffer-string)))
            (niwa-view-render-page-notify)
            (when (eq ,mode 'stale) (with-current-buffer data-buf (erase-buffer) (insert "Replaced\n")))
            (cl-letf (((symbol-function 'niwa-view-render-decoration)
                       (lambda (&rest args) (cl-incf calls) (apply decorate args))))
              (niwa-view-render-page-update view-buf)
              (should niwa-view-render--batch)
              (when (eq ,mode 'once) (should (zerop calls)))
              (niwa-view-render--batch-step view-buf niwa-view-render--batch)
              (if (eq ,mode 'cancel)
                  (progn (should (> calls 0)) (niwa-view-render-cancel-batch)
                         (should (eq index niwa-view-render--pages)) (should (equal before (buffer-string)))
                         (should (= 1 (cl-count-if (lambda (run) (plist-get run :text)) (plist-get index :transforms)))))
                (cl-loop repeat 200 while niwa-view-render--batch do (niwa-view-render--batch-step view-buf niwa-view-render--batch))
                (if (eq ,mode 'once) (should (= calls 1))
                  (should (string-search "Replaced" (buffer-string)))))))))))
  (mode) 'cancel 'once 'stale)

(defun niwa-batch-test--sealed-turns (from to)
  "Append settled multibyte turns FROM below TO to the current buffer."
  (goto-char (point-max))
  (cl-loop for i from from below to do
           (insert (format "Frage %02d ü日本\n" i)
                   (propertize (format "Antwort %02d — 語ä %s\n" i (make-string 40 ?x))
                               'gptel 'response)
                   (niwa--format-hook-audit-record
                    (list :type 'fork-point :fork-point-id (format "fork-%02d" i))))))

(defmacro niwa-batch-test--with-sealable (&rest body)
  "Run BODY in VIEW-BUF over DATA-BUF, a saved SESSION of nine paged turns."
  (declare (indent 0))
  `(cl-destructuring-bind (session . tempdir)
       (test-niwa-session-persistence--make-materialized-session)
     (let ((data-buf (get-buffer "*test-data-buf*"))
           (view-buf (generate-new-buffer " *test-view*"))
           (niwa-user-dir (file-name-as-directory (make-temp-file "niwa-view-user-" t)))
           (niwa-session-seal-threshold most-positive-fixnum) (niwa-view-render-page-bytes 160))
       (unwind-protect
           (progn
             (with-current-buffer data-buf
               (setq-local niwa--session session)
               (setq-local gptel-response-separator "\n\n")
               (setq-local niwa-view--abort-function #'niwa-view-test--abort-interactions)
               (delete-region (niwa-session-artifacts-content-start data-buf) (point-max))
               (niwa-batch-test--sealed-turns 0 9)
               (niwa-session-artifacts-save session data-buf t))
             (niwa-view--setup view-buf data-buf)
             (cl-letf (((symbol-function 'niwa-recovery-save) #'ignore)
                       ((symbol-function 'niwa-view--position-screen-y)
                        #'niwa-view-test--position-screen-y))
               (with-current-buffer view-buf ,@body)))
         (kill-buffer view-buf)
         (test-niwa-session-persistence--cleanup tempdir)
         (delete-directory niwa-user-dir t)))))

(defun niwa-batch-test--render-all (length)
  "Show every page of a segment of LENGTH characters; return its text."
  (let* ((origin (plist-get niwa-view-render--pages :origin))
         (niwa-view-render--search-pages
          (mapcar (lambda (offset) (list (+ origin offset)))
                  (number-sequence 0 (1- length) 8))))
    (niwa-view--full-rerender)
    (should-not (text-property-not-all (point-min) (point-max) 'niwa-view-page-gap nil))
    (buffer-substring-no-properties
     (text-property-not-all (point-min) (point-max) 'niwa-view-turn-context nil)
     (niwa-view-transcript-tail))))

(defun niwa-batch-test--page-text (page data)
  "Return PAGE's source text, from its sealed part or live DATA."
  (let* ((units (plist-get page :turns))
         (owner (or (plist-get (car units) :owner) (car units))))
    (with-current-buffer (or (plist-get owner :data) data)
      (buffer-substring-no-properties (plist-get (car units) :start)
                                      (plist-get (car (last units)) :end)))))

(niwa-deftest niwa-view-render--page-index/sealed ()
  ,test
  (test)
  :doc "sealed parts page as the uncut segment did and are read only when shown"
  (niwa-batch-test--with-sealable
    (goto-char (point-max))
    (niwa-view--full-rerender)
    (let* ((body (with-current-buffer data-buf
                   (buffer-substring-no-properties
                    (niwa-session-artifacts-content-start data-buf) (point-max))))
           (uncut (niwa-batch-test--render-all (length body)))
           (address (cl-loop for page in (plist-get niwa-view-render--pages :ranges)
                             for address = (plist-get page :address)
                             when (string-search "Frage 01" (substring body (plist-get address :begin)
                                                                       (plist-get address :end)))
                             return address))
           reads)
      (should address)
      (with-current-buffer data-buf
        (should-not niwa-selection-sealed)
        (let ((cut (save-excursion (goto-char (point-min)) (search-forward "Frage 05")
                                   (match-beginning 0)))
              (niwa-session-seal-threshold 10))
          (cl-letf (((symbol-function 'niwa-session-seal--cut) (lambda (&rest _) cut)))
            (should (niwa-session-seal-turn session data-buf)))
          (should (niwa-session-seal-turn session data-buf)))
        (should (= 2 (length (niwa-selection-sealed-parts))))
        (should (string-prefix-p "Frage 07" (buffer-substring-no-properties
                                             (niwa-session-artifacts-content-start data-buf)
                                             (point-max)))))
      :doc "after sealing, the tail renders without reading a part"
      (setq reads niwa-session-seal-reads)
      (goto-char (point-max))
      (setq niwa-view--continuation-prompt-cache nil)
      (let ((read-artifact (symbol-function 'niwa-session-artifacts-read-artifact))
            (part-reads 0))
        (cl-letf (((symbol-function 'niwa-session-artifacts-read-artifact)
                   (lambda (owner name &rest args)
                     (when (niwa-session-artifacts-part-number name) (cl-incf part-reads))
                     (apply read-artifact owner name args))))
          (niwa-view--full-rerender))
        (should (zerop part-reads)))
      (should (= reads niwa-session-seal-reads))
      (should (string-search "Frage 08" (buffer-string)))
      (should-not (string-search "Frage 06" (buffer-string)))
      (should (text-property-not-all (point-min) (point-max) 'niwa-view-page-gap nil))
      :doc "sealed and tail turns render in order exactly like the uncut segment"
      (should (equal uncut (niwa-batch-test--render-all (length body))))
      (should (= (+ reads 2) niwa-session-seal-reads))
      :doc "sealed page addresses count characters of the logical segment within a byte budget"
      (let ((pages (plist-get niwa-view-render--pages :ranges)) multibyte)
        (should (cl-every (lambda (page) (plist-get page :turns)) pages))
        (dolist (page pages)
          (let ((text (niwa-batch-test--page-text page data-buf))
                (range (plist-get page :address)))
            (should (equal text (substring body (plist-get range :begin) (plist-get range :end))))
            (when (cdr (plist-get page :turns))
              (should (<= (string-bytes text) niwa-view-render-page-bytes)))
            (when (and (< (plist-get range :begin)
                          (niwa-sealed-frame-base (buffer-local-value 'niwa-selection-sealed data-buf)))
                       (> (string-bytes text) (length text)))
              (setq multibyte t))))
        (should multibyte))
      :doc "leaving sealed pages releases their source buffers"
      (goto-char (point-max))
      (niwa-view--full-rerender)
      (should-not niwa-view-render--parts)
      (should-not (string-search "Frage 00" (buffer-string)))
      :doc "a page address captured before sealing shows the same text"
      (niwa-view-render-ensure-source
       (+ (niwa-view-render-origin data-buf) (plist-get address :begin)))
      (should (string-search "Frage 01 ü日本" (buffer-string)))
      :doc "scrolling and re-rendering a changed tail read no part"
      (goto-char (point-max))
      (niwa-view--full-rerender)
      (setq reads niwa-session-seal-reads)
      (with-current-buffer data-buf (niwa-batch-test--sealed-turns 9 10))
      (niwa-view--full-rerender)
      (search-backward "Frage 09")
      (niwa-view-render-page-update view-buf)
      (niwa-view--full-rerender)
      (should (string-search "Frage 09" (buffer-string)))
      (should (= reads niwa-session-seal-reads))
      :doc "the first page reads exactly the first part"
      (let ((niwa-view-render-page-target '(first)))
        (niwa-view--full-rerender))
      (should (= (1+ reads) niwa-session-seal-reads))
      (should (= 1 (length niwa-view-render--parts)))
      (should (string-search "Frage 00" (buffer-string)))
      (should-not (string-search "Frage 06" (buffer-string)))
      :doc "search crosses into sealed parts"
      (goto-char (point-max))
      (niwa-view--full-rerender)
      (let ((isearch-forward nil))
        (should (isearch-search-string "Frage 03" nil t))
        (should (looking-at "Frage 03"))))))

(niwa-deftest niwa-view-audit-show-result/sealed ()
  ,test
  (test)
  :doc "showing a sealed execution pages its original row in, live and from a rotated segment"
  (niwa-batch-test--with-sealable
    (with-current-buffer data-buf
      (save-excursion
        (goto-char (point-min))
        (search-forward "Frage 02")
        (goto-char (match-beginning 0))
        (insert (propertize "(:name \"bash\" :args (:command \"printf ü\"))\n\nERGEBNIS — 語\n"
                            'gptel '(tool . "original"))))
      (let ((niwa-session-seal-threshold 10))
        (should (niwa-session-seal-turn session data-buf)))
      (should-not (string-search "ERGEBNIS" (buffer-string))))
    (cl-flet ((show ()
                (goto-char (point-max))
                (niwa-view--full-rerender)
                (should-not (string-search "printf ü" (buffer-string)))
                (cl-letf (((symbol-function 'niwa-view-audit--evidence)
                           (lambda (_) (ert-fail "Fell back instead of loading the row"))))
                  (niwa-view-audit-show-result '(:owner "/root" :tool-use-id "original")))
                (should (equal "original" (get-text-property (point) 'niwa-view-tool-use-id)))
                (should (search-forward "ERGEBNIS — 語" nil t))))
      (show)
      ;; The remembered fold survives a redraw, and folding reads the part again.
      (niwa-view--full-rerender)
      (goto-char (point-min))
      (should (search-forward "ERGEBNIS — 語" nil t))
      (goto-char (point-min))
      (goto-char (prop-match-beginning
                  (text-property-search-forward 'niwa-view-tool-use-id "original" #'equal)))
      (niwa-view-toggle-section)
      (goto-char (point-min))
      (should-not (search-forward "ERGEBNIS — 語" nil t))
      (with-current-buffer data-buf
        (should (niwa-session-artifacts-rotate-segment session data-buf "Summary.")))
      (show)
      (should (niwa-view-historical-segment-p)))))

;; Rows that keep facts of their own: a command and two agent starts, the
;; second from Lisp.
(defun niwa-batch-test--insert-rows (session)
  "Insert a turn of rows after turn 1 of the current buffer of SESSION.
Its agents a1 and a2 have saved entries that say they run."
  (cl-flet ((row (id form result facts)
              (insert "#+begin_tool\n"
                      (propertize (concat (prin1-to-string form) "\n\n" result "\n"
                                          (niwa-tool-render-data-format facts id))
                                  'gptel (cons 'tool id))
                      "#+end_tool\n"))
            (start (name)
              (list :kind 'collaboration-event :event 'started :path (concat "/root/" name)
                    :agent-id name :status 'running)))
    (goto-char (point-min))
    (search-forward "Frage 02")
    (goto-char (match-beginning 0))
    (insert "Arbeite ü日本\n")
    (row "b1" '(:name "bash" :args (:command "printf ü")) "ERGEBNIS — 語"
         '(:kind bash :execution-id "exec-1" :state completed :status success))
    (row "s1" '(:name "agent-start" :args (:task_name "a1" :message "m")) "Gestartet ü" (start "a1"))
    (let ((args '(:task_name "a2" :message "m")))
      (row "e1" '(:name "eval" :args (:expression "(niwa-call-tool \"agent-start\" :task_name \"a2\" :message \"m\")"))
           "Result:\n{\"path\":\"/root/a2\"}"
           (list :kind 'eval :direct-tool "agent-start" :status 'success
                 :calls (list (list :id "e1/1" :order 1 :tool "agent-start" :args args :status 'success
                                    :result "{\"path\":\"/root/a2\"}" :render-data (start "a2"))))))
    (insert (propertize "Erledigt — 語\n" 'gptel 'response)))
  (dolist (name '("a1" "a2"))
    (push (list name :agent-path (concat "/root/" name) :status 'running)
          (niwa-session-agent-transcripts session))))

(defun niwa-batch-test--show-rows (session data-buf seal)
  "Show all of SESSION's DATA-BUF, with its rows sealed when SEAL."
  (with-current-buffer data-buf
    (niwa-batch-test--insert-rows session)
    (niwa-session-artifacts-stabilize-gptel-bounds)
    (niwa-session-artifacts-save session data-buf t)
    (when seal
      (let ((niwa-session-seal-threshold 10)) (should (niwa-session-seal-turn session data-buf)))
      (should-not (string-search "ERGEBNIS" (buffer-string)))))
  (niwa-view--full-rerender)
  (should (string-search "Started /root/a1" (buffer-string))))

(niwa-deftest niwa-view-agent-start-status (:quiet t)
  (niwa-batch-test--with-sealable
    (let ((niwa-view-render-page-bytes 100000) (niwa-view-tool-group-collapse-threshold 100)
          (niwa-view-render--search-pages (mapcar #'list (number-sequence 0 20000 8)))
          (niwa-view-agent-refresh-delay 0) restored)
      (niwa-tools-register)
      (cl-flet ((shown (name)
                  (goto-char (point-min))
                  (search-forward (concat "Started /root/" name))
                  (goto-char (match-beginning 0))
                  (list (char-before (1- (point))) (get-text-property (point) 'niwa-view-agent-status)))
                (settle (name status)
                  (setf (plist-get (cdr (assoc name (niwa-session-agent-transcripts session))) :status) status)
                  (cl-letf (((symbol-function 'niwa-view-rerender)
                             (lambda (&rest _) (ert-fail "Redrew the transcript"))))
                    (niwa-view-refresh-agent-rendering view-buf (concat "/root/" name)))))
        (niwa-batch-test--show-rows session data-buf ,seal)
        ;; Without a retained agent a row does not run, whatever is saved.
        (should (equal '(?… nil) (shown "a1")))
        (should (equal '(?… nil) (shown "a2")))
        (setf (niwa-session-agent-registry session)
              (cl-loop for name in '("a1" "a2") for path = (concat "/root/" name)
                       collect (cons path (niwa-agent-record--create :id name :path path :activity 'running))))
        (niwa-view--full-rerender)
        (should (equal '(?● running) (shown "a1")))
        (should (equal '(?● running) (shown "a2")))
        ;; Settling refreshes the row in place; a redraw agrees.
        (settle "a1" 'completed)
        (settle "a2" 'error)
        (dotimes (_ 2)
          (should (equal '(?✓ completed) (shown "a1")))
          (should (equal '(?× error) (shown "a2")))
          (niwa-view--full-rerender))
        ;; An agent that starts again runs again.
        (settle "a1" 'running)
        (should (equal '(?● running) (shown "a1")))
        ;; A cold reopen reads the status from the sidecar.
        (setf (niwa-session-agent-registry session) nil)
        (with-current-buffer data-buf (niwa-session-artifacts-save session data-buf t))
        (let ((directory (niwa-session-save-path session)) (view (generate-new-buffer " *test-reopened-view*")))
          (test-niwa-session-persistence--release-and-kill data-buf session)
          (unwind-protect
              (progn
                (setq restored (niwa-session-persistence-restore
                                directory nil nil (niwa-session-workspace session)))
                (niwa-view--setup view restored)
                (with-current-buffer view
                  (niwa-view--full-rerender)
                  (should (equal '(?… nil) (shown "a1")))
                  (should (equal '(?× error) (shown "a2")))))
            (dolist (buffer (buffer-list))
              (when (eq (buffer-local-value 'niwa--data-buffer buffer) restored) (kill-buffer buffer)))
            (test-niwa-session-persistence--release-and-kill
             restored (and (buffer-live-p restored) (buffer-local-value 'niwa--session restored))))))))
  (seal) nil t)

(niwa-deftest niwa-view-audit-insert-history-link/sealed (:quiet t)
  (niwa-batch-test--with-sealable
    (let ((niwa-view-render-page-bytes 100000) (niwa-view-tool-group-collapse-threshold 100)
          (niwa-view-render--search-pages (mapcar #'list (number-sequence 0 20000 8))))
      (niwa-tools-register)
      (niwa-batch-test--show-rows session data-buf ,seal)
      (goto-char (point-min))
      (goto-char (prop-match-beginning
                  (text-property-search-forward 'niwa-view-tool-use-id "b1" #'equal)))
      (niwa-view-toggle-section)
      (should (search-forward "ERGEBNIS — 語" nil t))
      (let (shown)
        (cl-letf (((symbol-function 'niwa-view-audit-show-history) (lambda (id) (setq shown id))))
          (funcall (get-text-property
                    (text-property-not-all (point) (point-max) 'niwa-view-zone-activate nil)
                    'niwa-view-zone-activate)))
        (should (equal "exec-1" shown)))))
  (seal) nil t)

(niwa-deftest niwa-view-render--priority-turns/sealed (:quiet t)
  (niwa-batch-test--with-sealable
    (with-current-buffer data-buf
      (let ((niwa-session-seal-threshold 10)) (should (niwa-session-seal-turn session data-buf))))
    (niwa-view--full-rerender)
    (let* ((origin (plist-get niwa-view-render--pages :origin))
           (niwa-view-render--search-pages
            (mapcar (lambda (offset) (list (+ origin offset))) (number-sequence 0 2000 8))))
      ;; A redraw in the background draws the turn under the reader first.
      (dolist (text '("Antwort 01" "Antwort 05" "Antwort 08"))
        (niwa-view--full-rerender)
        (goto-char (point-min))
        (search-forward text)
        (let ((priority (symbol-function 'niwa-view-render--priority-turns)) first)
          (cl-letf (((symbol-function 'niwa-view-render--priority-turns)
                     (lambda (turns &optional anchors-only)
                       (let ((selected (funcall priority turns anchors-only)))
                         (unless anchors-only (setq first selected))
                         selected))))
            (niwa-view-render-batched-full)
            (cl-loop repeat 200 until first
                     do (niwa-view-render--batch-step view-buf niwa-view-render--batch)))
          (niwa-view-render-cancel-batch)
          (should (= 1 (length first)))
          (should (string-search text (niwa-batch-test--page-text (list :turns first) data-buf))))))))

(niwa-deftest niwa-view-render--page-index/sealed-targets ()
  ,test
  (test)
  :doc "sealed prompt-index targets resolve through paging"
  (niwa-batch-test--with-sealable
    (with-current-buffer data-buf
      (let ((niwa-session-seal-threshold 10))
        (should (niwa-session-seal-turn session data-buf))))
    (goto-char (point-max))
    (niwa-view--full-rerender)
    (let ((entry (cl-find "fork-01" (cdr (assoc 1 (niwa-session-prompt-index session)))
                          :key (lambda (prompt) (plist-get prompt :fork-point-id)) :test #'equal))
          (id (niwa-session-session-id session))
          target)
      (should (plist-get entry :part))
      (should-not (string-search "Antwort 01" (buffer-string)))
      :doc "a variant switch target in a sealed part loads its page and button"
      (cl-letf (((symbol-function 'niwa-session-persistence-conversation-variants)
                 (lambda (_session _id &optional _sessions)
                   `((:variant-origin source :summary (:session-id ,id))
                     (:variant-origin conversation :summary (:session-id "child"))))))
        (niwa-view-goto-conversation-variant "fork-01"))
      (should (string-search "Antwort 01" (buffer-substring (point) (point-max))))
      :doc "the settled response there is the prompt index's sealed fork target"
      (setq target (niwa-view-fork-point-at-point))
      (should (equal "fork-01" (plist-get target :fork-point-id)))
      (should (equal (plist-get entry :part) (plist-get target :part)))
      (should (= (plist-get entry :transcript-cutoff) (plist-get target :transcript-cutoff)))
      :doc "an armed fork there dims only rows after its response"
      (setq-local niwa-view--armed-session-fork target)
      (unwind-protect
          (progn
            (niwa-view--dim-unforked-turns)
            (should (< (save-excursion (goto-char (point-min)) (search-forward "Antwort 01"))
                       (overlay-start niwa-view--armed-session-fork-overlay))))
        (setq-local niwa-view--armed-session-fork nil)
        (niwa-view--dim-unforked-turns))
      :doc "an archived sealed segment leads with its first part"
      (let ((head (niwa-view--segment-head session 1)))
        (unwind-protect
            (should (string-search "Frage 00" (with-current-buffer head (buffer-string))))
          (kill-buffer head)))
      :doc "a jump to an archived sealed prompt shows that prompt"
      (save-window-excursion
        (set-window-buffer (selected-window) view-buf)
        (setf (niwa-session-current-segment session) 2)
        (should-error (niwa-view-segments-jump-to-prompt
                       1 (1+ (plist-get entry :pos)) nil (plist-get entry :part))
                      :type 'user-error)
        (should-not (niwa-view-historical-segment-p))
        (niwa-view-segments-jump-to-prompt
         1 (plist-get entry :pos) (selected-window) (plist-get entry :part))
        (should (niwa-view-historical-segment-p))
        (forward-line 1)
        (should (looking-at "Frage 01"))))))


(defun niwa-batch-test--rows ()
  "Return the rendered transcript's text and its runs as (TEXT PROPERTIES).
Keep property names, with values only when they are symbols or strings;
turn ids are fresh per render."
  (let ((pos (or (text-property-any (point-min) (point-max) 'niwa-view-type 'compaction-summary)
                 (text-property-not-all (point-min) (point-max) 'niwa-view-turn-context nil)))
        (limit (niwa-view-transcript-tail)) runs)
    (while (< pos limit)
      (let ((next (next-property-change pos nil limit)))
        (push (list (buffer-substring-no-properties pos next)
                    (sort (cl-loop for (key value) on (text-properties-at pos) by #'cddr
                                   collect (if (and (or (symbolp value) (stringp value))
                                                    (not (eq key 'niwa-view-turn-id)))
                                               (list key value)
                                             (list key)))
                          (lambda (a b) (string< (car a) (car b)))))
              runs)
        (setq pos next)))
    (list (buffer-substring-no-properties (point-min) limit) (nreverse runs)
          (mapcar (lambda (overlay) (overlay-properties overlay)) (overlays-in (point-min) limit)))))

(niwa-deftest niwa-view-render--page-index/sealed-rows ()
  ,test
  (test)
  :doc "sealed turns render the uncut segment's rows, buttons and compaction row"
  (niwa-batch-test--with-sealable
    (cl-letf (((symbol-function 'niwa-session-persistence-conversation-variants)
               (lambda (_session _id &optional _sessions)
                 `((:variant-origin source :summary (:session-id ,(niwa-session-session-id session)))
                   (:variant-origin conversation :summary (:session-id "child"))))))
      (with-current-buffer data-buf
        (goto-char (niwa-session-artifacts-content-start data-buf))
        (insert (niwa-session-artifacts-summary-block "Earlier work.") "\n")
        (niwa-session-artifacts-save session data-buf t))
      (goto-char (point-max))
      (niwa-view--full-rerender)
      (let* ((length (with-current-buffer data-buf
                       (- (point-max) (niwa-session-artifacts-content-start data-buf))))
             (uncut (progn (niwa-batch-test--render-all length) (niwa-batch-test--rows)))
             reads header)
        (should (string-search "conversation compacted" (car uncut)))
        (should (= 9 (cl-count-if (lambda (run) (assq 'niwa-view-variant-fork-point-id (cadr run)))
                                  (cadr uncut))))
        (with-current-buffer data-buf
          (let ((niwa-session-seal-threshold 10))
            (should (niwa-session-seal-turn session data-buf)))
          (should (string-search "#+begin_summary"
                                 (niwa-session-seal-part-text
                                  session (car (niwa-selection-sealed-parts))))))
        :doc "the tail alone shows no sealed row"
        (goto-char (point-max))
        (niwa-view--full-rerender)
        (should-not (string-search "conversation compacted" (buffer-string)))
        :doc "every sealed row carries the uncut row's text, properties and overlays"
        (niwa-batch-test--render-all length)
        (should (equal uncut (niwa-batch-test--rows)))
        :doc "previous-query within the tail reads no part"
        (with-current-buffer data-buf (niwa-batch-test--sealed-turns 9 11))
        (goto-char (point-max))
        (niwa-view--full-rerender)
        (setq reads niwa-session-seal-reads
              header (niwa-view-segments-prompt-header
                      data-buf (with-current-buffer data-buf
                                 (goto-char (point-max)) (search-backward "Frage 10"))))
        (goto-char header)
        (niwa-view-previous-user-query)
        (should (equal "Frage 09" (save-excursion (forward-line 1) (buffer-substring-no-properties (point) (+ (point) 8)))))
        (should (= reads niwa-session-seal-reads))
        (niwa-view-previous-user-query)
        (should (equal "Frage 08" (save-excursion (forward-line 1) (buffer-substring-no-properties (point) (+ (point) 8)))))
        (should (= reads niwa-session-seal-reads))
        (niwa-view-previous-user-query)
        (should (equal "Frage 07" (save-excursion (forward-line 1) (buffer-substring-no-properties (point) (+ (point) 8)))))
        (should (= reads niwa-session-seal-reads))
        :doc "previous-query from the tail's first prompt reads only the last sealed part"
        (niwa-view-previous-user-query)
        (should (equal "Frage 06" (save-excursion (forward-line 1) (buffer-substring-no-properties (point) (+ (point) 8)))))
        (should (= (1+ reads) niwa-session-seal-reads))
        (should (= 1 (length niwa-view-render--parts)))
        :doc "next-query returns to the tail without reading again"
        (niwa-view-next-user-query)
        (should (equal "Frage 07" (save-excursion (forward-line 1) (buffer-substring-no-properties (point) (+ (point) 8)))))
        (should (= (1+ reads) niwa-session-seal-reads))))))

(defun niwa-batch-test--seal-at (session data text)
  "Seal SESSION's DATA before the turn starting with TEXT.
Return the parts read outside the seal's own projection."
  (with-current-buffer data
    (let ((cut (save-excursion (goto-char (point-min)) (search-forward text) (match-beginning 0)))
          (niwa-session-seal-threshold 10) (reads niwa-session-seal-reads) (prepare 0)
          (projection (symbol-function 'niwa-session-seal-prepare)))
      (cl-letf (((symbol-function 'niwa-session-seal--cut) (lambda (&rest _) cut))
                ((symbol-function 'niwa-session-seal-prepare)
                 (lambda (&rest args)
                   (let ((before niwa-session-seal-reads))
                     (prog1 (apply projection args)
                       (cl-incf prepare (- niwa-session-seal-reads before)))))))
        (should (niwa-session-seal-turn session data)))
      (- niwa-session-seal-reads reads prepare))))

(defun niwa-batch-test--shown (window)
  "Return the text at WINDOW's start and at its point."
  (mapcar (lambda (pos) (buffer-substring-no-properties pos (min (point-max) (+ pos 24))))
          (list (window-start window) (window-point window))))

(niwa-deftest niwa-view-render--page-index/sealed-rebase ()
  ,test
  (test)
  :doc "sealing keeps every reader on its text and reads only the parts readers show"
  (niwa-batch-test--with-sealable
    (with-current-buffer data-buf
      (niwa-batch-test--sealed-turns 9 30)
      (niwa-session-artifacts-save session data-buf t))
    (goto-char (point-max))
    (niwa-view--full-rerender)
    (let* ((length (with-current-buffer data-buf
                     (- (point-max) (niwa-session-artifacts-content-start data-buf))))
           (uncut (niwa-batch-test--render-all length))
           reads before restored)
      (save-window-excursion
        (delete-other-windows)
        (set-window-buffer (selected-window) view-buf)
        (let ((top (selected-window)) (bottom (split-window)))
          (set-window-buffer bottom view-buf)
          (dolist (place `((,bottom "Frage 28") (,top "Frage 10")))
            (goto-char (point-min))
            (search-forward (cadr place))
            (set-window-start (car place) (line-beginning-position) t)
            (set-window-point (car place) (- (point) 3)))
          (setq before (mapcar #'niwa-batch-test--shown (list top bottom))
                reads (niwa-batch-test--seal-at session data-buf "Frage 20"))
          (should (equal before (mapcar #'niwa-batch-test--shown (list top bottom))))
          (should (equal (cadr (car before)) (buffer-substring-no-properties (point) (+ (point) 24))))
          (should (niwa-view-render-source-part
                   (marker-buffer (car (get-text-property (window-point top) 'niwa-view-source)))))
          (niwa-view--full-rerender)
          (should (equal before (mapcar #'niwa-batch-test--shown (list top bottom))))
          :doc "only the part under the reader in the sealed prefix is read"
          (should (= 1 reads))
          (should (= 1 (length niwa-view-render--parts)))
          :doc "a second seal outside every reader's pages reads no part"
          (should (= 0 (niwa-batch-test--seal-at session data-buf "Frage 22")))
          (should (= 2 (length (niwa-selection-sealed-parts data-buf))))
          (should (equal before (mapcar #'niwa-batch-test--shown (list top bottom))))))
      :doc "a cold reopen renders the sealed segment from its frame like the uncut one"
      (let ((directory (niwa-session-save-path session)))
        (test-niwa-session-persistence--release-and-kill data-buf session)
        (unwind-protect
            (let ((view (generate-new-buffer " *test-reopened-view*")))
              (setq restored (niwa-session-persistence-restore
                              directory nil nil (niwa-session-workspace session)))
              (should (= 2 (length (niwa-selection-sealed-parts restored))))
              (niwa-view--setup view restored)
              (unwind-protect
                  (with-current-buffer view
                    (goto-char (point-max))
                    (niwa-view--full-rerender)
                    (should (equal uncut (niwa-batch-test--render-all length))))
                ;; Restoring also opens the session's own view; close every view of it.
                (dolist (buffer (buffer-list))
                  (when (eq (buffer-local-value 'niwa--data-buffer buffer) restored)
                    (kill-buffer buffer)))))
          (test-niwa-session-persistence--release-and-kill
           restored (and (buffer-live-p restored) (buffer-local-value 'niwa--session restored))))))))

(niwa-deftest niwa-view-render--page-index/sealing-pause ()
  ,test
  (test)
  :doc "reader updates pause from a seal's capture until its rebase renders"
  (niwa-batch-test--with-sealable
    (with-current-buffer data-buf
      (niwa-batch-test--sealed-turns 9 30)
      (niwa-session-artifacts-save session data-buf t))
    (goto-char (point-max))
    (niwa-view--full-rerender)
    (let ((renders 0))
      (cl-letf (((symbol-function 'niwa-view-render--cache-current-p) #'ignore)
                ((symbol-function 'niwa-view-render-batched-full) (lambda () (cl-incf renders))))
        (dolist (abort '(t nil))
          (let ((rebase (niwa-view-render-sealing data-buf)))
            (should niwa-view-render--sealing)
            (niwa-view-render-page-update view-buf)
            (should (= 0 renders))
            (funcall rebase abort)
            (should-not niwa-view-render--sealing)))
        (niwa-view-render-page-update view-buf)
        (should (= 1 renders))))))

(provide 'test-niwa-view-render-batch)
;;; test-niwa-view-render-batch.el ends here
