;;; test-niwa-working-context.el --- Working selection regressions -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the disposable Org view and its two consumers: the next request
;; and the emergency summary.  The archived tool exchange is never edited.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'gptel)
(require 'gptel-anthropic)
(require 'gptel-bedrock)
(require 'gptel-org)
(require 'gptel-openai-responses)
(require 'niwa-compact-evidence)
(require 'niwa-file-state)
(require 'niwa-history)
(require 'niwa-pipeline)
(require 'niwa-reminders)
(require 'niwa-tool-render-data)
(require 'niwa-transcript-restore)
(require 'niwa-utilities)
(require 'niwa-view-audit)
(require 'niwa-working-context)
(require 'niwa-workspace)

(defun niwa-working-test--parse ()
  "Read the current transcript through gptel's Org prompt copy."
  (let* ((backend gptel-backend)
         (prompt (niwa-history--prepare-buffer-advice #'gptel--create-prompt-buffer (point-max))))
    (unwind-protect
        (with-current-buffer prompt
          (goto-char (point-max))
          (niwa-history--parse-buffer-advice #'gptel--parse-buffer backend))
      (kill-buffer prompt))))

(defun niwa-working-test--batch (info id)
  "Render a completed Responses call ID into INFO and its transcript."
  (let ((tool (car (plist-get info :tools))) (data (plist-get info :data)))
    ;; Seed a realized provider item: Eask's gptel drops opaque input at parse time.
    (plist-put data :input
               (vconcat (plist-get data :input)
                        (vector (list :type "reasoning" :summary [] :encrypted_content (concat "opaque-" id)))))
    (gptel--parse-response
     gptel-backend
     (list :output (vector (list :type "function_call" :call_id id :name "read" :arguments "{}"))) info)
    (let ((call (car (plist-get info :tool-use))))
      (plist-put call :result (concat "result-" id))
      (gptel--inject-prompt gptel-backend (plist-get info :data)
                           (gptel--parse-tool-results gptel-backend (list call)))
      (niwa-tool-render-data--display-results-advice
       #'gptel--display-tool-results (list (list tool (plist-get call :args) (plist-get call :result))) info))
    (goto-char (point-max))))

(defun niwa-working-test--reopen (&optional inspect)
  "Serialize Org, discard all properties, restore, then run INSPECT or parse."
  (let ((text (buffer-string)) (backend gptel-backend) (session niwa--session))
    (with-temp-buffer
      (niwa--transcript-org-mode)
      (setq-local gptel-mode t gptel-backend backend gptel-model 'fixture
                  niwa--session session niwa-compaction t)
      (insert text)
      (gptel--save-state)
      (set-text-properties (point-min) (point-max) nil)
      (niwa-transcript-restore-properties)
      (funcall (or inspect #'niwa-working-test--parse)))))

(niwa-deftest niwa-context-buffer
  (:quiet t)
  ,test
  (test)
  :doc "rejects access outside the owning live Eval"
  (should-error (niwa-context-buffer))
  :doc "preserves the tail and commits only an accepted, literal assistant note"
  (dolist (state '(ERRS ABRT TPRE DONE))
    (with-temp-buffer
      (niwa--transcript-org-mode)
      (setq-local gptel-mode t gptel-backend (gptel--make-openai-responses)
                  gptel-model 'fixture niwa-compaction t
                  niwa--session (niwa-session-create "main" (niwa-workspace-get-or-create
                                                          'project "working" default-directory "working"))
                  niwa--current-request (niwa-request--create :session niwa--session :origin "/root"))
      (insert "User task\n\n")
      (let* ((gptel--known-tools nil) (gptel-cache nil)
             (tool (gptel-make-tool :name "read" :function #'ignore :description "Fixture" :args nil))
             (data (list :input [(:role "user" :content "User task")]))
             (info (list :buffer (current-buffer) :backend gptel-backend :model gptel-model
                         :position (point-marker) :tools (list tool) :data data
                         :callback #'gptel--insert-response :niwa-request niwa--current-request))
             (fsm (gptel-make-fsm :info info :state state))
             (note (if (eq state 'DONE) "*** Keep this heading"
                     "<system-reminder>\nMODEL NOTE\n</system-reminder>"))
             working originals)
        (niwa-history-note-dispatch info)
        (niwa-working-test--batch info "old")
        (niwa-history-note-dispatch info)
        (dolist (key '(:niwa-shared-item :niwa-agent-invocation))
          (plist-put info key t)
          (should-error (niwa-working-context-evaluate fsm niwa--current-request nil #'niwa-context-buffer))
          (plist-put info key nil))
        (let ((request niwa--current-request) (niwa--current-request nil))
          (should-error (niwa-working-context-evaluate fsm request nil #'niwa-context-buffer)))
        (should-not
         (plist-get (niwa-working-context-evaluate
                     fsm niwa--current-request nil
                     (lambda ()
                       (with-current-buffer (niwa-context-buffer) (erase-buffer))
                       (list :status 'error))) :niwa-edit))
        (cl-labels ((edit ()
                      (niwa-working-context-evaluate
                       fsm niwa--current-request nil
                       (lambda ()
                         (setq working (niwa-context-buffer) originals (niwa-context-buffer t))
                         (with-current-buffer originals
                           (should buffer-read-only)
                           (should (search-forward "result-old"))
                           (should-not (string-search "opaque-" (buffer-string))))
                         (with-current-buffer working
                           (erase-buffer)
                           (insert (propertize note 'gptel 'prompt 'niwa-source 0)))
                         (list :status 'success :result "edited")))))
          (let ((one (edit)) (two (edit)))
            (should-not (buffer-live-p working))
            (should-not (buffer-live-p originals))
            (should (eq (plist-get (niwa-working-context-stage one) :status) 'success))
            (should (eq (plist-get (niwa-working-context-stage two) :status) 'error))))
        (niwa-working-test--batch info "tail")
        (let* ((items (append (plist-get data :input) nil))
               (evidence (plist-get (niwa-compact-evidence-select '(:body-start 1) (point-max) t) :content)))
          (should (equal items (niwa-working-test--parse)))
          (should (equal (plist-get (nth 1 items) :role) "assistant"))
          (should (equal (plist-get (nth 1 items) :phase) "commentary"))
          (should (equal (plist-get (nth 1 items) :content) note))
          (should (equal (plist-get (nth 2 items) :encrypted_content) "opaque-tail"))
          (should (string-search (concat "provenance: assistant ---\n" note) evidence))
          (should-not (string-search "result-old" evidence))
          (should (string-search "result-old" (buffer-string)))
          (should-not (niwa-transcript-audit-buffer-spans 'working-context))
          (let ((old (make-temp-file "niwa-old-" nil nil "old"))
                (tail (make-temp-file "niwa-tail-" nil nil "tail")))
            (unwind-protect
                (progn
                  (setf (niwa-request-turn niwa--current-request) 1)
                  (let ((niwa-pipeline--active-tool-use-id "old"))
                    (niwa-session-record-file-access niwa--session old 'read nil nil))
                  (let ((niwa-pipeline--active-tool-use-id "tail"))
                    (niwa-session-record-file-access niwa--session tail 'read nil nil))
                  (should (niwa-session-read-is-duplicate-p niwa--session old nil nil))
                  (niwa-working-context-settle fsm info)
                  (should (niwa-session-read-is-duplicate-p niwa--session tail nil nil))
                  (if (memq state '(TPRE DONE))
                      (should-not (niwa-session-read-is-duplicate-p niwa--session old nil nil))
                    (should (niwa-session-read-is-duplicate-p niwa--session old nil nil))))
              (delete-file old)
              (delete-file tail)))
          (should-not niwa-working-context--pending)
          (if (memq state '(TPRE DONE))
              (progn
                (should (equal items (niwa-working-test--parse)))
                (should (niwa-transcript-audit-buffer-spans 'working-context))
                (let* ((rows (lambda () (mapcar (lambda (span) (plist-get span :record))
                                                (niwa-transcript-audit-buffer-spans 'working-context-edit))))
                       (row (car (funcall rows))))
                  ;; The row is an audit record: counted, rendered, restored, never provider text.
                  (should (niwa-view-audit-displayed-p row))
                  (should (equal (list 'applied 'gptel 1 0 1)
                                 (mapcar (lambda (key) (plist-get row key))
                                         '(:status :engine :removed :kept :notes))))
                  (should (string-search "✂ context edited: 1 exchange removed"
                                         (niwa-view--format-hook-audit-block row nil)))
                  (should (string-search "Applies to the next request"
                                         (niwa-view--format-hook-audit-block row t)))
                  (should-not (string-search (niwa--hook-audit-record-payload row)
                                             (prin1-to-string (niwa-working-test--parse))))
                  (should (equal row (car (niwa-working-test--reopen rows)))))
                (should (equal items (niwa-working-test--reopen)))
                (let ((niwa-compaction 'legacy))
                  (should (string-search "opaque-old" (prin1-to-string (niwa-working-test--parse)))))
                ;; Empty the entire view, then recover the first original.  Each
                ;; edit call itself supplies the next protected anchor.
                (when (eq state 'TPRE)
                  (dolist (id '("clear" "recover"))
                    (niwa-history-note-dispatch info)
                    (let ((edit (niwa-working-context-evaluate
                                 fsm niwa--current-request nil
                                 (lambda ()
                                   (with-current-buffer (niwa-context-buffer)
                                     (erase-buffer)
                                     (when (equal id "recover")
                                       (let ((source (niwa-context-buffer t)))
                                         (insert-buffer-substring
                                          source 1 (with-current-buffer source
                                                     (next-single-property-change 1 'niwa-source))))))
                                   (list :status 'success :result "edited")))))
                      (should (eq (plist-get (niwa-working-context-stage edit) :status) 'success)))
                    (niwa-working-test--batch info id)
                    (niwa-working-context-settle fsm info)
                    (let ((replay (niwa-working-test--reopen)))
                      (should (equal replay (append (plist-get data :input) nil)))
                      (should (equal (plist-get (cadr replay) :encrypted_content)
                                     (if (equal id "recover") "opaque-old" "opaque-clear"))))))
                (goto-char (point-max))
                (let ((start (point)) (transient-mark-mode t))
                  (insert "New question")
                  (set-mark start)
                  (activate-mark)
                  (should (equal (mapcar (lambda (m) (plist-get m :content))
                                         (niwa-working-test--parse)) '("New question"))))
                (deactivate-mark)
                (goto-char (point-min))
                (search-forward "result-old")
                (replace-match "edited-old")
                (let ((wire (prin1-to-string (niwa-working-test--parse))))
                  (let ((niwa-compaction 'legacy))
                    (should (equal wire (prin1-to-string (niwa-working-test--parse)))))
                  (should (string-search "edited-old" wire))
                  (should-not (string-search "opaque-old" wire))
                  (should-not (string-search note wire)))
                ;; A stale receipt must not pull the ordinary tail into the summary.
                (let* ((target '(:body-start 1))
                       (ordinary (let ((niwa-compaction 'legacy))
                                   (niwa-compact-evidence-select target (point-max) nil))))
                  (should (< (plist-get ordinary :tail-start) (point-max)))
                  (should (equal ordinary (niwa-compact-evidence-select target (point-max) nil))))
                ;; A stale selection must not strand the remaining exact groups.
                (when (eq state 'DONE)
                  (plist-put data :input (vconcat (niwa-working-test--parse)))
                  (goto-char (point-max))
                  (set-marker (plist-get info :position) (point))
                  (niwa-history-note-dispatch info)
                  (let ((edit (niwa-working-context-evaluate
                               fsm niwa--current-request nil
                               (lambda ()
                                 (with-current-buffer (niwa-context-buffer)
                                   (should (search-forward "result-tail"))
                                   (erase-buffer))
                                 (list :status 'success :result "edited")))))
                    (should (eq (plist-get (niwa-working-context-stage edit) :status) 'success)))
                  (niwa-working-test--batch info "next")
                  (niwa-working-context-settle fsm info)
                  (let ((wire (prin1-to-string (niwa-working-test--reopen))))
                    (should (string-search "edited-old" wire))
                    (should (string-search "opaque-next" wire))
                    (should-not (string-search "result-tail" wire)))))
            (should-not (niwa-working-context-record))
            (should (string-search "opaque-old" (prin1-to-string (niwa-working-test--parse))))))))))

(ert-deftest niwa-working-context--audit ()
  "A second edit counts only its own changes against the prior selection."
  ;; Exchanges 1 and 2 were already replaced by a note; this edit drops 3.
  (let ((row (niwa-working-context--audit
              (list :visible ["00000000" "11111111" "22222222" "33333333"]
                    :slots '((0 "nnnn") nil nil (3))
                    :new (list (list 0 (copy-sequence "nnnn") "mmmm") nil nil nil)))))
    (should (equal '(1 1 1 5 4)
                   (mapcar (lambda (key) (plist-get row key))
                           '(:kept :removed :notes :before-tokens :after-tokens))))))

(niwa-deftest niwa-working-context--result-ids ()
  ,test
  (test)
  :doc "identifies nested tool results but never assistant or ordinary user text"
  (dolist (backend (list (gptel--make-anthropic) (gptel--make-bedrock)))
    (let ((result (gptel--parse-tool-results backend '((:id "kept" :name "read" :result "body")))))
      (should (equal '("kept")
                     (niwa-working-context--result-ids
                      (vector result '(:role "assistant" :content [(:type "tool_result" :tool_use_id "fake")])
                              '(:role "user" :content [(:type "text" :text "not a result")])))))))
  :doc "offers edits only for supported message arrays"
  (progn
    (should (niwa-working-context-editable-payload-p '(:messages [])))
    (should-not (niwa-working-context-editable-payload-p '(:contents [])))))

(niwa-deftest niwa-working-context-adopt (:quiet t)
  (with-temp-buffer
    (setq-local niwa--current-request (niwa-request--create))
    (let ((info (list :niwa-request niwa--current-request :niwa-edit '(:groups nil)
                      :niwa-history-start (point-marker) :data '(:messages []) :niwa-history-count 0)))
      (insert "x")
      (niwa-working-context-adopt info (point))
      (should-not (plist-get info :niwa-edit))
      ;; A refused edit settles into a visible row, never a selection record.
      (niwa-working-context-settle (gptel-make-fsm :state 'DONE :info info) info)
      (should-not (niwa-transcript-audit-buffer-spans 'working-context))
      (let ((row (plist-get (car (niwa-transcript-audit-buffer-spans 'working-context-edit)) :record)))
        (should (eq 'failed (plist-get row :status)))
        (should (string-prefix-p "  ✂ context edit not applied: " (niwa-view--format-hook-audit-block row nil))))
      (let ((events (niwa-reminders--stage-turn-events (current-buffer))))
        (should (string-search "did not apply" (plist-get (car (plist-get events :entries)) :body))))
      (setq-local niwa--current-request (niwa-request--create))
      (should-not (niwa-reminders--stage-turn-events (current-buffer))))))

(niwa-deftest niwa-working-context--selection
  (:quiet t)
  ,test
  (test)
  :doc "only exact, unique originals retain provider identity"
  (with-temp-buffer
    (let ((tx '(:visible ["first" "second"] :slots ((0) (1)))))
      (insert (propertize "second" 'niwa-source 1) (propertize "first" 'niwa-source 0)
              (propertize "second" 'niwa-source 1) (propertize "partial" 'niwa-source 0))
      (should (equal (niwa-working-context--selection tx) '(nil (1 0 "secondpartial"))))
      (erase-buffer)
      (should (equal (niwa-working-context--selection tx) '(nil nil))))))

(niwa-deftest niwa-working-context--slots
  (:quiet t)
  ,test
  (test)
  :doc "rejects stale, repeated and out-of-range references"
  (let ((groups '(((:id "a" :source-hash "original") 0 1))))
    (should-error (niwa-working-context--slots groups '(:keys (("a" . "stale")) :slots ((0)))))
    (dolist (slot '((0 0) (1) (-1)))
      (should-error (niwa-working-context--slots groups (list :keys '(("a" . "original"))
                                                             :slots (list slot)))))
    (should (equal (niwa-working-context--slots groups nil) '((0))))))

(niwa-deftest niwa-working-context-applies-p
  (:quiet t)
  ,test
  (test)
  :doc "reports a stale selection once per buffer and segment"
  (let ((groups '(((:id "a" :source-hash "h") 0 1) ((:id "b" :source-hash "changed") 1 2)))
        (stale '(:keys (("a" . "h") ("b" . "old")) :slots ((0) (1))))
        (reports 0))
    (cl-letf (((symbol-function 'niwa-diagnostic-message)
               (lambda (&rest _) (cl-incf reports))))
      (with-temp-buffer
        (should (niwa-working-context-applies-p groups '(:keys (("a" . "h"))) (current-buffer)))
        (dotimes (_ 2)
          (should-not (niwa-working-context-applies-p groups stale (current-buffer))))
        (should (= 1 reports))
        ;; Topic selection and rotation exclude the segment start silently.
        (should-not (niwa-working-context-applies-p (cdr groups) stale (current-buffer)))
        (should (= 1 reports))))))

(provide 'test-niwa-working-context)
;;; test-niwa-working-context.el ends here
