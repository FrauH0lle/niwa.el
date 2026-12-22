;;; test-niwa-workspace-resource-requests.el --- Private requests -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise Delegate and inspection through the tool pipeline with offline mail.

;;; Code:

(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-session-seal-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-seal-test-support"))
(require 'niwa-chat)
(require 'niwa-coordination)
(require 'niwa-execution)
(require 'niwa-pipeline)
(require 'niwa-resource-capf)
(require 'niwa-tools)
(require 'niwa-transcript-audit)
(require 'niwa-view-markdown)

(defun niwa-requests-test--call (buffer name &rest args)
  "Run NAME with ARGS from BUFFER, expecting success unless NAME is a list."
  (with-current-buffer buffer
    (let (outcome)
      (niwa-pipeline-run-tool-outcome
       (niwa-tool-ensure (if (listp name) (car name) name))
       (lambda (value) (setq outcome value)) args)
      (niwa-test--await 10 "Tool did not settle" outcome)
      (ert-info ((format "%s %S: %S" name args outcome))
        (should (eq (stringp name) (eq 'success (plist-get outcome :status))))
        (if (equal name "delegate")
            (json-parse-string (plist-get outcome :result) :object-type 'plist)
          (plist-get outcome :result))))))

(niwa-deftest niwa-workspace-resource-request-launch
  (:doc "The two roots open the same launched assignment without sending or consuming mail" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (request (niwa-requests-test--call chat "delegate" :action "start"
                                              :assignment "Check revision β#42.\nUse case A."))
           (id (plist-get request :request_id))
           (task (niwa-coordination--live-buffer (plist-get request :task_session)))
           (link (concat "workspace://requests/" id)))
      (niwa-test--await 5 "Task did not receive assignment" (= 1 (length payloads)))
      (should (string-search "Check revision β#42" (car payloads)))
      (should (equal link (plist-get request :address)))
      (dolist (actor (list chat task))
        (let ((listing (niwa-requests-test--call actor "read" :file_path "workspace://requests/"))
              (text (niwa-requests-test--call actor "read" :file_path link)))
          (should (string-search link listing))
          (should (string-search "awaiting" listing))
          (should (string-search (format "%s  awaiting  %s -> %s  provider: co-test:co-main" link
                                         (niwa-session-session-id (buffer-local-value 'niwa--session chat))
                                         (niwa-session-session-id (buffer-local-value 'niwa--session task))) text))
          (should (string-search "Check revision β#42." text))
          (should (string-search "Use case A." text))))
      (should (= 1 (length payloads))))))

(niwa-deftest niwa-workspace-resource-request-audience
  (:doc "The coordinator of a requester sees neither its nested request nor lifecycle mail" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (first (niwa-coordination-test--delegate (buffer-local-value 'niwa--session chat) "Check A"))
           (sender (niwa-coordination--live-buffer (plist-get first :recipient-id)))
           (request (niwa-requests-test--call sender "delegate" :action "start" :assignment "Nested-only"))
           (id (plist-get request :request_id))
           (task (niwa-coordination--live-buffer (plist-get request :task_session)))
           (directory "workspace://requests/")
           (link (plist-get request :address)))
      (niwa-test--await 5 "Missing nested assignment" (= 2 (length payloads)))
      (cl-labels ((mail (actor type)
                    (niwa-agent-control-session-mail-record
                     (buffer-local-value 'niwa--session actor) (concat type ":" id)))
                  (inspect (status evidence)
                    (should-not (mail chat "request"))
                    (should-not (mail chat "report"))
                    (should-not (string-search id (niwa-requests-test--call chat "read" :file_path directory)))
                    (dolist (tool '("glob" "grep"))
                      (let ((pattern (if (equal tool "glob") id evidence)))
                        (should-not (string-search id (niwa-requests-test--call chat tool :path directory
                                                                               :pattern pattern)))
                        (should (string-search "unavailable" (niwa-requests-test--call
                                                              chat (list tool) :path link :pattern pattern)))))
                    (let ((denied (niwa-requests-test--call chat '("read") :file_path link)))
                      (should (string-search "unavailable" denied))
                      (should-not (string-search evidence denied)))
                    (dolist (actor (list sender task))
                      (let ((text (niwa-requests-test--call actor "read" :file_path link)))
                        (should (equal link (string-trim (niwa-requests-test--call
                                                         actor "glob" :pattern (concat "*" (substring id 2))
                                                         :path directory))))
                        (should (equal link (string-trim (niwa-requests-test--call
                                                         actor "grep" :pattern evidence :path directory))))
                        (should (string-search (concat link "  " status "  ") text))
                        (should (string-search evidence text))
                        (should (eq (equal status "awaiting (blocked)") (and (string-search "Which build?" text) t)))))
                    (should (= 2 (length payloads)))))
        (inspect "awaiting" "Nested-only")
        (niwa-requests-test--call task "delegate" :action "report" :state "progress" :summary "Half done")
        (inspect "awaiting (progress)" "Half done")
        (niwa-requests-test--call task "delegate" :action "report" :state "blocked"
                                  :summary "Need input" :question "Which build?")
        (inspect "awaiting (blocked)" "Need input")
        (should-not (mail sender "report"))
        (niwa-requests-test--call task "delegate" :action "report" :summary "Final evidence")
        (niwa-test--await 5 "Missing final report" (mail sender "report"))
        (should (equal "Final evidence" (plist-get (mail sender "report") :payload)))
        (inspect "delivered (ready)" "Final evidence")
        (should (equal "Final evidence" (plist-get (mail sender "report") :payload)))))))

(niwa-deftest niwa-workspace-resource-request-search
  (:doc "grep cites exact read lines; IDs, not body text, are names; patching is unsupported" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (request (niwa-coordination-test--delegate (buffer-local-value 'niwa--session chat)
                                                      "First β\nBranch #2\nBranch #3"))
           (link (concat "workspace://requests/" (plist-get request :id))))
      (dolist (path (list "workspace://requests/" link))
        (let ((hit (niwa-requests-test--call chat "grep" :path path :pattern "Branch"
                                             :output_mode "content" :offset 1 :head_limit 1)))
          (should (string-search (concat link ":4:Branch #3") hit))
          (should-not (string-search "Branch #2" hit)))
        (should-not (string-search link (niwa-requests-test--call chat "glob" :path path :pattern "*Branch*")))
        (niwa-requests-test--call chat '("apply-patch") :patch
                                  (concat "*** Begin Patch\n*** Delete File: " path "\n*** End Patch")))
      (dolist (tail '("/" "?id=1" "#summary" "/.." "/foo" "%2F" "*" "%FF"))
        (niwa-requests-test--call chat '("read") :file_path (concat link tail)))
      (let ((page (niwa-requests-test--call chat "read" :file_path link :offset 4 :limit 1 :char_offset 7)))
        (should (string-search "#3" page))
        (should-not (string-match-p "Branch\\|First β" page))))))

(niwa-deftest niwa-workspace-resource-request-restricted
  (:doc "A child cannot turn its root's session identity into Delegate inspection rights" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (request (niwa-coordination-test--delegate (buffer-local-value 'niwa--session chat) "Root-only"))
           (link (concat "workspace://requests/" (plist-get request :id))))
      (with-current-buffer chat
        (dolist (call `(("read" :file_path ,link) ("glob" :pattern "*" :path "workspace://requests/")
                        ("grep" :pattern "Root-only" :path ,link)))
          (let (outcome)
            (niwa-pipeline-run-tool-outcome
             (niwa-tool-ensure (car call)) (lambda (value) (setq outcome value)) (cdr call)
             '(:origin "/root/worker"))
            (niwa-test--await 5 "Missing child outcome" outcome)
            (should-not (eq (plist-get outcome :status) 'success))
            (should-not (string-search "Root-only" (plist-get outcome :result)))))))))

(niwa-deftest niwa-workspace-resource-request-links
  (:doc "Discovery, local completion and rendered grep hits respect the participant" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (third (niwa--chat-buffer "Bystander" t workspace))
           (request (niwa-coordination-test--delegate (buffer-local-value 'niwa--session chat) "Link evidence"))
           (directory "workspace://requests/")
           (link (concat directory (plist-get request :id))))
      (should (string-search directory (niwa-requests-test--call chat "read" :file_path "workspace://")))
      (cl-labels ((complete (actor token)
                    (with-temp-buffer
                      (setq-local niwa--session (buffer-local-value 'niwa--session actor))
                      (insert token)
                      (when-let* ((result (niwa-resource-capf)))
                        (all-completions "" (nth 2 result))))))
        (should (member directory (complete chat "workspace://")))
        (cl-letf (((symbol-function 'niwa-coordination-snapshot)
                   (lambda (&rest _) (ert-fail "Composer reread the route store"))))
          (should (member link (complete chat directory)))
          (should-not (member link (complete third directory)))))
      (save-window-excursion
        (with-temp-buffer
          (switch-to-buffer (current-buffer))
          (setq-local niwa--session (buffer-local-value 'niwa--session chat))
          (insert (niwa-requests-test--call chat "grep" :path directory :pattern "Link evidence"
                                            :output_mode "content"))
          (niwa-view--decorate-markdown-in-range (point-min) (point-max))
          (goto-char (point-min))
          (search-forward link)
          (button-activate (button-at (1- (point))))
          (with-current-buffer (window-buffer (next-window))
            (should buffer-read-only)
            (should (looking-at "Assignment: Link evidence"))))))))

(niwa-deftest niwa-workspace-resource-request-receipts
  (:doc "Receipt retires replay, not evidence; a queued follow-up cannot bypass model admission" :quiet t)
  (niwa-coordination-test--with-workspace
    (let ((chat (niwa-coordination-chat workspace)))
      (niwa-requests-test--call chat '("delegate") :action "start" :assignment "Not launched"
                                :model "co-test:co-nope")
      (should-not payloads)
      (let* ((request (niwa-requests-test--call chat "delegate" :action "start" :assignment "First brief"))
             (link (plist-get request :address))
             (task-id (plist-get request :task_session))
             (task (niwa-coordination--live-buffer task-id))
             (session (buffer-local-value 'niwa--session chat)))
        (niwa-test--await 5 "Missing task turn" (= 1 (length payloads)))
        (niwa-requests-test--call task "delegate" :action "report" :state "failed" :summary "Test failure")
        (niwa-test--await 5 "Report never reached requester" (= 2 (length payloads)))
        (should (string-search "Failed: Test failure" (car payloads)))
        (should-not (niwa-agent-control-session-mail-record
                     session (concat "report:" (plist-get request :request_id))))
        (niwa-coordination-replay session)
        (niwa-requests-test--call chat '("delegate") :action "start" :task_session task-id
                                  :assignment "Wrong setup" :model "co-test:co-other")
        (let* ((next (niwa-requests-test--call chat "delegate" :action "start" :task_session task-id
                                               :assignment "Pending second brief"))
               (second (plist-get next :address))
               (mail-id (concat "request:" (plist-get next :request_id)))
               (recipient (buffer-local-value 'niwa--session task)))
          (should-not (equal second link))
          (should (equal task-id (plist-get next :task_session)))
          (niwa-test--await 5 "Missing pending assignment"
            (niwa-agent-control-session-mail-record recipient mail-id))
          (should (string-search "Pending second brief" (niwa-requests-test--call chat "read" :file_path second)))
          (should-not (string-search "Pending second brief" (niwa-requests-test--call task "read" :file_path second)))
          (should (niwa-agent-control-session-mail-record recipient mail-id))
          (dolist (actor (list chat task))
            (let ((text (niwa-requests-test--call actor "read" :file_path link)))
              (should (string-search "First brief" text))
              (should (string-search "Failed: Test failure" text))
              (should-not (string-search "second brief" text))))
          (should (= 2 (length payloads))))))))

(niwa-deftest niwa-workspace-resource-request-reopen
  (:doc "After settlement Eval resolves the saved request for the reopened caller, not the focused chat" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (third (niwa--chat-buffer "Bystander" t workspace))
           (request (niwa-requests-test--call chat "delegate" :action "start" :assignment "Review 739"))
           (expr (format "(niwa-call-tool \"read\" :file_path %S)" (plist-get request :address)))
           (task (niwa-coordination--live-buffer (plist-get request :task_session))))
      (niwa-test--await 5 "Missing task turn" (= 1 (length payloads)))
      (niwa-requests-test--call task "delegate" :action "report" :state "dropped" :summary "Already reviewed")
      (niwa-test--await 5 "Missing requester turn" (= 2 (length payloads)))
      (let (kill-buffer-query-functions) (kill-buffer chat))
      (let ((sid (plist-get request :requester_session))
            (link (plist-get request :address)))
        (should-not (niwa-coordination--live-buffer sid))
        (should (string-search "Dropped: Already reviewed" (niwa-requests-test--call task "read" :file_path link)))
        (should-not (niwa-coordination--live-buffer sid)))
      (let ((reopened (niwa-coordination-chat workspace)))
        (with-current-buffer third
          (setq-local gptel-tools (mapcar (lambda (name) (niwa-tool-gptel-tool (niwa-tool-ensure name)))
                                          '("read" "eval"))))
        (save-window-excursion
          (switch-to-buffer third)
          (let ((result (niwa-requests-test--call reopened "eval" :mode "live" :expression expr)))
            (should (string-search "Review 739" result))
            (should (string-search "Dropped: Already reviewed" result)))
          (switch-to-buffer reopened)
          (let ((error (niwa-requests-test--call third '("eval") :mode "live" :expression expr)))
            (should (string-search "unavailable" error))
            (should-not (string-search "Already reviewed" error)))))
      (should (= 2 (length payloads))))))

(niwa-deftest niwa-workspace-resource-request-authority
  (:doc "An Inbox-restricted caller cannot read another root's otherwise hidden evidence" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (request (niwa-requests-test--call chat "delegate" :action "start" :assignment "Review private-739"))
           (link (plist-get request :address))
           (task (niwa-coordination--live-buffer (plist-get request :task_session))))
      (niwa-test--await 5 "Missing task turn" (= 1 (length payloads)))
      (should (string-search "Review private-739" (niwa-requests-test--call chat "read" :file_path link)))
      (should (string-search link (niwa-requests-test--call chat "grep" :pattern "private-739" :path link)))
      (niwa-coordination-set-external-origin (buffer-local-value 'niwa--session chat) t)
      (should (string-search "Assignment: unavailable" (niwa-requests-test--call chat "read" :file_path link)))
      (should-not (string-search link (niwa-requests-test--call chat "grep" :pattern "private-739" :path link)))
      (should (string-search "Review private-739" (niwa-requests-test--call task "read" :file_path link))))))

(niwa-deftest niwa-workspace-resource-request-delivery
  (:doc "Pending grep hits require the original participants and evidence authority at delivery" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (let* ((request (niwa-requests-test--call (current-buffer) "delegate" :action "start"
                                                :assignment "ORIGINAL-742"))
             (id (plist-get request :request_id))
             (link (plist-get request :address))
             (start (symbol-function 'niwa-execution-start-helper)))
        (niwa-test--await 5 "Missing task turn" (= 1 (length payloads)))
        (dolist (change '(none restrict replace remove))
          (let (pending outcome)
            (cl-letf (((symbol-function 'niwa-execution-start-helper)
                       (lambda (deliver &rest args)
                         (apply start (lambda (value) (setq pending (lambda () (funcall deliver value)))) args))))
              (niwa-pipeline-run-tool-outcome
               (niwa-tool-ensure "grep") (lambda (value) (setq outcome value))
               (list :path (if (eq change 'replace) "workspace://requests/" link)
                     :pattern "ORIGINAL-742" :output_mode "content"))
              (niwa-test--await 10 "Missing pending match" pending))
            (should-not outcome)
            (pcase change
              ('restrict (niwa-coordination-set-external-origin niwa--session t))
              ((or 'replace 'remove)
               (niwa-coordination--update
                workspace id (lambda (row) (plist-put (copy-sequence row)
                                                      (if (eq change 'replace) :recipient-id :requester-id)
                                                      "different-session")))))
            (funcall pending)
            (should (eq (if (eq change 'none) 'success 'error) (plist-get outcome :status)))
            (should (eq (eq change 'none) (and (string-search "ORIGINAL-742" (plist-get outcome :result)) t)))
            (niwa-coordination-set-external-origin niwa--session nil)
            (when (eq change 'replace)
              (niwa-coordination--update
               workspace id (lambda (row) (plist-put (copy-sequence row) :recipient-id
                                                     (plist-get request :task_session)))))))))))

(niwa-deftest niwa-workspace-resource-request-bounds
  (:doc "Discovery skips transcript bodies; oversized live evidence stays unavailable" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (request (niwa-requests-test--call chat "delegate" :action "start" :assignment "Review 739"))
           (directory "workspace://requests/")
           (link (plist-get request :address))
           (task (niwa-coordination--live-buffer (plist-get request :task_session)))
           (scan (symbol-function 'niwa-transcript-audit-buffer-spans))
           scanned)
      (niwa-test--await 5 "Missing task turn" (= 1 (length payloads)))
      (cl-letf (((symbol-function 'niwa-transcript-audit-buffer-spans)
                 (lambda (&rest args)
                   (when (eq (current-buffer) task) (setq scanned t))
                   (apply scan args))))
        (should (string-search link (niwa-requests-test--call chat "read" :file_path directory)))
        (should (string-search link (niwa-requests-test--call chat "glob" :pattern "*" :path directory)))
        (with-temp-buffer
          (setq-local niwa--session (buffer-local-value 'niwa--session chat))
          (insert directory)
          (should (member link (all-completions "" (nth 2 (niwa-resource-capf))))))
        (should-not scanned)
        (should (string-search "Review 739" (niwa-requests-test--call chat "read" :file_path link)))
        (should scanned)
        (with-current-buffer task
          (let ((inhibit-read-only t)) (goto-char (point-max)) (insert-char ?a (* 2 1024 1024))))
        (setq scanned nil)
        (should (string-search "Assignment: unavailable" (niwa-requests-test--call chat "read" :file_path link)))
        (dolist (path (list link directory))
          (let ((result (niwa-requests-test--call chat "grep" :pattern "Review 739" :path path :output_mode "content")))
            (should (string-search "Partial search" result))
            (should-not (string-search "Review 739" result))))
        (should-not scanned)))))

(niwa-deftest niwa-workspace-resource-request-sealed
  (:doc "A sealed assignment and report read as before the seal, live or saved, from their parts alone"
   :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (third (niwa--chat-buffer "Bystander" t workspace))
           (request (niwa-requests-test--call chat "delegate" :action "start" :assignment "Prüfe 739 — 日本"))
           (link (plist-get request :address))
           (task (niwa-coordination--live-buffer (plist-get request :task_session))))
      (niwa-test--await 5 "Missing task turn" (= 1 (length payloads)))
      (niwa-requests-test--call task "delegate" :action "report" :state "failed" :summary "Fehler — ü")
      (niwa-test--await 5 "Report never reached requester" (= 2 (length payloads)))
      (let ((uncut (niwa-requests-test--call chat "read" :file_path link)))
        (should (string-search "Prüfe 739 — 日本" uncut))
        (should (string-search "Fehler — ü" uncut))
        ;; Two seals each: the mail's part and a newer one that need not be read.
        (dolist (buffer (list task chat))
          (with-current-buffer buffer
            ;; The offline transport never answers, so end the turn here.
            (let ((inhibit-read-only t) (niwa--current-request nil))
              (dolist (from '(0 5))
                (test-niwa-session-seal-executions--turns from (+ from 5))
                (test-niwa-session-seal-executions--settle niwa--session buffer t)))
            (should (length= (niwa-selection-sealed-parts) 2))
            (should-not (cl-some #'cdr (niwa-transcript-audit-facts 'mail)))))
        (let ((reads niwa-session-seal-reads))
          (should (equal uncut (niwa-requests-test--call chat "read" :file_path link)))
          (should (= 2 (- niwa-session-seal-reads reads))))
        (should-error (niwa-requests-test--call third "read" :file_path link))
        :doc "a part over the limit stays unavailable, though the tail is not"
        (let ((niwa-workspace-resource--segment-limit
               (with-current-buffer task (1- (position-bytes (point-max)))))
              (part (car (niwa-selection-sealed-parts task))))
          (should (> (- (niwa-sealed-part-end part) (niwa-sealed-part-begin part))
                     niwa-workspace-resource--segment-limit))
          (should (string-search "Assignment: unavailable" (niwa-requests-test--call chat "read" :file_path link))))
        :doc "a closed holder's part is read from its publication"
        (let (kill-buffer-query-functions) (kill-buffer task))
        (test-niwa-session-seal--forget)
        (let ((reads niwa-session-seal-reads))
          (should (equal uncut (niwa-requests-test--call chat "read" :file_path link)))
          (should (= 2 (- niwa-session-seal-reads reads))))))))

(niwa-deftest niwa-workspace-resource-request-collision
  (:doc "A colliding unread ID cannot override a consumed delivery" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (request (niwa-requests-test--call chat "delegate" :action "start" :assignment "Review 739"))
           (link (plist-get request :address))
           (id (plist-get request :request_id))
           (sid (plist-get request :task_session))
           (task (niwa-coordination--live-buffer sid)))
      (niwa-test--await 5 "Missing task turn" (= 1 (length payloads)))
      (with-current-buffer task
        (let ((record (list :type 'REQUEST :id (concat "request:" id) :recipient "/root"
                            :sender (plist-get request :requester_session) :payload "Not the delivery"
                            :meta (list :task-session sid :request-id id))))
          (dolist (records (list (list record) (list record record)))
            (setf (niwa-session-messages niwa--session) records)
            (should (string-search "Assignment: unavailable"
                                   (niwa-requests-test--call chat "read" :file_path link)))))))))

(niwa-deftest niwa-workspace-resource-request-proof
  (:doc "Missing, ambiguous and mismatched receipts cannot authorize other transcript text" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (request (niwa-requests-test--call chat "delegate" :action "start" :assignment "Review 739"))
           (link (plist-get request :address))
           (task (niwa-coordination--live-buffer (plist-get request :task_session))))
      (niwa-test--await 5 "Missing task turn" (= 1 (length payloads)))
      (with-current-buffer task
        (let ((inhibit-read-only t) (original (buffer-string)))
          (dolist (text (list (substring-no-properties original) (concat original original)
                              (replace-regexp-in-string "<agent-message [^>]+>" "\\&\nFalse outer body\n\\&" original t)
                              (replace-regexp-in-string "request_id=\"" "request_id=\"other" original t t)))
            (erase-buffer)
            (insert text)
            (let ((result (niwa-requests-test--call chat "read" :file_path link)))
              (should-not (string-search "Review 739" result))
              (should (string-search "Assignment: unavailable" result)))))))))

(niwa-deftest niwa-workspace-resource-request-separators
  (:doc "A trusted receipt cannot justify stripping report text in place of a newline" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (request (niwa-requests-test--call chat "delegate" :action "start" :assignment "Score"))
           (link (plist-get request :address))
           (task (niwa-coordination--live-buffer (plist-get request :task_session))))
      (niwa-test--await 5 "Missing task turn" (= 1 (length payloads)))
      (niwa-requests-test--call task "delegate" :action "report" :summary "-42 points")
      (niwa-test--await 5 "Missing requester turn" (= 2 (length payloads)))
      (with-current-buffer chat
        (let ((inhibit-read-only t) (original (buffer-string)))
          (dolist (body '("\n-42 points\n" "-42 points\n" "\n-42 points"))
            (erase-buffer)
            (insert (replace-regexp-in-string "\n-42 points\n" body original t t))
            (let* ((valid (equal body "\n-42 points\n"))
                   (read (niwa-requests-test--call task "read" :file_path link)))
              (should (string-search (if valid "Report: -42 points" "Report: unavailable") read))
              (dolist (path (list link "workspace://requests/"))
                (let ((hit (niwa-requests-test--call task "grep" :pattern "42 points" :path path
                                                    :output_mode "content")))
                  (if valid (should (string-search "Report: -42 points" hit))
                    (should (string-search "Partial search" hit))
                    (should-not (string-search "42 points" hit))))))))))))

(niwa-deftest niwa-workspace-resource-request-cancel
  (:doc "Cancelling grep discards the private snapshot and suppresses late results" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa-coordination-test--delegate niwa--session "Check cancellation")
      (let (deliver cancel directory outcomes)
        (cl-letf (((symbol-function 'niwa-execution-start-helper)
                   (lambda (callback _name _command _reads _writes &rest options)
                     (setq deliver callback directory default-directory)
                     (plist-get options :teardown-callback))))
          (setq cancel (niwa-pipeline-run-tool-outcome
                        (niwa-tool-ensure "grep") (lambda (value) (push value outcomes))
                        '(:path "workspace://requests/" :pattern "cancellation"))))
        (should (functionp deliver))
        (should (directory-files-recursively directory "."))
        (funcall cancel)
        (should-not (file-exists-p directory))
        (let ((before (copy-tree outcomes)))
          (funcall deliver '(:exit-code 1 :output ""))
          (should (equal before outcomes)))))))

(niwa-deftest niwa-workspace-resource-request-raw
  (:doc "A regular file read after consumption must not gain the private bodies" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (third (niwa--chat-buffer "Bystander" t workspace))
           (request (niwa-requests-test--call chat "delegate" :action "start" :assignment "Brief739"))
           (task (niwa-coordination--live-buffer (plist-get request :task_session)))
           (file (niwa-coordination--file workspace)))
      (niwa-test--await 5 "Missing task turn" (= 1 (length payloads)))
      (niwa-requests-test--call task "delegate" :action "report" :state "progress" :summary "Working739")
      ;; The raw route already exposes current progress, but never a consumed assignment.
      (should-not (string-search "Brief739" (niwa-requests-test--call third "read" :file_path file)))
      (niwa-requests-test--call task "delegate" :action "report" :summary "Report739")
      (niwa-test--await 5 "Missing requester turn" (= 2 (length payloads)))
      (should (string-search "delivered (ready)" (niwa-requests-test--call chat "read" :file_path
                                                                           (plist-get request :address))))
      (let ((read (niwa-requests-test--call third "read" :file_path file))
            (glob (niwa-requests-test--call third "glob" :pattern "*.eld" :path (file-name-directory file)))
            (grep (niwa-requests-test--call third "grep" :pattern "739" :path file :output_mode "content")))
        (should (string-search "coordination.eld" glob))
        (should (string-search "delivered" read))
        (dolist (body '("Brief739" "Working739" "Report739"))
          (should-not (string-search body read))
          (should-not (string-search body grep)))))))

(niwa-deftest niwa-workspace-resource-request-unmarked
  (:doc "Inspection leaves legacy coordination unmarked; the next write initializes it" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (request (niwa-requests-test--call chat "delegate" :action "start" :assignment "Review 739"))
           (link (plist-get request :address))
           (marker (niwa-coordination--initialization-marker workspace)))
      (niwa-test--await 5 "Missing task turn" (= 1 (length payloads)))
      (delete-file marker)
      (should (string-search "Review 739" (niwa-requests-test--call chat "read" :file_path link)))
      (should-not (file-exists-p marker))
      (should (string-search link (niwa-requests-test--call chat "grep" :pattern "739" :path link)))
      (should-not (file-exists-p marker))
      (niwa-coordination-register-task workspace "next-task")
      (should (file-exists-p marker)))))

(niwa-deftest niwa-workspace-resource-request-empty-glob
  (:doc "glob succeeds without rows before initialization and for a nonparticipant" :quiet t)
  (niwa-coordination-test--with-workspace
    (let ((third (niwa--chat-buffer "Bystander" t workspace))
          (directory "workspace://requests/"))
      (cl-labels ((empty-listing ()
                    (should (equal "No files found matching pattern"
                                   (niwa-requests-test--call third "glob" :pattern "*" :path directory)))))
        (empty-listing)
        (should-not (file-exists-p (niwa-coordination--file workspace)))
        (niwa-requests-test--call (niwa-coordination-chat workspace) "delegate" :action "start" :assignment "Review")
        (empty-listing)))))

(niwa-deftest niwa-workspace-resource-request-malformed
  (:doc "Absent and empty differ from malformed or ambiguous private request stores" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa--chat-buffer "Caller" t workspace))
           (file (niwa-coordination--file workspace))
           (directory "workspace://requests/")
           (row (list :id "r-0123456789" :status 'delivered :recipient-id "peer"
                      :requester-id (niwa-session-session-id (buffer-local-value 'niwa--session chat))))
           (conflict (plist-put (copy-sequence row) :report "False report")))
      (should-not (file-exists-p file))
      (should (string-search "Saved private requests" (niwa-requests-test--call chat "read" :file_path directory)))
      (make-directory (file-name-directory file) t)
      (with-temp-file file (insert "(:requests nil)\n"))
      (should (string-search "Saved private requests" (niwa-requests-test--call chat "read" :file_path directory)))
      (should (equal "No files found matching pattern"
                     (niwa-requests-test--call chat "glob" :pattern "*" :path directory)))
      (dolist (text (list "nil" "(:other nil)" "(:requests (oops))" "(:requests nil) extra" "oops" "(:requests 3)"
                         "(:external-tasks nil :external-tasks (\"caller\"))"
                         (prin1-to-string (list :requests (list (append row '(:recipient-id "other")))))
                         (prin1-to-string (list :requests (list row conflict)))))
        (with-temp-file file (insert text))
        (dolist (call `((("read") :file_path ,directory) (("grep") :path ,directory :pattern "False")
                        (("glob") :path ,directory :pattern "*")))
          (let ((result (apply #'niwa-requests-test--call chat call)))
            (should (string-search "Private request store unavailable" result))
            (should-not (string-search "False report" result))))))))

(niwa-deftest niwa-workspace-resource-request-fields
  (:doc "Only writer statuses and textual evidence can be presented as a report" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (file (niwa-coordination--file workspace))
           (link "workspace://requests/r-0123456789")
           (row (list :id "r-0123456789" :status 'awaiting :recipient-id "peer"
                      :requester-id (niwa-session-session-id (buffer-local-value 'niwa--session chat)))))
      (cl-labels ((save-row (status &rest fields)
                    (plist-put row :status status)
                    (with-temp-file file (prin1 (list :requests (list (append row fields))) (current-buffer)))))
        (dolist (status '(launching awaiting failed aborted lost reported delivering delivered unknown undeliverable))
          (save-row status :launch '(:provider "co-test:co-main"))
          (should (string-search (format "%s  %s  " link status)
                                 (niwa-requests-test--call chat "read" :file_path link))))
        (save-row 'awaiting :state 'progress :summary "ABC")
        (should (string-search "Report: ABC" (niwa-requests-test--call chat "read" :file_path link)))
        (dolist (fields '((awaiting :summary (65 66 67)) (reported :report [65 66 67])
                          (awaiting :question (65 66 67)) (launching :launch (:provider 42))
                          (awaiting :state bogus) (reported :report-destination bogus) (bogus :summary "ABC")))
          (apply #'save-row fields)
          (dolist (call `((("read") :file_path ,link) (("grep") :path ,link :pattern "ABC")
                          (("grep") :path "workspace://requests/" :pattern "ABC")))
            (let ((result (apply #'niwa-requests-test--call chat call)))
              (should (string-search "Private request store unavailable" result))
              (should-not (string-search "ABC" result)))))))))

(niwa-deftest niwa-workspace-resource-request-store
  (:doc "Unavailable records are neither an empty success nor a storage path disclosure" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (record (niwa-coordination-test--delegate (buffer-local-value 'niwa--session chat) "Private"))
           (file (niwa-coordination--file workspace)))
      (delete-file file)
      (let ((error (niwa-requests-test--call chat '("read") :file_path
                                             (concat "workspace://requests/" (plist-get record :id)))))
        (should (string-search "unavailable" error))
        (should-not (string-search "coordination.eld" error))
        (should-not (string-search root error))))))

(provide 'test-niwa-workspace-resource-requests)
;;; test-niwa-workspace-resource-requests.el ends here
