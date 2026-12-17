;;; test-niwa-history-search-session.el --- Session conversation resources -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise conversation links through the registered filesystem tools.

;;; Code:

(require 'niwa-history-test-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-history-test-helpers"))
(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-chat)
(require 'niwa-coordination)
(require 'niwa-execution)
(require 'niwa-history-search)
(require 'niwa-models)
(require 'niwa-pipeline)
(require 'niwa-resource-capf)
(require 'niwa-session-fork)
(require 'niwa-tool-fs-search)
(require 'niwa-tool-media)
(require 'niwa-tools)
(require 'niwa-view-markdown)
(require 'niwa-workspace-inbox)
(require 'niwa-workspace-outbox)

(defun test-niwa-history-session--call (success name &rest args)
  "Run NAME with ARGS and assert expected SUCCESS."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome
     (niwa-tool-ensure name) (lambda (value) (setq outcome value)) args)
    (niwa-test--await 10 "Conversation operation timed out" outcome)
    (ert-info ((format "%s %S: %S" name args outcome))
      (should (eq success (eq 'success (plist-get outcome :status))))
      (plist-get outcome :result))))

(niwa-deftest niwa-history-session-live ()
  ,test
  (test)
  :doc "Child finds the owner's live root and its own transcript, never its result"
  (let* ((root (make-temp-file "niwa-history-live-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (session (niwa-session-create "owner" workspace nil "owner"))
         (index "sessions://current/history/")
         (link "sessions://owner/history/root"))
    (unwind-protect
        (with-temp-buffer
          (niwa--transcript-org-mode)
          (setq-local niwa--session session)
          (niwa-session-set-root-buffer session (current-buffer))
          (insert "Unsaved root decision\n")
          (with-temp-buffer
            (niwa--transcript-org-mode)
            (setq-local niwa--session session)
            (insert "Unsaved child decision\n")
            (niwa-session--set-agent-registry
             session (list (cons "/root/check"
                                 (niwa-agent-record--create
                                  :path "/root/check" :role "worker" :activity 'idle
                                  :conversation-buffer (current-buffer)
                                  :settled-result "{\"x\":{\"\":\"Not the transcript\"}}" :settled-outcome 'completed))))
            (let ((result "sessions://owner/agents/root/check"))
              (should (string-search "Not the transcript"
                                     (test-niwa-history-session--call t "read" :file_path (concat result "#/x/"))))
              (dolist (address (list (concat result "/") (concat result "/#/x")
                                     (concat link "/") (concat link "/check/")))
                (test-niwa-history-session--call nil "read" :file_path address)))
            (let ((listing (test-niwa-history-session--call t "read" :file_path index)))
              (should (string-search (concat link "/check") listing))
              (should-not (string-search "current" listing))
              (should-not (string-search "decision" listing)))
            (let ((hits (test-niwa-history-session--call t "grep" :path index :pattern "decision"
                                                         :output_mode "content")))
              (should (string-search (concat link ":2:Unsaved root decision") hits))
              (should-not (string-search "child" hits)))
            (dolist (pair '(("" . "root") ("/check" . "child")))
              (let* ((address (concat link (car pair)))
                     (text (format "Unsaved %s decision" (cdr pair)))
                     (page (test-niwa-history-session--call t "read" :file_path address :offset 2 :limit 1))
                     (hit (test-niwa-history-session--call t "grep" :path address :pattern "decision"
                                                           :output_mode "content")))
                (should (string-search text page))
                (should (string-search (concat address ":2:" text) hit))))
            (should (string-search "Unsaved root decision"
                                   (test-niwa-history-session--call
                                    t "read" :file_path (concat index "root"))))
            (should-not (niwa-session-save-path session))))
      (niwa-execution-teardown-all)
      (niwa-workspace-clear-registry)
      (delete-directory root t))))

(niwa-deftest niwa-history-session-active
  (:doc "An active child's link opens its transcript, not the unsettled result or a peer's copy")
  (let* ((root (make-temp-file "niwa-history-active-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (owner (niwa-session-create "owner" workspace nil "owner"))
         (activity "sessions://owner/agents/")
         (result (concat activity "root/check"))
         (index "sessions://owner/history/")
         (link (concat index "root/check"))
         (encoded (concat index "root/%63heck"))
         shown)
    (unwind-protect
        (save-window-excursion
          (with-temp-buffer
            (niwa--transcript-org-mode)
            (setq-local niwa--session owner)
            (insert "Private progress.\n")
            (niwa-session--set-agent-registry
             owner (list (cons "/root/check" (niwa-agent-record--create
                                              :path "/root/check" :role "worker" :activity 'running
                                              :settled-result "Stale payload" :settled-outcome 'completed
                                              :conversation-buffer (current-buffer)))))
            (with-temp-buffer
              (setq-local niwa--session owner)
              (let ((hit (test-niwa-history-session--call t "grep" :path activity :pattern "worker")))
                (should (equal result (string-trim hit)))
                (let ((status (test-niwa-history-session--call t "read" :file_path (string-trim hit))))
                  (should (string-search "NOT READY" status))
                  (should-not (string-search "Stale payload" status))
                  (should (string-search link status))
                  (insert status)
                  (niwa-view--decorate-markdown-in-range (point-min) (point-max))
                  (goto-char (point-min))
                  (search-forward link)
                  (button-activate (button-at (match-beginning 0)))
                  (setq shown (get-buffer (format "*%s*" link)))
                  (with-current-buffer shown (should (string-search "Private progress" (buffer-string))))
                  (kill-buffer shown)
                  (erase-buffer)))
              (should (string-search (concat link ":2:Private progress")
                                     (test-niwa-history-session--call t "grep" :path link :pattern "progress"
                                                                      :output_mode "content")))
              (insert activity)
              (let* ((capf (niwa-resource-capf))
                     (annotation (plist-get (nthcdr 3 capf) :annotation-function)))
                (should (string-search "(running)" (funcall annotation result))))
              (erase-buffer)
              (let ((listing (test-niwa-history-session--call t "read" :file_path index)))
                (should (string-search (concat link "\tworker\tready") listing)))
              (insert index)
              (let* ((capf (niwa-resource-capf))
                     (annotation (plist-get (nthcdr 3 capf) :annotation-function)))
                (should (string-search "(ready)" (funcall annotation link))))
              (erase-buffer)
              (insert encoded ":2")
              (niwa-view--decorate-markdown-in-range (point-min) (point-max))
              (button-activate (button-at (point-min)))
              (setq shown (get-buffer (format "*%s*" encoded)))
              (with-current-buffer shown (should (looking-at-p "Private progress")))
              (setq-local niwa--session (niwa-session-create "other" workspace))
              (should-error (button-activate (button-at (point-min))) :type 'user-error)
              (test-niwa-history-session--call nil "grep" :path link :pattern "progress"))))
      (when (buffer-live-p shown) (kill-buffer shown))
      (niwa-workspace-clear-registry)
      (delete-directory root t))))

(niwa-deftest niwa-history-session-scope
  (:doc "Discovery does not authorize writes, globs, fragments, aliases or public storage names")
  (let* ((root (make-temp-file "niwa-history-scope-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (index "sessions://current/history/"))
    (unwind-protect
        (with-temp-buffer
          (niwa--transcript-org-mode)
          (setq-local niwa--session (niwa-session-create "scope" workspace))
          (niwa-session-set-root-buffer niwa--session (current-buffer))
          (insert "Intact\n")
          (dolist (tail '("" "root" "root/check"))
            (let ((address (concat index tail)))
              (test-niwa-history-session--call nil "glob" :pattern "*" :path address)
              (test-niwa-history-session--call
               nil "apply-patch" :patch (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" address))))
          (dolist (tail '("segment-0001.chat.org" "root#" "root?x" "root/*" "root/%2F" "root/../x"
                          "root/check/turns/id"))
            (test-niwa-history-session--call nil "read" :file_path (concat index tail)))
          (test-niwa-history-session--call nil "read" :file_path "history://root")
          (should (equal "Intact\n" (buffer-string)))
          (setq-local niwa--session (niwa-session--create :session-id "isolated"))
          (test-niwa-history-session--call nil "read" :file_path "sessions://elsewhere/history/root"))
      (niwa-workspace-clear-registry)
      (delete-directory root t))))

(niwa-deftest niwa-history-session-saved
  (:doc "Another session reads only authorized committed root evidence, never the owner's live edits")
  (let* ((root (make-temp-file "niwa-history-saved-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (source (test-niwa-history-search--source workspace "source" "Saved decision.\n"))
         (session (car source)) (buffer (cdr source))
         (sid (niwa-session-session-id session))
         (index (format "sessions://%s/history/" sid))
         (link (concat index "root")))
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--session (niwa-session-create "other" workspace))
          (with-current-buffer buffer
            (goto-char (point-max))
            (insert "Unsaved decision.\n"))
          (niwa-session--set-agent-registry
           session (list (cons "/root/check" (niwa-agent-record--create
                                              :path "/root/check" :role "worker" :activity 'idle
                                              :conversation-buffer (current-buffer)))))
          (insert "Child decision.\n")
          (with-current-buffer buffer
            (let ((hits (test-niwa-history-session--call t "grep" :path "workspace://history/"
                                                         :pattern "decision" :output_mode "content")))
              (should (string-search "Saved decision." hits))
              (should-not (string-match-p "Child\\|Unsaved" hits))))
          (let* ((address "workspace://history/")
                 (listing (test-niwa-history-session--call t "read" :file_path address))
                 (found (string-trim (test-niwa-history-session--call t "glob" :pattern sid :path address))))
            (should (string-search address (test-niwa-history-session--call t "read" :file_path "workspace://")))
            (should (string-search index listing))
            (should (string-search "source" listing))
            (should (string-match-p "[0-9]\\{4\\}-[0-9][0-9]-[0-9][0-9]" listing))
            (should-not (string-search "decision" listing))
            (should (equal index found))
            (should (string-search link (test-niwa-history-session--call t "read" :file_path found)))
            (should-not (string-search sid (test-niwa-history-session--call t "glob" :pattern "source" :path address)))
            (let* ((failure (test-niwa-history-session--call nil "read" :file_path "history://saved"))
                   (manual "niwa://docs/tools/resources.md"))
              (should (string-search manual failure))
              (should (string-search address (test-niwa-history-session--call t "read" :file_path manual))))
            (dolist (guess (list (concat address sid) (concat address "#x")))
              (test-niwa-history-session--call nil "read" :file_path guess))
            (test-niwa-history-session--call nil "apply-patch" :patch
                                             "*** Begin Patch\n*** Delete File: workspace://history/\n*** End Patch"))
          (should (string-search link (test-niwa-history-session--call t "read" :file_path index)))
          (let ((page (test-niwa-history-session--call t "read" :file_path link :offset 2 :limit 1)))
            (should (string-search "Saved decision." page)))
          (dolist (address (list index link))
            (let ((hits (test-niwa-history-session--call t "grep" :path address :pattern "decision"
                                                         :output_mode "content")))
              (should (string-search (concat link ":2:Saved decision.") hits))
              (should-not (string-search "Unsaved" hits))))
          (test-niwa-history-session--call nil "read" :file_path (concat link "/check"))
          (niwa-coordination-register-task workspace (niwa-session-session-id niwa--session) t)
          (dolist (entry (list (test-niwa-history-session--call t "read" :file_path "workspace://history/")
                               (test-niwa-history-session--call t "glob" :pattern sid :path "workspace://history/")
                               (test-niwa-history-session--call t "grep" :pattern "decision" :path "workspace://history/")))
            (should-not (string-search sid entry))
            (should-not (string-search "source" entry)))
          (dolist (address (list index link))
            (test-niwa-history-session--call nil "read" :file_path address)
            (test-niwa-history-session--call nil "grep" :path address :pattern "decision"))
          (niwa-coordination-register-task workspace sid t)
          (should (string-search "Saved decision." (test-niwa-history-session--call t "read" :file_path link)))
          (should (eq buffer (niwa-session-root-buffer session)))
          ;; The sidecar still indexes a segment absent from the manifest.
          (let* ((dir (niwa-session-save-path session))
                 (publication (niwa-session-publication-read dir))
                 (head (file-name-concat dir (plist-get publication :head)))
                 (manifest (niwa-session-durability-record-read head))
                 (path "workspace://history/")
                 (before (test-niwa-history-session--call t "read" :file_path path)))
            ;; The restricted reader itself has no published conversation.
            (should (string-search index before))
            (should (string-search "Skipped 1" before))
            (let ((broken (copy-tree manifest)))
              (setf (plist-get broken :artifacts)
                    (assoc-delete-all "segment-0001.chat.org" (plist-get broken :artifacts)))
              (with-temp-file head (insert (niwa-session-artifacts-printed-value broken))))
            (test-niwa-history-session--call nil "read" :file_path index)
            (dolist (result (list (test-niwa-history-session--call t "read" :file_path path)
                                  (test-niwa-history-session--call t "glob" :pattern "*" :path path)
                                  (test-niwa-history-session--call t "grep" :pattern "decision" :path path)))
              (should-not (string-search sid result))
              (should (string-search "Skipped 2" result)))
            ;; Even a warm projection requires verification of the bytes.
            (with-temp-file head (insert (niwa-session-artifacts-printed-value manifest)))
            (let ((artifact (cdr (assoc "segment-0001.chat.org" (plist-get publication :artifacts)))))
              (write-region "Bad decision." nil (plist-get artifact :published) nil 'silent))
            (let ((error (test-niwa-history-session--call nil "grep" :pattern "decision" :path path)))
              (should (string-search "verification" error))
              (should-not (string-search root error))
              (should-not (string-search "decision" error)))))
      (niwa-execution-teardown-all)
      (test-niwa-session-persistence--release-and-kill buffer session)
      (niwa-workspace-clear-registry)
      (delete-directory root t))))

(defun test-niwa-history-session--count (regexp text)
  "Count occurrences of REGEXP in TEXT."
  (with-temp-buffer
    (insert text)
    (count-matches regexp (point-min) (point-max))))

(niwa-deftest niwa-history-session-damaged
  (:doc "A damaged continuation excludes its whole conversation, not healthy neighbours")
  (let* ((root (make-temp-file "niwa-history-damaged-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (bad (test-niwa-history-search--source workspace "Damaged" "Earlier hit.\n" "a-damaged"))
         (good (test-niwa-history-search--source workspace "Healthy" "First hit.\nSecond hit.\n" "b-healthy"))
         (niwa-history-search--cache (make-hash-table :test #'equal))
         (niwa-history-search--cache-bytes 0)
         (path "workspace://history/"))
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--session (niwa-session-create "peer" workspace))
          (with-current-buffer (cdr bad)
            (niwa-session-artifacts-rotate-segment (car bad) (cdr bad) "Summary")
            (goto-char (point-max))
            (insert "Middle hit.\n")
            (niwa-session-artifacts-rotate-segment (car bad) (cdr bad) "Summary 2")
            (goto-char (point-max))
            (insert "Later hit.\n")
            (niwa-session-artifacts-save (car bad) (cdr bad)))
          (let* ((publication (niwa-session-publication-read (niwa-session-save-path (car bad))))
                 (file (plist-get (cdr (assoc "segment-0002.chat.org" (plist-get publication :artifacts))) :published))
                 (warm (test-niwa-history-session--call t "grep" :path path :pattern "hit" :output_mode "content")))
            (should (string-search "Earlier hit." warm))
            (should (string-search "Middle hit." warm))
            (should (string-search "Later hit." warm))
            (dolist (damage '(missing tampered multiple))
              (pcase damage
                ('missing (delete-file file))
                ('tampered (write-region "Tampered hit." nil file nil 'silent))
                ('multiple (delete-file (plist-get (cdr (assoc "segment-0003.chat.org"
                                                               (plist-get publication :artifacts))) :published))))
              (dolist (listing (list (test-niwa-history-session--call t "read" :file_path path)
                                     (test-niwa-history-session--call t "glob" :path path :pattern "*")))
                (should (string-search "sessions://a-damaged/history/" listing)))
              (let* ((address "sessions://a-damaged/history/root")
                     (failure (test-niwa-history-session--call nil "read" :file_path address)))
                (should (string-search address failure))
                (should-not (string-match-p "segment-\\|\\.publications\\|generation-" failure))
                (should-not (string-search root failure)))
              (let ((hits (test-niwa-history-session--call t "grep" :path path :pattern "hit" :output_mode "content")))
                (should (string-search "sessions://b-healthy/history/root:2:First hit." hits))
                (should (string-search "Second hit." hits))
                (should (string-search "Skipped 1 " hits))
                (should-not (string-match-p "a-damaged\\|Earlier\\|Middle\\|Later\\|Tampered\\|\\.publications" hits)))
              (let ((page (test-niwa-history-session--call t "grep" :path path :pattern "hit" :output_mode "content"
                                                           :offset 1 :head_limit 1)))
                (should (string-search "Second hit." page))
                (should (string-search "Skipped 1 " page))
                (should-not (string-search "First hit." page))))))
      (niwa-execution-teardown-all)
      (dolist (pair (list bad good))
        (test-niwa-session-persistence--release-and-kill (cdr pair) (car pair)))
      (niwa-workspace-clear-registry)
      (delete-directory root t))))

(niwa-deftest niwa-history-session-archive
  (:doc "Only proved inherited copies disappear from live and saved root search")
  (let* ((root (make-temp-file "niwa-history-archive-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (source (test-niwa-history-search--source workspace "source" ""))
         (session (car source)) (buffer (cdr source))
         (peer (niwa-session-create "other" workspace))
         (index (format "sessions://%s/history/" (niwa-session-session-id session)))
         (link (concat index "root"))
         (tail (concat "Again?\n\n" (propertize "Repeated answer." 'gptel 'response) "\n\n")))
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (goto-char (point-max))
            (insert "Archived question.\n\n" (propertize "Archived answer.\n\n" 'gptel 'response) tail)
            (niwa-session-artifacts-rotate-segment session buffer "Summary" :tail-text tail)
            (goto-char (point-max))
            (let ((middle (propertize "Continuation.\n\n" 'gptel 'response)))
              (insert middle)
              (niwa-session-artifacts-rotate-segment session buffer "Summary2" :tail-text (concat tail middle)))
            (goto-char (point-max))
            (insert (propertize "Repeated answer.\n\n" 'gptel 'response))
            (niwa-session-artifacts-save session buffer)
            (goto-char (point-max))
            (insert "Live correction.\n"))
          (dolist (caller (list session peer))
            (with-temp-buffer
              (setq-local niwa--session caller)
              (let ((page (test-niwa-history-session--call t "read" :file_path link)))
                (should (string-search "Archived answer." page))
                (should (eq (eq caller session) (and (string-search "Live correction." page) t))))
              (dolist (address (list index link "workspace://history/"))
                (let ((hits (test-niwa-history-session--call
                             t "grep" :path address :pattern "Archived|Again|Repeated|Continuation|Live"
                             :output_mode "content")))
                  (should (string-search (concat link ":2:Archived question.") hits))
                  (should (= 1 (test-niwa-history-session--count "Again" hits)))
                  (should (= 1 (test-niwa-history-session--count "Continuation" hits)))
                  (should (= 2 (test-niwa-history-session--count "Repeated" hits)))
                  (should (eq (and (eq caller session) (not (equal address "workspace://history/")))
                              (and (string-search "Live correction." hits) t)))))))
          (with-current-buffer buffer
            (org-entry-put (point-min) "NIWA_INHERITED" (concat "1 " (make-string 64 ?a)))
            (let ((text (test-niwa-history-session--call t "read" :file_path link)))
              (should (string-search "unverified" text))
              (should (= 3 (test-niwa-history-session--count "Repeated" text))))))
      (niwa-execution-teardown-all)
      (test-niwa-session-persistence--release-and-kill buffer session)
      (niwa-workspace-clear-registry)
      (delete-directory root t))))

(niwa-deftest niwa-history-session-mail
  (:doc "Standalone delivered mail is attributed and searchable without draining pending input")
  (let* ((root (make-temp-file "niwa-history-mail-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (source (test-niwa-history-search--source workspace "source" ""))
         (session (car source)) (buffer (cdr source))
         (index (format "sessions://%s/history/" (niwa-session-session-id session)))
         (link (concat index "root"))
         (pending '((:id "second" :type MAIL :sender "/root/check" :recipient "/root" :payload "Queued decision."))))
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (setf (niwa-session-messages session)
                  '((:id "first" :type MAIL :sender "/root/check" :recipient "/root" :payload "Delivered decision.")
                    (:id "assignment-hold:r-123" :type MAIL :sender "session:task" :recipient "/root"
                         :payload "Held decision.")
                    (:id "ordinary" :type MAIL :sender "session:task" :recipient "/root"
                         :payload "Ordinary decision about assignment-hold:r-123.")))
            (niwa-tools--handle-message-inject
             (gptel-make-fsm :info (list :buffer buffer :backend nil :data (list :messages []))))
            (setf (niwa-session-messages session) pending)
            (niwa-session-artifacts-save session buffer))
          (dolist (caller (list session (niwa-session-create "peer" workspace)))
            (with-temp-buffer
              (setq-local niwa--session caller)
              (let ((text (test-niwa-history-session--call t "read" :file_path link))
                    (hit (test-niwa-history-session--call t "grep" :path index :pattern "decision"
                                                          :output_mode "content" :context 1)))
                (dolist (result (list text hit))
                  (should (string-search "type=\"MAIL\" sender=\"/root/check\" recipient=\"/root\"" result))
                  (should (string-search "Delivered decision." result))
                  (should (string-search "Ordinary decision about assignment-hold:r-123." result))
                  (should (eq (eq caller session) (and (string-search "Held decision." result) t)))
                  (should-not (string-search "Queued decision." result))))))
          (should (equal pending (niwa-session-messages session))))
      (niwa-execution-teardown-all)
      (test-niwa-session-persistence--release-and-kill buffer session)
      (niwa-workspace-clear-registry)
      (delete-directory root t))))

(niwa-deftest niwa-history-session-private-mail
  (:doc "Delegation mail stays in its recipient's history, not a sibling's read or grep")
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (owner (buffer-local-value 'niwa--session chat))
           (request (niwa-coordination-test--delegate owner "Private assignment."))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
           (other (niwa-coordination-test--delegate owner "Sibling work."))
           (sibling (niwa-coordination--live-buffer (plist-get other :recipient-id)))
           (recipient (buffer-local-value 'niwa--session task))
           (peer (buffer-local-value 'niwa--session sibling))
           (sid (niwa-session-session-id owner)))
      (niwa-coordination-report (buffer-local-value 'niwa--session task) "Private report.")
      (niwa-test--await 10 "Report not consumed" (= 3 (length payloads)))
      (niwa-workspace-inbox--tx
       workspace "route" "ticket" nil
       (lambda (thread)
         (setf (plist-get thread :owner) sid)
         (plist-put thread :events '((:event-id "note:1" :epoch 1 :phase claimed
                                      :title "Private receipt." :kind "comment" :surface "mr")))))
      (let ((draft (niwa-workspace-outbox-stage workspace "route" "note:1" "Private draft." sid "ticket" t)))
        (dolist (path (list "workspace://inbox/route/events/note%3A1"
                            (concat "workspace://outbox/" (niwa-resource-encode-component (plist-get draft :id)))))
          (with-current-buffer sibling
            (test-niwa-history-session--call nil "read" :file_path path))
          (with-current-buffer chat
            (let ((result (test-niwa-history-session--call t "read" :file_path path)))
              (should (string-search "Private" result))
              (goto-char (point-max))
              (insert "\n\n")
              (test-niwa-history-session--tool "read" (list :file_path path) result)))))
      (dolist (buffer (list task chat))
        (let* ((session (buffer-local-value 'niwa--session buffer))
               (sid (niwa-session-session-id session))
               (link (format "sessions://%s/history/root" sid))
               (private (if (eq task buffer) "Private assignment." "Private report.")))
          (with-current-buffer buffer
            (goto-char (point-max))
            (insert (propertize "\nPublic evidence.\n" 'gptel 'response))
            (niwa-session-artifacts-save session buffer)
            (should (string-search private (test-niwa-history-session--call t "read" :file_path link))))
          (let (kill-buffer-query-functions) (kill-buffer buffer))
          (with-current-buffer sibling
            (let* ((dir (niwa-session-save-path session))
                   (entry (cdr (assoc "segment-0001.chat.org"
                                      (plist-get (niwa-session-publication-read dir) :artifacts))))
                   (proof (list :session-id sid :sha256 (plist-get entry :sha256)
                                :published (file-relative-name (plist-get entry :published) dir))))
              (should (string-search private (niwa-history-search-read-evidence session sid proof)))
              (should-not (string-search private (niwa-history-search-read-evidence niwa--session sid proof))))
            (dolist (text (list (test-niwa-history-session--call t "read" :file_path link)
                                (test-niwa-history-session--call t "grep" :path link :pattern "."
                                                                 :output_mode "content")))
              (should (string-search "Public evidence." text))
              (should-not (string-search (plist-get request :id) text))
              (should-not (string-search private text))))))
      ;; Both recipients are closed. Replay each order on the same publications.
      (dolist (order (list (list owner recipient peer) (list peer recipient owner)))
        (let ((niwa-history-search--cache (make-hash-table :test #'equal))
              (niwa-history-search--cache-bytes 0))
          (dolist (caller order)
            (with-temp-buffer
              (setq-local niwa--session caller)
              (let* ((path "workspace://history/")
                     (listing (test-niwa-history-session--call t "read" :file_path path))
                     (hits (test-niwa-history-session--call t "grep" :path path :pattern "Private|Public"
                                                           :output_mode "content")))
                (should-not (string-search "Private" listing))
                (dolist (target (list recipient owner))
                  (let ((link (format "sessions://%s/history/root" (niwa-session-session-id target))))
                    (should (string-search link hits))
                    (dolist (marker (if (eq target recipient) '("Private assignment.")
                                      '("Private report." "Private receipt." "Private draft.")))
                      (should (eq (eq caller target) (and (string-search marker hits) t)))
                      (when (eq caller peer)
                        (should-not (string-search marker (test-niwa-history-session--call
                                                           t "read" :file_path link))))))))))))
        (dolist (closed (list owner recipient))
          (should-not (niwa-coordination--live-buffer (niwa-session-session-id closed)))))))

(defun test-niwa-history-session--tool (name args result &optional data)
  "Insert a transcript call to NAME with ARGS, RESULT and optional render DATA."
  (let ((id (format "%s-%d" name (point))))
    (insert (propertize (format "#+begin_tool\n(:name %S :args %S)\n\n%s%s\n#+end_tool\n" name args result
                                (if data (niwa-tool-render-data-format data id) ""))
                        'gptel (cons 'tool id)))))

(niwa-deftest niwa-history-session-render
  (:doc "History strips owned renderer data only, before truncation and after media extraction")
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (setq-local niwa--session (niwa-session--create :session-id "owner"))
    (niwa-session-set-root-buffer niwa--session (current-buffer))
    (let ((niwa-tool-media--store nil)
          (address "sessions://owner/history/root"))
      (insert "Authored text.\n\n")
      (test-niwa-history-session--tool
       "read" '(:file_path "diagram.png")
       (concat (niwa-tool-media-attach-result
                "Visible result" '((:kind image :mime "image/png" :data "QUJD" :path "diagram]private.png"))
                nil (format "read-%d" (point)))
               (niwa-tool-render-data-format '(:note "Literal marker") "different-id"))
       (list :note "Hidden accounting" :detail (make-string 8100 ?x)))
      (insert (propertize "Following answer.\n" 'gptel 'response))
      (let ((text (test-niwa-history-session--call t "read" :file_path address))
            (hits (test-niwa-history-session--call t "grep" :path address :pattern "." :output_mode "content")))
        (dolist (item '("Authored text." "Visible result" "Literal marker" "[media: image; MIME image/png]"))
          (should (string-search item text))
          (should (string-search item hits)))
        (should (string-match "\\([0-9]+\\)\tFollowing answer" text))
        (should (string-search (concat address ":" (match-string 1 text) ":Following answer") hits))
        (dolist (hidden '("Hidden accounting" "tool output truncated" "QUJD" "private.png"))
          (should-not (string-search hidden text))
          (should-not (string-search hidden hits)))
        (let ((ordinary (niwa-transcript-project-evidence (list (cons (point-min) (point-max))))))
          (should (string-search "Hidden accounting" ordinary))
          (should (string-search "diagram]private.png" ordinary)))))))

(niwa-deftest niwa-history-session-private-tools
  (:doc "Private lookups and replies are owner-only, unlike authored examples and ordinary calls")
  (let* ((root (make-temp-file "niwa-history-tools-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (source (test-niwa-history-search--source workspace "source" ""))
         (session (car source)) (buffer (cdr source))
         (peer (niwa-session-create "other" workspace))
         (sid (niwa-session-session-id session))
         (link (format "sessions://%s/history/root" sid)) id)
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (goto-char (point-max))
            (setq id (niwa-request-exchange-id (niwa-request-begin session)))
            (insert "Discuss Delegate and workspace://requests/example.\n\n")
            (insert "Discuss artifact://example and sessions://current/executions/output/.\n\n")
            (test-niwa-history-session--tool "bash" '(:command "echo artifact://example") "bash evidence")
            (test-niwa-history-session--tool "read" '(:file_path "sessions://current/executions/") "Execution status")
            (dolist (path (list (format "sessions://%s/executions/output/secret.log" sid)
                                "sessions://current/executions/%6futput/" "artifact://secret.log" "artifact://"))
              (test-niwa-history-session--tool "read" (list :file_path path) "Output bytes")
              (test-niwa-history-session--tool "glob" (list :path path :pattern "*") "Output list")
              (test-niwa-history-session--tool "grep" (list :path path :pattern ".") "Output match"))
            (test-niwa-history-session--tool
             "Eval" '(:expression "(inspect)") "Output bridge"
             '(:kind eval :calls ((:tool "read" :args (:file_path "sessions://current/executions/output")))))
            (test-niwa-history-session--tool
             "ToolCall" '(:expression "(inspect)") "Output bridge"
             '(:kind ptc :calls ((:tool "grep" :args (:path "artifact://secret.log")))))
            (test-niwa-history-session--tool "Delegate" '(:action "start" :assignment "Private brief") "Private route")
            (test-niwa-history-session--tool "Delegate" '(:action "report" :summary "Private answer") "Private state")
            (test-niwa-history-session--tool "read" '(:file_path "workspace://requests/r-123") "Private reply")
            (test-niwa-history-session--tool "grep" '(:path "workspace://%72equests/") "Private match")
            (test-niwa-history-session--tool "glob" '(:path "workspace://requests/") "Private list")
            (test-niwa-history-session--tool "read" '(:file_path "history://root") "Private lookup")
            (test-niwa-history-session--tool "grep" '(:path "workspace://history/") "Private hits")
            (test-niwa-history-session--tool
             "Eval" '(:expression "(niwa-call-tool \"Delegate\" :action \"start\" :assignment task)") "Private route"
             '(:kind eval :direct-tool "Delegate" :calls ((:tool "Delegate" :args (:action "start" :assignment "task")))))
            (test-niwa-history-session--tool
             "Eval" '(:expression "(niwa-call-tool \"read\" :file_path path)") "Private via Eval"
             '(:kind eval :calls ((:tool "read" :args (:file_path "sessions://current/%68istory/root")))))
            (test-niwa-history-session--tool
             "Eval" '(:expression "(niwa-call-tool \"read\" :file_path path)") "Ordinary Eval"
             '(:kind eval :calls ((:tool "read" :args (:file_path "sessions://current/work/history/foo")
                                   :result "Hidden child preview"))))
            (test-niwa-history-session--tool
             "Eval" '(:expression "(inspect)")
             (concat "Unverified result"
                     (niwa-tool-render-data-format
                      '(:kind eval :calls ((:tool "Delegate" :result "Unverified preview"))) "wrong-owner")))
            (test-niwa-history-session--tool "Eval" '(:expression "(+ 1 1)") "Plain Eval")
            (test-niwa-history-session--tool "read" '(:file_path "ordinary.txt") "Public result")
            (insert (propertize "Done.\n" 'gptel 'response))
            (setf (niwa-session-turn-count session) 1)
            (niwa-session-artifacts-save session buffer t)
            (niwa-request-end))
          (pcase-let ((`(,publication ,data) (niwa-history-search--observed-root peer sid)))
            (with-temp-buffer
              (niwa-history-search-restore-artifact publication "segment-0001.chat.org")
              (dolist (text (list (niwa-history-search-project-segment 1 data)
                                  (niwa-history-search-project-segment 1 data peer)))
                (should (string-search "Public result" text))
                (should-not (string-search "Private" text)))))
          (dolist (caller (list session peer session))
            (with-temp-buffer
              (setq-local niwa--session caller)
              (dolist (text (list (test-niwa-history-session--call t "read" :file_path link)
                                  (test-niwa-history-session--call t "grep" :path link :pattern "." :output_mode "content")
                                  (niwa-history-search-read-evidence caller sid id)))
                (should (string-search "Discuss Delegate and workspace://requests/example." text))
                (should (string-search "Discuss artifact://example and sessions://current/executions/output/." text))
                (should (string-search "bash evidence" text))
                (should (string-search "Execution status" text))
                (should (= (if (eq session caller) 14 0) (test-niwa-history-session--count "Output " text)))
                (should (eq (eq session caller) (and (string-search "secret.log" text) t)))
                (should (string-search "Public result" text))
                (should (string-search "Ordinary Eval" text))
                (should-not (string-search "Hidden child preview" text))
                (should (string-search "Plain Eval" text))
                (should (eq (eq session caller) (and (string-search "Unverified result" text) t)))
                (if (eq session caller)
                    (should (= 11 (test-niwa-history-session--count "Private" text)))
                  (should-not (string-search "Unverified preview" text))
                  (should-not (string-search "Private" text))
                  (should-not (string-search "r-123" text)))))))
      (niwa-execution-teardown-all)
      (test-niwa-session-persistence--release-and-kill buffer session)
      (niwa-workspace-clear-registry)
      (delete-directory root t))))

(niwa-deftest niwa-history-session-private-inbox-outbox
  (:doc "Saved history and recorded turn reads keep v0.10.0 Inbox and Outbox evidence with its owner")
  (let* ((root (make-temp-file "niwa-history-outbox-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (source (test-niwa-history-search--source workspace "source" ""))
         (session (car source)) (buffer (cdr source))
         (peer (niwa-session-create "other" workspace))
         (sid (niwa-session-session-id session))
         (base (format "sessions://%s/history/turns/" sid))
         (links (list (format "sessions://%s/history/root" sid))))
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (goto-char (point-max))
            (push (concat base (niwa-request-exchange-id (niwa-request-begin session))) links)
            (insert "Discuss StageReply and workspace://outbox/example.\n\n")
            ;; Keep the recorded direct and child names literal, unlike the live lookup calls below.
            (test-niwa-history-session--tool
             "Read" '(:file_path "workspace://inbox/forge/events/note%3A1") "Stored event")
            (test-niwa-history-session--tool "Read" '(:file_path "workspace://outbox/send%3A1") "Unsent draft")
            (test-niwa-history-session--tool
             "Glob" '(:path "workspace://%63onnections/" :pattern "*") "Known connection")
            (test-niwa-history-session--tool
             "Eval" '(:expression "(lookup)") "Thread matches"
             '(:kind eval :calls ((:tool "Grep" :args (:path "workspace://%69nbox/forge/threads/" :pattern ".")))))
            (test-niwa-history-session--tool
             "ToolCall" '(:expression "(Read :file_path path)") "Publication diff"
             '(:kind ptc :calls ((:tool "Read" :args (:file_path "workspace://%6Futbox/pub%3A1")))))
            (test-niwa-history-session--tool
             "InboxLookup" '(:connection "forge" :event_id "note:1") "Lookup facts")
            (test-niwa-history-session--tool
             "Inbox" '(:action "hand_back" :connection "forge" :thread_id "issue:42"
                       :generation 1 :text "Private hand-back reason") "Thread handed back")
            (test-niwa-history-session--tool
             "Eval" '(:expression "(subscribe)") "Nested private subscription"
             '(:kind eval :calls ((:tool "Inbox" :args (:action "subscribe" :thread_id "issue:42")))))
            (test-niwa-history-session--tool
             "ToolCall" '(:expression "(bind)") "Nested private binding"
             '(:kind ptc :calls ((:tool "Inbox" :args (:action "bind" :thread_id "issue:42")))))
            (test-niwa-history-session--tool
             "StageReply" '(:connection "forge" :event_ref "note:1" :text "Proposed reply" :keep_as_draft t)
             "Reply receipt")
            (test-niwa-history-session--tool
             "StagePullRequest" '(:connection "forge" :thread_id "issue:1" :branch "niwa/fix"
                                  :title "Fix" :body "Draft description" :tests "Passed")
             "Publication receipt")
            (test-niwa-history-session--tool
             "Outbox" '(:operation "reply" :connection "forge" :event_ref "e" :text "New private draft"
                        :keep_as_draft t) "Private staging response")
            (test-niwa-history-session--tool
             "Eval" '(:expression "(stage)") "Nested private response"
             '(:kind eval :calls ((:tool "Outbox" :args (:operation "reply" :text "Secret")))))
            (test-niwa-history-session--tool
             "ToolCall" '(:expression "(propose)") "Nested private publication"
             '(:kind ptc :calls ((:tool "Outbox" :args (:operation "pull_request" :body "Secret")))))
            (test-niwa-history-session--tool "inbox" '(:action "bind" :thread "workspace://inbox/x/threads/y")
                                             "Current private binding")
            (test-niwa-history-session--tool "delegate" '(:action "report" :summary "Current private report")
                                             "Current private report")
            (test-niwa-history-session--tool
             "eval" '(:expression "(stage)") "Current private reply"
             '(:kind eval :calls ((:tool "outbox" :args (:operation "reply" :text "Secret")))))
            (test-niwa-history-session--tool
             "Eval" '(:expression "(lookup)") "Unidentified child evidence"
             '(:kind eval :calls ((:result "Unknown preview"))))
            (test-niwa-history-session--tool
             "eval" '(:expression "(lookup)") "Unverified read target"
             '(:kind eval :calls ((:tool "read" :result "Unknown preview"))))
            (test-niwa-history-session--tool "read" '(:file_path "workspace://work/outbox/file") "Ordinary evidence")
            (insert (propertize "Done.\n" 'gptel 'response))
            (setf (niwa-session-turn-count session) 1)
            (niwa-session-artifacts-save session buffer t)
            (niwa-request-end)
            (let* ((lookup (car links))
                   (result (test-niwa-history-session--call t "read" :file_path lookup))
                   (next (concat base (niwa-request-exchange-id (niwa-request-begin session)))))
              (should (string-search "Unsent draft" result))
              (goto-char (point-max))
              (insert "\n\nDiscuss StageReply and workspace://outbox/example.\n\n")
              (test-niwa-history-session--tool "read" (list :file_path lookup) result)
              (insert (propertize "Ordinary evidence\n" 'gptel 'response))
              (push next links))
            (setf (niwa-session-turn-count session) 2)
            (niwa-session-artifacts-save session buffer t)
            (niwa-request-end))
          (dolist (caller (list session peer session))
            (with-temp-buffer
              (setq-local niwa--session caller)
              (dolist (link (cons "workspace://history/" links))
                (dolist (text (cons (test-niwa-history-session--call
                                     t "grep" :path link :pattern "." :output_mode "content")
                                    (when (member link links)
                                      (list (test-niwa-history-session--call t "read" :file_path link)))))
                  (should (string-search "Discuss StageReply and workspace://outbox/example." text))
                  (should (string-search "Ordinary evidence" text))
                  (dolist (item '("Stored event" "Unsent draft" "Known connection" "Thread matches" "send%3A1"
                                  "Publication diff" "Lookup facts" "Proposed reply" "Reply receipt"
                                  "issue:42" "Private hand-back reason" "Thread handed back"
                                  "Nested private subscription" "Nested private binding"
                                  "Draft description" "Publication receipt" "New private draft" "Private staging response"
                                  "Current private binding" "Current private report" "Current private reply"
                                  "Nested private response" "Nested private publication"
                                  "Unidentified child evidence" "Unverified read target"))
                    (ert-info ((format "Caller %s, path %s" (niwa-session-session-id caller) link))
                      (if (eq caller session)
                          (should (string-search item text))
                        (should-not (string-search item text)))))))))
          ;; Save As can rebind the same caller object before delivery.
          (with-current-buffer buffer
            (let ((search (symbol-function 'niwa-tool-fs-search--documents)) captured)
              (unwind-protect
                  (cl-letf (((symbol-function 'niwa-tool-fs-search--documents)
                             (lambda (deliver &rest args)
                               (apply search
                                      (lambda (result)
                                        (setq captured (plist-get result :result))
                                        (setf (niwa-session-session-id session) "copy")
                                        (funcall deliver result)) args))))
                    (should-not (string-search "Unsent draft"
                                               (test-niwa-history-session--call nil "grep" :path base
                                                                                :pattern "Unsent" :output_mode "content")))
                    (should (string-search "Unsent draft" captured)))
                (setf (niwa-session-session-id session) sid))))
          ;; Simulate an internally contradictory store with intact file digests.
          (with-current-buffer buffer
            (let* ((dir (niwa-session-save-path session))
                   (pub (niwa-session-publication-read dir))
                   (sidecar (plist-get pub :sidecar))
                   (head (file-name-concat dir (plist-get pub :head)))
                   (manifest (niwa-session-durability-record-read head))
                   (entry (cdr (assoc "session.meta.eld" (plist-get manifest :artifacts))))
                   (data (niwa-session-durability-record-read sidecar))
                   (prompts (cdar (plist-get data :prompt-index))))
              (should (length= prompts 2))
              (setf (plist-get (cadr prompts) :exchange-id) (plist-get (car prompts) :exchange-id))
              (with-temp-file sidecar (insert (niwa-session-artifacts-printed-value data)))
              (setf (plist-get entry :sha256) (secure-hash 'sha256 (niwa-session-artifacts-read-file-raw sidecar)))
              (with-temp-file head (insert (niwa-session-artifacts-printed-value manifest)))
              (should (equal prompts (cdar (plist-get (niwa-session-durability-record-read sidecar) :prompt-index)))))
            (test-niwa-history-session--call nil "read" :file_path (cadr links))
            (test-niwa-history-session--call nil "read" :file_path base)
            (test-niwa-history-session--call nil "glob" :path base :pattern "*")
            (test-niwa-history-session--call nil "grep" :path base :pattern "Ordinary")
            (let ((text (test-niwa-history-session--call t "grep" :path "workspace://history/" :pattern "Ordinary")))
              (should-not (string-search base text))
              (should (string-search "Skipped 1" text)))))
      (niwa-execution-teardown-all)
      (test-niwa-session-persistence--release-and-kill buffer session)
      (niwa-workspace-clear-registry)
      (delete-directory root t))))

(defun test-niwa-history-session--save-copy ()
  "Save the current session under a new name and verify its confirmation."
  (let (notice)
    (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "Synthetic copy")))
      (prog1 (niwa-test--with-captured-messages notice (niwa-save-session t))
        (should (equal "Session saved as Synthetic copy\n" notice))))))

(defun test-niwa-history-session--finish-unreported (workspace request)
  "Settle the current task without dispatching a report for WORKSPACE's REQUEST."
  (let ((id (plist-get request :id)) (task-id (niwa-session-session-id niwa--session)) notice)
    (niwa-test--with-captured-messages notice
      (niwa-coordination-test--finish-turn (current-buffer))
      (niwa-test--await 10 "Task did not settle" (null niwa--current-request)))
    (should (equal notice (format "Task %s ended without reporting on request %s; see M-x niwa-coordination-status\n"
                                  task-id id)))
    (let ((outcome (seq-find (lambda (r) (equal (plist-get r :id) id)) (niwa-coordination-requests workspace))))
      (should (eq 'lost (plist-get outcome :status)))
      (should-not (plist-get outcome :report)))))

(niwa-deftest niwa-history-session-copied-lookup
  (:doc "Save As cannot republish a private root lookup from a retained child or the root")
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (request (niwa-coordination-test--delegate (buffer-local-value 'niwa--session chat) "Private assignment."))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
           (session (buffer-local-value 'niwa--session task))
           (original (niwa-session-session-id session))
           (root-link "sessions://current/history/root")
           (child-link (concat root-link "/check"))
           (child (generate-new-buffer " *history-check*"))
           (relative "agents/check.chat.org")
           (inv (niwa-agent-invocation--create
                 :agent-id "check--1" :path "/root/check" :parent-session session :buffer child
                 :transcript-relative-path relative :parent-data-buffer task))
           (record (niwa-agent-record--create
                    :id "check--1" :role "default" :activity 'idle :conversation-location relative
                    :configuration (test-niwa-session-persistence--agent-configuration)
                    :path "/root/check" :parent-path "/root" :conversation-buffer child))
           path sid turn)
      (niwa-test--await 10 "Assignment not consumed" (= 1 (length payloads)))
      (with-current-buffer task
        (setq turn (concat "sessions://current/history/turns/" (niwa-request-exchange-id niwa--current-request)))
        (goto-char (point-max))
        (insert (propertize "\nFinished.\n" 'gptel 'response))
        (test-niwa-history-session--finish-unreported workspace request))
      (niwa-session--set-agent-registry session (list (cons "/root/check" record)))
      (with-current-buffer child
        (niwa--transcript-org-mode)
        (setq-local buffer-file-name (expand-file-name relative (niwa-session-save-path session)))
        (let (activation)
          (niwa-test--with-captured-diagnostics activation (niwa-transcript-enable-gptel-mode))
          (should (equal "" activation)))
        (setq-local niwa--session session niwa--agent-invocation inv)
        (should (funcall (niwa-tools-visibility inv) "read"))
        (insert "Ordinary child history.\n\n")
        (test-niwa-history-session--tool "read" '(:file_path "ordinary.txt") "Ordinary result.")
        (test-niwa-history-session--tool "read" (list :file_path root-link)
                                         (test-niwa-history-session--call t "read" :file_path root-link))
        (let ((text (test-niwa-history-session--call t "read" :file_path turn)))
          (should (string-search "Private assignment." text))
          (test-niwa-history-session--tool "read" (list :file_path turn) text))
        (niwa-agent-conversation-save inv))
      (with-current-buffer task
        (goto-char (point-max))
        (let ((args '(:path "sessions://current/history/" :pattern "Private" :output_mode "content")))
          (test-niwa-history-session--tool "grep" args (apply #'test-niwa-history-session--call t "grep" args)))
        (niwa-session-artifacts-save session task)
        (should (= 2 (test-niwa-history-session--count
                      "Private assignment." (test-niwa-history-session--call t "read" :file_path child-link))))
        (should (= 2 (test-niwa-history-session--count
                      "Private assignment." (test-niwa-history-session--call t "read" :file_path root-link))))
        (setq path (test-niwa-history-session--save-copy))
        (setq sid (niwa-session-session-id session))
        (should-not (equal sid original))
        (should (string-search "Private assignment." (niwa-session-artifacts-read-artifact session relative t))))
      (dotimes (pass 2)
        (when (= pass 1)
          (let (kill-buffer-query-functions) (kill-buffer task))
          (when (buffer-live-p child) (kill-buffer child))
          (setq task (niwa-session-persistence-restore path nil nil workspace)))
        (with-current-buffer task
          (should (local-variable-p 'gptel-backend))
          (should (eq backend gptel-backend))
          (should (equal "co-test:co-main" (niwa-model-current-provider-label task)))
          (should (equal sid (niwa-session-session-id niwa--session)))
          (dolist (link (list child-link root-link))
            (dolist (text (list (test-niwa-history-session--call t "read" :file_path link)
                                (test-niwa-history-session--call t "grep" :path link :pattern "." :output_mode "content")))
              (when (equal link child-link)
                (should (string-search "Ordinary child history." text))
                (should (string-search "Ordinary result." text)))
              (should-not (string-search "Private assignment." text))
              (should-not (string-search (plist-get request :id) text)))))))))

(niwa-deftest niwa-history-session-private-fork
  (:doc "A fork can read its own new private rows but not the source's copied ones")
  (let* ((root (make-temp-file "niwa-history-fork-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (source (test-niwa-history-search--source workspace "source" ""))
         (session (car source)) (buffer (cdr source))
         (link "sessions://current/history/root") child id)
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (goto-char (point-max))
            (setq id (niwa-request-exchange-id (niwa-request-begin session)))
            (insert "Public question.\n\n")
            (test-niwa-history-session--tool "Delegate" '(:action "start") "Source secret")
            (insert (propertize "Done.\n" 'gptel 'response))
            (setf (niwa-session-turn-count session) 1)
            (niwa-session-artifacts-save session buffer t)
            (niwa-request-end))
          (cl-letf (((symbol-function 'niwa--run-session-start-hooks) #'ignore)
                    ((symbol-function 'niwa-model-apply-session-policy) #'ignore))
            (setq child (niwa-session-fork-create buffer (cadar (niwa-session-prompt-index session)) 'conversation)))
          (with-current-buffer buffer
            (goto-char (point-max))
            (niwa-request-begin session)
            (insert "\n\nLater question.\n\n" (propertize "Later answer.\n" 'gptel 'response))
            (setf (niwa-session-turn-count session) 2)
            (niwa-session-artifacts-save session buffer t)
            (niwa-request-end))
          (with-current-buffer child
            (let* ((parent (concat "sessions://" (niwa-session-session-id session)))
                   (meta (test-niwa-history-session--call t "read" :file_path "sessions://current"))
                   (origin (and (string-match "Originating turn: \\(sessions://[^[:space:]]+\\)" meta)
                                (match-string 1 meta))))
              (should (string-search (concat "Forked from: " parent "\n") meta))
              (should (equal origin (concat parent "/history/turns/" id)))
              (let ((text (test-niwa-history-session--call t "read" :file_path origin)))
                (should (string-search "Public question." text))
                (should-not (string-search "Later question." text))
                (should-not (string-search "Source secret" (concat meta text))))
              (cl-letf (((niwa-session-forked-from-fork-point-id niwa--session) (make-string 32 ?0)))
                (let ((unknown (test-niwa-history-session--call t "read" :file_path "sessions://current")))
                  (should (string-search (concat "Forked from: " parent) unknown))
                  (should-not (string-search "Originating turn:" unknown)))))
            (goto-char (point-max))
            (test-niwa-history-session--tool "Delegate" '(:action "start") "Child secret")
            (let ((text (test-niwa-history-session--call t "read" :file_path link)))
              (should (string-search "Public question." text))
              (should (string-search "Child secret" text))
              (should-not (string-search "Source secret" text)))
            (let ((text (niwa-history-search-read-evidence niwa--session (niwa-session-session-id niwa--session) id)))
              (should (string-search "Public question." text))
              (should-not (string-search "Source secret" text)))
            (niwa-session-artifacts-rotate-segment
             niwa--session child "Summary"
             :tail-text (buffer-substring (niwa-session-artifacts-content-start child) (point-max)))
            (goto-char (point-max))
            (test-niwa-history-session--tool "Delegate" '(:action "report") "Later secret")
            (let ((text (test-niwa-history-session--call t "grep" :path link :pattern "secret" :output_mode "content")))
              (should (string-search "Child secret" text))
              (should (string-search "Later secret" text))
              (should-not (string-search "Source secret" text)))
            (let* ((data (niwa-session-codec-serialize niwa--session))
                   (sid (niwa-session-session-id niwa--session))
                   (proof (caddr (plist-get data :history-copy-boundary))))
              (dolist (boundary (list nil (list "other" 1 proof) (list sid 1 "bogus")))
                (setf (plist-get data :history-copy-boundary) boundary)
                (should-not (string-search "Later secret" (niwa-history-search-project-segment 2 data niwa--session)))))
            (org-entry-delete (point-min) "NIWA_INHERITED")
            (let ((text (test-niwa-history-session--call t "read" :file_path link)))
              (should (string-search "unverified" text))
              (should (string-search "Child secret" text))
              (should-not (string-search "Later secret" text))
              (should-not (string-search "Source secret" text)))))
      (niwa-execution-teardown-all)
      (when (buffer-live-p child)
        (test-niwa-session-persistence--release-and-kill child (buffer-local-value 'niwa--session child)))
      (test-niwa-session-persistence--release-and-kill buffer session)
      (niwa-workspace-clear-registry)
      (delete-directory root t))))

(niwa-deftest niwa-history-session-save-as
  (:doc "Save As from a real fork does not transfer private evidence to the next identity")
  (let* ((root (make-temp-file "niwa-history-save-as-" t))
         (gptel--known-backends nil)
         (backend (gptel-make-openai "copy-test" :host "copy.invalid" :models '(copy-main)))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (source (test-niwa-history-search--source workspace "source" ""))
         (session (car source)) (buffer (cdr source))
         (link "sessions://current/history/root") child path fork-sid sid)
    (unwind-protect
        (cl-letf (((symbol-function 'niwa--run-session-start-hooks) #'ignore))
          (with-current-buffer buffer
            (niwa-model-set-session-provider session (list :backend backend :model 'copy-main))
            (goto-char (point-max))
            (niwa-request-begin session)
            (insert "Public question.\n\n" (propertize "Done.\n" 'gptel 'response))
            (setf (niwa-session-turn-count session) 1)
            (niwa-session-artifacts-save session buffer t)
            (niwa-request-end))
          (setq child (niwa-session-fork-create buffer (cadar (niwa-session-prompt-index session)) 'conversation))
          (with-current-buffer child
            (setq fork-sid (niwa-session-session-id niwa--session))
            (goto-char (point-max))
            (setf (niwa-session-messages niwa--session)
                  '((:id "report:r-123" :type REPORT :sender "session:task" :recipient "/root"
                         :meta (:request-id "r-123") :payload "Private report.")))
            (niwa-tools--handle-message-inject
             (gptel-make-fsm :info (list :buffer child :backend backend :data (list :messages []))))
            (niwa-session-artifacts-save niwa--session child)
            (should (string-search "Private report." (test-niwa-history-session--call t "read" :file_path link)))
            (setq path (test-niwa-history-session--save-copy))
            (setq sid (niwa-session-session-id niwa--session))
            (should (length= (delete-dups (list sid fork-sid (niwa-session-session-id session))) 3))
            (should (equal fork-sid (niwa-session-forked-from-session-id niwa--session)))
            (should (niwa-session-forked-from-fork-point-id niwa--session))
            (goto-char (point-max))
            (test-niwa-history-session--tool "Delegate" '(:action "start") "New secret")
            (test-niwa-history-session--tool "read" (list :file_path link) "New lookup")
            (niwa-session-artifacts-save niwa--session child))
          (dotimes (pass 2)
            (when (= pass 1)
              (test-niwa-session-persistence--release-and-kill child (buffer-local-value 'niwa--session child))
              (setq child (niwa-session-persistence-restore path nil nil workspace)))
            (with-current-buffer child
              (should (equal sid (niwa-session-session-id niwa--session)))
              (should (equal "copy-test:copy-main" (niwa-model-current-provider-label child)))
              (let* ((data (niwa-session-codec-serialize niwa--session))
                     (proof (caddr (plist-get data :history-copy-boundary))))
                (dolist (boundary (list nil (list fork-sid 1 proof) (list sid 1 (concat "0 " (make-string 64 ?a)))))
                  (setf (plist-get data :history-copy-boundary) boundary)
                  (let ((text (niwa-history-search-project-segment 1 data niwa--session)))
                    (should (string-search "Public question." text))
                    (should-not (string-search "New secret" text))
                    (should-not (string-search "New lookup" text))
                    (should-not (string-search "Private report." text)))))
              (dolist (text (list (test-niwa-history-session--call t "read" :file_path link)
                                  (test-niwa-history-session--call t "grep" :path link :pattern "." :output_mode "content")))
                (should (string-search "Public question." text))
                (should (string-search "New secret" text))
                (should (string-search "New lookup" text))
                (should-not (string-search "Private report." text))))))
      (niwa-execution-teardown-all)
      (when (buffer-live-p child)
        (test-niwa-session-persistence--release-and-kill child (buffer-local-value 'niwa--session child)))
      (test-niwa-session-persistence--release-and-kill buffer session)
      (niwa-workspace-clear-registry)
      (delete-directory root t))))

(niwa-deftest niwa-history-session-link
  (:doc "Opening a saved hit from another session visits its exact line without resuming")
  (let* ((root (make-temp-file "niwa-history-link-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (source (test-niwa-history-search--source workspace "source" "Published evidence: artifact://old-output\n"))
         (session (car source)) (buffer (cdr source))
         (link (format "sessions://%s/history/root" (niwa-session-session-id session)))
         shown)
    (unwind-protect
        (save-window-excursion
          (test-niwa-session-persistence--release-and-kill buffer session)
          (with-temp-buffer
            (setq-local niwa--session (niwa-session-create "peer" workspace))
            (insert (concat link ":2"))
            (niwa-view--decorate-markdown-in-range (point-min) (point-max))
            (button-activate (button-at (point-min)))
            (should (setq shown (get-buffer (format "*%s*" link))))
            (should (get-buffer-window shown))
            (niwa-test--await 10 "History link did not load"
              (with-current-buffer shown (looking-at-p "Published evidence")))
            (with-current-buffer shown
              (should buffer-read-only)
              (should (looking-at-p "Published evidence"))
              (search-forward "artifact://")
              (should-not (button-at (point))))
            (should-not (buffer-live-p (niwa-session-root-buffer session)))))
      (when (buffer-live-p shown) (kill-buffer shown))
      (niwa-workspace-clear-registry)
      (delete-directory root t))))

(niwa-deftest niwa-history-session-revalidate
  (:doc "A saved grep result cannot outlive its publication or the caller's audience")
  (let* ((root (make-temp-file "niwa-history-revalidate-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (source (test-niwa-history-search--source workspace "source" "Saved decision.\n"))
         (session (car source)) (buffer (cdr source))
         (link (format "sessions://%s/history/root" (niwa-session-session-id session)))
         (mapper (symbol-function 'niwa-tool-fs-search--shared-output)))
    (unwind-protect
        (with-temp-buffer
          (dolist (case `((,link save) (,link restrict) ("workspace://history/" restrict)
                          ("workspace://history/" identity) ("workspace://history/" workspace)))
            (let ((caller (niwa-session-create "other" workspace)) hit)
              (setq-local niwa--session caller)
              (cl-letf (((symbol-function 'niwa-tool-fs-search--shared-output)
                         (lambda (&rest args)
                           (prog1 (setq hit (apply mapper args))
                             (pcase (cadr case)
                               ('save (with-current-buffer buffer
                                        (goto-char (point-max))
                                        (insert "Revised decision.\n")
                                        (niwa-session-artifacts-save session buffer)))
                               ('restrict (niwa-coordination-register-task workspace (niwa-session-session-id caller) t))
                               ('identity (setf (niwa-session-session-id caller) "copy"))
                               ('workspace (setf (niwa-session-workspace caller) nil)))))))
                (let ((result (test-niwa-history-session--call nil "grep" :path (car case) :pattern "Saved decision"
                                                               :output_mode "content" :head_limit 1)))
                  (should (string-search "Saved decision." hit))
                  (should-not (string-search "Revised decision." hit))
                  (should-not (string-search "decision" result))
                  (should (string-search "unavailable" result)))))))
      (niwa-execution-teardown-all)
      (test-niwa-session-persistence--release-and-kill buffer session)
      (niwa-workspace-clear-registry)
      (delete-directory root t))))

(niwa-deftest niwa-history-session-cancel
  (:doc "Cancelling registered history tools stops preparation once and rejects late callbacks")
  (let* ((root (make-temp-file "niwa-history-cancel-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (source (test-niwa-history-search--source workspace "source" "Saved decision.\n"))
         (link (format "sessions://%s/history/root" (niwa-session-session-id (car source))))
         (start (symbol-function 'niwa-history-search-start)))
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--session (niwa-session-create "other" workspace))
          (dolist (case '(("grep" "root") ("read" "root") ("grep" "turns/") ("read" "turns/") ("glob" "turns/")
                          ("read") ("glob") ("grep")))
            (let ((stops 0) (tool (car case)) results late
                  (link (if (cadr case) (concat (file-name-directory link) (cadr case)) "workspace://history/")))
              (cl-letf (((symbol-function 'niwa-history-search-start)
                         (lambda (callback args descriptor)
                           (setq late callback)
                           (let ((stop (funcall start callback args descriptor)))
                             (lambda () (cl-incf stops) (funcall stop))))))
                (let ((cancel (niwa-pipeline-run-tool-outcome
                               (niwa-tool-ensure tool) (lambda (value) (push value results))
                               (if (equal tool "read") (list :file_path link)
                                 (list :path link :pattern "decision")))))
                  (should (functionp late))
                  (funcall cancel)
                  (funcall cancel)
                  (funcall late '(:result "Late evidence"))
                  (should (equal (cons tool 1) (cons tool stops)))
                  (should (length= results 1))
                  (should-not (string-search "Late evidence" (plist-get (car results) :result))))))))
      (test-niwa-session-persistence--release-and-kill (cdr source) (car source))
      (niwa-workspace-clear-registry)
      (delete-directory root t))))

(niwa-deftest niwa-history-session-media-lines
  (:doc "Media paths never swallow ordinary lines or leak into previews and turn hits")
  (let* ((root (make-temp-file "niwa-history-lines-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (source (test-niwa-history-search--source workspace "source" ""))
         (session (car source)) (buffer (cdr source))
         (base (format "sessions://%s/history/turns/" (niwa-session-session-id session)))
         (media "[media: image; MIME image/png; path /private/raw.png]") link)
    (unwind-protect
        (with-current-buffer buffer
          (goto-char (point-max))
          (setq link (concat base (niwa-request-exchange-id (niwa-request-begin session))))
          (insert "ordinary; path to lunch\nSECOND LINE\n"
                  (propertize (concat "THIRD LINE\n" media "\nFOURTH LINE\n") 'gptel 'response))
          (setf (niwa-session-turn-count session) 1)
          (niwa-session-artifacts-save session buffer t)
          (niwa-request-end)
          (dolist (address (list "sessions://current/history/root" link))
            (let ((text (test-niwa-history-session--call t "read" :file_path address))
                  (hits (test-niwa-history-session--call t "grep" :path address :pattern "." :output_mode "content")))
              (dolist (line '("ordinary; path to lunch" "SECOND LINE" "THIRD LINE" "[media: image; MIME image/png]" "FOURTH LINE"))
                (should (string-search line text))
                (should (string-search line hits)))
              (should (string-search link hits))
              (should (string-search "provenance: user" text))
              (should (string-search "provenance: assistant" text))
              (should-not (string-search "/private/" (concat text hits)))))
          (niwa-request-begin session)
          (goto-char (point-max))
          (insert "\n\n" media "\n" (propertize "Done." 'gptel 'response))
          (setf (niwa-session-turn-count session) 2)
          (niwa-session-artifacts-save session buffer t)
          (niwa-request-end)
          (let ((preview (test-niwa-history-session--call t "read" :file_path base)))
            (should (string-search "ordinary; path to lunch" preview))
            (should (string-search "[media: image; MIME image/png]" preview))
            (should-not (string-search "/private/" preview)))
          ;; Appending a draft leaves settled evidence intact.  Editing it does not.
          (let ((transcript (concat (file-name-directory (directory-file-name base)) "root")))
            (goto-char (point-max))
            (insert "\nNew draft.\n")
            (should (equal link (string-trim (test-niwa-history-session--call t "grep" :path transcript :pattern "lunch"))))
            (goto-char (point-min))
            (search-forward "lunch")
            (replace-match "dinner")
            (let ((found (string-trim (test-niwa-history-session--call t "grep" :path "workspace://history/"
                                                                      :pattern "lunch|dinner"))))
              (should (equal link found))
              (should (string-search "lunch" (test-niwa-history-session--call t "read" :file_path found))))
            (should (equal transcript (string-trim (test-niwa-history-session--call t "grep" :path transcript :pattern "dinner"))))
            (should (string-search "lunch" (test-niwa-history-session--call t "read" :file_path link)))))
      (niwa-execution-teardown-all)
      (test-niwa-session-persistence--release-and-kill buffer session)
      (niwa-workspace-clear-registry)
      (delete-directory root t))))

(niwa-deftest niwa-history-session-turn-audience
  (:doc "A delegated turn keeps its private continuation and output away from a sibling")
  (niwa-coordination-test--with-workspace
    (let* ((owner (buffer-local-value 'niwa--session (niwa-coordination-chat workspace)))
           (request (niwa-coordination-test--delegate owner "Private assignment."))
           (task (niwa-coordination--live-buffer (plist-get request :recipient-id)))
           (other (niwa-coordination-test--delegate owner "Sibling work."))
           (sibling (niwa-coordination--live-buffer (plist-get other :recipient-id)))
           (session (buffer-local-value 'niwa--session task))
           (base (format "sessions://%s/history/turns/" (niwa-session-session-id session)))
           (output (concat (niwa-resource-output-prefix session) "executions/check.log"))
           (file (file-name-concat (niwa-session-save-path session) "tool-results/executions/check.log"))
           (tail (propertize "Checking.\n\n" 'gptel 'response)) link)
      (niwa-test--await 10 "Assignments not consumed" (= 2 (length payloads)))
      (make-directory (file-name-directory file) t)
      (with-temp-file file (insert "Retained evidence.\n"))
      (with-current-buffer task
        (setq link (concat base (niwa-request-exchange-id niwa--current-request)))
        (goto-char (point-max))
        (insert "\n\n" tail)
        (niwa-session-artifacts-rotate-segment session task "Summary" :tail-text tail)
        (goto-char (point-max))
        ;; Match `niwa--compact-target-resume': rotation collapsed the response marker.
        (set-marker (plist-get (gptel-fsm-info (niwa-request-fsm niwa--current-request)) :position) (point-max))
        (setf (niwa-session-messages session)
              '((:id "assignment-hold:r1" :type MAIL :sender "session:task" :recipient "/root"
                     :payload "Private hold.")
                (:id "normal" :type MAIL :sender "/root/check" :recipient "/root" :payload "Public mail.")))
        (niwa-tools--handle-message-inject
         (gptel-make-fsm :info (list :buffer task :backend nil :data (list :messages []))))
        (goto-char (point-max))
        (test-niwa-history-session--tool "Delegate" '(:action "report") "Private report.")
        (test-niwa-history-session--tool "bash" '(:command "check") "Public result."
                                         (list :execution-id "check" :output-path output :detail "Hidden facts"))
        (insert (propertize "Public answer.\n" 'gptel 'response))
        (test-niwa-history-session--finish-unreported workspace request)
        (should (= (niwa-session-turn-count session) 1)))
      (dolist (buffer (list task sibling task))
        (with-current-buffer buffer
          (let ((preview (test-niwa-history-session--call t "read" :file_path base)))
            (should (string-search "Background work has reported" preview))
            (should-not (string-match-p "Private\\|check.log" preview)))
          (let* ((path "workspace://history/")
                 (found (string-trim (test-niwa-history-session--call t "grep" :path path :pattern "Public answer")))
                 (private (test-niwa-history-session--call t "grep" :path path :pattern "Private assignment")))
            (should (equal found link))
            (should (eq (eq task buffer) (and (string-search link private) t)))
            (should (eq (eq task buffer) (and (string-search "Private assignment."
                                                             (test-niwa-history-session--call t "read" :file_path found)) t))))
          (dolist (text (list (test-niwa-history-session--call t "read" :file_path link)
                              (test-niwa-history-session--call t "grep" :path base :pattern "." :output_mode "content")))
            (dolist (item '("Background work has reported" "Public mail." "Public result." "Public answer."))
              (should (string-search item text)))
            (should-not (string-search "Hidden facts" text))
            (dolist (item (list "Private assignment." (plist-get request :id) "Private hold." "Private report." output))
              (should (eq (eq task buffer) (and (string-search item text) t)))))
          (if (eq task buffer)
              (should (string-search "Retained evidence." (test-niwa-history-session--call t "read" :file_path output)))
            (test-niwa-history-session--call nil "read" :file_path output))))
      (save-window-excursion
        (with-temp-buffer
          (setq-local niwa--session session)
          (insert base)
          (let* ((capf (niwa-resource-capf))
                 (annotation (plist-get (nthcdr 3 capf) :annotation-function)))
            (should (string-search "exchange" (funcall annotation base))))
          (niwa-view--decorate-markdown-in-range (point-min) (point-max))
          (unwind-protect
              (dolist (pair (list (cons base link) (cons link output)))
                (button-activate (button-at (point-min)))
                (let ((name (format "*%s*" (car pair))))
                  (should (get-buffer-window name))
                  (niwa-test--await 10 "Missing history catalog entry"
                    (with-current-buffer name (save-excursion (goto-char (point-min)) (search-forward (cdr pair) nil t))))
                  (set-buffer name)
                  (goto-char (point-min))
                  (search-forward (cdr pair))
                  (goto-char (match-beginning 0))
                  (should (equal (cdr pair) (button-get (button-at (point)) 'niwa-view-url)))))
            (dolist (address (list base link))
              (when-let* ((shown (get-buffer (format "*%s*" address)))) (kill-buffer shown))))))
      (delete-file file)
      (with-current-buffer task
        (let ((text (test-niwa-history-session--call t "read" :file_path link)))
          (should (string-search "Full output unavailable" text))
          (should-not (string-search output text))))
      (should-not (niwa-agent-control-context-mailbox owner))
      (should-not (niwa-turn-busy-p (niwa-session-root-buffer owner)))
      (should (= 2 (length payloads))))))

(niwa-deftest niwa-history-session-turns
  (:doc "A root citation crosses two rotations without losing genuine repetitions")
  (let* ((root (make-temp-file "niwa-history-turns-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (source (test-niwa-history-search--source workspace "source" ""))
         (session (car source)) (buffer (cdr source))
         (history (format "sessions://%s/history/" (niwa-session-session-id session)))
         ;; A leading empty conversation must not disable later turn links.
         (empty (test-niwa-history-search--source workspace (concat (make-string 150 ?x) "hidden") "" "000-empty"))
         (index (concat history "turns/"))
         (tail (concat "Again?\n\n" (propertize "Repeated answer." 'gptel 'response) "\n\n"))
         (middle (propertize "Continuing.\n\n" 'gptel 'response)) id)
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (goto-char (point-max))
            (setq id (niwa-request-exchange-id (niwa-request-begin session)))
            (insert tail)
            (niwa-session-artifacts-rotate-segment session buffer "Summary" :tail-text tail)
            (goto-char (point-max))
            (insert middle)
            (niwa-session-artifacts-rotate-segment session buffer "Summary 2" :tail-text (concat tail middle))
            (goto-char (point-max))
            (insert (propertize "Repeated answer." 'gptel 'response))
            (setf (niwa-session-turn-count session) 1)
            (niwa-session-artifacts-save session buffer t)
            (niwa-request-end)
            (setf (niwa-session-messages session)
                  '((:id "outside" :type MAIL :sender "/root/check" :recipient "/root" :payload "After settlement.")))
            (niwa-tools--handle-message-inject
             (gptel-make-fsm :info (list :buffer buffer :backend nil :data (list :messages []))))
            (niwa-session-artifacts-save session buffer)
            (setf (niwa-session-messages session)
                  '((:id "pending" :type MAIL :sender "/root/check" :recipient "/root" :payload "Not delivered."))))
          (dolist (caller (list session (niwa-session-create "peer" workspace)))
            (with-temp-buffer
              (setq-local niwa--session caller)
              (let ((first (test-niwa-history-session--call t "read" :file_path "workspace://history/" :limit 1)))
                (should (string-search "sessions://000-empty/history/" first))
                (should-not (string-search "hidden" first))
                (should-not (string-search history first)))
              (let ((text (test-niwa-history-session--call t "read" :file_path (concat index id))))
                (should (= 1 (test-niwa-history-session--count "Again" text)))
                (should (= 1 (test-niwa-history-session--count "Continuing" text)))
                (should (= 2 (test-niwa-history-session--count "Repeated answer" text)))
                (should-not (string-search "Summary" text))
                (should-not (string-search "After settlement" text))
                (should-not (string-search "Not delivered" text))
                (dolist (where (list history (concat history "root") "workspace://history/"))
                  (let* ((root-link (concat history "root"))
                         (hits (test-niwa-history-session--call t "grep" :path where :pattern "After settlement"
                                                                :output_mode "content")))
                    (should (string-match (concat (regexp-quote root-link) ":\\([0-9]+\\):.*After settlement") hits))
                    (let ((line (string-to-number (match-string 1 hits))))
                      (should (string-search "After settlement"
                                             (test-niwa-history-session--call t "read" :file_path root-link
                                                                              :offset line :limit 1))))
                    (should (equal "pending" (plist-get (car (niwa-session-messages session)) :id))))
                  (let ((found (string-trim (test-niwa-history-session--call t "grep" :path where :pattern "Repeated"))))
                    (should (equal (concat index id) found))
                    (should (equal text (test-niwa-history-session--call t "read" :file_path found))))
                  (should (equal (concat history "root")
                                 (string-trim (test-niwa-history-session--call t "grep" :path where :pattern "After settlement"))))
                  (should (string-search (concat index id)
                                         (test-niwa-history-session--call t "grep" :path where :pattern "Continuing"
                                                                          :output_mode "content"))))
                (should (string-search index (test-niwa-history-session--call t "read" :file_path history)))
                (let* ((path (if (eq caller session) "sessions://current/history/turns/" index))
                       (listing (test-niwa-history-session--call t "read" :file_path path))
                       (link (concat index id))
                       (glob (test-niwa-history-session--call t "glob" :pattern (concat (substring id 0 6) "*") :path path)))
                  (should (string-search link listing))
                  (should (string-search "Again?" listing))
                  (should-not (string-search "Repeated" listing))
                  (should (equal link (string-trim glob)))
                  (dolist (invalid (list (concat link "/") (concat link "#1") (concat link "/root")
                                         (concat index "1") (concat history "turns/root/" id)))
                    (test-niwa-history-session--call nil "read" :file_path invalid))
                  (test-niwa-history-session--call nil "glob" :pattern "*" :path link)
                  (test-niwa-history-session--call
                   nil "apply-patch" :patch (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" link))
                  (let ((first (test-niwa-history-session--call t "grep" :path path :pattern "Repeated"
                                                                :output_mode "content" :head_limit 1)))
                    (should (= 1 (test-niwa-history-session--count "Repeated answer" first))))
                  (dolist (where (list path link))
                    (let ((hits (test-niwa-history-session--call t "grep" :path where :pattern "Repeated"
                                                                 :output_mode "content")))
                      (should (= 2 (test-niwa-history-session--count "Repeated answer" hits)))
                      (should (string-match (concat (regexp-quote link) ":\\([0-9]+\\):Repeated answer") hits))
                      (let ((line (string-to-number (match-string 1 hits))))
                        (should (string-search "Repeated answer"
                                               (test-niwa-history-session--call t "read" :file_path link
                                                                                :offset line :limit 1)))))))))))
      (niwa-execution-teardown-all)
      (test-niwa-session-persistence--release-and-kill (cdr empty) (car empty))
      (test-niwa-session-persistence--release-and-kill buffer session)
      (niwa-workspace-clear-registry)
      (delete-directory root t))))

(provide 'test-niwa-history-search-session)
;;; test-niwa-history-search-session.el ends here
