;;; test-niwa-claude-code-history-edit.el --- Selected Claude evidence -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the shared editor against real transcript roles and cold Org restore.

;;; Code:

(require 'niwa-compact-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-compact-test-support"))
(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-engine-test-support"))
(require 'niwa-claude-code-history)
(require 'niwa-claude-code-session)
(require 'gptel-openai-responses)
(require 'niwa-history)
(require 'niwa-selection)
(require 'niwa-transcript-restore)
(require 'niwa-view-audit)
(require 'niwa-working-context)

(defun niwa-claude-code-history-test--text (session)
  "Return every text block of SESSION's assembled native seed."
  (mapconcat (lambda (item) (alist-get 'text item))
             (niwa-claude-code-history-content session nil (point-max)) "\n"))

(niwa-deftest niwa-claude-code-history-stage-input/changed-during-save (:quiet t)
  (niwa-engine-test--with-claude-session
    (let ((start (point)))
      (insert "Authored")
      (setf (niwa-engine-info request) (list :buffer buffer :position (point-max-marker)))
      (niwa-claude-code-history-stage-input
       request start "Expanded" '(((mimeType . "image/png") (data . "dGVzdA=="))))
      (cl-letf (((symbol-function 'niwa-selection-store-image)
                 (lambda (&rest _) (goto-char (1+ start)) (insert "changed") "id")))
        (should-error (funcall (plist-get (niwa-engine-info request) :niwa-claude-input-commit)))
        (should-not (niwa-transcript-audit-buffer-spans 'transformed-dispatch))))))

(niwa-deftest niwa-selection-image (:quiet t)
  (niwa-engine-test--with-claude-session
    (let ((id (niwa-selection-store-image session "image/png" "dGVzdA==")))
      (should (equal "dGVzdA==" (plist-get (niwa-selection-image session id) :data)))
      (should-error (niwa-selection-image session (make-string 64 ?a)) :type 'user-error)
      (niwa-tool-media--write-media-store-record
       (list :id id :tool-use-id "user-image" :items '((:mime "image/png" :kind image :data "Yg==")))
       (niwa-session-tool-results-directory session) session)
      (should-error (niwa-selection-image session id) :type 'user-error))))

(niwa-deftest niwa-claude-code-history-content/summary-selection (:quiet t)
  (dolist (keep '(t nil))
    (niwa-engine-test--with-claude-session
      (insert (niwa-session-artifacts-summary-block "Prior summary")
              (propertize "Covered answer\n" 'gptel 'response))
      (let ((receipt (test-niwa-compact--receipt)))
        (should (plist-get receipt :selection))
        (unless keep (plist-put receipt :selection nil))
        (insert (niwa--format-hook-audit-record receipt)
                (propertize (concat "Later work" (decode-coding-string
                                                   (unibyte-string #o200 #o231) 'utf-8-unix) "\n")
                            'gptel 'response)))
      (let ((excerpt (niwa-claude-code-history-test--text session)))
        (should (string-search "Later work" excerpt))
        (when keep (should (string-search "Later work\ufffd\ufffd" excerpt)))
        (should (eq keep (and (string-search "Covered answer" excerpt) t)))
        (with-temp-buffer
          (insert excerpt)
          (dolist (needle '("Prior summary" "compaction-summary"))
            (should (= (if keep 1 0) (how-many needle (point-min) (point-max))))))
        (should (string-search "Prior summary" (buffer-string)))))))

(niwa-deftest niwa-selection-segments/native ()
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (insert (propertize "prior" 'gptel 'response)
            (niwa-selection-note "#+begin_tool\nliteral\n#+end_tool")
            (propertize "later" 'gptel 'response))
    (let ((end (point))
          (segments (niwa-selection-segments (point-min) (point-max))))
      (should (= (point) end))
      (should (equal (mapcar #'car segments) '(response response response)))
      (should (equal (buffer-string)
                     (mapconcat (lambda (segment) (apply #'buffer-substring (cdr segment)))
                                segments ""))))))

(niwa-deftest niwa-selection-groups/native ()
  ,test
  (test)
  :doc "keeps native keys when a completing execution rewrites render data"
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local niwa--session (niwa-session--create))
    (insert "Task.\n"
            (propertize
             (concat "#+begin_tool bash\n(:name \"bash\" :args (:command \"make\"))\n\nrunning\n"
                     (niwa-tool-render-data-format '(:status running) "native")
                     "#+end_tool\n")
             'gptel '(tool . "native")))
    (niwa-transcript-normalize-properties)
    (let ((keys (mapcar #'car (niwa-selection-groups (point-min) (point-max)))))
      (should (= 1 (length keys)))
      (let ((inhibit-modification-hooks t))
        (should (niwa-tool-render-data-update
                 (current-buffer) "native" '(:status success :output "done"))))
      (should (equal keys (mapcar #'car (niwa-selection-groups (point-min) (point-max))))))))

(niwa-deftest niwa-claude-code-history-editable-p/agent-launch (:quiet t)
  ,test
  (test)
  :doc "an agent keeps its launch strategy when the option changes afterwards"
  (dolist (case '((legacy t t) (t nil nil)))
    (niwa-engine-test--with-claude-session
      (let* ((history (list :id "child" :state 'ready))
             (owner (niwa-agent-invocation--create
                     :path "/root/work" :parent-session session :buffer buffer
                     :frozen-configuration
                     (niwa-agent-configuration--create :context-editing-p (nth 1 case))
                     :runtime-context
                     (list :buffer buffer :external-history t :niwa-native-eval t
                           :backend gptel-backend :niwa-claude-history history))))
        (setq-local niwa--agent-invocation owner niwa-compaction (car case))
        (setf (niwa-session-external-conversations session) (list (cons "/root/work" history)))
        ;; The owner and engine checks have their own tests; this one is the option gate.
        (cl-letf (((symbol-function 'niwa-claude-code-history-owner-p) #'always)
                  ((symbol-function 'niwa-working-context-enabled-p) #'always))
          (should (eq (nth 2 case) (and (niwa-claude-code-history-editable-p owner) t))))))))

(niwa-deftest niwa-claude-code-history-commit-edit (:quiet t)
  (niwa-engine-test--with-claude-session
    (setq-local niwa-compaction t)
    (let* ((tool (niwa-tool-ensure "eval")) committed
           (info (list :buffer buffer :external-history t :backend gptel-backend
                       :callback #'gptel--insert-response :niwa-native-eval t
                       :tools (list (niwa-tool-gptel-tool tool))))
           (call (lambda (id text)
                   (niwa-acp-turn--tool-result request tool '(:expression "1") id
                                               (list :status 'success :result text))))
           (edit (lambda ()
                   (niwa-working-context-evaluate
                    request request nil
                    (lambda ()
                      (with-current-buffer (niwa-context-buffer t)
                        (should buffer-read-only)
                        (should (string-search "DROP-ME" (buffer-string))))
                      (with-current-buffer (niwa-context-buffer)
                        (goto-char (point-min))
                        (search-forward "DROP-ME")
                        (delete-region (or (previous-single-property-change (point) 'niwa-source)
                                           (point-min))
                                       (or (next-single-property-change (point) 'niwa-source)
                                           (point-max)))
                        (insert "*** literal note\n"))
                      (list :status 'success :result "edited")))))
           (excerpt (lambda () (niwa-claude-code-history-test--text session)))
           start)
      (niwa--insert-user-turn "ORIGINAL-QUESTION")
      (setq start (copy-marker (point-max)))
      (setf (niwa-engine-info request) (plist-put info :position start))
      (setf (alist-get "root" (niwa-session-external-conversations session) nil nil #'equal)
            (niwa-claude-code-history-open request "old"))
      (should (niwa-claude-code-history-editable-p request))
      (plist-put info :niwa-native-eval nil)
      (should-not (niwa-claude-code-history-editable-p request))
      (plist-put info :niwa-native-eval t)
      (funcall call "a" "DROP-ME")
      (funcall call "b" (concat (make-string 9200 ?x) "KEEP-TAIL"))
      ;; Even an earlier sibling in the editing Eval's batch must be retained.
      (niwa-working-context-evaluate
       request request nil
       (lambda ()
         (with-current-buffer (niwa-context-buffer)
           (should (string-search "ORIGINAL-QUESTION" (buffer-string)))
           (should-not (string-search "DROP-ME" (buffer-string))))
         nil))
      (plist-put info :niwa-native-edit-limit (copy-marker (point-max)))
      (funcall call "sibling" "UNSEEN-SIBLING")
      (should (= 2 (length (niwa-selection-groups (point-min) (plist-get info :niwa-native-edit-limit)))))
      (niwa-working-context-evaluate
       request request nil
       (lambda ()
         (with-current-buffer (niwa-context-buffer)
           (should-not (string-search "UNSEEN-SIBLING" (buffer-string))))
         nil))
      (dolist (key '(:niwa-native-isolated :niwa-native-no-edit :niwa-end-turn))
        (plist-put info key t)
        (should-error (niwa-working-context-evaluate request request nil #'niwa-context-buffer))
        (plist-put info key nil))
      (should-error (niwa-working-context-evaluate nil request nil #'niwa-context-buffer))
      (let ((result (funcall edit)))
        (should (eq 'success (plist-get (niwa-working-context-stage result) :status))))
      (should (plist-get info :niwa-native-edit))
      (should (string-search "DROP-ME" (funcall excerpt)))
      (should (eq 'error (plist-get (niwa-working-context-stage (funcall edit)) :status)))
      (funcall call "c" "CURRENT-EFFECT")
      (goto-char (point-max))
      (insert (cdr (niwa-claude-code-context--batch
                    '((:type context-memory :body "OBSOLETE-MEMORY")
                      (:type context-meter :body "HISTORICAL-METER")
                      (:type working-context :body "OBSOLETE-EDITOR")
                      (:type goal-budget :body "BUDGET-EVENT")) 'start "old")))
      (plist-put info :niwa-native-restart t)
      (let ((original (buffer-string)))
        (setq committed (niwa-claude-code-history-commit-edit request))
        (should (car committed))
        (should (= (point-max) (plist-get (cdr committed) :marker)))
        (should (string-prefix-p original (buffer-string))))
      (should-not (plist-get info :niwa-native-edit))
      (let ((receipt (niwa-working-context-record)))
        (should (plist-get receipt :frontier))
        (should (plist-get receipt :sources))
        (should (plist-get receipt :selection))
        (should-not (plist-member receipt :slots)))
      ;; A saved selection applies even without the editor on the next send.
      (setq-local niwa-compaction 'legacy)
      ;; Publishing a selection is not evidence that a replacement was sent.
      (should-not (niwa-transcript-audit-buffer-spans 'working-context-edit))
      (let ((row (plist-get (cdr committed) :row)))
        (should (equal (list 'claude-code 1 2)
                       (mapcar (lambda (key) (plist-get row key)) '(:engine :removed :kept))))
        (should-not (string-search (niwa--hook-audit-record-payload row) (funcall excerpt))))
      ;; No independent user prompt is prepended to selected history.
      (let ((parts (niwa-claude-code-history-content session nil (point-max))))
        (should (= 1 (cl-count-if (lambda (part) (string-search "ORIGINAL-QUESTION" (alist-get 'text part))) parts)))
        (should (string-search "Selected conversation" (alist-get 'text (aref parts 0)))))
      (dotimes (i 2)
        (when (= i 1)
          (gptel--save-state)
          (set-text-properties (point-min) (point-max) nil)
          (niwa-transcript-restore-properties))
        (let ((wire (funcall excerpt)))
          (should (string-search "ORIGINAL-QUESTION" wire))
          (should-not (string-search "DROP-ME" wire))
          (should-not (string-search "OBSOLETE-" wire))
          (should (string-search "HISTORICAL-METER" wire))
          (should (string-search "BUDGET-EVENT" wire))
          (should (string-search "UNSEEN-SIBLING" wire))
          (should (string-search "\"role\":\"assistant-note\",\"text\":\"*** literal note" wire))
          (should (string-search "KEEP-TAIL" wire))
          (should (string-search "CURRENT-EFFECT" wire))))
      ;; Transfer uses the same receipt, not the native editor's eligibility.
      (setq-local gptel-backend (gptel--make-openai-responses) gptel-model 'fixture)
      (let ((prompt (niwa-history--prepare-buffer-advice #'gptel--create-prompt-buffer (point-max)))
            (backend gptel-backend))
        (unwind-protect
            (with-current-buffer prompt
              (goto-char (point-max))
              (let* ((items (niwa-history--parse-buffer-advice #'gptel--parse-buffer backend))
                     (wire (prin1-to-string items))
                     (note (cl-find "*** literal note" items :key (lambda (item) (plist-get item :content))
                                    :test #'equal)))
                (should (equal "assistant" (plist-get note :role)))
                (should (equal "commentary" (plist-get note :phase)))
                (should-not (string-search "DROP-ME" wire))
                (should (string-search "KEEP-TAIL" wire))
                (should (string-search "CURRENT-EFFECT" wire))))
          (kill-buffer prompt)))
      (goto-char (point-min))
      (search-forward "DROP-ME")
      (insert "-EDITED")
      (should-error (funcall excerpt) :type 'user-error))))

(niwa-deftest niwa-claude-code--native-restart/refused-edit-row (:quiet t)
  (niwa-engine-test--with-claude-session
    (let ((rows (lambda () (mapcar (lambda (span) (plist-get (plist-get span :record) :reason))
                                   (niwa-transcript-audit-buffer-spans 'working-context-edit)))))
      ;; Without a confirmed stop the edit dies with the turn, visibly.
      (setf (niwa-engine-info request) (plist-put (niwa-engine-info request) :niwa-native-edit '(:groups nil)))
      (niwa-claude-code--native-restart request session buffer nil nil nil nil nil nil)
      (should (equal '("the turn ended without a confirmed stop") (funcall rows)))
      ;; A mid-turn refusal waits for the turn's end instead of editing a streaming transcript.
      (setf (niwa-engine-info request)
            (plist-put (plist-put (niwa-engine-info request) :buffer buffer) :niwa-native-edit '(:groups nil)))
      (niwa-claude-code--drop-ineligible-edit request)
      (should (= 1 (length (funcall rows))))
      (niwa-claude-code--native-restart request session buffer nil nil nil nil nil nil)
      (should (= 2 (length (funcall rows)))))))

(provide 'test-niwa-claude-code-history-edit)
;;; test-niwa-claude-code-history-edit.el ends here
