;;; test-niwa-working-context.el --- Working selection regressions -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the disposable Org view and its two consumers: the next request
;; and the emergency summary.  The archived tool exchange is never edited.

;;; Code:

(require 'niwa-compact-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-compact-test-support"))
(require 'helpers
         (file-name-concat
          (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'gptel)
(require 'gptel-anthropic)
(require 'gptel-bedrock)
(require 'gptel-org)
(require 'gptel-openai-responses)
(require 'niwa-compact)
(require 'niwa-compact-evidence)
(require 'niwa-compact-estimation)
(require 'niwa-claude-code-history)
(require 'niwa-context-delivery)
(require 'niwa-gptel-retry)
(require 'niwa-file-state)
(require 'niwa-history)
(require 'niwa-mentions)
(require 'niwa-pipeline)
(require 'niwa-reminders)
(require 'niwa-selection)
(require 'niwa-tools)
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

(defun niwa-working-test--dispatch (fsm)
  "Dispatch FSM through the provider gate without staging or sending."
  (cl-letf (((symbol-function 'niwa-context-delivery-stage) #'ignore)
            ((symbol-function 'niwa-gptel-retry-dispatch) #'ignore))
    (niwa--compact-provider-dispatch fsm)))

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

(niwa-deftest niwa-context-buffer/first-dispatch (:quiet t)
  (dolist (case '(apply stale empty filtered))
    (with-temp-buffer
      (niwa--transcript-org-mode)
      (setq-local gptel-mode t gptel-backend (gptel--make-openai-responses)
                  gptel-model 'fixture niwa-compaction t
                  niwa--session (niwa-session--create :touched-files (make-hash-table))
                  niwa--current-request (niwa-request--create :session niwa--session :origin "/root"))
      (insert "Question λ\n")
      (niwa-selection-dispatch 1 (point-max) "Expanded λ")
      (insert (niwa--format-hook-audit-record
               '(:type injected-reminders :phase turn-start
                 :items ((:type context-memory :body "OBSOLETE-MEMORY")
                         (:type goal-budget :body "DELIVERY")
                         (:type context-meter :body "[harness] turn 1 | context 30 tokens | total in 30 (cached 0) out 3 | 1.0 min elapsed")))))
      (let* ((gptel-cache nil) (gptel--known-tools nil)
             (tool (gptel-make-tool :name "read" :function #'ignore :description "Fixture" :args nil))
             (system '(:role "system" :content "PROTECTED"))
             (data (list :input (vconcat (list system) (niwa-working-test--parse))))
             (info (list :buffer (current-buffer) :backend gptel-backend :model gptel-model
                         :position (point-marker) :tools (cons tool (unless (eq case 'filtered)
                                                                    (list (niwa-tool-gptel-tool (niwa-tool-ensure "eval")))))
                         :data data :callback #'gptel--insert-response :niwa-request niwa--current-request))
             (fsm (gptel-make-fsm :info info :state 'TPRE)))
        (niwa-history-note-dispatch info)
        (if (eq case 'filtered)
            (should-error (niwa-working-context-evaluate fsm niwa--current-request nil #'niwa-context-buffer))
          (let ((edit (niwa-working-context-evaluate
                       fsm niwa--current-request nil
                       (lambda ()
                         (dolist (copy (list (niwa-context-buffer) (niwa-context-buffer t)))
                           (with-current-buffer copy
                             (should (search-forward "Expanded λ"))
                             (should (search-forward "DELIVERY"))
                             (should (search-forward "[harness]"))
                             (dolist (hidden '("OBSOLETE-MEMORY" "Question" "PROTECTED"))
                               (should-not (string-search hidden (buffer-string))))))
                         (with-current-buffer (niwa-context-buffer)
                           (let ((meter (buffer-substring (previous-single-property-change (point) 'niwa-source)
                                                          (point-max))))
                             (erase-buffer)
                             (unless (eq case 'empty) (insert meter "*** Forged role"))))
                         (list :status 'success :result "edited")))))
            (when (eq case 'stale) (save-excursion (goto-char 2) (insert "X")))
            (cl-letf (((symbol-function 'niwa-history-serialize)
                       (lambda (&rest _) (ert-fail "Stage serialized the conversation"))))
              (should (eq (plist-get (niwa-working-context-stage edit) :status)
                          (if (eq case 'stale) 'error 'success)))))
          (unless (eq case 'stale)
            (niwa-working-test--batch info "current")
            (niwa-history-note-dispatch info)
            (niwa-working-context-settle fsm info)
            (let* ((items (plist-get data :input)) (replay (niwa-working-test--reopen)))
              (should (eq system (aref items 0)))
              (should (equal replay (cdr (append items nil))))
              (should (equal '("current") (niwa-working-context--result-ids items)))
              (should-not (string-match-p "Expanded\\|Question\\|DELIVERY" (prin1-to-string replay)))
              (if (eq case 'empty)
                  (should-not (plist-get (niwa-working-context-record) :selection))
                (should (equal "developer" (plist-get (car replay) :role)))
                (should (equal "assistant" (plist-get (cadr replay) :role)))))))))))

(niwa-deftest niwa-context-buffer
  (:quiet t)
  ,test
  (test)
  :doc "rejects access outside the owning live Eval"
  (should-error (niwa-context-buffer))
  :doc "preserves the tail and commits only an accepted, literal assistant note"
  (dolist (state '(ERRS ABRT TPRE DONE stale))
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
                         :position (point-marker) :tools (list tool (niwa-tool-gptel-tool (niwa-tool-ensure "eval"))) :data data
                         :callback #'gptel--insert-response :niwa-request niwa--current-request))
             (fsm (gptel-make-fsm :info info :state state))
             (note (if (eq state 'DONE) "*** Keep this heading"
                     "<system-reminder>\nMODEL NOTE\n</system-reminder>"))
             working originals before)
        (niwa-working-test--dispatch fsm)
        (niwa-working-test--batch info "old")
        (niwa-working-test--dispatch fsm)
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
                           (should (search-forward "User task"))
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
            (should (string-prefix-p "Context edit accepted." (plist-get one :result)))
            (should-not (string-search "edited" (plist-get one :result)))
            (should (string-search "literal assistant commentary" (plist-get one :result)))
            (should (eq (plist-get (niwa-working-context-stage two) :status) 'error))))
        (when (eq state 'stale)
          (save-excursion (goto-char 1) (search-forward "User task") (replace-match "EDIT task")))
        (setq before (copy-sequence (plist-get data :input)))
        (niwa-working-test--batch info "tail")
        (if (eq state 'stale)
            (progn
              (should-not (niwa-working-context-edit-selection niwa-working-context--pending))
              (should (string-search "opaque-old" (prin1-to-string data))))
        (let* ((items (append (plist-get data :input) nil))
               (evidence (plist-get (niwa-compact-evidence-select '(:body-start 1) (point-max) t) :content)))
          (should (equal items (niwa-working-test--parse)))
          (should (equal (plist-get (nth 0 items) :role) "assistant"))
          (should (equal (plist-get (nth 0 items) :phase) "commentary"))
          (should (equal (plist-get (nth 0 items) :content) note))
          (should (equal (plist-get (nth 1 items) :encrypted_content) "opaque-tail"))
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
                  (plist-put data :instructions (make-string 1200 ?s))
                  (plist-put data :tools [(:name "read" :description "tool schema")])
                  (plist-put info :tokens '(:input 70 :cached 5 :output 1))
                  (niwa-working-test--dispatch fsm)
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
                  (should (equal (list 'applied 'gptel 2 0 1)
                                 (mapcar (lambda (key) (plist-get row key))
                                         '(:status :engine :removed :kept :notes))))
                  (should (= (niwa-compact-estimation-estimate-data-tokens data)
                             (plist-get row :after-tokens)))
                  (should (= (niwa-compact-estimation-estimate-data-tokens
                              (plist-put (copy-sequence data) :input (vconcat before (cdr items))))
                             (plist-get row :before-tokens)))
                  (should (string-search "✂ context edited · request ~"
                                         (niwa-view--format-hook-audit-block row nil)))
                  (should (string-search "Measured input: 75 tokens"
                                         (niwa-view--format-hook-audit-block row t)))
                  (should-not (string-search (niwa--hook-audit-record-payload row)
                                             (prin1-to-string (niwa-working-test--parse))))
                  (should (equal row (car (niwa-working-test--reopen rows)))))
                (should (equal items (niwa-working-test--reopen)))
                (let ((native (mapconcat (lambda (item) (alist-get 'text item))
                                         (niwa-claude-code-history-content niwa--session nil (point-max)) "\n")))
                  (should-not (string-search "result-old" native))
                  (should (string-search "result-tail" native))
                  (should (string-search (json-serialize note) native)))
                (let ((niwa-compaction 'legacy))
                  (should (equal items (niwa-working-test--parse))))
                ;; Empty the entire view, then recover the first original.  Each
                ;; edit call itself supplies the next protected anchor.
                (when (eq state 'TPRE)
                  (dolist (id '("clear" "recover"))
                    (niwa-working-test--dispatch fsm)
                    (let ((edit (niwa-working-context-evaluate
                                 fsm niwa--current-request nil
                                 (lambda ()
                                   (with-current-buffer (niwa-context-buffer)
                                     (erase-buffer)
                                     (when (equal id "recover")
                                       (let ((source (niwa-context-buffer t)))
                                         (insert-buffer-substring
                                          source (with-current-buffer source (next-single-property-change 1 'niwa-source))
                                          (with-current-buffer source
                                            (next-single-property-change
                                             (next-single-property-change 1 'niwa-source) 'niwa-source))))))
                                   (list :status 'success :result "edited")))))
                      (should (eq (plist-get (niwa-working-context-stage edit) :status) 'success)))
                    (setq before (copy-sequence (plist-get data :input)))
                    (niwa-working-test--batch info id)
                    (niwa-working-test--dispatch fsm)
                    (niwa-working-context-settle fsm info)
                    (let* ((replay (niwa-working-test--reopen))
                           (row (plist-get (car (last (niwa-transcript-audit-buffer-spans 'working-context-edit))) :record))
                           (prior (plist-put (copy-sequence data) :input (vconcat before (last replay 3)))))
                      (should (= (plist-get row :before-tokens)
                                 (niwa-compact-estimation-estimate-data-tokens prior)))
                      (should (equal replay (append (plist-get data :input) nil)))
                      (should (equal (plist-get (car replay) :encrypted_content)
                                     (if (equal id "recover") "opaque-old" "opaque-clear"))))))
                (goto-char (point-max))
                (let ((start (point)) (transient-mark-mode t))
                  (insert "New question")
                  (set-mark start)
                  (activate-mark)
                  (should-error (niwa-working-test--parse) :type 'user-error))
                (deactivate-mark)
                (insert "\n* Topic\n:PROPERTIES:\n:GPTEL_TOPIC: branch\n:END:\nAnother question")
                (should-error (niwa-working-test--parse) :type 'user-error)
                (goto-char (point-min))
                (search-forward "result-old")
                (replace-match "edited-old")
                (should-error (niwa-working-test--parse) :type 'user-error)
                (should-error (niwa-compact-evidence-select '(:body-start 1) (point-max) nil)
                              :type 'user-error)
                (should (niwa-transcript-audit-buffer-spans 'working-context)))
            (should-not (niwa-working-context-record))
            (should (string-search "opaque-old" (prin1-to-string (niwa-working-test--parse)))))))))))

(ert-deftest niwa-working-context--audit ()
  "A second edit counts only its own changes against the prior selection."
  ;; Exchanges 1 and 2 were already replaced by a note; this edit drops 3.
  (let ((row (niwa-working-context--audit
              (list :visible [nil "00000000" "11111111" "22222222" "33333333"]
                    :old '(1 "nnnn" 4)
                    :new (list 1 (copy-sequence "nnnn") "mmmm")))))
    (should (equal '(1 1 1 nil nil)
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
    (let ((tx '(:visible [nil "first" "second"])))
      (insert (propertize "second" 'niwa-source 2) (propertize "first" 'niwa-source 1)
              (propertize "second" 'niwa-source 2) (propertize "partial" 'niwa-source 1))
      (should (equal (niwa-working-context--selection tx) '(2 1 "secondpartial")))
      (erase-buffer)
      (should-not (niwa-working-context--selection tx)))))

(ert-deftest niwa-selection-edit/identity ()
  "Resolve and freeze without copying materialized dialogue into the receipt."
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (insert "Input λ\n" (propertize "Early reply.\n" 'gptel 'response))
    (let* ((view (niwa-selection-resolve 1 (point-max) nil nil t))
           (ids (plist-get view :old))
           (record (plist-get (niwa-selection-edit view ids (point-max)) :record)))
      (should (equal '(1 2) ids))
      (should (equal ids (plist-get record :selection)))
      (should (equal '("Input λ\n" "Early reply.\n")
                     (mapcar (lambda (part) (plist-get part :text)) (plist-get view :sources))))
      (should-not (string-search "Early reply" (prin1-to-string record)))
      (should (equal-including-properties (buffer-string) (niwa-selection-project 1 (point-max) view))))))

(ert-deftest niwa-selection-project/order ()
  "Reorder user and assistant parts, emitting the post-frontier tail once."
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (insert "Input λ\n" (propertize "Early reply.\n" 'gptel 'response))
    (let ((record (test-niwa-compact--receipt)))
      (insert (niwa--format-hook-audit-record (plist-put record :selection '(2 1))) "New work")
      (let ((text (niwa-selection-project 1 (point-max))))
        (should (equal "Early reply.\nInput λ\nNew work" text))
        (should (eq (get-text-property 0 'gptel text) 'response))))))

(ert-deftest niwa-selection-project/invalid ()
  "Reject stale, repeated and out-of-range references."
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (insert "Input")
    (let ((record (test-niwa-compact--receipt)))
      (dolist (items '((1 1) (2) (0) (-1)))
        (should-error (niwa-selection-resolve 1 (point-max) (plist-put record :selection items))))
      (plist-put record :selection '(1))
      (goto-char 2) (insert " changed")
      (should-error (niwa-selection-resolve 1 (point-max) record)))))

(ert-deftest niwa-selection-edit/adjacent ()
  "A live tool wrapper belongs to its batch, never also the preceding user."
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local gptel-mode t gptel-backend (gptel--make-openai-responses)
                niwa--session (niwa-session--create) gptel-model 'fixture)
    (insert "Input λ\n\n")
    (let* ((gptel--known-tools nil) (gptel-cache nil)
           (tool (gptel-make-tool :name "read" :function #'ignore :description "Fixture" :args nil))
           (info (list :buffer (current-buffer) :backend gptel-backend :model gptel-model
                       :position (point-marker) :tools (list tool) :callback #'gptel--insert-response
                       :data (list :input [(:role "user" :content "Input λ")]))))
      (dotimes (i 2)
        (niwa-history-note-dispatch info)
        (niwa-working-test--batch info (format "omitted-%d" i)))
      (plist-put info :niwa-history-start (point-marker))
      (let* ((niwa-working-context--eval (list :info info))
             (groups (progn (kill-buffer (niwa-context-buffer))
                            (plist-get niwa-working-context--eval :groups)))
             (record (test-niwa-compact--receipt :groups groups :items '(1))))
        (should (equal '(user batch batch)
                       (mapcar (lambda (item) (plist-get item :role)) (plist-get record :sources))))
        (let ((print-length 1) (print-level 1))
          (should (equal record (test-niwa-compact--receipt :groups groups :items '(1)))))
        (insert (niwa--format-hook-audit-record record))
        (should (equal (niwa-working-test--reopen) '((:role "user" :content "Input λ"))))))))

(ert-deftest niwa-selection-edit/ordering ()
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (insert "Input λ")
    (goto-char (niwa-selection-dispatch 1 (point-max) "Expanded"))
    (insert (propertize "Covered answer" 'gptel 'response))
    (let ((record (test-niwa-compact--receipt)))
      (should (equal '(dispatch response)
                     (mapcar (lambda (item) (plist-get item :role)) (plist-get record :sources))))
      (should (string-empty-p (niwa-selection-project 1 (point-max) (niwa-selection-resolve 1 (point-max) (plist-put record :selection nil))))))))

(ert-deftest niwa-selection-edit/mail ()
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (insert "A" (niwa--format-hook-audit-record
                 '(:type injected-reminders :items ((:type pending-events :body "MAIL")))) "B")
    (let* ((groups (list '((:id "a") 0 1) (list '(:id "b") (1- (buffer-size)) (buffer-size))))
           (record (test-niwa-compact--receipt :groups groups :items '(2 3))))
      (should (equal '(batch event batch)
                     (mapcar (lambda (item) (plist-get item :role)) (plist-get record :sources))))
      (should (equal '(2 3) (plist-get record :selection)))
      (let ((text (niwa-selection-project 1 (point-max) (niwa-selection-resolve 1 (point-max) record groups))))
        (should (string-suffix-p "B" text))
        (should (equal (niwa--format-hook-audit-record
                        '(:type injected-reminders :items ((:type pending-events :body "MAIL"))))
                       (substring text 0 -1)))))))

(ert-deftest niwa-selection-edit/summary ()
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (insert (niwa-session-artifacts-summary-block "Prior work") "Question")
    (insert (niwa--format-hook-audit-record (test-niwa-compact--receipt)))
    (goto-char 1) (search-forward "Prior work") (replace-match "Other work")
    (should-error (niwa-selection-project 1 (point-max)) :type 'user-error)))

(ert-deftest niwa-selection-edit/child-summary ()
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (insert "Inherited text\n")
    (let ((task (point)))
      (insert "* Agent Task: example\n" (niwa-session-artifacts-summary-block "Prior work") "Question")
      (let ((record (test-niwa-compact--receipt :begin task)))
        (should (equal '(user summary user)
                       (mapcar (lambda (item) (plist-get item :role)) (plist-get record :sources))))))))

(ert-deftest niwa-selection-edit/normalized-padding ()
  (dolist (suffix '("  indented prompt\n" "\n  \nprompt\n" "\tprompt\n" "\n \r\nprompt\n"))
    (with-temp-buffer
      (niwa--transcript-org-mode)
      (insert "Question")
      (let ((record (test-niwa-compact--receipt)))
        (insert (niwa--format-hook-audit-record record) suffix)
        (niwa-transcript-normalize-properties)
        (should (equal record (plist-get (niwa-working-context-resolve) :record)))))))

(ert-deftest niwa-selection-edit/damaged ()
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (insert "Question")
    (dotimes (_ 2)
      (insert (niwa--format-hook-audit-record (test-niwa-compact--receipt))))
    (search-backward niwa--hook-audit-close)
    (backward-char 8)
    (let ((inhibit-read-only t)) (subst-char-in-region (point) (1+ (point)) (char-after) ?!))
    (should-error (niwa-selection-project 1 (point-max)) :type 'user-error)))

(ert-deftest niwa-selection-edit/truncated ()
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (insert "Question")
    (insert (niwa--format-hook-audit-record (test-niwa-compact--receipt)))
    (search-backward niwa--hook-audit-close)
    (delete-region (point) (point-max))
    (should-error (niwa-selection-project 1 (point-max)) :type 'user-error)))

(ert-deftest niwa-selection-edit/one-resolution ()
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local gptel-mode t gptel-backend (gptel--make-openai-responses)
                niwa--session (niwa-session--create) gptel-model 'fixture)
    (insert "Question")
    (insert (niwa--format-hook-audit-record (test-niwa-compact--receipt)))
    (let ((original (symbol-function 'niwa-selection--sources)) (calls 0))
      (cl-letf (((symbol-function 'niwa-selection--sources)
                 (lambda (&rest args) (cl-incf calls) (apply original args))))
        (niwa-compact-evidence-select '(:body-start 1) (point-max) t)
        (should (= 1 calls))
        (setq calls 0)
        (niwa-working-test--parse)
        (should (= 1 calls))))))

(ert-deftest niwa-selection-edit ()
  "Source roles, empty selections and transformed input survive without Eval."
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (insert "Original λ")
    (niwa-selection-dispatch 1 (point-max) "Expanded λ")
    (let ((receipt (test-niwa-compact--receipt)))
      (should (plist-get receipt :sources))
      (should-not (plist-member receipt :slots))
      (should (equal "Expanded λ" (niwa-selection-project 1 (point-max) (niwa-selection-resolve 1 (point-max) receipt))))
      (let ((empty (plist-put (copy-tree receipt) :selection nil)))
        (should (string-empty-p (niwa-selection-project 1 (point-max) (niwa-selection-resolve 1 (point-max) empty)))))
      (put-text-property 1 4 'gptel 'response)
      (should-error (niwa-selection-project 1 (point-max) (niwa-selection-resolve 1 (point-max) receipt)) :type 'user-error))))

(ert-deftest niwa-history-note-dispatch/transformed ()
  "Persist the transformed user message once, not the authored placeholder."
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local gptel-mode t gptel-backend (gptel--make-openai-responses)
                niwa--session (niwa-session--create) gptel-model 'fixture)
    (insert "Input λ")
    (let* ((info (list :buffer (current-buffer) :backend gptel-backend :position (point-marker)
                       :data nil))
           (fsm (gptel-make-fsm :info info))
           (prompt (niwa-history--prepare-buffer-advice #'gptel--create-prompt-buffer (point-max))))
      (unwind-protect
          (with-current-buffer prompt
            (erase-buffer)
            (insert "Expanded λ")
            (niwa-history-stage-input fsm)
            (plist-put info :data (list :input (vconcat (niwa-history--parse-buffer-advice
                                                         #'gptel--parse-buffer gptel-backend)))))
        (kill-buffer prompt))
      (should-not (niwa-transcript-audit-buffer-spans 'transformed-dispatch))
      (dotimes (_ 2) (niwa-history-note-dispatch info))
      (should (= 1 (length (niwa-transcript-audit-buffer-spans 'transformed-dispatch))))
      (should (string-prefix-p "Input λ" (buffer-string)))
      (should (equal (niwa-working-test--reopen) (append (plist-get (plist-get info :data) :input) nil))))))

(niwa-deftest niwa-history-note-dispatch/bedrock-image (:quiet t)
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local gptel-mode t gptel-backend (gptel--make-bedrock)
                niwa--session (niwa-session--create) niwa-compaction t gptel-model 'fixture)
    (insert "Input λ")
    (let* ((image (make-temp-file "niwa-submit" nil ".png" "pixels"))
           (info (list :buffer (current-buffer) :backend gptel-backend :position (point-marker)
                       :niwa-submitted-media (list (list image "image/png"))
                       :niwa-dispatch-input (list :original "Input λ" :prepared "Input λ"
                                                  :begin (copy-marker 1) :end (point-marker))
                       :data (list :messages (vector (list :role "user" :content [(:text "Input λ")])))))
           (fsm (gptel-make-fsm :info info)))
      (unwind-protect (niwa-tools--handle-steering-inject fsm) (delete-file image))
      (niwa-history-note-dispatch info)
      (should-not (string-search (base64-encode-string "pixels" t) (buffer-string)))
      (should (= 1 (length (niwa-transcript-audit-buffer-spans 'transformed-dispatch))))
      (should (equal (niwa-working-test--reopen) (append (plist-get (plist-get info :data) :messages) nil))))))

(niwa-deftest niwa-history-note-dispatch/image (:quiet t)
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local gptel-mode t gptel-backend (gptel--make-openai-responses)
                niwa--session (niwa-session--create) niwa-compaction t gptel-model 'fixture)
    (insert "Input λ")
    (let* ((image (make-temp-file "niwa-submit" nil ".png" "pixels"))
           (info (list :buffer (current-buffer) :backend gptel-backend :position (point-marker)
                       :niwa-submitted-media (list (list image "image/png"))
                       :niwa-dispatch-input (list :original "Input λ" :prepared "Input λ"
                                                  :begin (copy-marker 1) :end (point-marker))
                       :data (list :input (vector (list :role "user" :content "Input λ")))))
           (fsm (gptel-make-fsm :info info)))
      (unwind-protect (niwa-tools--handle-steering-inject fsm) (delete-file image))
      (niwa-history-note-dispatch info)
      (should-not (string-search (base64-encode-string "pixels" t) (buffer-string)))
      (should (= 1 (length (niwa-transcript-audit-buffer-spans 'transformed-dispatch))))
      (should (equal (niwa-working-test--reopen) (append (plist-get (plist-get info :data) :input) nil))))))

(niwa-deftest niwa-context-buffer/request-meter (:quiet t)
  ;; Measure the sent replacement once, from its own attempt; an estimator
  ;; fault leaves the size unknown and still sends.
  (dolist (mode '(measured failed))
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local gptel-mode t gptel-backend (gptel--make-openai-responses)
                gptel-model 'fixture niwa-compaction t
                niwa--session (niwa-session--create :touched-files (make-hash-table))
                niwa--current-request (niwa-request--create :session niwa--session :origin "/root"))
    (insert "Question\n")
    (let* ((gptel-cache nil) (gptel--known-tools nil)
           (tool (gptel-make-tool :name "read" :function #'ignore :description "Fixture" :args nil))
           (data (list :input (vconcat (niwa-working-test--parse))))
           (info (list :buffer (current-buffer) :backend gptel-backend :model gptel-model
                       :position (point-marker) :tools (list tool (niwa-tool-gptel-tool (niwa-tool-ensure "eval")))
                       :data data :callback #'gptel--insert-response :niwa-request niwa--current-request))
           (fsm (gptel-make-fsm :info info :state 'TPRE))
           (state (make-string 1200 ?s)) (commits 0))
      (plist-put info :niwa-state-prefix "initial")
      (niwa-reminders-stage-entry fsm 'context-memory "Original")
      (niwa-reminders--handle-inject fsm)
      (niwa-reminders-stage-entry fsm 'context-memory state)
      (niwa-reminders--handle-inject fsm)
      (niwa-working-test--dispatch fsm)
      (niwa-working-context-stage
       (niwa-working-context-evaluate fsm niwa--current-request nil
                                      (lambda ()
                                        (with-current-buffer (niwa-context-buffer) (erase-buffer))
                                        (list :status 'success :result "edited"))))
      (let ((prior (plist-get data :input)) snapshot)
        (niwa-working-test--batch info "current")
        (should (eq 'spliced (plist-get info :niwa-refresh-context)))
        (plist-put info :niwa-state-prefix "consolidated")
        (plist-put info :niwa-reminder-commits (list (lambda () (cl-incf commits))))
        (niwa-reminders-stage-entry fsm 'context-memory state)
        (let ((measure (symbol-function 'niwa-compact-estimation-request-size)) sizes sent)
          (cl-letf (((symbol-function 'niwa-context-delivery-stage) #'ignore)
                    ((symbol-function 'niwa-gptel-retry-dispatch) (lambda (&rest _) (cl-incf sent)))
                    ((symbol-function 'niwa-compact-estimation-request-size)
                     (lambda (payload)
                       (push (length (plist-get payload :input)) sizes)
                       (funcall measure payload))))
            (setq sent 0)
            (if (eq mode 'failed)
                (cl-letf (((symbol-function 'niwa-compact-estimation-size-append)
                           (lambda (&rest _) (error "Estimator fault"))))
                  (niwa--compact-provider-dispatch fsm))
              (niwa--compact-provider-dispatch fsm))
            (should (= sent 1))
            (should (equal sizes (list 3 (length (plist-get data :input)))))
            (setq snapshot (copy-sequence data))
            ;; Later continuations keep the replacement's measurement.
            (let ((measured (copy-sequence (niwa-working-context-edit-row niwa-working-context--pending))))
              (niwa-working-test--batch info "later")
              (niwa--compact-provider-dispatch fsm)
              (should (equal measured (niwa-working-context-edit-row niwa-working-context--pending))))))
        ;; A retried response reports only its own attempt as input.
        (plist-put info :tokens '(:input 700 :output 1))
        (niwa-gptel-retry--totalize-usage '(:reported-tokens (:input 9000 :output 5)) info)
        (niwa-working-context-settle fsm info)
        (let* ((row (plist-get (car (niwa-transcript-audit-buffer-spans 'working-context-edit)) :record))
               (after (plist-get snapshot :input))
               (before (list :input (vconcat prior (seq-drop after 1)))))
          (should (= commits 1))
          (should (= 700 (plist-get row :actual-input)))
          (should (string-search state (prin1-to-string after)))
          (should-not (string-search "Original" (prin1-to-string after)))
          (should (= (niwa-compact-estimation-estimate-data-tokens snapshot) (plist-get row :after-tokens)))
          (if (eq mode 'failed)
              (should-not (plist-get row :before-tokens))
            (should (= (niwa-compact-estimation-estimate-data-tokens before) (plist-get row :before-tokens))))))))))

(niwa-deftest niwa-view--format-working-context-edit-audit/request-meter (:quiet t)
  (let* ((old '(:type working-context-edit :status applied :removed 2 :kept 2 :notes 0
                :before-tokens 8000 :after-tokens 1000))
         (row (niwa-working-context-request-audit (copy-sequence old) nil 4300)))
    (with-temp-buffer
      (niwa--transcript-org-mode)
      (setq-local gptel-mode t gptel-backend (gptel--make-openai-responses))
      (insert "Question\n" (niwa--format-hook-audit-record old))
      (niwa-working-test--reopen
       (lambda ()
         (let ((saved (plist-get (car (niwa-transcript-audit-buffer-spans 'working-context-edit)) :record)))
           (should (string-search "2 exchanges removed · ~8k → ~1k" (niwa-view--format-hook-audit-block saved nil)))
           (should (string-search "Estimated editor size:" (niwa-view--format-hook-audit-block saved t)))))))
    (should (string-search "request unknown → ~4k" (niwa-view--format-hook-audit-block row nil)))
    (should (string-search "Measured input: unknown" (niwa-view--format-hook-audit-block row t)))))

(provide 'test-niwa-working-context)
;;; test-niwa-working-context.el ends here
