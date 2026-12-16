;;; room.el --- Isolated real-host browser acceptance fixture -*- lexical-binding: t; -*-

;;; Commentary:

;; Run an isolated Emacs session controlled by the browser tests through files.

;;; Code:

(require 'gptel-openai)
(require 'helpers)
(require 'niwa)
(require 'niwa-chat)
(require 'niwa-tools)
(require 'niwa-collaboration)
(require 'niwa-collaboration-projection)
(require 'niwa-collaboration-transport)
(require 'niwa-tool-editing)
(require 'niwa-shared-editing)
(require 'niwa-view)
(require 'niwa-pending-inputs)
(require 'niwa-pipeline)
(require 'tramp-sh)

;; `niwa-coordination-test-support'
(declare-function niwa-coordination-test--transport "niwa-coordination-test-support" (fsm))
(defvar niwa-coordination-test--answers)

;; Package setup registers the tools and defines the presets a new session,
;; such as an artifact's own conversation, starts with.
(niwa-tools-register)
(niwa--define-presets)

(defvar editing-test-root (getenv "NIWA_EDITING_TEST_ROOT"))
(defvar editing-test-local-browser (equal (getenv "NIWA_EDITING_LOCAL_BROWSER") "1"))
(when-let* ((config (getenv "NIWA_TEST_SSH_CONFIG")))
  (setq tramp-use-connection-share t
        tramp-ssh-controlmaster-options (format "-F %s" (shell-quote-argument config))))
(defvar editing-test-workspace-root
  (if-let* ((remote (getenv "NIWA_TEST_SSH_ROOT")))
      (make-temp-file (file-name-concat remote "shared-editing-") t)
    editing-test-root))
(defvar editing-test-buffer (get-buffer-create " *shared editing acceptance*"))
(defvar editing-test-node niwa-shared-editing-node-program)
(defun editing-test-store-modes (mode)
  "Set authored and protected artifact storage directories to MODE."
  (let* ((workspace (niwa-session-workspace editing-test-session))
         (store (niwa-artifact-store-directory workspace)))
    (when (file-directory-p store)
      (dolist (directory
               (append (list store (file-name-concat store ".state"))
                       (cl-loop for id in (niwa-artifact-store-ids workspace)
                                append (list (niwa-artifact-store-artifact-directory workspace id)
                                             (niwa-artifact-store-bookkeeping-directory workspace id)))))
        (when (file-directory-p directory) (set-file-modes directory mode))))))
(defvar editing-test-session
  (niwa-session-create
   "editing" (let ((default-directory (file-name-as-directory editing-test-workspace-root)))
               (niwa-workspace))
   editing-test-workspace-root))
(unless (niwa-session-codec-portable-authority-p editing-test-session)
  (error "Browser acceptance requires the normal project lease"))
(puthash (niwa-execution-target-identity (niwa-session-execution-target editing-test-session))
         t niwa-session-durability--disclosed-targets)
(setq niwa-collaboration-relay-url (getenv "NIWA_EDITING_RELAY"))
(defun editing-test-start-relay-share ()
  "Start sharing the test session and return its browser links."
  (let ((room (niwa-collaboration--start editing-test-session editing-test-buffer)))
    (list :full (plist-get room :link-full) :view (plist-get room :link-view)
          :owner (plist-get room :link-owner))))

(with-current-buffer editing-test-buffer
  (niwa-chat-prepare-transcript-buffer)
  (setq-local niwa--session editing-test-session)
  (setq default-directory editing-test-workspace-root)
  (niwa-session-set-root-buffer editing-test-session editing-test-buffer)
  (niwa-session-set-pending-input-paused editing-test-session t)
  (let ((view (niwa-view--ensure editing-test-buffer)))
    (with-current-buffer (niwa-view-composer-buffer view)
      (goto-char (point-max))
      (insert "> Host draft\nsecond line")))
  (niwa-tool-editing--register)
  (write-region
   (niwa-shared-editing--json
    (if editing-test-local-browser
        (cl-letf (((symbol-function 'browse-url) (lambda (url &rest _) (list :local url))))
          (niwa-browser))
      (editing-test-start-relay-share)))
   nil (file-name-concat editing-test-root "links.json") nil 'silent))

(defun editing-test-lose-discussion-reply (_transport _peer frame)
  "Drop only the first accepted question's acknowledgment FRAME."
  (when (and (equal (plist-get frame :t) "discussion") (plist-get frame :queued))
    (advice-remove 'niwa-collaboration--transport-send #'editing-test-lose-discussion-reply)
    t))

(defun editing-test-echo (fsm)
  "Echo the last user prompt in FSM's OpenAI payload, not a trailing reminder."
  (let* ((data (plist-get (gptel-fsm-info fsm) :data))
         (prompt (cl-find-if (lambda (message)
                               (and (equal (plist-get message :role) "user")
                                    (not (string-prefix-p "<system-reminder>" (plist-get message :content)))))
                             (plist-get data :messages) :from-end t))
         (text (plist-get prompt :content))
         (niwa-coordination-test--answers (list (concat "Received: " text))))
    (niwa-coordination-test--transport fsm)))

(defun editing-test-emacs-prompt (text)
  "Start offline turn delivery and send TEXT through the native composer."
  (when (niwa-session-pending-input-paused editing-test-session)
    (require 'niwa-coordination-test-support)
    (gptel-make-openai "Browser" :key "fixture" :models '(reply)
                       :protocol "http" :host "127.0.0.1:1")
    (niwa-model-set-session-provider
     editing-test-session (niwa-model-resolve-provider "Browser:reply") editing-test-buffer)
    (setq-local gptel-system-prompt "Browser fixture" gptel-tools nil
                gptel-use-curl nil gptel-stream nil
                gptel-prompt-transform-functions '(niwa-skills--transform-apply-request-model-policy)
                gptel-send--handlers (niwa-preset--build-handlers (copy-tree gptel-send--handlers)))
    (niwa-chat-install-request-hooks)
    (advice-add 'gptel--url-get-response :override #'editing-test-echo)
    (advice-add 'gptel-curl-get-response :override #'editing-test-echo)
    (niwa-session-set-pending-input-paused editing-test-session nil))
  (niwa-view-composer-replace text niwa--view-buffer)
  (with-current-buffer (niwa-view-composer-buffer niwa--view-buffer) (niwa-view-send)))

(defvar editing-test-foreign-admission nil)
(defun editing-test-observe-foreign-hello (lobby peer frame _root)
  "Record whether LOBBY admitted PEER after handling a mismatched FRAME."
  (when-let* ((key (plist-get frame :scheduleWorkspace))
              ((not (equal key (niwa-collaboration--workspace-key lobby)))))
    (setq editing-test-foreign-admission
          (if (gethash peer (plist-get lobby :schedule-guests)) "admitted" "refused"))))

(defun editing-test-schedule-lobby (op)
  "Perform host operation OP and return fixture links or local time labels."
  (require 'niwa-collaboration-lobby)
  (require 'niwa-workspace-schedule)
  (pcase op
    ("stop" (niwa-collaboration-lobby-stop) '(:ok t))
    ("rotate" (niwa-collaboration-lobby-rotate) '(:ok t))
    ("foreign-result" (list :result editing-test-foreign-admission))
    (_
     (let* ((other (equal op "other"))
            (root (if other (file-name-concat editing-test-root "other-project")
                    editing-test-workspace-root)))
       (when other
         (unless (zerop (call-process "git" nil nil nil "init" "-q" root))
           (error "Cannot create second workspace"))
         (advice-add 'niwa-collaboration-lobby--dispatch-frame :after #'editing-test-observe-foreign-hello))
       (let* ((lobby (niwa-collaboration-lobby-start root))
              (workspace (plist-get lobby :workspace))
              (result (list :full (plist-get lobby :link-full) :view (plist-get lobby :link-view))))
         (unless (eq (not other) (eq workspace (niwa-session-workspace editing-test-session)))
           (error "Unexpected room/lobby workspace identity"))
         (when (member op '("seed" "other"))
           (let* ((job (niwa-workspace-schedule-create
                        workspace (niwa-workspace-schedule-propose
                                   `(:name ,(if other "Other job" "Workspace drill") :when "2h"
                                     :prompt "Private job prompt" :policy
                                     (:model-provider "test:fixture" :reasoning-effort nil)))))
                  (now (niwa-schedule-now)))
             (setq result (append result (niwa-collaboration--schedule-time-fields (plist-get job :due) now)))
             (unless other
               (let* ((wake (niwa-schedule-create editing-test-session editing-test-buffer "4h" "Room wake-up"))
                      (fields (niwa-collaboration--schedule-time-fields (plist-get wake :due) now)))
                 (setq result (plist-put result :wakeShort (plist-get fields :short)))))))
         result)))))

;; The test process supplies deterministic model calls through real tools.
;; This file is not packaged or loaded by the product.
(with-current-buffer editing-test-buffer
  (setq-local gptel-model 'editing-test-model)
  (put gptel-model :capabilities '(media))
  (put gptel-model :mime-types '("image/png")))
(while (not (file-exists-p (file-name-concat editing-test-root "stop")))
  (accept-process-output nil 0.03)
  (let ((input (file-name-concat editing-test-root "request.json")))
    (when (file-exists-p input)
      (let ((command (niwa-shared-editing--parse
                      (with-temp-buffer (insert-file-contents input) (buffer-string)))))
        (delete-file input)
        (with-current-buffer editing-test-buffer
          (condition-case err
              (pcase (plist-get command :tool)
                ((and "LoseDiscussionReply" (guard editing-test-local-browser))
                 (advice-add 'niwa-collaboration--transport-send :before-until #'editing-test-lose-discussion-reply)
                 (write-region "{}" nil (file-name-concat editing-test-root "reply.json") nil 'silent))
                ((and "EmacsPrompt" (guard editing-test-local-browser))
                 (editing-test-emacs-prompt (plist-get (plist-get command :args) :text))
                 (write-region "{}" nil (file-name-concat editing-test-root "reply.json") nil 'silent))
                ((and "StartRelayShare" (guard editing-test-local-browser))
                 (setq niwa-collaboration-relay-url
                       (format "ws://127.0.0.1:%d" (plist-get (plist-get command :args) :port)))
                 (write-region (niwa-shared-editing--json (editing-test-start-relay-share))
                               nil (file-name-concat editing-test-root "reply.json") nil 'silent))
                ((and "StopRelayShare" (guard editing-test-local-browser))
                 (unless (niwa-collaboration-stop-session editing-test-buffer)
                   (error "No active relay share"))
                 (write-region "{}" nil (file-name-concat editing-test-root "reply.json") nil 'silent))
                ((and "StopBrowser" (guard editing-test-local-browser))
                 (niwa-browser-stop)
                 (write-region "{}" nil (file-name-concat editing-test-root "reply.json") nil 'silent))
                ("ScheduleLobby"
                 (write-region (niwa-shared-editing--json
                                (editing-test-schedule-lobby (plist-get (plist-get command :args) :op)))
                               nil (file-name-concat editing-test-root "reply.json") nil 'silent))
                ("RequestState"
                 (if (eq (plist-get (plist-get command :args) :busy) t)
                     (niwa-request-begin editing-test-session)
                   (niwa-request-end))
                 (write-region "{}" nil (file-name-concat editing-test-root "reply.json") nil 'silent))
                ("CompactHistory"
                 (goto-char (point-max))
                 (niwa--insert-user-turn "Earlier room question")
                 (insert (propertize "A preserved earlier answer.\n" 'gptel 'response))
                 (niwa-session-artifacts-rotate-segment
                  editing-test-session editing-test-buffer "Earlier work was summarized.")
                 (write-region "{}" nil (file-name-concat editing-test-root "reply.json") nil 'silent))
                ("EndShare"
                 (niwa-collaboration--stop-internal
                  (niwa-collaboration--room-for-session editing-test-session) 'test)
                 (write-region "{}" nil (file-name-concat editing-test-root "reply.json") nil 'silent))
                ("AttachRemote"
                 (require 'niwa-remote-artifact)
                 (let* ((args (plist-get command :args))
                        (id (niwa-remote-artifact-attach
                             (niwa-session-workspace editing-test-session)
                             (plist-get args :link) (plist-get args :name))))
                   (niwa-artifact-store-attach editing-test-session id editing-test-buffer)
                   (write-region "{}" nil (file-name-concat editing-test-root "reply.json") nil 'silent)))
                ("AttachArtifact"
                 (require 'niwa-remote-artifact)
                 (let ((args (plist-get command :args)))
                   (niwa-remote-artifact-attach (niwa-session-workspace editing-test-session)
                                                (plist-get args :link) (plist-get args :alias)))
                 (write-region "{}" nil (file-name-concat editing-test-root "reply.json") nil 'silent))
                ;; The host operation behind sharing an artifact through a
                ;; link: `share', `revoke' or `rotate' one of the session's items.
                ("ArtifactSharing"
                 (require 'niwa-collaboration-artifact-room)
                 (let* ((args (plist-get command :args))
                        (workspace (niwa-session-workspace editing-test-session))
                        (id (plist-get args :id))
                        (links (niwa-collaboration-artifact-room-sharing
                                workspace id (intern (plist-get args :operation)))))
                   ;; Sharing starts an asynchronous host dial. Don't race it with a guest.
                   (when links
                     (let ((room (niwa-collaboration-artifact-room--find
                                  (niwa-workspace-root workspace) id)))
                       (niwa-test--await 5 "Artifact host did not open"
                         (niwa-collaboration--transport-open-p (plist-get room :transport)))))
                   (when-let* ((alias (plist-get args :alias)))
                     (require 'niwa-remote-artifact)
                     (niwa-remote-artifact-attach workspace (plist-get links :link-edit) alias))
                   (write-region (if links
                                     (niwa-shared-editing--json
                                      (list :view (plist-get links :link-view)
                                            :edit (plist-get links :link-edit)))
                                   "{}")
                                 nil (file-name-concat editing-test-root "reply.json") nil 'silent)))
                ;; An HTML artifact's file as the origin's own editor sees
                ;; it: with `content', write it first, creating the artifact
                ;; (that file its primary one, titled `title') if needed.
                ;; Reply with the file's text, null when it is absent.
                ("HtmlFile"
                 (let* ((args (plist-get command :args))
                        (workspace (niwa-session-workspace editing-test-session))
                        (id (plist-get args :id))
                        (file (plist-get args :file))
                        (content (plist-get args :content)))
                   (when (stringp content)
                     (unless (niwa-artifact-store-meta workspace id)
                       (niwa-artifact-store-create-meta workspace id file 'html
                                                           (plist-get args :title)))
                     (let ((path (niwa-artifact-store-file-path workspace id file))
                           (coding-system-for-write 'utf-8-unix))
                       (make-directory (file-name-directory path) t)
                       (write-region content nil path nil 'silent)))
                   (let ((bytes (niwa-artifact-store-read-file workspace id file)))
                     (write-region (niwa-shared-editing--json
                                    (list :text (and bytes (decode-coding-string bytes 'utf-8-unix))))
                                   nil (file-name-concat editing-test-root "reply.json") nil 'silent))))
                ("FenceHost"
                 ;; Model a paused former host waking after another Emacs
                 ;; took its items over: its remembered leases are stale.
                 (let ((workspace (niwa-session-workspace editing-test-session))
                       (niwa-session-durability--client-id (make-string 64 ?f)))
                   (dolist (id (mapcar (lambda (item) (plist-get item :id)) (niwa-shared-editing-list workspace)))
                     (let ((directory (niwa-artifact-lease-directory workspace id)))
                       (unless (niwa-artifact-lease--claim
                                directory (niwa-session-durability-lease-head directory)
                                id)
                         (error "Successor could not claim %s" id)))))
                 (write-region "{}" nil (file-name-concat editing-test-root "reply.json") nil 'silent))
                ("RuntimeAvailable"
                 (setq niwa-shared-editing-node-program
                       (if (eq (plist-get (plist-get command :args) :available) t)
                           editing-test-node
                         (file-name-concat editing-test-root "missing-node")))
                 (write-region "{}" nil (file-name-concat editing-test-root "reply.json") nil 'silent))
                ("ImportShared"
                 (niwa-shared-editing-call
                  (niwa-session-workspace editing-test-session)
                  (append (list :action "import" :format "excalidraw" :opId "import" :actor "Guest: Test"
                                :id (substring (secure-hash 'sha256 (format "%s" (random t))) 0 32))
                          (plist-get command :args))
                  (lambda (reply)
                    (write-region (niwa-shared-editing--json
                                   (if (plist-get reply :error) (list :error (plist-get reply :error))
                                     (list :status "success"
                                           :result (niwa-shared-editing--json (plist-get reply :result)))))
                                  nil (file-name-concat editing-test-root "reply.json") nil 'silent))))
                ;; The test's own view of an item: its full state, which the
                ;; model reads in parts through artifact:// addresses instead.
                ("ReadShared"
                 (let ((id (plist-get (plist-get command :args) :id))
                       (reply-file (file-name-concat editing-test-root "reply.json")))
                   (if (not id)
                       (write-region (niwa-shared-editing--json
                                      (list :status "success"
                                            :result (niwa-shared-editing--json
                                                     (vconcat (niwa-shared-editing-list
                                                               (niwa-session-workspace editing-test-session))))))
                                     nil reply-file nil 'silent)
                     (niwa-shared-editing-call
                      (niwa-session-workspace editing-test-session) (list :action "read" :id id)
                      (lambda (reply)
                        (write-region (niwa-shared-editing--json
                                       (if (plist-get reply :error) (list :status "error" :result (plist-get reply :error))
                                         (list :status "success"
                                               :result (niwa-shared-editing--json (plist-get reply :result)))))
                                      nil reply-file nil 'silent))))))
                ("RestartHelper"
                 (niwa-shared-editing-stop)
                 (write-region "{}" nil (file-name-concat editing-test-root "reply.json") nil 'silent))
                ("StorageWritable"
                 (editing-test-store-modes
                  (if (eq (plist-get (plist-get command :args) :writable) t) #o700 #o500))
                 (write-region "{}" nil (file-name-concat editing-test-root "reply.json") nil 'silent))
                ("InspectTest"
                 (write-region
                  (niwa-shared-editing--json
                   (list :draft (with-current-buffer niwa--view-buffer (niwa-view--visible-draft))
                         :attachments (vconcat (mapcar (lambda (entry) (length (plist-get entry :guest-paths)))
                                                       (niwa-session-pending-inputs editing-test-session 'follow-up)))
                         :queue (vconcat (mapcar (lambda (entry) (plist-get entry :input))
						 (niwa-session-pending-inputs editing-test-session 'follow-up)))))
                  nil (file-name-concat editing-test-root "reply.json") nil 'silent))
                (_
                 (niwa-pipeline-run-tool-outcome
                  (niwa-tool-get (plist-get command :tool))
                  (lambda (reply)
                    (write-region (niwa-shared-editing--json
                                   (list :status (symbol-name (plist-get reply :status))
                                         :result (plist-get reply :result)
                                         :image (plist-get (car (plist-get reply :media)) :data))) nil
					 (file-name-concat editing-test-root "reply.json") nil 'silent))
                  (let ((args (plist-get command :args)))
                    ;; gptel's empty top-level argument object is a nil plist.
                    (if (hash-table-p args) nil args)))))
            (error
             (write-region (niwa-shared-editing--json (list :error (error-message-string err))) nil
                           (file-name-concat editing-test-root "reply.json") nil 'silent))))))))
(niwa-shared-editing-stop)
(niwa-artifact-lease-release-all)
(niwa-collaboration--stop-for-emacs)
(editing-test-store-modes #o700)
(when (niwa-session-save-path editing-test-session)
  (niwa-session-persistence-lock-release
   (niwa-session-save-path editing-test-session) editing-test-session))
(when (file-remote-p editing-test-workspace-root)
  (delete-directory editing-test-workspace-root t))
(kill-emacs 0)
