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
(require 'niwa-execution-test-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-execution-test-helpers"))
(require 'niwa-pipeline)
(require 'niwa-resource)
(require 'niwa-resource-capf)
(require 'niwa-session-artifacts)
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
      (niwa-resource-workspace-test--call nil "Read" :file_path "workspace://")
      (setq-local niwa--session (niwa-session-create "Caller" workspace))
      (let ((text (niwa-resource-workspace-test--call t "Read" :file_path "workspace://")))
        (should (string-search (niwa-workspace-root workspace) text))
        (should (string-search "local" text))
        (should (string-search "workspace://worktrees/" text))
        (should (string-search "sessions://" text))
        (should-not (niwa-session-save-path niwa--session))))))

(niwa-deftest niwa-resource-workspace-live
  (:doc "ListAgents and Read agree; current follows the caller and handoff links open the right live root"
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
          (let* ((listings (niwa-resource-workspace-test--call t "ListAgents" :scope "workspace"))
                 (rows (plist-get (json-parse-string listings :object-type 'plist) :sessions))
                 (roster (niwa-resource-workspace-test--call t "Read" :file_path "sessions://"))
                 (current (niwa-resource-workspace-test--call t "Read" :file_path "sessions://current")))
            (should (= (length rows) 2))
            (cl-loop for row across rows do
                     (dolist (field '(:address :title :state))
                       (should (string-search (plist-get row field) roster))))
            (should (string-search here current))
            (should-not (string-search there current))
            (should (string-search there roster))
            (should-not (string-search "Foreign" roster))
            (let ((text (niwa-resource-workspace-test--call t "Read" :file_path there)))
              (dolist (field (list "Second β" "live" "observed" "cwd" (niwa-workspace-root workspace)
                                   "isolation" "niwa-implement" "co-test:co-other" "high" here))
                (should (string-search field text)))
              (should-not (string-search "Unsent-secret" text)))
            (should-not (string-search "Foreign" (niwa-resource-workspace-test--call
                                                   nil "Read" :file_path (funcall link foreign))))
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
        (let ((text (niwa-resource-workspace-test--call t "Read" :file_path link)))
          (should (string-search "low" text))
          (should-not (string-search "high" text)))
        (setf (niwa-session-reasoning-effort session) 'high)
        (let (kill-buffer-query-functions)
          (kill-buffer (buffer-local-value 'niwa--view-buffer peer))
          (kill-buffer peer))
        (let ((text (niwa-resource-workspace-test--call t "Read" :file_path link))
              (roster (niwa-resource-workspace-test--call t "Read" :file_path "sessions://")))
          (dolist (field (list "saved" "closed here" "revision" "schedule" "success" stamp))
            (should (string-search field text))
            (should (string-search field roster)))
          (dolist (field '("co-test:co-other" "high" "niwa-implement"))
            (should (string-search field text)))
          (should-not (string-match-p "invisible-parent\\|\\.publications\\|live observed" text))
          (should-not (get-buffer (niwa-session-buffer-name "Saved peer" workspace))))))))

(niwa-deftest niwa-resource-workspace-search
  (:doc "Glob matches IDs and Grep searches only summary lines that open via Read" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Caller" t workspace))
           (peer (niwa--chat-buffer "Résumé #42" t workspace))
           (session (buffer-local-value 'niwa--session peer))
           (id (niwa-session-session-id session))
           (link (concat "sessions://" id)))
      (setf (niwa-session-model-provider session) "co-test:co-other")
      (with-current-buffer caller
        (should (equal link (string-trim (niwa-resource-workspace-test--call
                                         t "Glob" :path "sessions://" :pattern (concat "*" (substring id -12))))))
        (should-not (string-search link (niwa-resource-workspace-test--call
                                        t "Glob" :path "sessions://" :pattern "R*")))
        (let ((hit (niwa-resource-workspace-test--call t "Grep" :path "sessions://"
                                                       :pattern "Résumé" :output_mode "content")))
          (should (string-search (concat link ":1:" link) hit))
          (should (string-search "Résumé #42" (niwa-resource-workspace-test--call
                                               t "Read" :file_path link :offset 1 :limit 1))))
        (should-not (string-search link (niwa-resource-workspace-test--call
                                        t "Grep" :path "sessions://" :pattern "co-other")))
        (let ((page (niwa-resource-workspace-test--call t "Read" :file_path "sessions://"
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
                 (text (niwa-resource-workspace-test--call t "Read" :file_path address))
                 (hit (niwa-resource-workspace-test--call t "Grep" :path address
                                                         :pattern "détached" :output_mode "content")))
            (should (string-search "branch05" text))
            (dolist (field (list checkout "detached" head link))
              (should (string-search field text))
              (should (string-search field hit)))
            (should (string-search (concat address ":3:") hit))
            (should (string-search checkout (niwa-resource-workspace-test--call
                                             t "Read" :file_path address :offset 3 :limit 1)))
            (let ((metadata (niwa-resource-workspace-test--call t "Read" :file_path link)))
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
        (dolist (text (list (niwa-resource-workspace-test--call t "ListAgents" :scope "workspace")
                            (niwa-resource-workspace-test--call t "Read" :file_path "sessions://")))
          (should (string-search (niwa-session-session-id peer) text)))
        (dolist (text (list (niwa-resource-workspace-test--call t "Read" :file_path "workspace://worktrees/")
                            (niwa-resource-workspace-test--call t "Grep" :path "workspace://worktrees/"
                                                               :pattern "sessions://" :output_mode "content")))
          (should (string-search link text))
          (should-not (string-search stale text)))
        (should (string-search "isolation: normal checkout"
                               (niwa-resource-workspace-test--call t "Read" :file_path link)))
        (let ((text (niwa-resource-workspace-test--call t "Read" :file_path stale)))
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
        (let ((text (niwa-resource-workspace-test--call t "Read" :file_path "sessions://")))
          (should (string-search link text))
          (should-not (string-search stale text)))
        (should (string-search "closed here" (niwa-resource-workspace-test--call t "Read" :file_path link)))
        (niwa-resource-workspace-test--call nil "Read" :file_path stale)))))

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
        (should (string-search link (niwa-resource-workspace-test--call t "Read" :file_path "sessions://current")))
        (let ((attempt (niwa-resource-prepare 'read link (list :session niwa--session))))
          (niwa-coordination-set-external-origin niwa--session t)
          (should-error (niwa-resource-execute attempt) :type 'niwa-resource-unavailable))
        (dolist (address '("sessions://" "sessions://current" "workspace://worktrees/"))
          (let ((text (niwa-resource-workspace-test--call t "Read" :file_path address)))
            (should-not (string-search id text))
            (should (string-search (niwa-session-session-id niwa--session) text))))
        (niwa-resource-workspace-test--call nil "Read" :file_path link)
        (dolist (tool '("Glob" "Grep"))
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
              (dolist (text (list (niwa-resource-workspace-test--call t "Read" :file_path "sessions://")
                                  (niwa-resource-workspace-test--call t "Glob" :pattern "*" :path "sessions://")
                                  (niwa-resource-workspace-test--call t "Grep" :pattern "Caller" :path "sessions://")))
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
                (follow link "Handoff"))))
        (mapc #'kill-buffer buffers)))))

(niwa-deftest niwa-resource-workspace-completion
  (:doc "Complete portable local handoffs only while visible to this caller" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Caller" t workspace))
           (peer (niwa--chat-buffer "Peer" t workspace))
           (link (concat "sessions://" (niwa-session-session-id (buffer-local-value 'niwa--session peer)))))
      (cl-labels ((complete (token)
                    (with-temp-buffer
                      (setq-local niwa--session (buffer-local-value 'niwa--session caller))
                      (insert token)
                      (when-let* ((result (niwa-resource-capf)))
                        (all-completions "" (nth 2 result))))))
        (should (member "workspace://worktrees/" (complete "workspace://")))
        (should (member link (complete "sessions://")))
        (niwa-coordination-set-external-origin (buffer-local-value 'niwa--session caller) t)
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
            (let ((text (niwa-resource-workspace-test--call t "Read" :file_path "workspace://worktrees/")))
              (should (string-search (niwa-session-session-id niwa--session) text))
              (should-not (string-search link text)))
            (should (string-search "target identity unknown"
                                   (niwa-resource-workspace-test--call t "Read" :file_path link)))
            (should-not (niwa-execution-target-incarnation target))
            (should-not (niwa-execution-target-incarnation caller))
            (niwa-execution-target-restore-incarnation target "A")
            (niwa-execution-target-restore-incarnation caller "B")
            (should-not (string-search link (niwa-resource-workspace-test--call
                                             t "Read" :file_path "workspace://worktrees/")))
            (should (string-search "different target" (niwa-resource-workspace-test--call t "Read" :file_path link))))
          (let ((id (niwa-session-session-id niwa--session)))
            (dolist (address '("workspace://" "sessions://current" "workspace://worktrees/"))
              (let ((text (niwa-resource-workspace-test--call t "Read" :file_path address)))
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
            (niwa-resource-workspace-test--call nil "Glob" :pattern "*" :path address)
            (unless (equal address "workspace://worktrees/")
              (niwa-resource-workspace-test--call nil "Grep" :pattern "Caller" :path address))))
        (dolist (address (list "sessions://*" "sessions://%2e%2e" "workspace://worktrees/#selector"
                               "workspace://worktrees/other" (concat link "/work/secret")
                               (concat link "/") (concat link "?query")))
          (niwa-resource-workspace-test--call nil "Read" :file_path address))
        (niwa-resource-workspace-test--call t "Read" :file_path link)
        (should-not (niwa-session-save-path niwa--session))
        ;; Mutation admission materializes the caller before patch validation.
        (niwa-session-artifacts-assert-new-mutation-authority niwa--session)
        (let ((path (niwa-session-save-path niwa--session)))
          (dolist (address addresses)
            (niwa-resource-workspace-test--call
             nil "ApplyPatch" :patch (concat "*** Begin Patch\n*** Delete File: " address "\n*** End Patch"))
            (should (equal path (niwa-session-save-path niwa--session)))
            (should-not (niwa-session-save-path other))))))))

(niwa-deftest niwa-resource-workspace-cancel
  (:doc "Cancelling virtual session Grep drops the scratch copy and late results" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Caller" t workspace)
      (let (snapshot deliver outcomes cancel)
        (cl-letf (((symbol-function 'niwa-execution-start-helper)
                   (lambda (callback _name _command _paths _input &rest options)
                     (setq snapshot default-directory deliver callback)
                     (plist-get options :teardown-callback))))
          (setq cancel (niwa-pipeline-run-tool-outcome
                        (niwa-tool-ensure "Grep") (lambda (value) (push value outcomes))
                        '(:path "sessions://" :pattern "Caller"))))
        (should (file-exists-p (file-name-concat snapshot (niwa-session-session-id niwa--session))))
        (funcall cancel)
        (should-not (file-exists-p snapshot))
        (funcall deliver '(:exit-code 1 :output ""))
        (should (= (length outcomes) 1))
        (should (eq 'cancelled (plist-get (car outcomes) :reason)))))))

(provide 'test-niwa-workspace-resource)
;;; test-niwa-workspace-resource.el ends here
