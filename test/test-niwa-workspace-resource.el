;;; test-niwa-workspace-resource.el --- Workspace discovery -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise coordination through the registered filesystem tools.

;;; Code:

(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-chat)
(require 'niwa-execution)
(require 'niwa-execution-target)
(require 'niwa-goal)
(require 'niwa-execution-test-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-execution-test-helpers"))
(require 'niwa-pipeline)
(require 'niwa-resource)
(require 'niwa-resource-capf)
(require 'niwa-session-artifacts)
(require 'niwa-session-codec)
(require 'niwa-tool-ui)
(require 'niwa-tools)
(require 'niwa-view-markdown)

(defun niwa-resource-workspace-test--call (success name &rest args)
  "Run NAME with ARGS and assert expected SUCCESS."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome
     (niwa-tool-ensure name) (lambda (value) (setq outcome value)) args)
    (niwa-test--await 10 "Discovery did not settle" outcome)
    (ert-info ((format "%s %S: %S" name args outcome))
      (should (eq success (eq 'success (plist-get outcome :status))))
      (plist-get outcome :result))))

(niwa-deftest niwa-resource-workspace-identity
  (:doc "Workspace discovery uses the caller's project and target; no sessionless access")
  (niwa-coordination-test--with-workspace
    (with-temp-buffer
      (niwa-resource-workspace-test--call nil "read" :file_path "workspace://")
      (setq-local niwa--session (niwa-session-create "Caller" workspace))
      (let ((text (niwa-resource-workspace-test--call t "read" :file_path "workspace://")))
        (should (string-search (niwa-workspace-root workspace) text))
        (should (string-search "local" text))
        (should (string-search "workspace://worktrees/" text))
        (should (string-search "sessions://" text))
        (should-not (niwa-session-save-path niwa--session))))))

(niwa-deftest niwa-resource-workspace-live
  (:doc "The roster identifies both roots; current follows the caller and handoff links open the right live root"
   :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Caller" t workspace))
           (peer (niwa--chat-buffer "Second β" t workspace))
           (other (test-niwa-session-persistence--make-workspace (file-name-concat root "other")))
           (foreign (niwa--chat-buffer "Foreign" t other))
           (link (lambda (buf) (concat "sessions://" (niwa-session-session-id
                                                    (buffer-local-value 'niwa--session buf)))))
           (here (funcall link caller))
           (there (funcall link peer)))
      (with-current-buffer peer
        (niwa--ensure-chat-preset peer)
        (setf (niwa-session-model-provider niwa--session) "co-test:co-other"
              (niwa-session-reasoning-effort niwa--session) 'high
              (niwa-session-forked-from-session-id niwa--session) (substring here 11))
        (insert "Unsent-secret"))
      (save-window-excursion
        (switch-to-buffer foreign)
        (with-current-buffer caller
          (let* ((roster (niwa-resource-workspace-test--call t "read" :file_path "sessions://"))
                 (rows (seq-filter (lambda (line) (string-search "  session:" line)) (split-string roster "\n")))
                 (current (niwa-resource-workspace-test--call t "read" :file_path "sessions://current")))
            (should (length= rows 2))
            (dolist (pair (list (cons here "Caller") (cons there "Second β")))
              (let ((row (seq-find (lambda (line) (string-search (car pair) line)) rows)))
                (should (string-search (concat "session:" (substring (car pair) 11)) row))
                (should (string-search (concat "idle here (live)  " (cdr pair)) row))))
            (should (string-search here current))
            (should-not (string-search there current))
            (should-not (string-search "Foreign" roster))
            (let ((text (niwa-resource-workspace-test--call t "read" :file_path there)))
              (dolist (field (list "Second β" "live" "observed" "cwd" (niwa-workspace-root workspace)
                                   "isolation" "niwa-standard" "co-test:co-other" "high" here))
                (should (string-search field text)))
              (should-not (string-search "Unsent-secret" text)))
            (should-not (string-search "Foreign" (niwa-resource-workspace-test--call
                                                   nil "read" :file_path (funcall link foreign))))
            (should (eq foreign (window-buffer)))))))))

(niwa-deftest niwa-resource-workspace-saved
  (:doc "Live state wins; after close only saved coordination fields remain, without wake or private evidence"
   :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Caller" t workspace))
           (peer (niwa--chat-buffer "Saved peer" t workspace))
           (session (buffer-local-value 'niwa--session peer))
           (link (concat "sessions://" (niwa-session-session-id session)))
           stamp)
      (niwa--ensure-chat-preset peer)
      (with-current-buffer peer
        (setf (niwa-session-model-provider session) "co-test:co-other"
              (niwa-session-reasoning-effort session) 'high
              (niwa-session-forked-from-session-id session) "invisible-parent"
              (niwa-session-last-outcome session) 'success
              (niwa-session-last-turn-trigger session) 'schedule)
        (should (niwa-session-artifacts-save session peer nil t))
        (setq stamp (niwa-session-updated-at session))
        (setf (niwa-session-reasoning-effort session) 'low))
      (with-current-buffer caller
        (let ((text (niwa-resource-workspace-test--call t "read" :file_path link)))
          (should (string-search "low" text))
          (should-not (string-search "high" text)))
        (setf (niwa-session-reasoning-effort session) 'high)
        (let (kill-buffer-query-functions)
          (kill-buffer (buffer-local-value 'niwa--view-buffer peer))
          (kill-buffer peer))
        (let ((text (niwa-resource-workspace-test--call t "read" :file_path link))
              (roster (niwa-resource-workspace-test--call t "read" :file_path "sessions://")))
          (dolist (field (list "saved" "closed here" "revision" "schedule" "success" stamp))
            (should (string-search field text))
            (should (string-search field roster)))
          (dolist (field '("co-test:co-other" "high" "niwa-standard"))
            (should (string-search field text)))
          (should-not (string-match-p "invisible-parent\\|\\.publications\\|live observed" text))
          (should-not (get-buffer (niwa-session-buffer-name "Saved peer" workspace))))))))

(niwa-deftest niwa-resource-workspace-search
  (:doc "glob matches IDs and grep searches only summary lines that open via read" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Caller" t workspace))
           (peer (niwa--chat-buffer "Résumé #42" t workspace))
           (session (buffer-local-value 'niwa--session peer))
           (id (niwa-session-session-id session))
           (link (concat "sessions://" id)))
      (setf (niwa-session-model-provider session) "co-test:co-other")
      (with-current-buffer caller
        (should (equal link (string-trim (niwa-resource-workspace-test--call
                                         t "glob" :path "sessions://" :pattern (concat "*" (substring id -12))))))
        (should-not (string-search link (niwa-resource-workspace-test--call
                                        t "glob" :path "sessions://" :pattern "R*")))
        (let ((hit (niwa-resource-workspace-test--call t "grep" :path "sessions://"
                                                       :pattern "Résumé" :output_mode "content")))
          (should (string-search (concat link ":1:" link) hit))
          (should (string-search "Résumé #42" (niwa-resource-workspace-test--call
                                               t "read" :file_path link :offset 1 :limit 1))))
        (should-not (string-search link (niwa-resource-workspace-test--call
                                        t "grep" :path "sessions://" :pattern "co-other")))
        (let ((page (niwa-resource-workspace-test--call t "read" :file_path "sessions://"
                                                        :offset 1 :limit 1 :char_offset 10)))
          (should-not (string-search "Workspace roots" page))
          (should (string-search "observed" page)))))))

(niwa-deftest niwa-resource-workspace-worktrees
  (:doc "Git inventory reports real target paths, HEADs, branches and linked live roots without switching"
   :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((default-directory (niwa-workspace-root workspace))
           (checkout (file-name-concat root "détached #2"))
           (address "workspace://worktrees/")
           (git (lambda (&rest args) (should (zerop (apply #'process-file "git" nil nil nil args))))))
      (funcall git "init" "-b" "branch05")
      (funcall git "-c" "user.email=test@example.org" "-c" "user.name=Test" "commit" "--allow-empty" "-m" "Initial")
      (funcall git "worktree" "add" "--detach" checkout)
      (let* ((head (car (process-lines "git" "rev-parse" "HEAD")))
             (caller (niwa--chat-buffer "Caller" t workspace))
             (peer (niwa--chat-buffer "Peer" t workspace (file-name-as-directory checkout)))
             (session (buffer-local-value 'niwa--session peer))
             (link (concat "sessions://" (niwa-session-session-id session))))
        (with-current-buffer caller
          (let* ((cwd default-directory)
                 (text (niwa-resource-workspace-test--call t "read" :file_path address))
                 (hit (niwa-resource-workspace-test--call t "grep" :path address
                                                         :pattern "détached" :output_mode "content")))
            (should (string-search "branch05" text))
            (dolist (field (list checkout "detached" head link))
              (should (string-search field text))
              (should (string-search field hit)))
            (should (string-search (concat address ":3:") hit))
            (should (string-search checkout (niwa-resource-workspace-test--call
                                             t "read" :file_path address :offset 3 :limit 1)))
            (let ((metadata (niwa-resource-workspace-test--call t "read" :file_path link)))
              (should (string-search checkout metadata))
              (should (string-search "isolation: linked worktree" metadata)))
            (should (equal cwd default-directory))
            (should (equal head (car (process-lines "git" "rev-parse" "HEAD"))))))))))

(niwa-deftest niwa-resource-workspace-incarnation
  (:doc "A live root on a replaced target remains visible but not resident in the new checkout" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((default-directory (niwa-workspace-root workspace))
           (old (secure-hash 'sha256 "previous target"))
           (save (lambda (name)
                   (with-current-buffer (niwa--chat-buffer name t workspace)
                     (niwa--ensure-chat-preset (current-buffer))
                     (should (niwa-session-artifacts-save niwa--session (current-buffer) nil t))
                     niwa--session)))
           (peer (cl-letf (((symbol-function 'niwa-execution-target--local-incarnation) (lambda () old)))
                   (funcall save "Previous")))
           (target (niwa-session-execution-target peer))
           (stale (concat "sessions://" (niwa-session-session-id peer)))
           (match (funcall save "Matching"))
           (link (concat "sessions://" (niwa-session-session-id match))))
      (should (zerop (process-file "git" nil nil nil "init")))
      (with-current-buffer (niwa--chat-buffer "Caller" t workspace)
        (niwa-execution-target-refresh-incarnation target)
        (should (niwa-execution-target-incarnation-changed-p target))
        (should (equal (niwa-execution-target-observed-incarnation target)
                       (niwa-execution-target-incarnation (niwa-session-execution-target niwa--session))))
        (should (string-search stale (niwa-resource-workspace-test--call t "read" :file_path "sessions://")))
        (dolist (text (list (niwa-resource-workspace-test--call t "read" :file_path "workspace://worktrees/")
                            (niwa-resource-workspace-test--call t "grep" :path "workspace://worktrees/"
                                                               :pattern "sessions://" :output_mode "content")))
          (should (string-search link text))
          (should-not (string-search stale text)))
        (should (string-search "isolation: normal checkout"
                               (niwa-resource-workspace-test--call t "read" :file_path link)))
        (let ((text (niwa-resource-workspace-test--call t "read" :file_path stale)))
          (should (string-search "recorded cwd:" text))
          (should (string-search "isolation: unknown" text))
          (should (string-search "replacement pending" text))
          (should-not (string-search old text)))
        (should (equal old (niwa-execution-target-incarnation target)))
        (should (niwa-execution-target-incarnation-changed-p target))
        (dolist (session (list peer match))
          (let ((kill-buffer-query-functions nil)
                (buffer (niwa-session-root-buffer session)))
            (kill-buffer (buffer-local-value 'niwa--view-buffer buffer))
            (kill-buffer buffer)))
        (let ((text (niwa-resource-workspace-test--call t "read" :file_path "sessions://")))
          (should (string-search link text))
          (should-not (string-search stale text)))
        (should (string-search "closed here" (niwa-resource-workspace-test--call t "read" :file_path link)))
        (niwa-resource-workspace-test--call nil "read" :file_path stale)))))

(niwa-deftest niwa-resource-workspace-audience
  (:doc "Inbox origin narrows discovery, including guesses and a prepared attempt" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((default-directory (niwa-workspace-root workspace))
           (caller (niwa--chat-buffer "Caller" t workspace))
           (peer (niwa--chat-buffer "Peer" t workspace))
           (id (niwa-session-session-id (buffer-local-value 'niwa--session peer)))
           (link (concat "sessions://" id)))
      (should (zerop (process-file "git" nil nil nil "init")))
      (with-current-buffer caller
        (setf (niwa-session-forked-from-session-id niwa--session) id)
        (should (string-search link (niwa-resource-workspace-test--call t "read" :file_path "sessions://current")))
        (let ((attempt (niwa-resource-prepare 'read link (list :session niwa--session))))
          (niwa-coordination-set-external-origin niwa--session t)
          (should-error (niwa-resource-execute attempt) :type 'niwa-resource-unavailable))
        (dolist (address '("sessions://" "sessions://current" "workspace://worktrees/"))
          (let ((text (niwa-resource-workspace-test--call t "read" :file_path address)))
            (should-not (string-search id text))
            (should (string-search (niwa-session-session-id niwa--session) text))))
        (niwa-resource-workspace-test--call nil "read" :file_path link)
        (dolist (tool '("glob" "grep"))
          (should-not (string-search id (niwa-resource-workspace-test--call
                                        t tool :pattern id :path "sessions://"))))))))

(niwa-deftest niwa-resource-workspace-incomplete
  (:doc "Unreadable saves mark discovery and searches incomplete without identifying them" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Caller" t workspace))
           (peer (niwa--chat-buffer "Private name" t workspace))
           (session (buffer-local-value 'niwa--session peer))
           (id (niwa-session-session-id session)))
      (niwa--ensure-chat-preset peer)
      (with-current-buffer peer (should (niwa-session-artifacts-save session peer nil t)))
      (let ((kill-buffer-query-functions nil)
            (path (niwa-session-save-path session)))
        (kill-buffer (buffer-local-value 'niwa--view-buffer peer))
        (kill-buffer peer)
        (unwind-protect
            (with-current-buffer caller
              (set-file-modes path 0)
              (dolist (text (list (niwa-resource-workspace-test--call t "read" :file_path "sessions://")
                                  (niwa-resource-workspace-test--call t "glob" :pattern "*" :path "sessions://")
                                  (niwa-resource-workspace-test--call t "grep" :pattern "Caller" :path "sessions://")))
                (should (string-search "incomplete" text))
                (should (string-search (niwa-session-session-id niwa--session) text))
                (should-not (string-search id text))
                (should-not (string-search "Private name" text))))
          (set-file-modes path #o700))))))

(niwa-deftest niwa-resource-workspace-links
  (:doc "Transcript handoff buttons reopen the roster and then the right summary, not the conversation" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Caller" t workspace))
           (peer (niwa--chat-buffer "Handoff" t workspace))
           (link (concat "sessions://" (niwa-session-session-id (buffer-local-value 'niwa--session peer))))
           buffers)
      (setf (niwa-session-tasks (buffer-local-value 'niwa--session peer))
            (list (niwa-task--create :id 3 :subject "Peer work" :status 'pending :description "Peer detail")))
      (unwind-protect
          (save-window-excursion
            (with-temp-buffer
              (switch-to-buffer (current-buffer))
              (setq-local niwa--session (buffer-local-value 'niwa--session caller))
              (insert "workspace://\n" link ":1:summary\n")
              (niwa-view--decorate-markdown-in-range (point-min) (point-max))
              (cl-labels ((follow (address expected)
                            (goto-char (point-min))
                            (search-forward address)
                            (button-activate (button-at (1- (point))))
                            (let ((shown (window-buffer (next-window))))
                              (should-not (memq shown (list caller peer (current-buffer))))
                              (push shown buffers)
                              (with-current-buffer shown
                                (should buffer-read-only)
                                (should (string-search expected (buffer-string))))
                              shown)))
                (let ((shown (follow "workspace://" "Project root")))
                  (with-current-buffer shown
                    (with-current-buffer (follow "sessions://" link)
                      (follow link "Handoff"))))
                (with-current-buffer (follow link "Handoff")
                  (follow (concat link "/goal") "\"goal\":null")
                  (with-current-buffer (follow (concat link "/tasks/") "Peer work")
                    (follow (concat link "/tasks/3") "Peer detail"))))))
        (mapc #'kill-buffer buffers)))))

(niwa-deftest niwa-resource-workspace-completion
  (:doc "Complete portable local handoffs only while visible to this caller" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Caller" t workspace))
           (peer (niwa--chat-buffer "Peer" t workspace))
           (link (concat "sessions://" (niwa-session-session-id (buffer-local-value 'niwa--session peer)))))
      (cl-labels ((complete (token &optional invocation)
                    (with-temp-buffer
                      (setq-local niwa--session (buffer-local-value 'niwa--session caller)
                                  niwa--agent-invocation invocation)
                      (insert token)
                      (when-let* ((result (niwa-resource-capf)))
                        (all-completions "" (nth 2 result))))))
        (should (member "workspace://worktrees/" (complete "workspace://")))
        (cl-letf (((symbol-function 'niwa-tool-ui-workspace-roster)
                   (lambda (&rest _) (ert-fail "Composer scanned saved sessions")))
                  ((symbol-function 'niwa-session-codec-progress)
                   (lambda (&rest _) (ert-fail "Composer read progress"))))
          (should (member link (complete "sessions://")))
          (let ((agent (niwa-agent-invocation--create :parent-session (buffer-local-value 'niwa--session caller)
                                                      :path "/root/reviewer")))
            (dolist (tail '("/tasks/" "/goal"))
              (should (member (concat link tail) (complete (concat link "/"))))
              (should-not (member (concat link tail) (complete (concat link "/") agent))))))
        (niwa-coordination-set-external-origin (buffer-local-value 'niwa--session caller) t)
        (should-not (complete (concat link "/")))
        (should-not (member link (complete "sessions://")))))))

(niwa-deftest niwa-resource-workspace-target
  (:doc "Worktree membership uses native cwd even in a subdirectory over local-shell TRAMP" :quiet t)
  (niwa-coordination-test--with-workspace
    (niwa-test--with-local-shell-tramp '("discovery")
      (let* ((native (file-name-concat root "target"))
             (remote (concat "/niwamock:discovery:" native))
             (project (test-niwa-session-persistence--make-workspace remote))
             (default-directory (file-name-as-directory native)))
        (should (zerop (process-file "git" nil nil nil "init" "-b" "branch05")))
        (make-directory (file-name-concat native "packages/api") t)
        (with-current-buffer (niwa--chat-buffer "Remote" t project (file-name-concat remote "packages/api/"))
          (cl-letf* ((other (buffer-local-value 'niwa--session (niwa--chat-buffer "Peer" t project)))
                     (link (concat "sessions://" (niwa-session-session-id other)))
                     (target (niwa-session-execution-target other))
                     (caller (niwa-session-execution-target niwa--session))
                     ((niwa-execution-target-incarnation target) nil)
                     ((niwa-execution-target-incarnation caller) nil))
            (let ((text (niwa-resource-workspace-test--call t "read" :file_path "workspace://worktrees/")))
              (should (string-search (niwa-session-session-id niwa--session) text))
              (should-not (string-search link text)))
            (should (string-search "target identity unknown"
                                   (niwa-resource-workspace-test--call t "read" :file_path link)))
            (should-not (niwa-execution-target-incarnation target))
            (should-not (niwa-execution-target-incarnation caller))
            (niwa-execution-target-restore-incarnation target "A")
            (niwa-execution-target-restore-incarnation caller "B")
            (should-not (string-search link (niwa-resource-workspace-test--call
                                             t "read" :file_path "workspace://worktrees/")))
            (should (string-search "different target" (niwa-resource-workspace-test--call t "read" :file_path link))))
          (let ((id (niwa-session-session-id niwa--session)))
            (dolist (address '("workspace://" "sessions://current" "workspace://worktrees/"))
              (let ((text (niwa-resource-workspace-test--call t "read" :file_path address)))
                (should (string-search native text))
                (should-not (string-search "/niwamock:" text))
                (unless (equal address "workspace://") (should (string-search id text)))
                (when (equal address "sessions://current") (should (string-search "packages/api" text)))))))))))

(niwa-deftest niwa-resource-workspace-matrix
  (:doc "Discovery does not authorize file writes, recursive session reads or unsupported searches" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Caller" t workspace)
      (let* ((other (buffer-local-value 'niwa--session (niwa--chat-buffer "Peer" t workspace)))
             (link (concat "sessions://" (niwa-session-session-id other)))
             (addresses (list "workspace://" "workspace://worktrees/" "sessions://" "sessions://current" link)))
        (should-not (niwa-session-save-path niwa--session))
        (dolist (address addresses)
          (unless (equal address "sessions://")
            (niwa-resource-workspace-test--call nil "glob" :pattern "*" :path address)
            (unless (equal address "workspace://worktrees/")
              (niwa-resource-workspace-test--call nil "grep" :pattern "Caller" :path address))))
        (dolist (address (list "sessions://*" "sessions://%2e%2e" "workspace://worktrees/#selector"
                               "workspace://worktrees/other" (concat link "/work/secret")
                               (concat link "/tasks/01") (concat link "/tasks/1/") (concat link "/goal/")
                               (concat link "/tasks/1#/field") (concat link "/goal?status")
                               (concat link "/") (concat link "?query")))
          (niwa-resource-workspace-test--call nil "read" :file_path address))
        (dolist (tool '("glob" "grep"))
          (niwa-resource-workspace-test--call nil tool :path (concat link "/goal") :pattern "goal"))
        (niwa-resource-workspace-test--call t "read" :file_path link)
        (should-not (niwa-session-save-path niwa--session))
        ;; Mutation admission materializes the caller before patch validation.
        (niwa-session-artifacts-assert-new-mutation-authority niwa--session)
        (let ((path (niwa-session-save-path niwa--session)))
          (dolist (address (append addresses (list (concat link "/tasks/") (concat link "/tasks/1")
                                                   (concat link "/goal"))))
            (niwa-resource-workspace-test--call
             nil "apply-patch" :patch (concat "*** Begin Patch\n*** Delete File: " address "\n*** End Patch"))
            (should (equal path (niwa-session-save-path niwa--session)))
            (should-not (niwa-session-save-path other))))))))

(niwa-deftest niwa-resource-workspace-cancel
  (:doc "Cancelling virtual session grep drops the scratch copy and late results" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Caller" t workspace)
      (let (snapshot deliver outcomes cancel)
        (cl-letf (((symbol-function 'niwa-execution-start-helper)
                   (lambda (callback _name _command _paths _input &rest options)
                     (setq snapshot default-directory deliver callback)
                     (plist-get options :teardown-callback))))
          (setq cancel (niwa-pipeline-run-tool-outcome
                        (niwa-tool-ensure "grep") (lambda (value) (push value outcomes))
                        '(:path "sessions://" :pattern "Caller"))))
        (should (file-exists-p (file-name-concat snapshot (niwa-session-session-id niwa--session))))
        (funcall cancel)
        (should-not (file-exists-p snapshot))
        (funcall deliver '(:exit-code 1 :output ""))
        (should (= (length outcomes) 1))
        (should (eq 'cancelled (plist-get (car outcomes) :reason)))))))

(niwa-deftest niwa-resource-session-tasks
  (:doc "Follow a peer's task links to task details, never the caller's tasks" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Caller" t workspace))
           (peer (niwa--chat-buffer "Peer" t workspace))
           (owner (buffer-local-value 'niwa--session peer))
           (link (concat "sessions://" (niwa-session-session-id owner)))
           (tasks (concat link "/tasks/"))
           (second (concat tasks "2")))
      (with-current-buffer peer
        (setf (niwa-session-tasks owner)
              (list (niwa-task--create :id 1 :subject "Prerequisite" :status 'in-progress)
                    (niwa-task--create :id 2 :subject "Release β" :status 'pending :owner "QA"
                                       :description "Only in detail" :metadata '(:size 5) :blocked-by '(1))))
        (should (string-search second (niwa-resource-workspace-test--call
                                       t "read" :file_path "sessions://current/tasks/"))))
      (with-current-buffer caller
        (should (string-search tasks (niwa-resource-workspace-test--call t "read" :file_path link)))
        (let ((text (niwa-resource-workspace-test--call t "read" :file_path tasks)))
          (should (string-search "live" text))
          (should (string-search second text))
          (should (string-search "#2 [pending] Release β owner=QA blockedBy=[1]" text))
          (should-not (string-search "Only in detail" text)))
        (let ((text (niwa-resource-workspace-test--call t "read" :file_path second)))
          (dolist (line '("#2 [pending] Release β" "Description: Only in detail" "Owner: QA"
                          "Blocked by: 1" "Metadata: (:size 5)"))
            (should (string-search line text))))
        (should (string-search "No tasks recorded" (niwa-resource-workspace-test--call
                                                    t "read" :file_path "sessions://current/tasks/")))
        (niwa-resource-workspace-test--call nil "read" :file_path (concat tasks "3"))
        (should-not (niwa-session-save-path owner))))))

(niwa-deftest niwa-resource-session-task-search
  (:doc "glob matches IDs, grep filters list rows or full details with resolvable lines" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Caller" t workspace)
      (let* ((tasks "sessions://current/tasks/")
             (link (concat "sessions://" (niwa-session-session-id niwa--session) "/tasks/"))
             (second (concat link "2")))
        (setf (niwa-session-tasks niwa--session)
              (list (niwa-task--create :id 1 :subject "Not [in_progress]" :status 'completed)
                    (niwa-task--create :id 2 :subject "Test β" :status 'in-progress
                                       :description "First\nNeedle β")))
        (should (equal second (string-trim (niwa-resource-workspace-test--call
                                            t "glob" :pattern "[2-3]" :path tasks))))
        (should-not (string-search link (niwa-resource-workspace-test--call t "glob" :pattern "Test*" :path tasks)))
        (let ((hit (niwa-resource-workspace-test--call t "grep" :path tasks :output_mode "content"
                                                      :pattern "^sessions://[^ ]+  #\\d+ \\[in_progress\\]")))
          (should (string-search "#2 [in_progress] Test β" hit))
          (should (string-search (concat link ":3:" second) hit))
          (should-not (string-search "Not" hit)))
        (should-not (string-search "Needle" (niwa-resource-workspace-test--call
                                             t "grep" :path tasks :pattern "Needle" :output_mode "content")))
        (let ((hit (niwa-resource-workspace-test--call t "grep" :path (concat tasks "2")
                                                       :pattern "Needle" :output_mode "content")))
          (should (string-search (concat second ":4:Needle β") hit))
          (should (string-search "β" (niwa-resource-workspace-test--call t "read" :file_path second
                                                                         :offset 4 :char_offset 7 :limit 1))))
        (niwa-resource-workspace-test--call nil "glob" :path second :pattern "*")))))

(niwa-deftest niwa-resource-session-goal
  (:doc "A coordinator sees Goal accounting, not private reasons or control of a peer" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Caller" t workspace))
           (peer (niwa--chat-buffer "Peer" t workspace))
           (owner (buffer-local-value 'niwa--session peer))
           (link (concat "sessions://" (niwa-session-session-id owner)))
           (address (concat link "/goal"))
           (goal (niwa-goal--create :id "g" :objective "Publish β" :status 'active
                                    :token-budget 100 :tokens-used 30 :time-used-seconds 9 :turns-run 2))
           (fsm (gptel-make-fsm :info (list :buffer peer :niwa-goal-accounting-id "g"
                                            :tokens-full '(:input 15 :output 5)))))
      (with-current-buffer peer
        (niwa--ensure-chat-preset peer)
        (setq-local niwa--current-request (niwa-request--create :session owner :fsm fsm))
        (niwa-goal-record-rejected-completion peer))
      (unwind-protect
          (with-current-buffer caller
            (should (string-search address (niwa-resource-workspace-test--call t "read" :file_path link)))
            (cl-labels ((inspect () (niwa-resource-workspace-test--call t "read" :file_path address)))
              (should (string-search "\"goal\":null" (inspect)))
              (setf (niwa-session-goal owner) goal)
              (let ((text (inspect)))
                (should-not (string-search "goal-update" text))
                (dolist (field '("\"objective\":\"Publish β\"" "\"status\":\"active\"" "\"token_budget\":100"
                                 "\"tokens_used\":50" "\"remaining_tokens\":50" "\"time_used_seconds\":9" "\"turns_run\":2"))
                  (should (string-search field text))))
              (should (= 30 (niwa-goal-tokens-used goal)))
              (should (eq 'active (niwa-goal-status goal)))
              (setf (niwa-goal-tokens-incomplete-p goal) t)
              (let ((text (inspect)))
                (dolist (field '("\"known_tokens_used\":50" "\"tokens_used\":null" "\"remaining_tokens\":null"))
                  (should (string-search field text))))
              (setf (niwa-goal-status goal) 'complete (niwa-goal-reason goal) "Verified")
              (should (string-search "Verified" (inspect)))
              (setf (niwa-goal-status goal) 'paused (niwa-goal-reason goal) "Private host path"
                    (niwa-goal-reason-diagnostic goal) t (niwa-goal-plan-reference goal) "local/plans/accepted-X.md")
              (should-not (string-match-p "Private host path\\|/plans/" (inspect)))
              (should (= 1 (buffer-local-value 'niwa-goal--rejected-completions peer)))
              (should-not (niwa-session-goal niwa--session))
              (should-not (niwa-session-save-path owner))))
        (with-current-buffer peer (setq-local niwa--current-request nil))))))

(niwa-deftest niwa-resource-session-goal-attribution
  (:doc "An active observation loses its hint when the request loses attribution" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Caller" t workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let* ((gptel-tools (mapcar (lambda (name) (niwa-tool-gptel-tool (niwa-tool-ensure name)))
                                  '("read" "goal-update")))
             (info (list :buffer (current-buffer) :niwa-goal-id "g" :tools gptel-tools))
             (fsm (gptel-make-fsm :info info))
             (niwa-tools--current-engine fsm)
             (niwa--current-request (niwa-request--create :session niwa--session :fsm fsm)))
        (setf (niwa-session-goal niwa--session)
              (niwa-goal--create :id "g" :objective "Publish" :status 'active
                                 :tokens-used 0 :time-used-seconds 0 :turns-run 0)
              (niwa-session-tool-inspections niwa--session) '((:inspect goal)))
        (cl-labels ((inspect () (niwa-resource-workspace-test--call t "read" :file_path "sessions://current/goal")))
          (should (string-search "tools://goal-update" (inspect)))
          (setf (plist-get info :niwa-goal-id) nil)
          (let ((text (inspect)))
            (should (string-search "Publish" text))
            (should-not (string-search "goal-update" text))))))))

(niwa-deftest niwa-resource-session-progress-saved
  (:doc "A checkpoint stays historical, never a fallback for an unavailable live peer" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Caller" t workspace))
           (peer (niwa--chat-buffer "Saved progress" t workspace))
           (owner (buffer-local-value 'niwa--session peer))
           (target (niwa-session-execution-target owner))
           (link (concat "sessions://" (niwa-session-session-id owner)))
           (tasks (concat link "/tasks/"))
           (goal (concat link "/goal"))
           (stamp "2026-01-02T03:04:05+0000"))
      (with-current-buffer peer
        (niwa--ensure-chat-preset peer)
        (setf (niwa-session-tasks owner)
              (list (niwa-task--create :id 1 :subject "Checkpoint" :status 'in-progress)
                    (niwa-task--create :id 2 :subject "Dependent" :status 'pending :blocked-by '(1)))
              (niwa-session-goal owner)
              (niwa-goal--create :id "g" :objective "Checkpoint" :status 'active :tokens-used 7
                                 :time-used-seconds 1 :turns-run 1 :created-at stamp :updated-at stamp))
        (should (niwa-session-artifacts-save owner peer nil t)))
      (with-current-buffer caller
        (let ((saved (niwa-session-updated-at owner)))
          (cl-letf (((niwa-session-tasks owner) nil) ((niwa-session-goal owner) nil))
            (dolist (address (list tasks goal))
              (let ((text (niwa-resource-workspace-test--call t "read" :file_path address)))
                (should (string-search "live" text)) (should-not (string-search "Checkpoint" text))))
            (cl-letf (((niwa-execution-target-incarnation target) "different"))
              (dolist (address (list tasks goal))
                (niwa-resource-workspace-test--call nil "read" :file_path address))
              (should-not (string-search tasks (niwa-resource-workspace-test--call t "read" :file_path link)))))
          (let (kill-buffer-query-functions)
            (kill-buffer (buffer-local-value 'niwa--view-buffer peer))
            (kill-buffer peer))
          (dolist (address (list tasks goal))
            (should (string-search address (niwa-resource-workspace-test--call t "read" :file_path link)))
            (let ((text (niwa-resource-workspace-test--call t "read" :file_path address)))
              (should-not (string-search "goal-update" text))
              (dolist (field (list "saved" "revision" "Checkpoint" saved
                                   (if (equal address tasks) "blockedBy=[1]" "\"status\":\"active\"")))
                (should (string-search field text)))))
          (let ((item (string-trim (niwa-resource-workspace-test--call t "grep" :path tasks :pattern "Dependent"))))
            (should (equal item (concat tasks "2")))
            (should (string-search "Blocked by: 1" (niwa-resource-workspace-test--call t "read" :file_path item))))
          (should-not (get-buffer (niwa-session-buffer-name "Saved progress" workspace))))))))

(niwa-deftest niwa-resource-session-tasks-unreadable
  (:doc "Invalid task IDs never become links, even after normal resume" :quiet t)
  (dolist (id '(1 "2" 0 nil))
    (niwa-coordination-test--with-workspace
      (let* ((peer (niwa--chat-buffer "Damaged" t workspace))
             (owner (buffer-local-value 'niwa--session peer))
             (sid (niwa-session-session-id owner))
             (link (concat "sessions://" sid))
             (tasks (concat link "/tasks/")))
        (with-current-buffer peer
          (niwa--ensure-chat-preset peer)
          (setf (niwa-session-tasks owner)
                (list (niwa-task--create :id 1 :subject "First-A" :status 'completed)
                      (niwa-task--create :id id :subject "Second-B" :status 'pending)))
          (should (niwa-session-artifacts-save owner peer nil t)))
        (let (kill-buffer-query-functions)
          (kill-buffer (buffer-local-value 'niwa--view-buffer peer))
          (kill-buffer peer))
        (with-current-buffer (niwa--chat-buffer "Caller" t workspace)
          (dolist (state '("saved" "live"))
            (when (equal state "live")
              (should (buffer-live-p (niwa-session-persistence-resume-id workspace sid))))
            (let ((text (niwa-resource-workspace-test--call t "read" :file_path link)))
              (should (string-search (concat "here (" state) text))
              (should (string-search (concat link "/goal") text))
              (niwa-resource-workspace-test--call nil "grep" :path tasks :pattern "Second-B")
              (niwa-resource-workspace-test--call nil "glob" :path tasks :pattern "*")
              (should-not (string-search tasks text)))
            (niwa-resource-workspace-test--call nil "read" :file_path tasks)
            (niwa-resource-workspace-test--call nil "read" :file_path (concat tasks "1"))))))))

(niwa-deftest niwa-resource-session-progress-unadmitted
  (:doc "A child without an admitted roster cannot use the buffer or deferred grant to inspect progress" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Caller" t workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let ((niwa--agent-invocation
             (niwa-agent-invocation--create :parent-session niwa--session :buffer (current-buffer)
                                            :path "/root/explorer" :plan-read-only t
                                            :tool-inspections '((:discoverable (:inspect tasks)))))
            (gptel-tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "read")))))
        (dolist (niwa-tools--current-engine (list nil (gptel-make-fsm :info (list :buffer (current-buffer) :tools nil))))
          (niwa-resource-workspace-test--call nil "read" :file_path "sessions://current/tasks/"))))))

(niwa-deftest niwa-resource-session-progress-audience
  (:doc "Roster membership alone does not grant progress to restricted roles or Inbox callers" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Caller" t workspace)
      (let* ((other (buffer-local-value 'niwa--session (niwa--chat-buffer "Peer" t workspace)))
             (link (concat "sessions://" (niwa-session-session-id other)))
             (tasks (concat link "/tasks/"))
             (goal (concat link "/goal"))
             (inv (niwa-agent-invocation--create :parent-session niwa--session :buffer (current-buffer)
                                                 :path "/root/explorer" :plan-read-only t)))
        (setf (niwa-session-tasks other) (list (niwa-task--create :id 1 :subject "Peer work" :status 'pending)))
        (cl-labels ((metadata () (niwa-resource-workspace-test--call t "read" :file_path link))
                    (denied ()
                      (dolist (address (list tasks (concat tasks "1") goal))
                        (niwa-resource-workspace-test--call nil "read" :file_path address))
                      (dolist (tool '("glob" "grep"))
                        (niwa-resource-workspace-test--call nil tool :path tasks :pattern "1"))))
          (let* ((niwa--agent-invocation inv)
                 (fsm (gptel-make-fsm :info (list :buffer (current-buffer))))
                 (niwa-tools--current-engine fsm)
                 (gptel-tools (mapcar (lambda (name) (niwa-tool-gptel-tool (niwa-tool-ensure name)))
                                      '("read" "glob" "grep"))))
            (setf (plist-get (gptel-fsm-info fsm) :tools) gptel-tools)
            (should-not (string-match-p "/tasks/\\|/goal" (metadata)))
            (denied)
            (setf (niwa-agent-invocation-tool-inspections inv) '((:inspect tasks)))
            (setf (plist-get (gptel-fsm-info fsm) :tools)
                  (niwa-tools-offered-providers (niwa-tools-native-roster fsm)))
            (should (string-search tasks (metadata)))
            (should-not (string-search goal (metadata)))
            (should (string-search "Peer work" (niwa-resource-workspace-test--call t "read" :file_path tasks)))
            (niwa-resource-workspace-test--call nil "read" :file_path goal)
            (setf (niwa-agent-invocation-tool-inspections inv) nil)
            (denied))
          (niwa-coordination-set-external-origin niwa--session t)
          (denied))))))

(niwa-deftest niwa-resource-session-progress-plan
  (:doc "Plan keeps inspection but not creation, completion or a restricted request's hidden capabilities" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Caller" t workspace)
      (niwa--ensure-chat-preset (current-buffer))
      ;; Plan hides Eval; explicitly retain promotion of deferred inspections.
      (push '(:inspect tools) (niwa-session-tool-inspections niwa--session))
      (let* ((fsm (gptel-make-fsm :info (list :buffer (current-buffer))))
             (niwa-tools--current-engine fsm)
             (niwa--current-request (niwa-request--create :session niwa--session :fsm fsm :plan-read-only t))
             (tasks "sessions://current/tasks/") (goal "sessions://current/goal"))
        (setf (plist-get (gptel-fsm-info fsm) :tools)
              (niwa-tools-offered-providers (niwa-tools-native-roster fsm) fsm))
        (niwa-resource-workspace-test--call t "read" :file_path tasks)
        (niwa-resource-workspace-test--call t "read" :file_path goal)
        (niwa-resource-workspace-test--call nil "goal-create" :objective "Not authorized")
        (niwa-resource-workspace-test--call nil "goal-update" :status "complete")
        (should-not (niwa-session-goal niwa--session))
        (setf (niwa-request-bridge-tools niwa--current-request) '("read"))
        (let ((text (niwa-resource-workspace-test--call t "read" :file_path "sessions://current")))
          (should-not (string-match-p "/tasks/\\|/goal" text)))
        (dolist (address (list tasks goal))
          (niwa-resource-workspace-test--call nil "read" :file_path address))))))

(niwa-deftest niwa-resource-session-task-delivery
  (:doc "Pending task matches respect cancellation, target replacement and lost coordination access" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Caller" t workspace)
      (let* ((other (buffer-local-value 'niwa--session (niwa--chat-buffer "Peer" t workspace)))
             (tasks (concat "sessions://" (niwa-session-session-id other) "/tasks/"))
             (target (niwa-session-execution-target other))
             (start (symbol-function 'niwa-execution-start-helper)))
        (setf (niwa-session-tasks other) (list (niwa-task--create :id 1 :subject "Confidential" :status 'pending)))
        (dolist (action '(allow cancel replace revoke))
          (let (pending outcomes directory)
            (cl-letf (((symbol-function 'niwa-execution-start-helper)
                       (lambda (deliver &rest args)
                         (setq directory default-directory)
                         (apply start (lambda (value) (setq pending (lambda () (funcall deliver value)))) args))))
              (let ((cancel (niwa-pipeline-run-tool-outcome
                             (niwa-tool-ensure "grep") (lambda (value) (push value outcomes))
                             (list :pattern "Confidential" :path tasks :output_mode "content"))))
                (niwa-test--await 10 "Missing task matches" pending)
                (should-not outcomes)
                (pcase action
                  ('cancel (funcall cancel))
                  ('revoke (niwa-coordination-set-external-origin niwa--session t)))
                (cl-letf (((niwa-execution-target-incarnation target)
                           (if (eq action 'replace) "other" (niwa-execution-target-incarnation target))))
                  (funcall pending))
                (should-not (file-exists-p directory))
                (should (length= outcomes 1))
                (let ((result (plist-get (car outcomes) :result)))
                  (pcase action
                    ('allow (should (string-search "Confidential" result)))
                    ('cancel (should (eq 'cancelled (plist-get (car outcomes) :reason))))
                    (_ (should (eq 'error (plist-get (car outcomes) :status)))
                       (should-not (string-search "Confidential" result)))))))))))))

(provide 'test-niwa-workspace-resource)
;;; test-niwa-workspace-resource.el ends here
