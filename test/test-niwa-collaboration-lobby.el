;;; test-niwa-collaboration-lobby.el --- Collaboration lobby tests -*- lexical-binding: t; -*-

;;; Commentary:

;; Tests the per-workspace lobby: persisted credentials, the session
;; listing, opening, creating and deleting sessions from guest frames,
;; the lobby lifecycle, and restarting lobbies with Emacs.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-session-test-support
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-session-test-support"))
(require 'cl-lib)
(require 'niwa-execution)
(require 'niwa)
(require 'niwa-chat)
(require 'niwa-claude-code-backend)
(require 'niwa-session-catalog)
(require 'niwa-collaboration)
(require 'niwa-collaboration-lobby)
(require 'niwa-collaboration-host)
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-owner)
(require 'niwa-collaboration-projection)
(require 'niwa-collaboration-share)
(require 'niwa-collaboration-transport)
(require 'button)
(require 'niwa-dispatcher)
(require 'niwa-interaction-prompt)
(require 'niwa-notice-actions)
(require 'niwa-notice-store)
(require 'niwa-permission-prompt)
(require 'niwa-schedule)
(require 'niwa-session-persistence)
(require 'niwa-session-durability)
(require 'niwa-structs)
(require 'niwa-turn)
(require 'niwa-utilities)
;; Restoring a session loads the chat view.  Its first load initializes
;; D-Bus (through `battery'), which reads events and so cannot happen
;; inside a lobby frame; load it here so lease cases test ownership only.
(require 'niwa-view-stream)
(require 'niwa-view-interaction)
(require 'niwa-workspace)
(require 'niwa-workspace-schedule)
(require 'niwa-workspace-schedule-runs)

(defun niwa-collaboration-lobby-test--workspace (root)
  "Return a workspace struct rooted at ROOT, outside the registry."
  (niwa-workspace--create
   :type 'project :id root :root root :name "proj"
   :file-cache (niwa-file-cache--create
                :table (make-hash-table :test #'equal)
                :order nil :total-bytes 0)))

(defmacro niwa-collaboration-lobby-test--with-user-dir (&rest body)
  "Run BODY with `niwa-user-dir' in a fresh temporary directory."
  (declare (indent 0))
  `(let ((niwa-user-dir (file-name-as-directory
                            (make-temp-file "niwa-lobby-user-" t))))
     (unwind-protect (progn ,@body)
       (delete-directory niwa-user-dir t))))

(defmacro niwa-collaboration-lobby-test--with-root (root &rest body)
  "Bind ROOT to a fresh temporary directory around BODY.
`niwa-user-dir' is a fresh temporary directory too, so recording a
running lobby touches no real state."
  (declare (indent 1))
  `(niwa-collaboration-lobby-test--with-user-dir
     (let ((,root (file-name-as-directory
                   (make-temp-file "niwa-lobby-" t))))
       (unwind-protect (progn ,@body)
         (delete-directory ,root t)))))

(defun niwa-collaboration-lobby-test--lobby (workspace &rest keys)
  "Return a lobby plist for WORKSPACE with KEYS added."
  (append keys
          (list :transport 'transport :workspace workspace
                :directory (niwa-workspace-root workspace)
                :project "proj"
                :write-token (make-string 16 ?w)
                :owner-token (make-string 16 ?o)
                :link-view "view-link" :link-full "full-link"
                :link-owner "owner-link"
                :guests (make-hash-table :test #'eql))))

(defun niwa-collaboration-lobby-test--session (id)
  "Return a session struct with session ID."
  (let ((session (niwa-session--create :name id)))
    (setf (niwa-session-session-id session) id)
    session))

(defun niwa-collaboration-lobby-test--dead-pid ()
  "Return the PID of a child process that has exited and been reaped."
  (let ((child (make-process :name "lobby-dead-holder" :command '("true")
                             :noquery t :sentinel #'ignore)))
    (while (process-live-p child) (accept-process-output child 0.01))
    (process-id child)))

(defun niwa-collaboration-lobby-test--file-bytes (path)
  "Return PATH's exact contents, or nil when it does not exist."
  (when (file-exists-p path)
    (with-temp-buffer
      (insert-file-contents-literally path)
      (buffer-string))))

(defun niwa-collaboration-lobby-test--session-live-p (id)
  "Return the live buffer of the session with ID, or nil."
  (seq-find (lambda (buffer)
              (when-let* ((session (buffer-local-value 'niwa--session
                                                       buffer)))
                (equal id (niwa-session-session-id session))))
            (buffer-list)))

(defun niwa-collaboration-lobby-test--open-leased (holder &optional interfere guest)
  "Open a real saved session with a foreign lease naming HOLDER.
INTERFERE receives the lease directory and observed head before a claim.
GUEST defaults to a writable guest.  Return the reply, lease bytes and head,
captured prompts, and whether the restored buffer is live and read-only."
  (cl-destructuring-bind (workspace . root)
      (test-niwa-session-persistence--make-tempdir-workspace)
    (let* (prompts lease-directory before sent
           (niwa-collaboration-lobby--lobbies
            (make-hash-table :test #'equal))
           (session (niwa-session-create "main" workspace))
           (id (niwa-session-session-id session))
           (data (generate-new-buffer " *lobby-leased*"))
           (lobby (niwa-collaboration-lobby-test--lobby workspace))
           (claim-next (symbol-function 'niwa-session-durability--claim-next))
           (ask (lambda (prompt &rest _)
                  (push prompt prompts)
                  (signal 'inhibited-interaction (list prompt)))))
      (unwind-protect
          (progn
            (with-current-buffer data
              (org-mode)
              (insert "Saved transcript\n")
              (niwa-session-artifacts-save session data))
            (test-niwa-session-persistence--release-and-kill data session)
            (setq lease-directory
                  (niwa-session-durability--lease-path
                   (niwa-session-save-path session)))
            (let ((niwa-session-durability--client-id (make-string 64 ?b)))
              (cl-letf (((symbol-function 'niwa-session-durability--holder)
                         (lambda () holder)))
                (should (niwa-session-durability-lease-acquire
                         (niwa-session-save-path session) "*other client*"))))
            (setq before (niwa-collaboration-lobby-test--lease-bytes lease-directory))
            (puthash 2 (or guest '(:name "Writer" :writable t))
                     (plist-get lobby :guests))
            (puthash root lobby niwa-collaboration-lobby--lobbies)
            (cl-letf (((symbol-function
                        'niwa-collaboration--transport-send)
                       (lambda (_transport peer frame)
                         (push (cons peer frame) sent) t))
                      ((symbol-function 'niwa-collaboration--start)
                       (lambda (_session _buffer)
                         '(:link-view "v" :link-full "f" :link-owner "o")))
                      ((symbol-function 'y-or-n-p) ask)
                      ((symbol-function 'yes-or-no-p) ask)
                      ((symbol-function 'read-char-choice) ask)
                      ((symbol-function 'read-directory-name) ask)
                      ((symbol-function 'niwa-session-durability--claim-next)
                       (lambda (directory expected buffer-name &rest args)
                         (when (and interfere expected)
                           (funcall interfere directory expected))
                         (apply claim-next directory expected buffer-name args))))
              (niwa-collaboration-lobby--on-frame
               root 2 (list :t "open-session" :reqId 7 :id id)))
            (should (= 1 (length sent)))
            (list :reply (cdar sent)
                  :before before
                  :after (niwa-collaboration-lobby-test--lease-bytes lease-directory)
                  :head (niwa-session-durability-lease-head lease-directory)
                  :prompts prompts
                  :read-only
                  (when-let* ((buffer (niwa-collaboration-lobby-test--session-live-p id)))
                    (buffer-local-value 'buffer-read-only buffer))
                  :live (and (niwa-collaboration-lobby-test--session-live-p
                              id)
                             t)))
        (let ((restored (niwa-collaboration-lobby-test--session-live-p id)))
          (test-niwa-session-persistence--release-and-kill
           restored (and restored (buffer-local-value 'niwa--session
                                                      restored))))
        (when (buffer-live-p data) (kill-buffer data))
        (delete-directory root t)
        (niwa-workspace-clear-registry)))))

(defun niwa-collaboration-lobby-test--lease-bytes (directory)
  "Return every lease file's path and bytes below DIRECTORY."
  (mapcar (lambda (path)
            (cons path (niwa-collaboration-lobby-test--file-bytes path)))
          (sort (directory-files-recursively directory ".") #'string<)))

(defun niwa-collaboration-lobby-test--holder-record (pid &optional identity)
  "Return same-host holder evidence for PID with IDENTITY."
  (list :host (niwa-session-durability--host) :uid (user-uid)
        :pid pid :process (or identity
                             (niwa--process-identity (emacs-pid)))))

(defun niwa-collaboration-lobby-test--holder ()
  "Start a live child process to stand in for a lease holder."
  (make-process :name "lobby-live-holder" :command '("sleep" "60")
                :noquery t :sentinel #'ignore))

(defun niwa-collaboration-lobby-test--identity (process)
  "Return PROCESS's current OS identity, skipping where none is available."
  (or (niwa--process-identity (process-id process))
      (ert-skip "Process identity is unavailable on this host")))

(defun niwa-collaboration-lobby-test--other-identity (identity &optional boot)
  "Return a valid IDENTITY for a different process incarnation.
With BOOT, keep the start ticks and replace the boot id instead, as
after a reboot; otherwise keep the boot and move the start earlier."
  (should (string-match "\\`\\(.+\\):\\([0-9]+\\)\\'" identity))
  (let ((boot-id (match-string 1 identity))
        (ticks (string-to-number (match-string 2 identity))))
    (if boot
        (format "%s:%d" boot ticks)
      (format "%s:%d" boot-id (max 0 (- ticks 1000))))))

(defun niwa-collaboration-lobby-test--should-open (outcome)
  "Assert OUTCOME opened the session under an owned lease, asking nothing."
  (should (equal '(:t "open-session" :reqId 7 :ok t :link "f")
                 (plist-get outcome :reply)))
  (should-not (plist-get outcome :prompts))
  (should (plist-get outcome :live))
  (should-not (plist-get outcome :read-only))
  (should (equal niwa-session-durability--client-id
                 (plist-get (plist-get outcome :head) :client-id)))
  (let ((holder (plist-get (plist-get outcome :head) :holder)))
    (should (equal (emacs-pid) (plist-get holder :pid)))
    (should (equal (niwa-session-durability--host) (plist-get holder :host)))
    (should (equal (niwa--process-identity (emacs-pid))
                   (plist-get holder :process)))))

(defun niwa-collaboration-lobby-test--should-inspect (outcome)
  "Assert OUTCOME opened read-only without changing the foreign lease."
  (should (equal '(:t "open-session" :reqId 7 :ok t :link "f")
                 (plist-get outcome :reply)))
  (should (plist-get outcome :live))
  (should (plist-get outcome :read-only))
  (should-not (plist-get outcome :prompts))
  (should (equal (plist-get outcome :before) (plist-get outcome :after))))

(defun niwa-collaboration-lobby-test--should-refuse (outcome &optional message)
  "Assert OUTCOME refused the guest and left the lease byte for byte.
MESSAGE, when non-nil, is the refusal the guest must receive."
  (let ((reply (plist-get outcome :reply)))
    (should (eq :json-false (plist-get reply :ok)))
    (should-not (plist-get reply :link))
    (when message
      (should (equal message (plist-get reply :message)))))
  (should-not (plist-get outcome :live))
  (should (equal (plist-get outcome :before) (plist-get outcome :after))))

(niwa-deftest niwa-collaboration-lobby--read-credentials
  (:doc "accepts only complete, well-formed stored credentials")
  (niwa-collaboration-lobby-test--with-root root
    (let ((path (file-name-concat root "lobby"))
          (b64 #'niwa-collaboration--base64url))
      (should-not (niwa-collaboration-lobby--read-credentials path))
      (with-temp-file path (insert "(unbalanced"))
      (should-not (niwa-collaboration-lobby--read-credentials path))
      ;; A truncated key is not a weaker lobby, it is no lobby.
      (with-temp-file path
        (prin1 (list :room-id "abcdefghijkl"
                     :key (funcall b64 (make-string 31 ?k))
                     :write-token (funcall b64 (make-string 16 ?w))
                     :owner-token (funcall b64 (make-string 16 ?o)))
               (current-buffer)))
      (should-not (niwa-collaboration-lobby--read-credentials path))
      (with-temp-file path
        (prin1 (list :room-id "bad/id"
                     :key (funcall b64 (make-string 32 ?k))
                     :write-token (funcall b64 (make-string 16 ?w))
                     :owner-token (funcall b64 (make-string 16 ?o)))
               (current-buffer)))
      (should-not (niwa-collaboration-lobby--read-credentials path))
      (with-temp-file path
        (prin1 (list :room-id "abcdefghijkl"
                     :key (funcall b64 (make-string 32 ?k))
                     :write-token (funcall b64 (make-string 16 ?w))
                     :owner-token (funcall b64 (make-string 16 ?o)))
               (current-buffer)))
      (should (equal (list :room-id "abcdefghijkl"
                           :key (make-string 32 ?k)
                           :write-token (make-string 16 ?w)
                           :owner-token (make-string 16 ?o))
                     (niwa-collaboration-lobby--read-credentials path))))))

(niwa-deftest niwa-collaboration-lobby--credentials
  (:doc "creates private credentials once, reuses them, and rotates them")
  (niwa-collaboration-lobby-test--with-root root
    (let* ((workspace (niwa-collaboration-lobby-test--workspace root))
           (path (niwa-collaboration-lobby--credentials-path workspace))
           (first (let ((print-length 7))
                    (niwa-collaboration-lobby--credentials workspace))))
      (should (equal (file-name-concat root ".niwa/" "lobby") path))
      (should (= #o600 (file-modes path)))
      (should (= 32 (length (plist-get first :key))))
      ;; A restart reads the same link back.
      (should (equal first (niwa-collaboration-lobby--credentials
                            workspace)))
      (let ((rotated (niwa-collaboration-lobby--credentials workspace t)))
        (should-not (equal (plist-get first :room-id)
                           (plist-get rotated :room-id)))
        (should-not (equal (plist-get first :key) (plist-get rotated :key)))
        (should (equal rotated (niwa-collaboration-lobby--credentials
                                workspace)))
        (should (= #o600 (file-modes path))))
      ;; Unreadable credentials are replaced rather than trusted.
      (with-temp-file path (insert "garbage"))
      (let ((fresh (niwa-collaboration-lobby--credentials workspace)))
        (should (= 16 (length (plist-get fresh :owner-token))))
        (should (equal fresh (niwa-collaboration-lobby--credentials
                              workspace)))))))

(niwa-deftest niwa-collaboration-lobby--preview
  (:doc "prefers the latest prompt, flattens whitespace, and bounds length")
  (progn
    (should-not (niwa-collaboration-lobby--preview nil))
    (should (equal "first"
                   (niwa-collaboration-lobby--preview
                    '(:first-user-message "first"))))
    (should (equal "latest words"
                   (niwa-collaboration-lobby--preview
                    '(:first-user-message "first"
                      :latest-user-message "  latest\n\n words "))))
    (should (= niwa-collaboration-lobby--max-preview-chars
               (string-width
                (niwa-collaboration-lobby--preview
                 (list :latest-user-message (make-string 500 ?x))))))))

(niwa-deftest niwa-collaboration-lobby--updated
  (:doc "converts a sidecar timestamp to epoch seconds")
  (progn
    (should-not (niwa-collaboration-lobby--updated nil))
    (should-not (niwa-collaboration-lobby--updated '(:updated-at "never")))
    (should (= (truncate (float-time (encode-time
                                      (list 14 49 0 15 9 2026 nil -1 nil))))
               (niwa-collaboration-lobby--updated
                '(:updated-at "2026-09-15T00-49-14"))))))

(niwa-deftest niwa-collaboration-lobby--live-sessions
  (:doc "keys live root sessions by session id")
  (let ((buffer (generate-new-buffer " *lobby-live*")))
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (setq-local niwa--session
                        (niwa-collaboration-lobby-test--session "s1")))
          (cl-letf (((symbol-function 'niwa--workspace-sessions)
                     (lambda (_workspace) `(("design" . ,buffer)))))
            (should (equal `(("s1" "design" . ,buffer))
                           (niwa-collaboration-lobby--live-sessions
                            'workspace)))))
      (kill-buffer buffer))))

(niwa-deftest niwa-collaboration-lobby--rows
  (:doc "lists unsaved live sessions first and marks open saved ones")
  (let ((live-buffer (generate-new-buffer " *lobby-live*"))
        (shared-buffer (generate-new-buffer " *lobby-shared*"))
        (s3 (list :session-id "s3")))
    (unwind-protect
        (let ((niwa-collaboration--rooms
               (niwa-test-room-registry
                (list :data-buffer shared-buffer))))
          (with-current-buffer live-buffer
            (setq-local niwa--session
                        (niwa-collaboration-lobby-test--session "fresh")))
          (with-current-buffer shared-buffer
            (setq-local niwa--session
                        (niwa-collaboration-lobby-test--session "s2")))
          (cl-letf (((symbol-function 'niwa--workspace-sessions)
                     (lambda (_workspace)
                       `(("new" . ,live-buffer) ("renamed" . ,shared-buffer))))
                    ((symbol-function 'niwa-artifact-store-dedicated-p)
                     (lambda (_workspace session-id id)
                       (equal (list session-id id) '("s3" "board"))))
                    ((symbol-function
                      'niwa-session-persistence-list-sessions)
                     (lambda (_workspace &optional _cached)
                       `((:save-path "/s2/"
                          :summary (:session-id "s2" :session-name "old"
                                    :updated-at "2026-09-15T00-49-14"
                                    :latest-user-message "hello"))
                         (:save-path "/s3/" :summary ,s3)))))
            (let ((rows (niwa-collaboration-lobby--rows 'workspace)))
              (should (equal '("fresh" "s2" "s3")
                             (mapcar (lambda (row) (plist-get row :id)) rows)))
              (should (equal '(:id "fresh" :name "new" :updated nil
                               :preview nil :live t :shared :json-false)
                             (nth 0 rows)))
              ;; The live name wins over the saved one, and an open
              ;; shared session says so.
              (should (equal "renamed" (plist-get (nth 1 rows) :name)))
              (should (eq t (plist-get (nth 1 rows) :shared)))
              (should (equal "hello" (plist-get (nth 1 rows) :preview)))
              (should (integerp (plist-get (nth 1 rows) :updated)))
              (should (equal '(:id "s3" :name "Untitled" :updated nil
                               :preview nil :live :json-false
                               :shared :json-false)
                             (nth 2 rows))))
            ;; An artifact's conversation is reached from its artifact.
            (setf (niwa-session-dedicated-artifact
                   (buffer-local-value 'niwa--session live-buffer))
                  "board")
            (plist-put s3 :dedicated-artifact "board")
            (should (equal '("s2")
                           (mapcar (lambda (row) (plist-get row :id))
                                   (niwa-collaboration-lobby--rows 'workspace))))))
      (kill-buffer live-buffer)
      (kill-buffer shared-buffer))))

(niwa-deftest niwa-collaboration-lobby-hidden-session
  (:quiet t :doc "dedicated live sessions cannot be opened, renamed or deleted by guessed id")
  (let* ((buffer (generate-new-buffer " *lobby-hidden*"))
         (session (niwa-collaboration-lobby-test--session "hidden"))
         (lobby (list :workspace 'workspace :guests (make-hash-table :test #'eql)))
         reply)
    (unwind-protect
        (progn
          (setf (niwa-session-dedicated-artifact session) "board")
          (with-current-buffer buffer (setq-local niwa--session session))
          (puthash 1 '(:owner t :writable t) (plist-get lobby :guests))
          (cl-letf (((symbol-function 'niwa--workspace-sessions)
                     (lambda (_) `(("hidden" . ,buffer))))
                    ((symbol-function 'niwa-session-persistence-list-sessions)
                     (lambda (&rest _) nil))
                    ((symbol-function 'niwa-collaboration--transport-send)
                     (lambda (_transport _peer frame) (setq reply frame))))
            (should (equal "No such session"
                           (niwa-collaboration-lobby--delete-failure
                            lobby '(:owner t) "hidden")))
            (should (buffer-live-p buffer))
            (should-error (niwa-collaboration-lobby-session-buffer workspace "hidden"))
            (niwa-collaboration-lobby--handle-rename
             lobby 1 '(:reqId 1 :id "hidden" :name "forged"))
            (should (eq :json-false (plist-get reply :ok)))
            (should (equal "hidden" (niwa-session-name session)))))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(niwa-deftest niwa-collaboration-lobby--frame
  (:doc "caps the listing and reports how many rows it left out")
  (let ((niwa-collaboration-lobby--max-sessions 2))
    (cl-letf (((symbol-function 'niwa-collaboration--workspace-key)
               (lambda (lobby) (format "key-%s" (plist-get lobby :workspace)))))
      (let ((frame (niwa-collaboration-lobby--frame
                    '(:workspace w :project "proj") '((:id "a") (:id "b") (:id "c")))))
        (should (equal "lobby" (plist-get frame :t)))
        (should (equal "proj" (plist-get frame :project)))
        (should (equal "key-w" (plist-get frame :workspace)))
        (should (equal [(:id "a") (:id "b")] (plist-get frame :sessions)))
        (should (= 1 (plist-get frame :omitted)))
        ;; Rows travel as a JSON array of objects.
        (should (string-prefix-p "{\"t\":\"lobby\",\"project\":\"proj\",\"workspace\":\"key-w\",\"sessions\":[{"
                                 (json-encode frame)))))))

(niwa-deftest niwa-collaboration-lobby-session-buffer (:quiet t)
  ,test
  (test)
  :doc "uses a live session, restores a listed one, and refuses others"
  (let ((live (generate-new-buffer " *lobby-live*"))
        restored)
    (unwind-protect
        (progn
          (with-current-buffer live
            (setq-local niwa--session
                        (niwa-collaboration-lobby-test--session "s1")))
          (cl-letf (((symbol-function 'niwa--workspace-sessions)
                     (lambda (_workspace) `(("one" . ,live))))
                    ((symbol-function
                      'niwa-session-persistence-list-sessions)
                     (lambda (_workspace &optional _cached)
                       '((:save-path "/sessions/s2/"
                          :summary (:session-id "s2")))))
                    ((symbol-function 'niwa-session-persistence-restore)
                     (lambda (dir _source _override workspace)
                       (setq restored (list dir workspace))
                       'restored-buffer)))
            (should (eq live (niwa-collaboration-lobby-session-buffer 'ws "s1")))
            (should-not restored)
            (should (eq 'restored-buffer (niwa-collaboration-lobby-session-buffer 'ws "s2")))
            (should (equal '("/sessions/s2/" ws) restored))
            ;; An id is a selection among listed sessions, never a path.
            (should-error (niwa-collaboration-lobby-session-buffer 'ws "../../etc"))))
      (kill-buffer live)))
  :doc "opens a session whose same-host holder died, without asking"
  (niwa-collaboration-lobby-test--should-open
   (niwa-collaboration-lobby-test--open-leased
    (niwa-collaboration-lobby-test--holder-record
     (niwa-collaboration-lobby-test--dead-pid))))
  :doc "opens a session whose recorded PID now names another incarnation"
  (let ((reuser (niwa-collaboration-lobby-test--holder)))
    (unwind-protect
        (let ((identity (niwa-collaboration-lobby-test--identity reuser)))
          (niwa-collaboration-lobby-test--should-open
           (niwa-collaboration-lobby-test--open-leased
            (niwa-collaboration-lobby-test--holder-record
             (process-id reuser)
             (niwa-collaboration-lobby-test--other-identity identity)))))
      (delete-process reuser)))
  :doc "inspects without changing a live same-host holder's lease"
  (let ((holder (niwa-collaboration-lobby-test--holder)))
    (unwind-protect
        (let ((identity (niwa-collaboration-lobby-test--identity holder)))
          (niwa-collaboration-lobby-test--should-inspect
           (niwa-collaboration-lobby-test--open-leased
            (niwa-collaboration-lobby-test--holder-record
             (process-id holder) identity))))
      (delete-process holder)))
  :doc "inspects without changing a live holder whose identity proves nothing"
  (let ((holder (niwa-collaboration-lobby-test--holder)))
    (unwind-protect
        (let ((identity (niwa-collaboration-lobby-test--identity holder)))
          (dolist (recorded (list nil "" "garbage" 42 (list identity)
                                  (niwa-collaboration-lobby-test--other-identity
                                   identity "00000000-0000-4000-8000-000000000000")
                                  (concat "not-a-boot-id:"
                                          (cadr (split-string identity ":")))
                                  (concat (car (split-string identity ":"))
                                          ":-5")
                                  (concat (car (split-string identity ":"))
                                          ":")
                                  (upcase identity)
                                  (concat (car (split-string identity ":"))
                                          ":0" (cadr (split-string identity ":")))
                                  (concat identity "x")))
            (ert-info ((format "recorded identity %S" recorded))
              (niwa-collaboration-lobby-test--should-inspect
               (niwa-collaboration-lobby-test--open-leased
                (list :host (niwa-session-durability--host) :uid (user-uid)
                      :pid (process-id holder) :process recorded))))))
      (delete-process holder)))
  :doc "inspects another host's lease even with a dead local PID"
  (niwa-collaboration-lobby-test--should-inspect
   (niwa-collaboration-lobby-test--open-leased
    (plist-put (niwa-collaboration-lobby-test--holder-record
                (niwa-collaboration-lobby-test--dead-pid))
               :host "other-boot/other-machine/pid:[1]")))
  :doc "refuses a view link, leaving even a dead holder's lease untouched"
  (niwa-collaboration-lobby-test--should-refuse
   (niwa-collaboration-lobby-test--open-leased
    (niwa-collaboration-lobby-test--holder-record
     (niwa-collaboration-lobby-test--dead-pid))
    nil '(:name "Viewer"))
   "A view link cannot open sessions")
  :doc "inspects a same-host lease without a usable PID"
  (dolist (pid '(nil "4242" 0 -1 1.5))
    (niwa-collaboration-lobby-test--should-inspect
     (niwa-collaboration-lobby-test--open-leased
      (niwa-collaboration-lobby-test--holder-record pid))))
  :doc "a competing claim wins without being overwritten by lobby restore"
  (let* (competitor
         (outcome
          (niwa-collaboration-lobby-test--open-leased
           (niwa-collaboration-lobby-test--holder-record
            (niwa-collaboration-lobby-test--dead-pid))
           (lambda (directory expected)
             (setq competitor
                   (plist-put (plist-put (plist-put (copy-sequence expected)
                                                   :generation (1+ (plist-get expected :generation)))
                                        :client-id (make-string 64 ?c))
                              :holder (niwa-session-durability--holder)))
             (niwa-session-durability--write-generation directory competitor)))))
    (should (eq t (plist-get (plist-get outcome :reply) :ok)))
    (should-not (plist-get outcome :prompts))
    (should (plist-get outcome :live))
    (should (plist-get outcome :read-only))
    (should (equal competitor (plist-get outcome :head)))))

(niwa-deftest niwa-collaboration-lobby--handle-open
  (:doc "hands writable guests the session room at their own tier")
  (let* ((guests (make-hash-table :test #'eql))
         (lobby (list :transport 'transport :guests guests :workspace 'ws))
         (session (niwa-collaboration-lobby-test--session "s1"))
         (buffer (generate-new-buffer " *lobby-open*"))
         (room '(:link-view "v" :link-full "f" :link-owner "o"))
         sent started)
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (setq-local niwa--session session))
          (puthash 1 '(:name "Viewer") guests)
          (puthash 2 '(:name "Writer" :writable t) guests)
          (puthash 3 '(:name "Owner" :writable t :owner t) guests)
          (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                     (lambda (_transport peer frame)
                       (push (cons peer frame) sent) t))
                    ((symbol-function 'niwa-collaboration-lobby-session-buffer)
                     (lambda (_workspace id)
                       (pcase id
                         ("s1" buffer)
                         ("asks" (signal 'inhibited-interaction nil))
                         (_ (error "No such session")))))
                    ((symbol-function 'niwa-collaboration--start)
                     (lambda (started-session data-buffer)
                       (setq started (list started-session data-buffer))
                       room)))
            (let ((open (lambda (peer id)
                          (setq sent nil)
                          (niwa-collaboration-lobby--handle-open
                           lobby peer (list :reqId 7 :id id))
                          (cdar sent))))
              (should (equal '(:t "open-session" :reqId 7 :ok :json-false
                               :message "A view link cannot open sessions")
                             (funcall open 1 "s1")))
              (should-not started)
              (should (equal '(:t "open-session" :reqId 7 :ok t :link "f")
                             (funcall open 2 "s1")))
              (should (equal (list session buffer) started))
              (should (equal "o" (plist-get (funcall open 3 "s1") :link)))
              ;; Nobody may be at the keyboard to answer a question.
              (should (equal "This session needs a decision in Emacs first"
                             (plist-get (funcall open 3 "asks") :message)))
              (should (string-match-p
                       "could not be opened: No such session"
                       (plist-get (funcall open 3 "gone") :message)))
              (should (eq :json-false (plist-get (funcall open 3 "") :ok)))
              ;; Neither an unknown peer nor a malformed request id is
              ;; answered.
              (should-not (funcall open 9 "s1"))
              (setq sent nil)
              (niwa-collaboration-lobby--handle-open
               lobby 3 '(:reqId "x" :id "s1"))
              (should-not sent))))
      (kill-buffer buffer))))

(niwa-deftest niwa-collaboration-lobby--handle-delete
  (:doc "deletes an owner's session, closing a live one, and relists it")
  (let* ((niwa-dispatcher-lobby-snapshot '(:gateway (:state "ok")))
         (guests (make-hash-table :test #'eql))
         (lobby (list :transport 'transport :guests guests :workspace 'ws
                      :directory default-directory))
         (live (generate-new-buffer " *lobby-delete-live*"))
         (in-use nil)
         (busy nil)
         (saved '((:save-path "/sessions/old/" :summary (:session-id "old"))
                  (:save-path "/sessions/live/" :summary (:session-id "live"))))
         sent deleted stop-reason)
    (unwind-protect
        (progn
          (with-current-buffer live
            (setq-local niwa--session
                        (niwa-collaboration-lobby-test--session "live"))
            (add-hook 'kill-buffer-hook
                      (lambda () (setq stop-reason niwa-collaboration-stop-reason))
                      nil t))
          (puthash 2 '(:name "Writer" :writable t) guests)
          (puthash 3 '(:name "Owner" :writable t :owner t) guests)
          (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                     (lambda (_transport peer frame)
                       (push (cons peer frame) sent) t))
                    ((symbol-function 'niwa--workspace-sessions)
                     (lambda (_workspace)
                       (and (buffer-live-p live) `(("draw" . ,live)))))
                    ((symbol-function 'niwa-turn-busy-p)
                     (lambda (&optional buffer)
                       (should (eq live buffer))
                       busy))
                    ((symbol-function
                      'niwa-session-persistence-list-sessions)
                     (lambda (_workspace &optional _cached) saved))
                    ((symbol-function 'niwa-session-persistence-delete)
                     (lambda (workspace path)
                       (should (eq 'ws workspace))
                       (when (eq in-use 'error) (error "Disk gone"))
                       (unless in-use (push path deleted))))
                    ((symbol-function 'niwa-collaboration-lobby--listings)
                     (lambda (_lobby) '((:t "lobby") (:t "lobby") (:t "lobby")))))
            (let ((delete (lambda (peer id)
                            (setq sent nil)
                            (niwa-collaboration-lobby--handle-delete
                             lobby peer (list :reqId 4 :id id))
                            (plist-get (cdar (last sent)) :message))))
              (should (equal "Only an owner link can delete sessions"
                             (funcall delete 2 "old")))
              ;; A running turn keeps its session.
              (setq busy t)
              (should (equal "draw is still working; stop it first"
                             (funcall delete 3 "live")))
              (should (buffer-live-p live))
              (setq busy nil)
              (should (equal "No such session" (funcall delete 3 "../x")))
              (should (equal "No session named" (funcall delete 3 nil)))
              (setq in-use t)
              (should (equal "The session is still in use elsewhere"
                             (funcall delete 3 "old")))
              (setq in-use 'error)
              (should (equal "Session could not be deleted: Disk gone"
                             (funcall delete 3 "old")))
              (should-not deleted)
              (setq in-use nil)
              (funcall delete 3 "old")
              (should (equal '("/sessions/old/") deleted))
              (should (equal '((3 :t "delete-session" :reqId 4 :ok t))
                             (last sent)))
              ;; Every guest's list drops the deleted row.
              (should (equal '(2 3) (sort (mapcar #'car (butlast sent)) #'<)))
              (should (cl-every (lambda (entry)
                                  (equal "lobby" (plist-get (cdr entry) :t)))
                                (butlast sent)))
              ;; A live session is closed, ending its room, before deletion,
              ;; since its buffer would save it straight back.
              (should-not (funcall delete 3 "live"))
              (should-not (buffer-live-p live))
              (should (eq 'session-deleted stop-reason))
              (should (equal '("/sessions/live/" "/sessions/old/") deleted))
              ;; One never saved is gone with its buffer.
              (setq live (generate-new-buffer " *lobby-delete-unsaved*")
                    saved nil deleted nil)
              (with-current-buffer live
                (setq-local niwa--session
                            (niwa-collaboration-lobby-test--session "live")))
              (should-not (funcall delete 3 "live"))
              (should-not (buffer-live-p live))
              (should-not deleted))))
      (when (buffer-live-p live) (kill-buffer live)))))

(niwa-deftest niwa-collaboration-lobby--on-frame
  (:doc "admits guests, routes lobby frames, and contains failures")
  (let* ((niwa-dispatcher-lobby-snapshot '(:gateway (:state "ok")))
         (niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
         (lobby (list :transport 'transport
                      :directory "/root/"
                      :guests (make-hash-table :test #'eql)
                      :write-token (make-string 16 ?w)
                      :owner-token (make-string 16 ?o)))
         sent routed interaction)
    (puthash "/root/" lobby niwa-collaboration-lobby--lobbies)
    (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
               (lambda (_transport peer frame) (push (cons peer frame) sent) t))
              ((symbol-function 'niwa-collaboration-lobby--listings)
               (lambda (_lobby) '((:t "lobby") (:t "lobby") (:t "lobby"))))
              ((symbol-function 'niwa-model-candidates)
               (lambda () '(("Codex:gpt-6-luna" . provider))))
              ((symbol-function 'niwa-collaboration-lobby--handle-open)
               (lambda (_lobby peer _frame)
                 (setq interaction inhibit-interaction)
                 (push (cons 'open peer) routed)))
              ((symbol-function 'niwa-collaboration--handle-new-session)
               (lambda (room peer _frame)
                 (should (eq lobby room))
                 (push (cons 'new peer) routed)))
              ((symbol-function 'niwa-collaboration-lobby--handle-delete)
               (lambda (_lobby peer _frame)
                 (push (cons 'delete peer) routed)))
              ((symbol-function 'niwa-collaboration-files-handle-list)
               (lambda (_lobby peer _frame root)
                 (push (list 'files peer root) routed)))
              ((symbol-function 'niwa-collaboration-files-handle-get)
               (lambda (_lobby peer _frame root)
                 (push (list 'file-get peer root) routed)))
              ((symbol-function 'niwa-collaboration-files-handle-upload)
               (lambda (_lobby peer _frame root)
                 (push (list 'file-upload peer root) routed)))
              ((symbol-function 'niwa-collaboration-files-handle-remove)
               (lambda (_lobby peer _frame root)
                 (push (list 'file-remove peer root) routed)))
              ((symbol-function 'niwa-collaboration--handle-artifact-get)
               (lambda (_lobby peer _frame) (push (list 'artifact-get peer) routed)))
              ((symbol-function 'niwa-collaboration--handle-artifact-delete)
               (lambda (_lobby peer _frame) (push (list 'artifact-delete peer) routed)))
              ((symbol-function 'niwa-collaboration-discussions-handle)
               (lambda (_lobby peer _frame) (push (list 'discussion peer) routed)))
              ((symbol-function 'niwa-collaboration--handle-store-list)
               (lambda (_lobby peer _frame) (push (list 'store-list peer) routed)))
              ((symbol-function 'niwa-collaboration--handle-store-action)
               (lambda (_lobby peer _frame) (push (list 'store-action peer) routed))))
      ;; A refresh from a peer that never said hello gets nothing.
      (niwa-collaboration-lobby--on-frame "/root/" 1 '(:t "lobby-refresh"))
      (should-not sent)
      (niwa-collaboration-lobby--on-frame
       "/root/" 1
       (list :t "hello" :proto niwa-collaboration--protocol-version
             :name "Phone"
             :writeToken (niwa-collaboration--base64url
                          (make-string 16 ?w))))
      (should (equal '((1 :t "lobby")) sent))
      (should (plist-get (niwa-collaboration--guest lobby 1) :writable))
      (niwa-collaboration-lobby--on-frame "/root/" 1 '(:t "lobby-refresh"))
      (should (= 2 (length sent)))
      ;; Only an owner can create a session here, so only it learns the
      ;; models to create one on.
      (niwa-collaboration-lobby--on-frame
       "/root/" 2
       (list :t "hello" :proto niwa-collaboration--protocol-version
             :name "Owner"
             :writeToken (niwa-collaboration--base64url
                          (make-string 16 ?w))
             :ownerToken (niwa-collaboration--base64url
                          (make-string 16 ?o))))
      (let ((listing (seq-find (lambda (item) (equal (plist-get (cdr item) :t) "lobby")) sent)))
        (should (equal 2 (car listing)))
        (should (equal (system-name) (plist-get (cdr listing) :host)))
        (should (equal ["Codex:gpt-6-luna"] (plist-get (cdr listing) :models)))
        (should (equal (symbol-name (default-toplevel-value 'niwa-permission-mode))
                       (plist-get (cdr listing) :defaultMode))))
      (setq sent nil)
      (niwa-collaboration-lobby--on-frame "/root/" 1 '(:t "open-session"))
      (niwa-collaboration-lobby--on-frame "/root/" 1 '(:t "new-session"))
      (niwa-collaboration-lobby--on-frame "/root/" 1 '(:t "delete-session"))
      (should (equal '((delete . 1) (new . 1) (open . 1)) routed))
      (should (eq t interaction))
      ;; Project file frames reach the files module with the lobby's root.
      (setq routed nil)
      (dolist (type '("files" "file-get" "file-upload" "file-remove"))
        (niwa-collaboration-lobby--on-frame "/root/" 1 (list :t type)))
      (should (equal '((file-remove 1 "/root/") (file-upload 1 "/root/")
                       (file-get 1 "/root/") (files 1 "/root/"))
                     routed))
      ;; The workspace's artifacts are reached by store identity.
      (setq routed nil)
      (dolist (type '("artifact-get" "artifact-delete" "discussion"
                      "store-list" "store-action"))
        (niwa-collaboration-lobby--on-frame "/root/" 1 (list :t type)))
      (should (equal '((store-action 1) (store-list 1) (discussion 1)
                       (artifact-delete 1) (artifact-get 1))
                     routed))
      (setq routed '((new . 1) (open . 1)))
      ;; Another workspace's frames never reach this lobby.
      (niwa-collaboration-lobby--on-frame "/other/" 1 '(:t "open-session"))
      (should (= 2 (length routed)))
      ;; A failing handler warns the host and tells only its sender, and
      ;; the lobby keeps working.
      (setq sent nil)
      (cl-letf (((symbol-function 'niwa-collaboration-lobby--handle-open)
                 (lambda (&rest _) (error "Boom"))))
        (let (captured)
          (niwa-test--with-captured-diagnostics captured
            (niwa-collaboration-lobby--on-frame
             "/root/" 1 '(:t "open-session")))
          (should (string-search "A guest's open-session frame failed: Boom"
                                 captured))))
      (should (equal '((1 :t "notice"
                          :message "The host could not handle this action"))
                     sent))
      (should (eq lobby (gethash "/root/"
                                 niwa-collaboration-lobby--lobbies))))))

(niwa-deftest niwa-collaboration-lobby--on-control
  (:doc "forgets a guest that left")
  (let* ((niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
         (guests (make-hash-table :test #'eql)))
    (puthash "/root/" (list :guests guests)
             niwa-collaboration-lobby--lobbies)
    (puthash 1 '(:name "a") guests)
    (puthash 2 '(:name "b") guests)
    (niwa-collaboration-lobby--on-control "/root/" 'peer-joined 3)
    (cl-letf (((symbol-function 'float-time) (lambda (&optional _) 1234)))
      (niwa-collaboration-lobby--on-control "/root/" 'peer-left 1))
    (let ((lobby (gethash "/root/" niwa-collaboration-lobby--lobbies)))
      (should (= 1234 (plist-get lobby :last-guest-departure)))
      (niwa-collaboration-lobby--on-control "/root/" 'peer-left 99)
      (should (= 1234 (plist-get lobby :last-guest-departure))))
    (should (equal '(2) (hash-table-keys guests)))))

(niwa-deftest niwa-collaboration-lobby--on-state
  (:doc "drops every guest when the relay connection goes down")
  (let* ((niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
         (guests (make-hash-table :test #'eql)))
    (puthash "/root/" (list :guests guests)
             niwa-collaboration-lobby--lobbies)
    (puthash 1 '(:name "a") guests)
    (niwa-collaboration-lobby--on-state "/root/" 'open)
    (should (= 1 (hash-table-count guests)))
    (cl-letf (((symbol-function 'float-time) (lambda (&optional _) 1234)))
      (niwa-collaboration-lobby--on-state "/root/" 'down))
    (let ((lobby (gethash "/root/" niwa-collaboration-lobby--lobbies)))
      (should (= 1234 (plist-get lobby :last-guest-departure)))
      (niwa-collaboration-lobby--on-state "/root/" 'down)
      (should (= 1234 (plist-get lobby :last-guest-departure))))
    (should (= 0 (hash-table-count guests)))))

(niwa-deftest niwa-workspace-for-directory
  (:doc "refuses a directory that does not exist")
  (should-error (niwa-workspace-for-directory
                 "/nonexistent/niwa-lobby/")
                :type 'user-error))

(niwa-deftest niwa-collaboration-lobby-live-p
  (:doc "reports only a live lobby of the given workspace")
  (let ((niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
        (workspace (niwa-workspace--create :root "/root/"))
        (other (niwa-workspace--create :root "/other/")))
    (should-not (niwa-collaboration-lobby-live-p nil))
    (should-not (niwa-collaboration-lobby-live-p workspace))
    (puthash "/root/" (list :project "root") niwa-collaboration-lobby--lobbies)
    (should (niwa-collaboration-lobby-live-p workspace))
    (should-not (niwa-collaboration-lobby-live-p other))))

(niwa-deftest niwa-collaboration-lobby-start
  (:doc "starts one lobby per workspace whose links survive a restart")
  (niwa-collaboration-lobby-test--with-root root
    (let ((niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
          (niwa-collaboration-relay-url "wss://relay.example")
          (kill-emacs-hook nil)
          (workspace (niwa-collaboration-lobby-test--workspace root))
          (sleep-updates 0)
          opened stopped announced)
      (cl-letf (((symbol-function 'niwa-workspace-for-directory)
                 (lambda (_directory) workspace))
                ((symbol-function 'niwa-sleep-update)
                 (lambda () (cl-incf sleep-updates)))
                ((symbol-function 'niwa-collaboration--announce-lobby)
                 (lambda (announced-workspace)
                   (push (and (niwa-collaboration-lobby--find announced-workspace) t)
                         announced)))
                ((symbol-function 'niwa-collaboration--transport-open)
                 (lambda (url _key &rest _callbacks)
                   (push url opened)
                   (list :url url)))
                ((symbol-function 'niwa-collaboration--transport-stop)
                 (lambda (transport) (push transport stopped)))
                ((symbol-function 'niwa-collaboration--transport-send)
                 (lambda (&rest _) t)))
        (let ((lobby (niwa-collaboration-lobby-start root)))
          (should (= 1 sleep-updates))
          (should (numberp (plist-get lobby :started-at)))
          (should-not (plist-get lobby :last-guest-departure))
          (should (eq lobby (niwa-collaboration-lobby--find workspace)))
          (should (equal "Lobby: proj" (plist-get lobby :session-label)))
          (should (equal root (plist-get lobby :directory)))
          (should (string-match-p
                   "\\`https://relay.example/#[A-Za-z0-9_-]+\\."
                   (plist-get lobby :link-owner)))
          (should (equal (list (format "wss://relay.example/r/%s?role=host"
                                       (plist-get lobby :room-id)))
                         opened))
          ;; The workspace's rooms hear that it runs, once it does.
          (should (equal '(t) announced))
          (should (memq #'niwa-collaboration-lobby--stop-all
                        kill-emacs-hook))
          ;; It runs until stopped, so the next Emacs restarts it.
          (should (equal (list root)
                         (niwa-collaboration-lobby--intended)))
          ;; A second start is the same lobby, not a second room.
          (should (eq lobby (niwa-collaboration-lobby-start root)))
          (should (= 1 sleep-updates))
          (should (= 1 (length opened)))
          (niwa-collaboration-lobby--stop lobby 'user-stop)
          (should-not (niwa-collaboration-lobby--find workspace))
          ;; And that it stopped, once it has.
          (should (equal '(nil t) announced))
          (should-not (niwa-collaboration-lobby--intended))
          (should-not kill-emacs-hook)
          ;; Restarting revives the very same links.
          (let ((again (niwa-collaboration-lobby-start root)))
            (should (= 2 sleep-updates))
            (should-not (eq lobby again))
            (should (equal (plist-get lobby :link-owner)
                           (plist-get again :link-owner)))
            (niwa-collaboration-lobby--stop again 'user-stop))
          (should (= 2 (length stopped))))))))

(niwa-deftest niwa-collaboration-lobby--stop
  ()
  ,test
  (test)
  :doc "says goodbye to connected guests except when Emacs exits"
  (niwa-collaboration-lobby-test--with-user-dir
    (let ((niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
          (kill-emacs-hook (list #'niwa-collaboration-lobby--stop-all))
          (workspace (niwa-collaboration-lobby-test--workspace "/root/"))
          sent stopped)
      (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                 (lambda (_transport peer frame)
                   (push (cons peer frame) sent) t))
                ((symbol-function 'niwa-collaboration--transport-stop)
                 (lambda (transport) (push transport stopped))))
        (let ((lobby (niwa-collaboration-lobby-test--lobby workspace)))
          (puthash "/root/" lobby niwa-collaboration-lobby--lobbies)
          (niwa-collaboration-lobby--stop lobby 'user-stop)
          ;; Nobody connected, nobody told.
          (should-not sent)
          (should (equal '(transport) stopped))
          (should-not kill-emacs-hook))
        (let ((lobby (niwa-collaboration-lobby-test--lobby workspace)))
          (puthash 1 '(:name "a") (plist-get lobby :guests))
          (niwa-collaboration-lobby--stop lobby 'rotated)
          (should (equal '((0 :t "bye" :reason "rotated")) sent))
          (setq sent nil)
          ;; Exiting tells nobody: the lobby restarts with the next Emacs.
          (let (announced)
            (cl-letf (((symbol-function 'niwa-collaboration--announce-lobby)
                       (lambda (workspace) (push workspace announced))))
              (niwa-collaboration-lobby--stop lobby 'emacs-exit))
            (should-not announced))
          (should-not sent)))))

  :doc "only an Emacs exit leaves the lobby recorded to restart"
  (niwa-collaboration-lobby-test--with-user-dir
    (let ((niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
          (kill-emacs-hook nil)
          (workspace (niwa-collaboration-lobby-test--workspace "/root/")))
      (cl-letf (((symbol-function 'niwa-collaboration--transport-stop)
                 #'ignore))
        (niwa-collaboration-lobby--set-intended "/root/" t)
        (niwa-collaboration-lobby--stop
         (niwa-collaboration-lobby-test--lobby workspace) 'emacs-exit)
        (should (equal '("/root/") (niwa-collaboration-lobby--intended)))
        (niwa-collaboration-lobby--stop
         (niwa-collaboration-lobby-test--lobby workspace) 'user-stop)
        (should-not (niwa-collaboration-lobby--intended))))))

(niwa-deftest niwa-collaboration-lobby--stop-all
  (:doc "stops every live lobby and keeps them recorded to restart")
  (niwa-collaboration-lobby-test--with-user-dir
    (let ((niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
          (kill-emacs-hook nil)
          stopped)
      (cl-letf (((symbol-function 'niwa-collaboration--transport-stop)
                 (lambda (transport) (push transport stopped))))
        (dolist (root '("/a/" "/b/"))
          (let ((print-length 1))
            (niwa-collaboration-lobby--set-intended root t))
          (puthash root
                   (niwa-collaboration-lobby-test--lobby
                    (niwa-collaboration-lobby-test--workspace root)
                    :transport root)
                   niwa-collaboration-lobby--lobbies))
        (niwa-collaboration-lobby--stop-all)
        (should (= 0 (hash-table-count niwa-collaboration-lobby--lobbies)))
        (should (equal '("/a/" "/b/") (sort stopped #'string<)))
        (should (equal '("/a/" "/b/")
                       (niwa-collaboration-lobby--intended)))))))

(niwa-deftest niwa-collaboration-lobby--status
  (:doc "reports each lobby without its secrets")
  (let ((niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal)))
    (should-not (niwa-collaboration-lobby--status))
    (let ((lobby (niwa-collaboration-lobby-test--lobby
                  (niwa-collaboration-lobby-test--workspace "/root/")
                  :session-label "Lobby: proj")))
      (puthash 1 '(:name "a") (plist-get lobby :guests))
      (puthash "/root/" lobby niwa-collaboration-lobby--lobbies)
      (cl-letf (((symbol-function 'niwa-collaboration--transport-open-p)
                 (lambda (_transport) t)))
        (should (equal "Lobby: proj: relay connected; 1 guest; Keep-awake request: active"
                       (niwa-collaboration-lobby--status)))))))

(niwa-deftest niwa-collaboration-lobby--intent-path
  (:doc "keeps the running lobbies in the user directory")
  (let ((niwa-user-dir "/home/user/.niwa/"))
    (should (equal "/home/user/.niwa/lobbies.eld"
                   (niwa-collaboration-lobby--intent-path)))))

(niwa-deftest niwa-collaboration-lobby--intended
  (:doc "reads the recorded roots and ignores a damaged record")
  (niwa-collaboration-lobby-test--with-user-dir
    (let ((path (niwa-collaboration-lobby--intent-path)))
      (should-not (niwa-collaboration-lobby--intended))
      (with-temp-file path (insert "(\"/a/\" 7 \"/b/\")"))
      (should (equal '("/a/" "/b/") (niwa-collaboration-lobby--intended)))
      (with-temp-file path (insert "(\"/a/\""))
      (should-not (niwa-collaboration-lobby--intended))
      (with-temp-file path (insert "(\"/a/\" . \"/b/\")"))
      (should-not (niwa-collaboration-lobby--intended)))))

(niwa-deftest niwa-collaboration-lobby--set-intended
  ()
  ,test
  (test)
  :doc "adds each root once and removes the record with the last one"
  (niwa-collaboration-lobby-test--with-user-dir
    (let ((path (niwa-collaboration-lobby--intent-path)))
      (niwa-collaboration-lobby--set-intended "/a/" t)
      (niwa-collaboration-lobby--set-intended "/b/" t)
      (niwa-collaboration-lobby--set-intended "/a/" t)
      (should (equal '("/a/" "/b/") (niwa-collaboration-lobby--intended)))
      (niwa-collaboration-lobby--set-intended "/a/" nil)
      (should (equal '("/b/") (niwa-collaboration-lobby--intended)))
      (niwa-collaboration-lobby--set-intended "/b/" nil)
      (should-not (file-exists-p path))
      ;; Forgetting what was never recorded writes nothing.
      (niwa-collaboration-lobby--set-intended "/c/" nil)
      (should-not (file-exists-p path))))

  :doc "reports a record it cannot write instead of failing the lobby"
  (niwa-collaboration-lobby-test--with-user-dir
    (let ((niwa-user-dir (file-name-concat niwa-user-dir "blocked/"))
          captured)
      ;; A file where the directory should be makes the write fail.
      (with-temp-file (directory-file-name niwa-user-dir))
      (niwa-test--with-captured-diagnostics captured
        (niwa-collaboration-lobby--set-intended "/a/" t))
      (should (string-match-p "Could not record the lobby of /a/" captured))
      (should-not (niwa-collaboration-lobby--intended)))))

(niwa-deftest niwa-collaboration-lobby-restore
  ()
  ,test
  (test)
  :doc "restarts each recorded lobby and reports one that fails"
  (niwa-collaboration-lobby-test--with-root root
    (let ((broken (file-name-as-directory
                   (file-name-concat root "broken")))
          started captured)
      (make-directory broken)
      (niwa-collaboration-lobby--set-intended broken t)
      (niwa-collaboration-lobby--set-intended root t)
      (cl-letf (((symbol-function 'niwa-collaboration-lobby-start)
                 (lambda (directory)
                   (push directory started)
                   (when (equal directory broken)
                     (user-error "No niwa workspace at %s" directory)))))
        (niwa-test--with-captured-diagnostics captured
          (niwa-collaboration-lobby-restore)))
      (should (equal (list root broken) started))
      (should (string-match-p
               (regexp-quote (format "Lobby of %s not restarted" broken))
               captured))
      ;; A failed restart is retried with the next Emacs.
      (should (equal (list broken root)
                     (niwa-collaboration-lobby--intended)))))

  :doc "an unavailable remote root cannot prompt or prevent later lobbies from restarting"
  (niwa-collaboration-lobby-test--with-root root
    (let ((remote "/ssh:unavailable:/project/")
          started captured
          (directory-p (symbol-function 'file-directory-p)))
      (niwa-collaboration-lobby--set-intended remote t)
      (niwa-collaboration-lobby--set-intended root t)
      (cl-letf (((symbol-function 'file-directory-p)
                 (lambda (directory)
                   (if (equal directory remote)
                       (progn
                         (should inhibit-interaction)
                         (signal 'inhibited-interaction '("Remote authentication needed")))
                     (funcall directory-p directory))))
                ((symbol-function 'niwa-collaboration-lobby-start)
                 (lambda (directory) (push directory started))))
        (niwa-test--with-captured-diagnostics captured
          (niwa-collaboration-lobby-restore)))
      (should (equal (list root) started))
      (should (string-match-p "not restarted" captured))
      (should (equal (list remote root) (niwa-collaboration-lobby--intended)))))

  :doc "forgets a lobby whose directory is gone"
  (niwa-collaboration-lobby-test--with-root root
    (let ((gone (file-name-as-directory (file-name-concat root "gone")))
          started captured)
      (niwa-collaboration-lobby--set-intended gone t)
      (cl-letf (((symbol-function 'niwa-collaboration-lobby-start)
                 (lambda (directory) (push directory started))))
        (niwa-test--with-captured-diagnostics captured
          (niwa-collaboration-lobby-restore)))
      (should-not started)
      (should (string-match-p "forgotten" captured))
      (should-not (niwa-collaboration-lobby--intended)))))

(niwa-deftest niwa-collaboration-lobby-stop
  ()
  ,test
  (test)
  :doc "stops the running lobby so it does not restart with Emacs"
  (niwa-collaboration-lobby-test--with-root root
    (let ((niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
          (niwa-collaboration-relay-url "wss://relay.example")
          (kill-emacs-hook nil)
          (workspace (niwa-collaboration-lobby-test--workspace root)))
      (cl-letf (((symbol-function 'niwa-workspace)
                 (lambda (&optional _buffer) workspace))
                ((symbol-function 'niwa-workspace-for-directory)
                 (lambda (_directory) workspace))
                ((symbol-function 'niwa-collaboration--transport-open)
                 (lambda (url &rest _) (list :url url)))
                ((symbol-function 'niwa-collaboration--transport-stop)
                 #'ignore))
        (niwa-collaboration-lobby-start root)
        (niwa-test--with-captured-messages nil
          (niwa-collaboration-lobby-stop))
        (should-not (niwa-collaboration-lobby--find workspace))
        (should-not (niwa-collaboration-lobby--intended)))))

  :doc "ends the retries of a lobby that failed to restart"
  (niwa-collaboration-lobby-test--with-root root
    (let ((niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
          (workspace (niwa-collaboration-lobby-test--workspace root))
          captured)
      (niwa-collaboration-lobby--set-intended root t)
      (cl-letf (((symbol-function 'niwa-workspace)
                 (lambda (&optional _buffer) workspace)))
        (niwa-test--with-captured-messages captured
          (niwa-collaboration-lobby-stop)))
      (should (string-match-p "no lobby is running" captured))
      (should-not (niwa-collaboration-lobby--intended)))))

(niwa-deftest niwa-collaboration-lobby-rotate
  (:doc "replaces stored credentials and restarts a running lobby")
  (niwa-collaboration-lobby-test--with-root root
    (let ((niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
          (niwa-collaboration-relay-url "wss://relay.example")
          (kill-emacs-hook nil)
          (workspace (niwa-collaboration-lobby-test--workspace root))
          presented opened)
      (cl-letf (((symbol-function 'niwa-workspace)
                 (lambda (&optional _buffer) workspace))
                ((symbol-function 'niwa-workspace-for-directory)
                 (lambda (_directory) workspace))
                ((symbol-function 'niwa-collaboration--transport-open)
                 (lambda (url &rest _) (push url opened) (list :url url)))
                ((symbol-function 'niwa-collaboration--transport-stop)
                 #'ignore)
                ((symbol-function 'niwa-collaboration-share-present)
                 (lambda (lobby) (push lobby presented))))
        (let ((before (niwa-collaboration-lobby--credentials workspace)))
          (niwa-test--with-captured-messages nil
            (niwa-collaboration-lobby-rotate))
          (should-not presented)
          (should-not (equal before (niwa-collaboration-lobby--credentials
                                     workspace))))
        (let* ((running (niwa-collaboration-lobby-start root))
               (old-link (plist-get running :link-owner)))
          (niwa-collaboration-lobby-rotate)
          (should (= 1 (length presented)))
          (should-not (eq running (car presented)))
          (should-not (equal old-link (plist-get (car presented) :link-owner)))
          (should (= 2 (length opened)))
          (niwa-collaboration-lobby--stop (car presented) 'user-stop))))))

(defmacro niwa-collaboration-lobby-test--with-stubbed-transport (&rest body)
  "Run BODY with lobby transports that record stops instead of closing.
The list of stopped transports is bound to `stopped'."
  (declare (indent 0))
  `(let (stopped)
     (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                (lambda (&rest _) t))
               ((symbol-function 'niwa-collaboration--transport-stop)
                (lambda (transport) (push transport stopped)))
               ((symbol-function 'niwa-collaboration--transport-open-p)
                (lambda (transport) (eq transport 'transport)))
               ((symbol-function 'niwa-collaboration-presence-publish)
                #'ignore)
               ((symbol-function 'niwa-collaboration-share-dismiss)
                #'ignore))
       ,@body)))

(niwa-deftest niwa-collaboration-lobby-shares
  (:doc "lists running lobbies, then recorded ones that are not running, without links")
  (niwa-collaboration-lobby-test--with-user-dir
    (niwa-collaboration-lobby-test--with-stubbed-transport
      (let* ((niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
             (workspace (niwa-collaboration-lobby-test--workspace "/root/"))
             (lobby (niwa-collaboration-lobby-test--lobby workspace)))
        (should-not (niwa-collaboration-lobby-shares))
        (puthash 1 (list :name "Phone") (plist-get lobby :guests))
        (puthash 2 (list :name "Laptop") (plist-get lobby :guests))
        (puthash "/root/" lobby niwa-collaboration-lobby--lobbies)
        (niwa-collaboration-lobby--set-intended "/root/" t)
        (niwa-collaboration-lobby--set-intended "/srv/excal/" t)
        (let ((shares (niwa-collaboration-lobby-shares)))
          (should (equal (list (list :kind 'lobby :label "proj" :guests 2
                                     :connected t :directory "/root/")
                               (list :kind 'recorded-lobby :label "excal"
                                     :guests 0 :connected nil
                                     :directory "/srv/excal/"))
                         shares))
          (should-not (string-search "link" (format "%S" shares))))))))

(niwa-deftest niwa-collaboration-lobby-show-directory
  (:doc "shows a running lobby and restarts a recorded one only when asked")
  (niwa-collaboration-lobby-test--with-user-dir
    (let* ((niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
           (workspace (niwa-collaboration-lobby-test--workspace "/root/"))
           (lobby (niwa-collaboration-lobby-test--lobby workspace))
           presented started)
      (cl-letf (((symbol-function 'niwa-collaboration-share-present)
                 (lambda (shown) (push shown presented)))
                ((symbol-function 'niwa-collaboration-lobby-start)
                 (lambda (root) (push root started) lobby)))
        (puthash "/root/" lobby niwa-collaboration-lobby--lobbies)
        (niwa-collaboration-lobby-show-directory "/root/")
        (should (equal (list lobby) presented))
        (clrhash niwa-collaboration-lobby--lobbies)
        ;; Stopped meanwhile: never restarted behind the user's back.
        (should-error (niwa-collaboration-lobby-show-directory "/root/")
                      :type 'user-error)
        ;; Restart needs the recording, which is the earlier consent.
        (should-error (niwa-collaboration-lobby-show-directory "/root/" t)
                      :type 'user-error)
        (should-not started)
        (niwa-collaboration-lobby--set-intended "/root/" t)
        (niwa-collaboration-lobby-show-directory "/root/" t)
        (should (equal '("/root/") started))
        (should (equal (list lobby lobby) presented))))))

(niwa-deftest niwa-collaboration-lobby-stop-directory
  (:doc "stops a running lobby and forgets a recorded one, so neither restarts")
  (niwa-collaboration-lobby-test--with-user-dir
    (niwa-collaboration-lobby-test--with-stubbed-transport
      (let* ((niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
             (workspace (niwa-collaboration-lobby-test--workspace "/root/"))
             (lobby (niwa-collaboration-lobby-test--lobby workspace))
             messages)
        (puthash "/root/" lobby niwa-collaboration-lobby--lobbies)
        (niwa-collaboration-lobby--set-intended "/root/" t)
        (niwa-collaboration-lobby--set-intended "/srv/excal/" t)
        (niwa-test--with-captured-messages messages
          (niwa-collaboration-lobby-stop-directory "/root/")
          (niwa-collaboration-lobby-stop-directory "/srv/excal/"))
        (should (equal '(transport) stopped))
        (should (zerop (hash-table-count niwa-collaboration-lobby--lobbies)))
        (should-not (niwa-collaboration-lobby--intended))
        (should (string-match-p "lobby stopped for proj" messages))
        (should (string-match-p "/srv/excal/ no longer restarts" messages))))))

(niwa-deftest niwa-collaboration-lobby-stop-every
  (:doc "stops every running lobby and forgets recorded ones, counting both")
  (niwa-collaboration-lobby-test--with-user-dir
    (niwa-collaboration-lobby-test--with-stubbed-transport
      (let* ((niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
             (workspace (niwa-collaboration-lobby-test--workspace "/root/"))
             (lobby (niwa-collaboration-lobby-test--lobby workspace)))
        (should (zerop (niwa-collaboration-lobby-stop-every)))
        (puthash "/root/" lobby niwa-collaboration-lobby--lobbies)
        (niwa-collaboration-lobby--set-intended "/root/" t)
        (niwa-collaboration-lobby--set-intended "/srv/excal/" t)
        (should (= 2 (niwa-collaboration-lobby-stop-every)))
        (should (equal '(transport) stopped))
        (should (zerop (hash-table-count niwa-collaboration-lobby--lobbies)))
        (should-not (niwa-collaboration-lobby--intended))
        (should-not (niwa-collaboration-lobby-shares))))))

(defmacro niwa-collaboration-lobby-test--with-relay (&rest body)
  "Start a lobby and run BODY with the relay frame and lifecycle callbacks."
  (declare (indent 0))
  `(niwa-collaboration-lobby-test--with-root root
     (let ((workspace (niwa-collaboration-lobby-test--workspace root))
           (niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
           (niwa-collaboration-relay-url "wss://relay.example")
           (kill-emacs-hook nil) callbacks controls replies recipients lobby)
       (cl-letf (((symbol-function 'niwa-workspace) (lambda (&optional _) workspace))
                 ((symbol-function 'niwa-collaboration--transport-open)
                  (lambda (_url _key &rest options) (setq callbacks options) 'relay))
                 ((symbol-function 'niwa-collaboration--transport-control)
                  (lambda (_transport frame) (push frame controls)))
                 ((symbol-function 'niwa-collaboration--transport-send)
                  (lambda (_transport peer frame) (push peer recipients) (push frame replies)))
                 ((symbol-function 'niwa-collaboration--transport-stop) #'ignore))
         (setq lobby (niwa-collaboration-lobby-start root))
         (cl-flet* ((send (peer frame) (funcall (plist-get callbacks :on-frame) peer frame))
                    (hello (peer id tier &rest fields)
                      (send peer (cl-list* :t "hello" :proto niwa-collaboration--protocol-version
                                       :guestId id :writeToken (unless (eq tier 'view)
                                                                 (niwa-collaboration--base64url
                                                                  (plist-get lobby :write-token)))
                                       :ownerToken (when (eq tier 'owner)
                                                     (niwa-collaboration--base64url
                                                      (plist-get lobby :owner-token))) fields))))
           ,@body)))))

(niwa-deftest niwa-collaboration-lobby/host-scope
  (:doc "only admitted host owners can list or open recorded workspaces")
  (niwa-collaboration-lobby-test--with-relay
    (let ((niwa-collaboration-host--room nil)
          (niwa-collaboration-host-display-name "Phone host")
          (workspace-callbacks callbacks)
          (workspace-link (plist-get lobby :link-owner))
          (process-environment (copy-sequence process-environment)))
      (setenv "XDG_STATE_HOME" (file-name-concat niwa-user-dir "state"))
      (unwind-protect
          (let* ((host-link (niwa-collaboration-host-link))
                 (secret (niwa-collaboration--base64url-decode
                          (car (last (split-string host-link "[.]")))))
                 (host-callbacks callbacks)
                 (open (list :t "host-open" :reqId 8 :id root)))
            (should (= #o600 (file-modes (file-name-concat niwa-user-dir "host-link"))))
            (setq callbacks workspace-callbacks)
            (hello 1 "workspace-owner" 'owner)
            (should (equal "Phone host"
                           (plist-get (seq-find (lambda (f) (equal (plist-get f :t) "lobby")) replies) :host)))
            (setq replies nil)
            (send 1 '(:t "host-refresh"))
            (send 1 open)
            (should-not replies)
            ;; Simulate an exit: the workspace is still in the restore list.
            (niwa-collaboration-lobby--stop lobby 'emacs-exit)
            (setq callbacks host-callbacks)
            (send 1 (list :t "hello" :proto niwa-collaboration--protocol-version
                          :writeToken (niwa-collaboration--base64url (substring secret 32 48))))
            (should (equal "host-owner-required" (plist-get (car replies) :code)))
            (setq replies nil)
            (send 1 open)
            (should-not replies)
            (should-not (niwa-collaboration-lobby-live-p workspace))
            (dolist (peer '(1 2))
              (send peer (list :t "hello" :proto niwa-collaboration--protocol-version
                               :writeToken (niwa-collaboration--base64url (substring secret 32 48))
                               :ownerToken (niwa-collaboration--base64url (substring secret 48)))))
            (let* ((listing (seq-find (lambda (frame) (equal (plist-get frame :t) "host-overview")) replies))
                   (projects (plist-get listing :projects)))
              (should (equal "Phone host" (plist-get listing :host)))
              (should (= (length projects) 1))
              (should (equal root (plist-get (aref projects 0) :id)))
              (should (eq :json-false (plist-get (aref projects 0) :running)))
              (should-not (string-search workspace-link (json-encode listing))))
            (setq replies nil recipients nil)
            (send 2 open)
            (should (equal '(2) recipients))
            (should (eq t (plist-get (car replies) :ok)))
            (should (equal workspace-link (plist-get (car replies) :link)))
            (should (niwa-collaboration-lobby-live-p workspace))
            (setq callbacks host-callbacks)
            (let* ((notice (niwa-notice-store-add root 'notify "Review here" "review"))
                   (id (plist-get notice :id)))
              (setq replies nil recipients nil)
              (send 2 (list :t "notice-action" :reqId 10 :action "open"
                            :workspace root :id id :cause "review"))
              (should (equal '(2 2) recipients))
              (should (equal workspace-link (plist-get (cadr replies) :link)))
              (should (plist-get (car (niwa-notice-store-list root)) :seen-at)))
            (let ((record (file-name-concat niwa-user-dir "lobbies.eld")))
              (with-temp-file record (insert "("))
              (should-error (niwa-collaboration-lobby-stop-directory root) :type 'user-error)
              (should (niwa-collaboration-lobby-live-p workspace))
              (niwa--write-private-data-file record (list root)))
            (niwa-collaboration-lobby-stop-directory root)
            (setq replies nil)
            (send 2 '(:t "host-refresh"))
            (should (equal [] (plist-get (seq-find (lambda (frame) (equal (plist-get frame :t) "host-overview")) replies) :projects)))
            (send 2 open)
            (should (eq :json-false (plist-get (car replies) :ok)))
            (should-not (niwa-collaboration-lobby-live-p workspace))
            (let ((rotated-lobby (progn (niwa-collaboration-lobby-rotate)
                                        (niwa-collaboration-lobby-start root))))
              (should-not (equal workspace-link (plist-get rotated-lobby :link-owner)))
              (should (equal host-link (niwa-collaboration-host-link)))
              (niwa-collaboration-host-rotate)
              (should-not (equal host-link (niwa-collaboration-host-link)))
              (should (eq rotated-lobby (niwa-collaboration-lobby-start root)))
              (let ((rotated-host-link (niwa-collaboration-host-link)))
                (niwa-collaboration-host-stop)
                (niwa-collaboration-lobby-restore)
                (should-not niwa-collaboration-host--room)
                (should (equal rotated-host-link (niwa-collaboration-host-link)))
                (niwa-collaboration-host--close "test exit")
                (niwa-collaboration-lobby-restore)
                (should (equal rotated-host-link (plist-get niwa-collaboration-host--room :link-owner))))))
        (niwa-collaboration-host-stop)))))

(niwa-deftest niwa-collaboration-host/clone-project
  (:doc "a host owner can clone public HTTPS and open the new lobby privately")
  (niwa-collaboration-lobby-test--with-relay
    (skip-unless (seq-every-p #'executable-find '("git" "openssl" "python3")))
    (let* ((niwa-collaboration-host--room nil)
           (niwa-collaboration-host-projects-root nil)
           (niwa-forge-instances nil)
           (niwa-propose-workspace-repositories nil)
           (workspace-callbacks callbacks)
           (forge (make-temp-file (file-name-concat niwa-user-dir "forge-") t))
           (projects (make-temp-file (file-name-concat niwa-user-dir "projects-") t))
           (checkout (file-name-concat projects "public"))
           (private (file-name-concat projects "private"))
           (workspace-function (symbol-function 'niwa-workspace))
           (git (executable-find "git"))
           (wrapper (file-name-concat forge "git"))
           (exec-path (cons forge exec-path))
           (process-environment (copy-sequence process-environment))
           (output (generate-new-buffer " *fixture forge*"))
           (server (make-process
                    :name "fixture-forge" :buffer output :noquery t
                    :command (list (executable-find "python3")
                                   (file-name-concat niwa-test--worktree-root
                                                     "test/fixtures/clone-forge.py") forge))))
      (unwind-protect
          (progn
            (with-timeout (10 (ert-fail "HTTPS fixture did not start"))
              (while (and (process-live-p server)
                          (not (with-current-buffer output (search-backward "\n" nil t))))
                (accept-process-output server 0.02)
                (with-current-buffer output (goto-char (point-max)))))
            (let* ((port (with-current-buffer output (string-to-number (buffer-string))))
                   (origin (format "https://127.0.0.1:%s/owner/" port))
                   (url (concat origin "public.git"))
                   (clone (list :t "host-clone" :reqId 8 :url url))
                   (host-link (niwa-collaboration-host-link))
                   (host-callbacks callbacks)
                   (secret (niwa-collaboration--base64url-decode
                            (car (last (split-string host-link "[.]"))))))
              (should (> port 0))
              (setq niwa-forge-instances
                    `(("fixture" . (:kind gitlab :base-url ,(format "https://127.0.0.1:%s" port)
                                     :owner-credential (:host "fake-forge" :user "owner")))))
              (with-temp-file (file-name-concat niwa-user-dir "host-project-instructions.md")
                (insert "The host instructions.\n"))
              (with-temp-file wrapper
                (insert (format (concat "#!/bin/sh\nprintf '%%s\\n' \"$@\" >> '%s'\n"
                                        "exec '%s' -c 'http.sslCAInfo=%s' \"$@\"\n")
                                (file-name-concat forge "git-argv") git
                                (file-name-concat forge "cert.pem"))))
              (set-file-modes wrapper #o700)
              (setq callbacks workspace-callbacks)
              (hello 1 "workspace-owner" 'owner)
              (setq replies nil)
              (send 1 clone)
              (should-not replies)
              (setq callbacks host-callbacks)
              (dolist (peer '(1 2))
                (send peer (list :t "hello" :proto niwa-collaboration--protocol-version
                                 :writeToken (niwa-collaboration--base64url (substring secret 32 48))
                                 :ownerToken (niwa-collaboration--base64url (substring secret 48)))))
              (should-not (eq t (plist-get (seq-find (lambda (frame) (equal (plist-get frame :t) "host-overview")) replies) :cloneEnabled)))
              (setq replies nil recipients nil)
              (send 1 clone)
              (should (equal "failed" (plist-get (car replies) :status)))
              (setq niwa-collaboration-host-projects-root projects)
              (send 1 '(:t "host-refresh"))
              (should (eq t (plist-get (seq-find (lambda (frame) (equal (plist-get frame :t) "host-overview")) replies) :cloneEnabled)))
              (cl-letf (((symbol-function 'niwa-workspace)
                         (lambda (&optional buffer)
                           (if (or (file-equal-p default-directory checkout)
                                   (file-equal-p default-directory private))
                               (niwa-collaboration-lobby-test--workspace
                                (file-name-as-directory default-directory))
                             (funcall workspace-function buffer)))))
                (setq replies nil recipients nil)
                (setenv "GIT_CONFIG_COUNT" "1")
                (setenv "GIT_CONFIG_KEY_0" "http.extraHeader")
                (setenv "GIT_CONFIG_VALUE_0" "Authorization: Basic not-for-the-forge")
                (send 1 clone)
                (should (equal "pending" (plist-get (car replies) :status)))
                (with-timeout (10 (ert-fail replies))
                  (while (equal "pending" (plist-get (car replies) :status))
                    (accept-process-output nil 0.02)))
                (should (equal '(1 1) recipients))
                (should (equal "done" (plist-get (car replies) :status)))
                (should (niwa-collaboration-lobby-live-p (niwa-workspace-for-directory checkout)))
                (should (equal (plist-get (car replies) :link)
                               (plist-get (niwa-collaboration-lobby-start checkout) :link-owner)))
                (should (member (file-name-as-directory checkout)
                                (niwa-collaboration-lobby--intended)))
                (should (file-exists-p (file-name-concat checkout "README")))
                (with-temp-buffer
                  (insert-file-contents (file-name-concat checkout ".git/config"))
                  (should (search-forward url nil t))
                  (should-not (search-forward "not-for-the-forge" nil t)))
              (dolist (case `((,url . "already exists")
                              ("http://127.0.0.1/repo.git" . "HTTPS")
                              ("https://name@127.0.0.1/repo.git" . "HTTPS")
                              (,(concat origin "..") . "HTTPS")
                              (,(concat origin "private.git") . "access")
                              (,(concat origin "redirect.git") . "redirect")
                              (,(concat origin "missing.git") . "not found")))
                (setq callbacks host-callbacks replies nil)
                (send 1 (list :t "host-clone" :reqId 9 :url (car case)))
                (with-timeout (10 (ert-fail replies))
                  (while (equal "pending" (plist-get (car replies) :status))
                    (accept-process-output nil 0.02)))
                (should (equal "failed" (plist-get (car replies) :status)))
                (should (string-search (cdr case) (plist-get (car replies) :message)))
                (should (equal '("public") (directory-files projects nil directory-files-no-dot-files-regexp))))
              (with-temp-buffer
                (insert-file-contents (file-name-concat forge "git-argv"))
                (should (= 1 (how-many "^clone$"))))
              (should (equal '("fixture" . "owner/public")
                             (niwa-propose-workspace-repository checkout)))
              (should (equal "The host instructions.\n"
                             (with-temp-buffer
                               (insert-file-contents (file-name-concat checkout "AGENTS.local.md"))
                               (buffer-string))))
              (make-directory (file-name-concat checkout ".xdg") t)
              (with-temp-file (file-name-concat checkout ".xdg/login") (insert "local state"))
              (let ((default-directory (file-name-as-directory checkout)))
                (should (zerop (process-file git nil nil nil "add" "-A")))
                (with-temp-buffer
                  (should (zerop (process-file git nil t nil "diff" "--cached" "--name-only")))
                  (should (string-empty-p (buffer-string)))))
              (let ((auth-sources (list (file-name-concat forge "authinfo"))))
                (with-temp-file (car auth-sources)
                  (insert "machine fake-forge login owner port https password glpat-fixture_token\n"))
                (set-file-modes (car auth-sources) #o600)
                (setq replies nil recipients nil)
                (send 1 (list :t "host-clone" :reqId 10 :url (concat origin "private.git")))
                (with-timeout (10 (ert-fail replies))
                  (while (equal "pending" (plist-get (car replies) :status))
                    (accept-process-output nil 0.02)))
                (should (equal '(1 1) recipients))
                (unless (equal "done" (plist-get (car replies) :status))
                  (ert-fail (list replies (with-current-buffer output (buffer-string)))))
                (should (equal '("fixture" . "owner/private")
                               (niwa-propose-workspace-repository private)))
                (should-not (file-exists-p (file-name-concat private ".git/shallow")))
                (with-temp-buffer
                  (insert-file-contents (file-name-concat private ".git/config"))
                  (should (search-forward (concat origin "private.git") nil t))
                  (goto-char (point-min))
                  (should-not (re-search-forward (regexp-opt '("Authorization" "glpat-" "extraHeader")) nil t)))))))
        (niwa-collaboration-host-stop)
        (delete-process server)
        (kill-buffer output)))))

(niwa-deftest niwa-collaboration-host/owner-devices
  (:doc "only validated host owners can send typed requests to the local gateway")
  (niwa-collaboration-lobby-test--with-relay
    (let* ((niwa-collaboration-host--room nil)
           (process-environment (copy-sequence process-environment))
           (workspace-callbacks callbacks)
           (path (file-name-concat niwa-user-dir "e05.sock"))
           (request '(:t "owner-device" :reqId 8 :request (:action "state")))
           (bootstrap (list :action "bootstrap" :key (make-string 87 ?A)
                            :challenge (make-string 43 ?B) :proof (make-string 43 ?C)))
           (approval '(:kind "approval" :repository "octo/project"))
           (prepared "{\"payload\":\"canonical approval\"}")
           (signature (list :action "submit-sign" :payload "canonical approval"
                            :signer (make-string 87 ?A) :proof (make-string 86 ?B)))
           (body "{\"host\":\"A-gateway\",\"devices\":[],\"pending\":[]}")
           (failure "{\"error\":{\"type\":\"bootstrap_refused\",\"message\":\"Internal detail\"}}")
           calls connections
           (gateway
            (make-network-process
             :name "e05-gateway" :family 'local :service path :server t :noquery t
             :coding 'utf-8-unix :sentinel #'ignore
             :log (lambda (_server peer _message) (push peer connections))
             :filter (lambda (peer packet)
                       (let ((input (concat (process-get peer 'input) packet)))
                         (process-put peer 'input input)
                         (when-let* ((response
                                      (cond ((string-suffix-p "{\"action\":\"state\"}" input) body)
                                            ((string-suffix-p (json-serialize bootstrap) input) failure)
                                            ((string-suffix-p (json-serialize signature) input) "{}")
                                            ((string-suffix-p
                                              (json-serialize (list :action "prepare-sign" :payload approval)) input)
                                             prepared))))
                           (push input calls)
                           (process-send-string
                            peer (format "HTTP/1.1 %s\r\nContent-Length: %d\r\n\r\n%s"
                                         (if (eq response failure) "403 Forbidden" "200 OK")
                                         (length response) response))))))))
      (setenv "NIWA_OWNER_DEVICE_SOCKET" path)
      (unwind-protect
          (let* ((host (niwa-collaboration-host-start))
                 (host-callbacks callbacks)
                 (hello (list :t "hello" :proto niwa-collaboration--protocol-version
                              :writeToken (niwa-collaboration--base64url
                                           (plist-get host :write-token)))))
            (setq callbacks workspace-callbacks)
            (hello 1 "workspace-owner" 'owner)
            (setq replies nil)
            (send 1 request)
            (should-not replies)
            (setq callbacks host-callbacks)
            (send 1 hello)
            (should (equal "host-owner-required" (plist-get (car replies) :code)))
            (setq replies nil)
            (send 1 (list :t "owner-device" :reqId 7 :request bootstrap))
            (should-not replies)
            (send 2 (append hello (list :ownerToken (niwa-collaboration--base64url
                                                    (plist-get host :owner-token)))))
            (should (seq-some (lambda (reply) (eq t (plist-get reply :ownerDevices))) replies))
            (setq replies nil recipients nil)
            (send 2 '(:t "owner-device" :reqId 9 :request (:action "state" :code "no secrets")))
            (should (eq :json-false (plist-get (car replies) :ok)))
            (should-not calls)
            (setq replies nil recipients nil)
            (send 2 request)
            (let ((deadline (+ (float-time) 5)))
              (while (and (not replies) (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (should (equal '(2) recipients))
            (should (equal 8 (plist-get (car replies) :reqId)))
            (should (eq t (plist-get (car replies) :ok)))
            (should (equal body (json-serialize (plist-get (car replies) :result))))
            (should (= 1 (length calls)))
            (should (string-prefix-p "POST /v1/owner/device HTTP/1.1\r\n" (car calls)))
            (setq replies nil recipients nil)
            (send 2 (list :t "owner-device" :reqId 10 :request bootstrap))
            (let ((deadline (+ (float-time) 5)))
              (while (and (not replies) (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (should (= 2 (length calls)))
            (should (equal '(2) recipients))
            (should (equal 10 (plist-get (car replies) :reqId)))
            (should (eq :json-false (plist-get (car replies) :ok)))
            (should (string-match-p "fresh code" (plist-get (car replies) :message)))
            (setq replies nil recipients nil)
            (send 1 (list :t "owner-device" :reqId 11 :request signature))
            (should-not replies)
            (should-not (niwa-collaboration-host-offer-approval 1 approval))
            (should (niwa-collaboration-host-offer-approval 2 approval))
            (let ((deadline (+ (float-time) 5)))
              (while (and (not replies) (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (should (equal '(2) recipients))
            (should (equal "owner-approval" (plist-get (car replies) :t)))
            (should (equal "canonical approval" (plist-get (car replies) :payload)))
            (setq replies nil recipients nil)
            (send 2 (list :t "owner-device" :reqId 12 :request signature))
            (let ((deadline (+ (float-time) 5)))
              (while (and (not replies) (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (should (equal '(2) recipients))
            (should (equal 12 (plist-get (car replies) :reqId)))
            (should (eq t (plist-get (car replies) :ok)))
            (should (= 4 (length calls))))
        (niwa-collaboration-host-stop)
        (mapc #'delete-process connections)
        (delete-process gateway)))))

(niwa-deftest niwa-collaboration-host-start
  (:doc "restart preserves malformed credentials and tells the owner how to recover")
  (niwa-collaboration-lobby-test--with-relay
    (let ((niwa-collaboration-host--room nil)
          (path (niwa-collaboration-host--credentials-path))
          (lobby-callbacks callbacks)
          (damaged "(:room-id \"damaged\"\n") warnings)
      (niwa--write-private-data-file (niwa-collaboration-host--intent-path) t)
      (with-temp-file path (insert damaged))
      (cl-letf (((symbol-function 'niwa-diagnostic-warning)
                 (lambda (_scope _category text &rest _) (push text warnings))))
        (niwa-collaboration-lobby-restore))
      (should-not niwa-collaboration-host--room)
      (should (eq callbacks lobby-callbacks))
      (should (string-match-p "Host link not restarted: .*niwa-collaboration-host-rotate"
                              (car warnings)))
      (should (equal damaged (with-temp-buffer
                               (insert-file-contents-literally path)
                               (buffer-string))))
      (niwa-collaboration-host-rotate)
      (should (niwa-collaboration--read-credentials path t)))))

(niwa-deftest niwa-collaboration-host-link
  (:doc "echoes the synthetic link without logging it, and returns it quietly to Lisp")
  (let* ((link "https://relay.example/host#synthetic-owner-link")
         (niwa-collaboration-host--room (list :link-owner link))
         (original-message (symbol-function 'message))
         (message-log-max t) shown)
    (cl-letf (((symbol-function 'message)
               (lambda (format &rest args)
                 (unless inhibit-message (push (apply #'format format args) shown))
                 (let ((inhibit-message t))
                   (apply original-message format args)))))
      (should (equal link (niwa-collaboration-host-link)))
      (should-not shown)
      (should (equal link (let ((noninteractive nil))
                            (call-interactively #'niwa-collaboration-host-link))))
      (should (equal (list link) shown))
      (with-current-buffer (messages-buffer)
        (should-not (string-search link (buffer-string)))))))

(niwa-deftest niwa-collaboration-host/owner-notices
  (:doc "the host owner sees and can act on grouped notices from both workspaces")
  (niwa-collaboration-lobby-test--with-relay
    (let ((niwa-collaboration-host--room nil)
          (other (file-name-as-directory (file-name-concat niwa-user-dir "other")))
          (unassigned (file-name-as-directory (file-name-concat niwa-user-dir "dispatcher")))
          (niwa-notice--handlers nil)
          (process-environment (copy-sequence process-environment)))
      (setenv "XDG_STATE_HOME" (file-name-concat niwa-user-dir "state"))
      (puthash other (list :link-owner "other-owner-link") niwa-collaboration-lobby--lobbies)
      (niwa-collaboration-lobby--set-intended other t)
      (unwind-protect
          (let* ((host (niwa-collaboration-host-start))
                 (credentials (list :t "hello" :proto niwa-collaboration--protocol-version
                                    :writeToken (niwa-collaboration--base64url (plist-get host :write-token))))
                 (actions '("open" "clear" "start" "start-gptel" "dismiss" "release")))
            (dolist (action '(start start-gptel dismiss release))
              (niwa-notice-register-action
               action (lambda (notice cause)
                        (should (equal default-directory (plist-get notice :workspace)))
                        (niwa-notice-store-remove-cause default-directory (plist-get cause :key))
                        nil)))
            (niwa-notice-store-add unassigned 'suggestion "Unassigned" "host" :action '(:host-only t))
            (dolist (directory (list root other))
              (dolist (action actions)
                (niwa-notice-store-add directory (if (member action '("open" "clear")) 'notify 'suggestion)
                                       action action :action '(:start t :release t :dismiss t))))
            (setq replies nil)
            (send 2 credentials)
            (should (equal '("error") (mapcar (lambda (frame) (plist-get frame :t)) replies)))
            (setq replies nil)
            (send 1 (append credentials (list :ownerToken (niwa-collaboration--base64url
                                                           (plist-get host :owner-token)))))
            (cl-flet ((groups () (plist-get (car replies) :groups)))
              (should (= 3 (length (groups))))
              (should-not (string-search unassigned (json-encode (groups))))
              (dolist (directory (list root other))
                (let* ((group (seq-find (lambda (group) (equal directory (plist-get group :workspace)))
                                        (groups)))
                       (rows (plist-get group :notices)))
                  (should (= (length actions) (length rows)))
                  (seq-doseq (row rows)
                    (let ((action (plist-get (aref (plist-get row :causes) 0) :key)))
                      (setq replies nil recipients nil)
                      (send 1 (list :t "notice-action" :reqId 10 :action action
                                    :workspace directory :id (plist-get row :id) :cause action))
                      (should (equal '(1 1) recipients))
                      (should (eq t (plist-get (cadr replies) :ok)))
                      (when (equal action "open")
                        (should (equal (if (equal root directory) (plist-get lobby :link-owner)
                                         "other-owner-link")
                                       (plist-get (cadr replies) :link))))))
                  (should (equal '("open") (mapcar (lambda (cause) (plist-get cause :key))
                                                    (plist-get (car (niwa-notice-store-list directory)) :causes))))))
              (should (= 1 (length (groups))))
              (should-not (plist-get (aref (groups) 0) :workspace))))
        (niwa-collaboration-host-stop)))))

(niwa-deftest niwa-collaboration-lobby/owner-notices
  (:doc "workspace listings and actions stay in scope and require owner tier")
  (niwa-collaboration-lobby-test--with-relay
    (let ((process-environment (copy-sequence process-environment))
          (other (file-name-as-directory (file-name-concat niwa-user-dir "other")))
          (niwa-notice--handlers nil))
      (setenv "XDG_STATE_HOME" (expand-file-name "state" niwa-user-dir))
      (dolist (action '(start start-gptel dismiss release))
        (niwa-notice-register-action
         action (lambda (notice cause)
                  (niwa-notice-store-remove-cause (plist-get notice :workspace) (plist-get cause :key))
                  nil)))
      (let ((here (plist-get (niwa-notice-store-add root 'notify "Here" "here") :id))
            (there (plist-get (niwa-notice-store-add other 'notify "There" "there") :id))
            (suggestion (plist-get (niwa-notice-store-add
                                    other 'suggestion "Suggestion" "suggestion"
                                    :action '(:start t :dismiss t :release t)) :id)))
        (niwa-notice-store-add root 'suggestion "Host-only item" "host" :action '(:host-only t))
        (cl-flet ((received (type)
                    (seq-find (lambda (frame) (equal type (plist-get frame :t))) replies)))
          (hello 1 "owner" 'owner)
          (dotimes (attempt 2)
            (let* ((groups (plist-get (received "owner-notices") :groups))
                   (group (aref groups 0)))
              (should (= 1 (length groups)))
              (should (equal root (plist-get group :workspace)))
              (should (equal (list here) (mapcar (lambda (row) (plist-get row :id))
                                                (plist-get group :notices)))))
            (setq replies nil)
            (when (zerop attempt) (send 1 '(:t "lobby-refresh"))))
          (hello 2 "guest" 'full :ownerToken "bad-token")
          (should-not (received "owner-notices"))
          (let ((before (niwa-notice-store-list)))
            (dolist (request `((2 ,root ,here "here" "clear")
                               (1 ,other ,there "there" "open")
                               (1 ,other ,there "there" "clear")
                               ,@(mapcar (lambda (action) (list 1 other suggestion "suggestion" action))
                                         '("start" "start-gptel" "dismiss" "release"))))
              (pcase-let ((`(,peer ,workspace ,id ,key ,action) request))
                (setq replies nil recipients nil)
                (send peer (list :t "notice-action" :reqId 8 :workspace workspace
                                 :id id :cause key :action action :owner t))
                (should (equal (list peer) recipients))
                (should (eq :json-false (plist-get (received "notice-action") :ok)))
                (should (equal before (niwa-notice-store-list)))))
          (setq replies nil recipients nil)
          (send 1 (list :t "notice-action" :reqId 9 :workspace root :id here :cause "here" :action "open"))
          (should (equal '(1 1) recipients))
          (should (eq t (plist-get (received "notice-action") :ok)))
          (should (equal [] (plist-get (received "owner-notices") :groups)))))))))

(niwa-deftest niwa-collaboration-lobby/conflict-notices
  (:doc "authenticated host and workspace peers receive different conflict details")
  (niwa-collaboration-lobby-test--with-relay
    (let* ((other-root (file-name-as-directory (file-name-concat niwa-user-dir "second-project")))
           (other (niwa-collaboration-lobby-test--workspace other-root))
           (process-environment (copy-sequence process-environment))
           (niwa-collaboration-host--room nil)
           (scopes (list (list root lobby callbacks "Alpha card" "s-111111"))))
      (setenv "XDG_STATE_HOME" (file-name-concat niwa-user-dir "state"))
      (make-directory other-root)
      (cl-letf (((symbol-function 'niwa-workspace)
                 (lambda (&optional dir)
                   (if (file-equal-p (or dir default-directory) other-root) other workspace))))
        (let ((second (niwa-collaboration-lobby-start other-root)))
          (setq scopes (append scopes (list (list other-root second callbacks "Beta card" "s-222222")))))
        (cl-loop for (_ lobby _ name id) in scopes do
                 (niwa-workspace-schedule-create
                  (plist-get lobby :workspace)
                  (list :id id :name name :prompt "Report" :created-at 1 :status 'paused
                        :preset 'niwa-implement :overlap 'skip
                        :policy '(:model-provider "test:model" :reasoning-effort nil :permission-mode full-auto)
                        :event '(:source "github" :repositories ["acme/project"]
                                 :kinds ["pr_opened"] :senders ["dependabot"] :ceiling "report"))))
        (niwa-dispatcher--publish-conflict
         "acme/project/pull/42" "thread" "conflict"
         (mapcar (lambda (scope) (cons (car scope) (nth 4 scope))) scopes) (mapcar #'car scopes)))
      (unwind-protect
          (cl-flet ((payload (room peer)
                      (setq replies nil recipients nil)
                      (send peer (list :t "hello" :proto niwa-collaboration--protocol-version
                                       :guestId (number-to-string peer)
                                       :writeToken (niwa-collaboration--base64url (plist-get room :write-token))
                                       :ownerToken (niwa-collaboration--base64url (plist-get room :owner-token))))
                      (let ((frames (cl-loop for frame in replies for recipient in recipients
                                             when (equal (plist-get frame :t) "owner-notices")
                                             collect (cons recipient frame))))
                        (should (equal (mapcar #'car frames) (list peer)))
                        (cdar frames))))
            (let* ((host (niwa-collaboration-host-start))
                   (frame (payload host 1))
                   (full (json-encode frame)))
              (should (length= (plist-get frame :groups) 1))
              (cl-loop for (_ room handlers name id) in scopes for peer from 2
                       for local = (progn (setq callbacks handlers) (json-encode (payload room peer)))
                       do (should (string-search name full)) (should (string-search id full))
                       (should (string-search name local)) (should (string-search id local))
                       (dolist (scope scopes)
                         (unless (eq room (nth 1 scope))
                           (dolist (private (list (nth 3 scope) (nth 4 scope)
                                                  (file-name-nondirectory (directory-file-name (car scope)))))
                             (should-not (string-search private local)))))))
            (niwa-notice-store-add other-root 'conflict "Legacy detail" "legacy")
            (should-not (string-search "Legacy detail" (json-encode (payload (nth 1 (cadr scopes)) 4)))))
        (niwa-collaboration-host-stop)))))

(niwa-deftest niwa-collaboration-lobby/proposal-notices
  (:doc "owners can open review and act on the current proposal, never a replaced cause")
  (niwa-collaboration-lobby-test--with-relay
    (let ((process-environment (copy-sequence process-environment))
          (niwa-notice--handlers nil)
          reviewed discarded)
      (setenv "XDG_STATE_HOME" (expand-file-name "state" niwa-user-dir))
      (niwa-notice-register-action 'publish
       (lambda (_notice cause) (setq reviewed (plist-get cause :key)) (current-buffer)))
      (niwa-notice-register-action 'discard
       (lambda (_notice cause) (setq discarded (plist-get cause :key))))
      (cl-labels ((received (type)
                    (seq-find (lambda (frame) (equal type (plist-get frame :t))) replies))
                  (cause ()
                    (let ((group (aref (plist-get (received "owner-notices") :groups) 0)))
                      (aref (plist-get (aref (plist-get group :notices) 0) :causes) 0)))
                  (act (peer id key action)
                    (setq replies nil)
                    (send peer (list :t "notice-action" :reqId 8 :workspace root
                                     :id id :cause key :action action :owner t))
                    (received "notice-action")))
        (let ((old (plist-get (niwa-notice-store-add root 'proposal "Review change" "v1"
                                                   :action '(:publish t :discard t)) :id)))
          (hello 1 "owner" 'owner)
          (should (member "publish" (append (plist-get (cause) :actions) nil)))
          (setq replies nil)
          (hello 2 "writer" 'full)
          (should-not (received "owner-notices"))
          (should (eq :json-false (plist-get (act 2 old "v1" "publish") :ok)))
          (should (eq t (plist-get (act 1 old "v1" "open") :ok)))
          (should-not reviewed)
          (should (equal "v1" (plist-get (cause) :key)))
          (let ((new (plist-get (niwa-notice-store-add root 'proposal "Review change" "v2"
                                                     :replace "v1" :action '(:publish t :discard t)) :id)))
            (dolist (action '("publish" "discard"))
              (should (eq :json-false (plist-get (act 1 old "v1" action) :ok))))
            (should-not reviewed)
            (should-not discarded)
            (cl-letf (((symbol-function 'niwa-collaboration-lobby--share-notice-session)
                       (lambda (buffer) (should (buffer-live-p buffer)) "owner-session-link")))
              (should (equal "owner-session-link" (plist-get (act 1 new "v2" "publish") :link))))
            (should (equal "v2" reviewed))
            (should (equal "v2" (plist-get (cause) :key)))
            (should (eq t (plist-get (act 1 new "v2" "discard") :ok)))
            (should (equal "v2" discarded))
            (niwa-notice-store-add root 'notify "Published" "published" :replace "v2"
                                   :action '(:change-request-url "https://github.com/acme/project/pull/42"))
            (setq replies nil)
            (send 1 '(:t "lobby-refresh"))
            (should (equal "https://github.com/acme/project/pull/42"
                           (plist-get (cause) :changeRequestUrl)))
            (niwa-notice-store-add root 'notify "Unsafe URL" "unsafe" :replace "published"
                                   :action '(:change-request-url "https://github.com.evil/acme/project/pull/42"))
            (setq replies nil)
            (send 1 '(:t "lobby-refresh"))
            (should-not (plist-get (cause) :changeRequestUrl))))))))

(niwa-deftest niwa-notices
  (:doc "the Emacs list opens and clears the same durable notices without a lobby")
  (niwa-collaboration-lobby-test--with-root root
    (let ((process-environment (copy-sequence process-environment))
          (other (file-name-as-directory (expand-file-name "other" niwa-user-dir))))
      (setenv "XDG_STATE_HOME" (expand-file-name "state" niwa-user-dir))
      (niwa-notice-store-add root 'notify "First run message" "first")
      (niwa-notice-store-add other 'suggestion "Other work message" "second")
      (save-window-excursion
        (unwind-protect
            (progn
              (call-interactively 'niwa-notices)
              (should (string-search root (buffer-string)))
              (should (string-search other (buffer-string)))
              (goto-char (point-min))
              (search-forward "First run message")
              (button-activate (next-button (point)))
              (should (plist-get (car (niwa-notice-store-list root)) :seen-at))
              (goto-char (point-min))
              (search-forward "First run message")
              (button-activate (next-button (button-end (next-button (point)))))
              (should-not (niwa-notice-store-list root))
              (should-not (string-search "First run message" (buffer-string)))
              (should (string-search "Other work message" (buffer-string))))
          (when-let* ((buffer (get-buffer "*Niwa Notices*"))) (kill-buffer buffer)))))))

(niwa-deftest niwa-collaboration-lobby/pending-wake-ups
  (:doc "admission and row patches show only timing and count for listed closed sessions")
  (niwa-collaboration-lobby-test--with-relay
    (let* ((session (niwa-session-create "Release prep" workspace))
           (id (niwa-session-session-id session))
           (buffer (generate-new-buffer " *lobby wake-ups*"))
           (niwa-schedule-clock (lambda () 1795176000))
           (niwa-schedule--snapshots (make-hash-table :test #'equal))
           (niwa-schedule--buffers nil) (niwa-schedule--closed nil) (niwa-schedule--timer nil)
           (process-environment (copy-sequence process-environment)))
      (setenv "TZ" "EET-2")
      (unwind-protect
          (progn
            (with-current-buffer buffer
              (org-mode)
              (insert "Saved transcript\n")
              (setq-local niwa--session session)
              (niwa-session-artifacts-save session buffer))
            (setf (niwa-session-root-buffer session) buffer)
            (niwa-schedule-create session buffer "1d" "Secret later note")
            (niwa-schedule-create session buffer "5m" "Secret next note")
            (test-niwa-session-persistence--release-and-kill buffer session)
            (cl-loop for tier in '(view full owner) for peer from 1 do
                     (setq replies nil)
                     (hello peer (format "browser-%d" peer) tier)
                     (let* ((frame (seq-find (lambda (f) (equal (plist-get f :t) "lobby")) replies))
                            (row (aref (plist-get frame :sessions) 0)))
                       (should (equal id (plist-get row :id)))
                       (should (eq :json-false (plist-get row :live)))
                       (if (eq tier 'view)
                           (should-not (plist-member row :wakeUp))
                         (should (equal '(:due "2026-11-20T14:05:00+02:00" :label "14:05" :count 2)
                                        (plist-get row :wakeUp))))
                       (should-not (string-search "Secret" (json-encode frame)))))
            (setq recipients nil replies nil)
            (should (niwa-session-durability-delete-abandoned (niwa-session-save-path session) 0))
            (should (equal '(2 3) (sort recipients #'<)))
            (dolist (frame replies)
              (should (equal (list :t "lobby-session-patch" :id id :wakeUp nil) frame)))
            (should-not (niwa-collaboration-lobby-test--session-live-p id)))
        (test-niwa-session-persistence--release-and-kill buffer session)
        (when niwa-schedule--timer (cancel-timer niwa-schedule--timer))))))

(niwa-deftest niwa-collaboration-lobby/late-delivery
  (:doc "only writable links get the listed session's late delivery, which expires on refresh")
  (niwa-collaboration-lobby-test--with-relay
    (let* ((session (niwa-session-create "Release prep" workspace))
           (id (niwa-session-session-id session))
           (buffer (generate-new-buffer " *lobby late delivery*"))
           (now 1795176000)
           (niwa-schedule-clock (lambda () now)))
      (unwind-protect
          (progn
            (hello 4 "not-listing-session" 'full)
            (with-current-buffer buffer
              (org-mode)
              (insert "Saved transcript\n")
              (setq-local niwa--session session)
              (niwa-session-artifacts-save session buffer))
            (hello 1 "view" 'view)
            (hello 2 "full" 'full)
            (hello 3 "owner" 'owner)
            (setf (niwa-session-latest-late-delivery session)
                  (list :delivered-at now :late-seconds 7200))
            (niwa-session-artifacts-save session buffer)
            (setq replies nil recipients nil controls nil)
            (run-hook-with-args 'niwa-schedule-late-delivery-hook session)
            (should (equal '(2 3) (sort recipients #'<)))
            (should-not controls)
            (let ((notice (plist-get (car replies) :lateDelivery)))
              (should (string-prefix-p "Wake-up delivered" notice))
              (dolist (frame replies)
                (should (equal (list :t "lobby-session-patch" :id id :lateDelivery notice) frame)))
              (test-niwa-session-persistence--release-and-kill buffer session)
              (dolist (expected (list notice nil))
                (dolist (peer '(1 2 3))
                  (setq replies nil)
                  (send peer '(:t "lobby-refresh"))
                  (let* ((frame (seq-find (lambda (item) (equal (plist-get item :t) "lobby")) replies))
                         (row (aref (plist-get frame :sessions) 0)))
                    (should (equal id (plist-get row :id)))
                    (should (eq :json-false (plist-get row :live)))
                    (if (= peer 1)
                        (should-not (plist-member row :lateDelivery))
                      (should (plist-member row :lateDelivery))
                      (should (equal expected (plist-get row :lateDelivery))))))
                (setq now (+ now 86400))))
            (should-not (niwa-collaboration-lobby-test--session-live-p id)))
        (test-niwa-session-persistence--release-and-kill buffer session)))))

(niwa-deftest niwa-collaboration-lobby/late-delivery-unsaved
  (:doc "refresh lists a confirmed receipt from a live session never saved")
  (niwa-collaboration-lobby-test--with-relay
    (let* ((session (niwa-session-create "Unsaved" workspace))
           (id (niwa-session-session-id session))
           (niwa-schedule-clock (lambda () 1795176000))
           (receipt '(:delivered-at 1795176000 :late-seconds 7200)))
      (hello 1 "full" 'full)
      (with-temp-buffer
        (setq-local niwa--session session)
        (setf (niwa-session-latest-late-delivery session) receipt)
        (should-not (niwa-session-save-path session))
        (setq replies nil)
        (send 1 '(:t "lobby-refresh"))
        (let ((row (aref (plist-get (car replies) :sessions) 0)))
          (should (equal id (plist-get row :id)))
          (should (eq t (plist-get row :live)))
          (should (equal (niwa-schedule-overview-late-delivery receipt)
                         (plist-get row :lateDelivery))))))))

(niwa-deftest niwa-collaboration-lobby/late-delivery-row-cutoff
  (:doc "the next wake-up patch clears a displayed notice at the absolute host cutoff")
  (niwa-collaboration-lobby-test--with-relay
    (let* ((session (niwa-session-create "Release prep" workspace))
           (buffer (generate-new-buffer " *row cutoff*"))
           (now 1795176000)
           (niwa-schedule-clock (lambda () now))
           (niwa-schedule--snapshots (make-hash-table :test #'equal))
           (niwa-schedule--buffers nil) (niwa-schedule--closed nil) (niwa-schedule--timer nil))
      (unwind-protect
          (with-current-buffer buffer
            (org-mode)
            (setq-local niwa--session session)
            (setf (niwa-session-root-buffer session) buffer
                  (niwa-session-latest-late-delivery session) (list :delivered-at now :late-seconds 300))
            (niwa-session-artifacts-save session buffer)
            (hello 1 "reader" 'full)
            (let* ((listing (seq-find (lambda (f) (equal (plist-get f :t) "lobby")) replies))
                   (notice (plist-get (aref (plist-get listing :sessions) 0) :lateDelivery)))
              (should (stringp notice))
              (cl-incf now 86399)
              (setq replies nil)
              (let* ((entry (niwa-schedule-create session buffer "5m" "Private wake-up"))
                     (patch (car replies)))
                (should (plist-get patch :wakeUp))
                (when (plist-member patch :lateDelivery)
                  (should (equal notice (plist-get patch :lateDelivery))))
                (cl-incf now)
                (setq replies nil)
                (niwa-schedule-cancel session buffer (plist-get entry :id))
                (let ((frame (car replies)))
                  (should (equal "lobby-session-patch" (plist-get frame :t)))
                  (should (plist-member frame :lateDelivery))
                  (should-not (plist-get frame :lateDelivery))))))
        (test-niwa-session-persistence--release-and-kill buffer session)
        (when niwa-schedule--timer (cancel-timer niwa-schedule--timer))))))

(niwa-deftest niwa-collaboration-lobby/push-tiers
  (:doc "only authenticated full and owner guests change their browser subscription; view guests are told why")
  (niwa-collaboration-lobby-test--with-relay
    (let ((subscribe '(:t "push-subscribe" :guestId "forged-id" :endpoint "https://push.test/a" :active t)))
      (send 1 subscribe)
      (hello 1 "browser-a" 'view)
      (setq replies nil)
      (send 1 subscribe)
      (should (equal `((:t "notice" :kind "push-refused"
                           :message ,niwa-collaboration--push-read-only-message))
                     replies))
      (send 1 '(:t "push-unsubscribe"))
      (send 1 '(:t "push-state" :active t))
      (should-not controls)
      (dolist (tier '(full owner))
        (hello 1 "browser-a" tier)
        (send 1 '(:t "push-subscribe" :endpoint "http://invalid.test"))
        (should-not controls)
        (send 1 subscribe)
        (send 1 '(:t "push-state" :active :json-false))
        (send 1 '(:t "push-unsubscribe" :guestId "forged-id"))
        (should (equal (nreverse controls)
                       '((:t "push-subscribe" :peer 1 :guestId "browser-a" :endpoint "https://push.test/a" :active t)
                         (:t "push-state" :peer 1 :guestId "browser-a" :active :json-false)
                         (:t "push-unsubscribe" :guestId "browser-a"))))
        (setq controls nil)))))

(niwa-deftest niwa-collaboration-lobby/push-restore
  (:doc "only current opt-ins replay inactive, after relay reconnect and after host restart")
  (niwa-collaboration-lobby-test--with-relay
    (hello 1 "browser-a" 'full)
    (send 1 '(:t "push-subscribe" :endpoint "https://push.test/old"))
    (send 1 '(:t "push-subscribe" :endpoint "https://push.test/new" :active t))
    (hello 2 "browser-b" 'owner)
    (send 2 '(:t "push-subscribe" :endpoint "https://push.test/b"))
    (send 2 '(:t "push-unsubscribe"))
    (dolist (event '(reconnect restart))
      (setq controls nil)
      (pcase event
        ('reconnect (funcall (plist-get callbacks :on-state) 'down))
        ('restart (niwa-collaboration-lobby--stop-all)
                  (niwa-collaboration-lobby-restore)))
      (funcall (plist-get callbacks :on-state) 'open)
      (should (equal controls '((:t "push-subscribe" :peer 0 :guestId "browser-a"
                                 :endpoint "https://push.test/new" :active :json-false)))))))

(niwa-deftest niwa-collaboration-lobby/push-waiting-cards
  (:doc "new actionable cards wake the verified lobby owner once, even without a session room")
  (niwa-collaboration-lobby-test--with-relay
    (hello 1 "owner-phone" 'owner)
    (send 1 '(:t "push-subscribe" :endpoint "https://push.test/owner"))
    (hello 2 "full-phone" 'full)
    (send 2 '(:t "push-subscribe" :endpoint "https://push.test/full" :owner t))
    (puthash "legacy-phone" '(:endpoint "https://push.test/legacy" :writable t)
             (plist-get lobby :push-guests))
    (with-temp-buffer
      (setq-local niwa--session (niwa-session-create "Phone request" workspace))
      (let ((niwa-collaboration-remote-interactions t))
        (dolist (remote '((:body "Ask" :answer ignore)
                          (:body "Plan" :options ((approve . "Approve"))
                           :options-owner-only t)
                          (:body "Patch" :body-kind "diff"
                           :options ((approve . "Apply")))
                          (:body "Propose" :audience owner
                           :options ((deny . "Deny")))))
          (setq controls nil)
          (let ((overlay (make-overlay (point-min) (point-min))))
            (overlay-put overlay 'niwa--remote remote)
            (niwa--prompt-announce overlay)
            (niwa--prompt-announce overlay)
            (should (equal controls '((:t "push" :guestIds ["owner-phone"]))))))
        (setq controls nil)
        (dolist (remote '(nil (:body "Applying patch") (:feedback t)
                          (:audience unknown :options ((approve . "Approve")))))
          (let ((overlay (make-overlay (point-min) (point-min))))
            (overlay-put overlay 'niwa--remote remote)
            (niwa--prompt-announce overlay)))
        (let ((niwa-collaboration-remote-interactions nil)
              (overlay (make-overlay (point-min) (point-min))))
          (overlay-put overlay 'niwa--remote '(:options ((approve . "Approve"))))
          (niwa--prompt-announce overlay))
        (funcall (plist-get callbacks :on-state) 'down)
        (funcall (plist-get callbacks :on-state) 'open)
        (should-not (seq-find (lambda (frame) (equal (plist-get frame :t) "push"))
                              controls))))))

(niwa-deftest niwa-collaboration-lobby/wake-reopened-plan
  (:doc "reconstructing one pending plan overlay does not wake the owner again")
  (niwa-collaboration-lobby-test--with-relay
    (hello 1 "owner-phone" 'owner)
    (send 1 '(:t "push-subscribe" :endpoint "https://push.test/owner"))
    (with-temp-buffer
      (setq-local niwa--session (niwa-session-create "Phone plan" workspace))
      (let ((niwa-collaboration-remote-interactions t)
            (plan (list nil)))
        (setq controls nil)
        (dotimes (_ 2)
          (let ((overlay (make-overlay (point-min) (point-min))))
            (overlay-put overlay 'niwa-lobby-wake-key plan)
            (overlay-put overlay 'niwa--remote '(:options ((approve . "Accept plan"))))
            (niwa--prompt-announce overlay)
            (delete-overlay overlay)))
        (should (equal controls '((:t "push" :guestIds ["owner-phone"]))))))))

(niwa-deftest niwa-collaboration-lobby/push-waiting-cards-reconnect
  (:doc "delivers each known-unsent wake once, only while the card and its targets remain valid")
  (niwa-collaboration-lobby-test--with-relay
    (hello 1 "keep-phone" 'owner)
    (send 1 '(:t "push-subscribe" :endpoint "https://push.test/keep"))
    (hello 2 "changed-phone" 'owner)
    (send 2 '(:t "push-subscribe" :endpoint "https://push.test/old"))
    (should (= 2 (hash-table-count (plist-get lobby :push-guests))))
    (with-temp-buffer
      (setq-local niwa--session (niwa-session-create "Offline cards" workspace))
      (let ((niwa-collaboration-remote-interactions t)
            (state (plist-get callbacks :on-state))
            (waiting (make-overlay (point-min) (point-min)))
            (settled (make-overlay (point-min) (point-min)))
            attempts online)
        (setq controls nil)
        (cl-letf (((symbol-function 'niwa-collaboration--transport-control)
                   (lambda (_transport frame)
                     (when (equal (plist-get frame :t) "push") (push frame attempts))
                     (when online (push frame controls)))))
          (funcall state 'down)
          (dolist (card (list waiting settled))
            (overlay-put card 'niwa--remote '(:options ((approve . "Approve"))))
            (niwa--prompt-announce card))
          (should (= 2 (length attempts)))
          (should-not controls)
          (niwa--prompt--settle settled 'aborted)
          (should (= 1 (length (plist-get lobby :card-wakes))))
          (puthash "changed-phone" '(:writable t :owner t :endpoint "https://push.test/new")
                   (plist-get lobby :push-guests))
          (setq online t)
          (funcall state 'open)
          (niwa--prompt-announce waiting)
          (funcall state 'open)
          (niwa--prompt--settle waiting 'aborted)
          (funcall state 'open)
          (should (equal '((:t "push" :guestIds ["keep-phone"]))
                         (seq-filter (lambda (frame) (equal (plist-get frame :t) "push"))
                                     controls)))
          (should-not (plist-get lobby :card-wakes)))))))

(niwa-deftest niwa-collaboration-lobby/push-owner-notice
  ()
  ,test
  (test)
  :doc "a committed notice wakes a verified owner in another workspace without exposing its contents"
  (niwa-collaboration-lobby-test--with-relay
    (let ((process-environment (copy-sequence process-environment))
          (other-root (file-name-concat root "other")))
      (setenv "XDG_STATE_HOME" (file-name-concat niwa-user-dir "state"))
      (make-directory other-root)
      (hello 1 "owner-device" 'owner)
      (send 1 '(:t "push-subscribe" :endpoint "https://push.test/owner"))
      (hello 2 "guest-device" 'full :ownerToken "not-an-owner-token")
      (send 2 '(:t "push-subscribe" :endpoint "https://push.test/guest" :owner t))
      (setq controls nil)
      (cl-letf (((symbol-function 'niwa-collaboration--transport-control)
                 (lambda (transport frame)
                   (should (eq transport 'relay))
                   (should (equal "private notice"
                                  (plist-get (car (plist-get (car (niwa-notice-store-list other-root)) :causes))
                                             :text)))
                   (push frame controls))))
        (niwa-notice-store-add other-root 'conflict "private notice" "conflict" :push t)
        (niwa-notice-store-add other-root 'suggestion "list only" "suggestion" :push t)
        (should (equal controls '((:t "push" :guestIds ["owner-device"])))))))
  :doc "restore an intended lobby and its owner subscription before waking; leave a stopped lobby down"
  (niwa-collaboration-lobby-test--with-relay
    (let ((process-environment (copy-sequence process-environment))
          (other-root (file-name-concat root "other"))
          online)
      (setenv "XDG_STATE_HOME" (file-name-concat niwa-user-dir "state"))
      (hello 1 "owner-device" 'full)
      (send 1 '(:t "push-subscribe" :endpoint "https://push.test/owner"))
      (hello 1 "owner-device" 'owner)
      (send 1 '(:t "push-subscribe" :endpoint "https://push.test/owner"))
      (niwa-collaboration-lobby--stop-all)
      (let* ((subscription-file (car (directory-files (niwa-workspace-state-dir workspace) t "^lobby-push-")))
             (saved (with-temp-buffer (insert-file-contents subscription-file) (json-parse-buffer))))
        (puthash "legacy-device" "https://push.test/legacy" saved)
        (with-temp-file subscription-file (insert (json-serialize saved :false-object :false))))
      (setq controls nil)
      (cl-letf (((symbol-function 'niwa-collaboration--transport-control)
                 (lambda (_transport frame) (when online (push frame controls)))))
        (niwa-notice-store-add other-root 'conflict "restore" "restore" :push t)
        (should (niwa-collaboration-lobby-live-p workspace))
        (should-not controls)
        (setq online t)
        (funcall (plist-get callbacks :on-state) 'open)
        (should (equal (car controls) '(:t "push" :guestIds ["owner-device"])))
        (should (equal (sort (mapcar (lambda (frame) (plist-get frame :guestId)) (cdr controls)) #'string<)
                       '("legacy-device" "owner-device")))
        (setq controls nil)
        (funcall (plist-get callbacks :on-state) 'down)
        (funcall (plist-get callbacks :on-state) 'open)
        (should-not (seq-find (lambda (frame) (equal (plist-get frame :t) "push")) controls))
        (niwa-test--with-captured-messages nil (niwa-collaboration-lobby-stop))
        (setq controls nil)
        (let ((result (niwa-notice-store-add other-root 'hold "stopped" "stopped" :push t)))
          (should-not (niwa-collaboration-lobby-live-p workspace))
          (should-not controls)
          (let ((notice (cl-find (plist-get result :id) (niwa-notice-store-list other-root)
                                 :key (lambda (item) (plist-get item :id)) :test #'equal)))
            (should notice)
            (should-not (plist-get notice :seen-at))))))))

(niwa-deftest niwa-collaboration-lobby/push-rotate
  (:doc "rotating credentials discards even an offline phone's stored endpoint")
  (niwa-collaboration-lobby-test--with-relay
    (hello 1 "browser-a" 'full)
    (send 1 '(:t "push-subscribe" :endpoint "https://push.test/private"))
    (let ((store (car (directory-files (niwa-workspace-state-dir workspace) t "^lobby-push-"))))
      (should (= #o600 (file-modes store)))
      (setq controls nil)
      (cl-letf (((symbol-function 'niwa-collaboration-share-present) #'ignore))
        (niwa-collaboration-lobby-rotate))
      (funcall (plist-get callbacks :on-state) 'open)
      (should-not controls)
      (should-not (file-exists-p store)))))

(niwa-deftest niwa-collaboration-lobby/push-write-failure
  (:doc "an unsuccessful unsubscribe is reported, not forwarded or forgotten")
  (niwa-collaboration-lobby-test--with-relay
    (hello 1 "browser-a" 'owner)
    (send 1 '(:t "push-subscribe" :endpoint "https://push.test/a"))
    (let* ((dir (directory-file-name (niwa-workspace-state-dir workspace)))
           (backup (concat dir ".offline")))
      (rename-file dir backup)
      (with-temp-file dir)
      (setq controls nil replies nil)
      (send 1 '(:t "push-unsubscribe"))
      (should (equal '(:t "notice" :message "The host could not handle this action") (car replies)))
      (should-not controls)
      (delete-file dir)
      (rename-file backup dir)
      (funcall (plist-get callbacks :on-state) 'open)
      (should (equal "https://push.test/a" (plist-get (car controls) :endpoint))))))

(niwa-deftest niwa-collaboration-lobby/push-invalid-store
  (:doc "a damaged or oversized store leaves a reachable lobby where phones can re-enroll")
  (niwa-collaboration-lobby-test--with-relay
    (hello 1 "browser-a" 'full)
    (send 1 '(:t "push-subscribe" :endpoint "https://push.test/a"))
    (let ((store (car (directory-files (niwa-workspace-state-dir workspace) t "^lobby-push-"))))
      (dolist (bad (list "{broken" (make-string (* 301 1024) ?x)
                         "{\"browser-a\":\"http://invalid\"}"))
        (niwa-collaboration-lobby--stop-all)
        (with-temp-file store (insert bad))
        (setq controls nil replies nil)
        (let (warning)
          (niwa-test--with-captured-diagnostics warning (niwa-collaboration-lobby-restore))
          (should (string-search "quarantined" warning)))
        (funcall (plist-get callbacks :on-state) 'open)
        (should-not controls)
        (hello 1 "browser-a" 'full)
        (should (seq-find (lambda (frame) (equal "lobby" (plist-get frame :t))) replies))
        (send 1 '(:t "push-unsubscribe"))
        (send 1 '(:t "push-subscribe" :endpoint "https://push.test/new"))
        (should (equal "https://push.test/new" (plist-get (car controls) :endpoint)))
        (should (seq-find (lambda (file)
                            (and (= #o600 (file-modes file))
                                 (equal bad (niwa-collaboration-lobby-test--file-bytes file))))
                          (directory-files (file-name-directory store) t "\\.damaged-")))))))

(niwa-deftest niwa-collaboration-lobby/push-unsafe-store
  (:doc "an unsafe store stays untouched while non-push lobby actions remain available")
  (niwa-collaboration-lobby-test--with-relay
    (hello 1 "browser-a" 'full)
    (send 1 '(:t "push-subscribe" :endpoint "https://push.test/a"))
    (let* ((store (car (directory-files (niwa-workspace-state-dir workspace) t "^lobby-push-")))
           (target (concat store ".original")) warning)
      (niwa-collaboration-lobby--stop-all)
      (rename-file store target)
      (make-symbolic-link target store)
      (niwa-test--with-captured-diagnostics warning (niwa-collaboration-lobby-restore))
      (should (string-search "disabled" warning))
      (setq controls nil replies nil)
      (funcall (plist-get callbacks :on-state) 'open)
      (hello 2 "browser-b" 'full)
      (send 2 '(:t "push-subscribe" :endpoint "https://push.test/b"))
      (should (equal "push-refused" (plist-get (car replies) :kind)))
      (should-not controls)
      (send 2 '(:t "lobby-refresh"))
      (should (equal "lobby" (plist-get (car replies) :t)))
      (should (equal target (file-symlink-p store)))
      (should (equal "{\"browser-a\":{\"endpoint\":\"https://push.test/a\",\"owner\":false}}"
                     (niwa-collaboration-lobby-test--file-bytes target))))))

(niwa-deftest niwa-collaboration-lobby/push-full
  (:doc "a full relay room rejects new devices without evicting existing ones")
  (niwa-collaboration-lobby-test--with-relay
    (dotimes (i 64)
      (hello 1 (format "browser-%d" i) 'owner)
      (send 1 (list :t "push-subscribe" :endpoint (format "https://push.test/%d" i))))
    (should (= 64 (length controls)))
    (hello 2 "browser-extra" 'full)
    (setq controls nil replies nil recipients nil)
    (send 2 '(:t "push-subscribe" :endpoint "https://push.test/extra"))
    (should-not controls)
    (should (equal '(2) recipients))
    (should (equal '((:t "notice" :kind "push-refused"
                      :message "Lobby notifications are full; unsubscribe another device and try again."))
                   replies))
    (send 1 '(:t "push-subscribe" :endpoint "https://push.test/new"))
    (should (equal "https://push.test/new" (plist-get (car controls) :endpoint)))
    (niwa-collaboration-lobby--stop-all)
    (niwa-collaboration-lobby-restore)
    (setq controls nil)
    (funcall (plist-get callbacks :on-state) 'open)
    (should (equal (sort (mapcar (lambda (frame) (plist-get frame :guestId)) controls) #'string<)
                   (sort (cl-loop for i below 64 collect (format "browser-%d" i)) #'string<)))))

(niwa-deftest niwa-collaboration-lobby/schedule-tiers
  (:doc "each admitted tier receives only the workspace schedule fields it may see")
  (niwa-collaboration-lobby-test--with-relay
    (let ((process-environment (copy-sequence process-environment)))
      (setenv "TZ" "Europe/Berlin")
      (cl-letf (((symbol-function 'niwa-workspace-schedule-list)
                 (lambda (ws)
                   (should (eq ws workspace))
                   '((:id "s-ab1234" :name "Private job" :timing (:kind cron :expression "0 9 * * 1")
                      :due 3600 :status paused :last-outcome skipped :prompt "secret prompt"
                      :policy "private policy" :last-error "private error" :session-id "private session")
                     (:id "s-ef5678" :name "Private assignment" :status active
                      :event (:source "github" :repositories ["secret/repo"] :kinds ["comment"]
                              :senders ["1234"] :handle "@private" :ceiling "report"))))))
        (dolist (tier '(view full owner))
          (hello 1 "browser-a" tier)
          (let ((listing (seq-find (lambda (frame) (equal "lobby" (plist-get frame :t))) replies)))
            (should (equal (plist-get listing :schedules)
                           (vector (append '(:id "s-ab1234" :timing "Mon at 09:00 Europe/Berlin"
                                             :status "paused" :lastOutcome "skipped")
                                           (unless (eq tier 'view) '(:name "Private job")))
                                   (append '(:id "s-ef5678" :eventTrigger "GitHub events" :status "active")
                                           (unless (eq tier 'view) '(:name "Private assignment"))))))
            (setq replies nil)))))))

(niwa-deftest niwa-collaboration-lobby/chat-schedule-admission
  (:doc "only a matching schedules hello gets active host times, and only writers get names")
  (niwa-collaboration-lobby-test--with-relay
    (let ((key (niwa-collaboration--workspace-key lobby))
          (niwa-schedule-clock (lambda () 1795176000))
          (process-environment (copy-sequence process-environment)))
      (setenv "TZ" "EET-2")
      (cl-letf (((symbol-function 'niwa-workspace-schedule-list)
                 (lambda (_) '((:status active :due 1795176300 :name "Triage" :prompt "private")
                               (:status paused :due 1795176400 :name "Paused")
                               (:status active :event (:source "github") :name "Assignment")))))
        (niwa-collaboration--guard-guest-frame
         (list :session (niwa-session-create "Room, not lobby" workspace)
               :guests (make-hash-table) :transport 'relay)
         4 (list :t "hello" :proto niwa-collaboration--protocol-version :scheduleWorkspace key)
         #'niwa-collaboration--dispatch-frame)
        (should-not replies)
        (hello 4 "wrong" 'owner :scheduleWorkspace "other")
        (should-not replies)
        (should-not (niwa-collaboration--guest lobby 4))
        (should-not (gethash 4 (plist-get lobby :schedule-guests)))
        (cl-loop for tier in '(view full owner) for peer from 1 do
                 (hello peer "chat" tier :scheduleWorkspace key)
                 (should-not (niwa-collaboration--guest lobby peer))
                 (should (gethash peer (plist-get lobby :schedule-guests)))
                 (should (equal (list peer) recipients))
                 (should (equal replies
                                (list (list :t "workspace-schedules" :workspace key :records
                                            (vector (append '(:due 1795176300 :short "14:05"
                                                              :time "2026-11-20 14:05 EET (UTC+0200)")
                                                            (unless (eq tier 'view) '(:name "Triage"))))))))
                 (setq replies nil recipients nil))))))

(niwa-deftest niwa-collaboration-lobby/chat-schedule-isolation
  (:doc "chat subscribers stay outside lobby membership, controls and content broadcasts")
  (niwa-collaboration-lobby-test--with-relay
    (let ((key (niwa-collaboration--workspace-key lobby)))
      (hello 1 "ordinary" 'full)
      (hello 2 "background" 'owner :scheduleWorkspace key)
      (setq replies nil recipients nil)
      (send 2 '(:t "lobby-refresh"))
      (send 2 '(:t "schedule-action" :reqId 1 :action "pause" :id "s-ab1234"))
      (hello 2 "background" 'owner)
      (should-not replies)
      (niwa-collaboration--broadcast lobby '(:t "discussions" :item "private"))
      (should (equal '(1) recipients))
      (setq replies nil recipients nil)
      (hello 3 "foreground" 'view)
      (should-not (memq 2 recipients))
      (should-not (string-search "background" (json-encode (vconcat replies))))
      (setq replies nil recipients nil)
      (run-hook-with-args 'niwa-workspace-schedule-changed-functions workspace)
      (should (equal (list (list :t "workspace-schedules" :workspace key :records []))
                     (cl-loop for peer in recipients for frame in replies when (= peer 2) collect frame)))
      (funcall (plist-get callbacks :on-control) 'peer-left 2)
      (setq replies nil recipients nil)
      (run-hook-with-args 'niwa-workspace-schedule-changed-functions workspace)
      (should-not (memq 2 recipients))
      (hello 2 "background" 'view :scheduleWorkspace key)
      (funcall (plist-get callbacks :on-state) 'down)
      (setq replies nil recipients nil)
      (run-hook-with-args 'niwa-workspace-schedule-changed-functions workspace)
      (should-not replies)
      (hello 2 "background" 'view :scheduleWorkspace key)
      (setq replies nil)
      (niwa-collaboration-lobby--stop lobby 'rotated)
      (should (equal replies '((:t "bye" :reason "rotated")))))))

(niwa-deftest niwa-collaboration-lobby/inaccessible-schedule-store
  (:doc "An inaccessible schedule store does not hide sessions or presence from a guest.")
  (niwa-collaboration-lobby-test--with-relay
    (let ((store (file-name-concat (niwa-workspace-state-dir workspace) "schedules")) warning diagnostic)
      (make-directory (file-name-directory store) t)
      (write-region "not a directory" nil store nil 'silent)
      (let ((cause (error-message-string (should-error (niwa-workspace-schedule-list workspace)))))
        (with-temp-buffer
          (setq-local niwa--session (niwa-collaboration-lobby-test--session "live"))
          (setf (niwa-session-workspace niwa--session) workspace)
          (dolist (request '(view owner refresh))
            (setq replies nil)
            (setq warning nil)
            (niwa-test--with-captured-messages diagnostic
              (cl-letf (((symbol-function 'display-warning)
                         (lambda (_type text &rest _) (setq warning text))))
                (pcase request
                  ('view (hello 1 "viewer" 'view))
                  ('owner (hello 2 "owner" 'owner))
                  ('refresh (send 1 '(:t "lobby-refresh"))))))
            (let ((listing (seq-find (lambda (f) (equal "lobby" (plist-get f :t))) replies)))
              (should (equal "live" (plist-get (aref (plist-get listing :sessions) 0) :id)))
              (should-not (plist-member listing :schedules)))
            (unless (eq request 'refresh)
              (should (seq-find (lambda (f) (equal "presence" (plist-get f :t))) replies)))
            (if (eq request 'view)
                (should (string-search cause warning))
              (should-not warning)
              (should (string-search cause diagnostic)))))
        (setq replies nil)
        (niwa-test--with-captured-diagnostics warning
          (send 2 '(:t "schedule-action" :reqId 42 :id "s-ab1234" :action "pause")))
        (should (equal replies '((:t "schedule-action" :reqId 42 :ok :json-false
                                    :message "Schedule could not be changed"))))
        (should (string-search cause warning))))))

(niwa-deftest niwa-collaboration-lobby/timed-acp-listing
  (:doc "List legacy timed ACP only before a host pass, with pause reasons only on the owner link.")
  (niwa-collaboration-lobby-test--with-relay
    (let* ((process-environment (copy-sequence process-environment))
           (gptel--known-backends nil)
           (niwa-schedule--workspaces nil) (niwa-schedule--timer nil)
           (now (niwa-schedule-now))
           (reason "Owner paused this job.")
           (base (list :name "Private" :prompt "secret" :preset 'niwa-implement
                       :policy '(:model-provider "Claude Code:sonnet" :reasoning-effort nil :permission-mode full-auto)
                       :timing '(:kind interval :seconds 900) :overlap 'skip
                       :created-at now :due (+ now 900)))
           (pass (file-name-concat root "niwa" "restricted-acp-self-test.json.passed")))
      (setenv "XDG_STATE_HOME" root)
      (niwa-claude-code-register)
      (unwind-protect
          (progn
            (niwa-workspace-schedule-create
             workspace (append '(:id "s-ac0001" :status active) base))
            (niwa-workspace-schedule-create
             workspace (append (list :id "s-ac0002" :status 'paused :pause-reason reason) base))
            (dolist (tier '(view full owner))
              (setq replies nil)
              (hello (cl-position tier '(unused view full owner)) (symbol-name tier) tier)
              (let* ((listing (seq-find (lambda (f) (equal (plist-get f :t) "lobby")) replies))
                     (rows (plist-get listing :schedules)))
                (should (= (length rows) 2))
                (seq-doseq (row rows)
                  (should (eq (plist-get row :legacyAcp) t))
                  (if (and (eq tier 'owner) (equal (plist-get row :status) "paused"))
                      (should (equal (plist-get row :pauseReason) reason))
                    (should-not (plist-member row :pauseReason))))))
            (make-directory (file-name-directory pass) t)
            (write-region "pass\n" nil pass nil 'silent)
            (setq replies nil)
            (send 3 '(:t "lobby-refresh"))
            (let* ((listing (seq-find (lambda (f) (equal (plist-get f :t) "lobby")) replies))
                   (rows (plist-get listing :schedules)))
              (should (= (length rows) 2))
              (seq-doseq (row rows) (should-not (plist-member row :legacyAcp)))))
        (when (timerp niwa-schedule--timer) (cancel-timer niwa-schedule--timer))))))

(niwa-deftest niwa-collaboration-lobby/schedule-action
  (:doc "only an authenticated owner can change a current schedule in this workspace")
  (niwa-collaboration-lobby-test--with-relay
    (let* ((key (plist-get lobby :key)) (id "s-ab1234") (seq 0) challenges
           (wire (append (list :key key :peers (make-hash-table)) callbacks))
           (niwa-schedule--workspaces nil) (niwa-schedule--timer nil)
           (process-environment (copy-sequence process-environment))
           (gptel--known-backends nil)
           (now (niwa-schedule-now))
           (job (list :id id :name "Private" :prompt "secret" :preset 'niwa-implement
                      :policy '(:model-provider "Claude Code:sonnet" :reasoning-effort nil :permission-mode full-auto)
                      :timing '(:kind interval :seconds 900) :overlap 'skip
                      :created-at now :due (+ now 900) :status 'active)))
      (setenv "XDG_STATE_HOME" root)
      (niwa-claude-code-register)
      (cl-labels
          ((sealed (peer frame)
             (let ((text (json-encode (append frame (list :challenge (alist-get peer challenges)
                                                          :seq (cl-incf seq) :nonce "browser")))))
               (niwa-collaboration--transport-receive
                wire (make-websocket-frame :opcode 'binary :completep t
                      :payload (niwa-collaboration--envelope-pack
                                peer (niwa-collaboration--seal key text))))))
           (action (peer target verb &optional req)
             (setq replies nil recipients nil)
             (sealed peer (list :t "schedule-action" :reqId (or req 32) :id target :action verb
                                :workspace "/other" :path "../other" :owner t))
             (car replies))
           (rows (status &optional outcome)
             (let (seen)
               (let* ((chat (cl-loop for peer in recipients for f in replies when (= peer 4) collect f))
                      (records (plist-get (car chat) :records)))
                 (should (= 1 (length chat)))
                 (should (equal "workspace-schedules" (plist-get (car chat) :t)))
                 (if (equal status "active")
                     (should (equal '("Private") (mapcar (lambda (r) (plist-get r :name)) records)))
                   (should (equal [] records))))
               (cl-loop for peer in recipients for frame in replies when (equal "lobby" (plist-get frame :t))
                        do (let ((row (aref (plist-get frame :schedules) 0)))
                             (should (equal id (plist-get row :id)))
                             (should (equal outcome (plist-get row :lastOutcome)))
                             (should (equal status (plist-get row :status))) (push peer seen)))
               (should (equal '(1 2 3) (sort seen #'<))))))
        (unwind-protect
            (progn
              (dolist (peer '(1 2 3 4))
                (niwa-collaboration--transport-receive
                 wire (make-websocket-frame :opcode 'text :completep t :payload
                       (json-encode (list :t "peer-joined" :peer peer))))
                (push (cons peer (plist-get (car replies) :challenge)) challenges)
                (should-not (action peer id "pause"))
                (sealed peer (cl-list* :t "hello" :proto niwa-collaboration--protocol-version
                                   :writeToken (when (> peer 1) (niwa-collaboration--base64url
                                                                 (plist-get lobby :write-token)))
                                   :ownerToken (when (= peer 3) (niwa-collaboration--base64url
                                                                 (plist-get lobby :owner-token)))
                                       (when (= peer 4) (list :scheduleWorkspace
                                                              (niwa-collaboration--workspace-key lobby))))))
              (setq recipients nil replies nil)
              (niwa-workspace-schedule-create workspace job)
              (rows "active")
              (dolist (peer '(1 2))
                (should (eq :json-false (plist-get (action peer id "pause") :ok))))
              (should-not (action 3 id "pause" -1))
              (dolist (invalid '(("s-ab1234" "delete") ("../s-ab1234" "pause") ("s-999999" "pause")))
                (should (eq :json-false (plist-get (action 3 (car invalid) (cadr invalid)) :ok))))
              (should (equal job (niwa-workspace-schedule-get workspace id)))
              (pcase-dolist (`(,verb ,status) '(("pause" paused) ("resume" active)))
                (should (equal '(:t "schedule-action" :reqId 32 :ok t) (action 3 id verb)))
                (should (eq status (plist-get (niwa-workspace-schedule-get workspace id) :status)))
                (rows (symbol-name status)))
              (setq recipients nil replies nil)
              (niwa-workspace-schedule-update
               workspace id (lambda (entry) (setf (plist-get entry :status) 'finished)
                              (plist-put entry :last-outcome 'done)))
              (rows "finished" "done")
              (niwa-test--with-captured-diagnostics nil
                (should (equal "Schedule could not be changed" (plist-get (action 3 id "resume") :message)))))
          (when (timerp niwa-schedule--timer) (cancel-timer niwa-schedule--timer)))))))

(niwa-deftest niwa-collaboration-lobby/schedule-changes
  (:doc "a store change refreshes all admitted peers once, and a viewer refresh stays local")
  (niwa-collaboration-lobby-test--with-relay
    (let ((reads 0) (process-environment (copy-sequence process-environment)) jobs)
      (setenv "TZ" "Europe/Berlin")
      (cl-letf (((symbol-function 'niwa-workspace-schedule-list)
                 (lambda (ws) (should (eq workspace ws)) (cl-incf reads) jobs)))
        (hello 1 "browser-a" 'view)
        (hello 2 "browser-b" 'owner)
        (setq reads 0 recipients nil replies nil
              jobs '((:id "s-ab1234" :name "Private" :timing (:kind interval :seconds 900)
                      :status active :due 3600 :last-outcome private-error)
                     (:id "s-cd1234" :name "One-time" :timing (:kind once :at 4200)
                      :status active :due 4300)
                     (:id "s-ef1234" :name "Recurring" :timing (:kind cron :expression "0 8 * * 1-5")
                      :status active :due 7200 :expires-at 86400)
                     (:id "s-fa1234" :name "Morning job" :timing (:kind cron :expression "0 8 * * *")
                      :status expired)))
        (run-hook-with-args 'niwa-workspace-schedule-changed-functions workspace)
        (should (= 1 reads))
        (should (equal '(1 2) (sort (copy-sequence recipients) #'<)))
        (cl-loop for frame in replies for peer in recipients
                 for rows = (plist-get frame :schedules)
                 for row = (aref rows 0) for once = (aref rows 1)
                 for weekdays = (aref rows 2) for expired = (aref rows 3) do
                 (should (equal "Europe/Berlin" (plist-get frame :timeZone)))
                 (should (equal (and (= peer 2) "Private") (plist-get row :name)))
                 (should-not (plist-member row :lastOutcome))
                 (should (= 3600 (float-time (date-to-time (plist-get row :nextRun)))))
                 (should (equal "Once" (plist-get once :timing)))
                 (should (= 4200 (float-time (date-to-time (plist-get once :onceAt)))))
                 (should-not (plist-member once :nextRun))
                 (should-not (plist-member once :expiresAt))
                 (should (equal "Weekdays at 08:00 Europe/Berlin" (plist-get weekdays :timing)))
                 (should (= 7200 (float-time (date-to-time (plist-get weekdays :nextRun)))))
                 (should (= 86400 (float-time (date-to-time (plist-get weekdays :expiresAt)))))
                 (should (equal "Daily at 08:00 Europe/Berlin" (plist-get expired :timing)))
                 (should-not (plist-member expired :nextRun)))
        (setq recipients nil)
        (send 1 '(:t "lobby-refresh"))
        (should (equal '(1) recipients))))))

(defconst niwa-collaboration-lobby-test--heartbeat
  (expand-file-name "../gateway/testdata/contract/gateway-v1.json"
                    (file-name-directory (or load-file-name buffer-file-name))))

(niwa-deftest niwa-collaboration-lobby/gateway-status
  (:doc "owner listings and poll updates show heartbeat health and rejected entries")
  (niwa-collaboration-lobby-test--with-relay
    (let* ((niwa-dispatcher-inbox-directory (file-name-concat root "inbox"))
           (niwa-dispatcher-lobby-snapshot nil)
           (inbox niwa-dispatcher-inbox-directory)
           (heartbeat (file-name-concat inbox "gateway.json"))
           (rejected (file-name-concat inbox "rejected")))
      (make-directory rejected t)
      (write-region "bad entry" nil (file-name-concat rejected "entry.json") nil 'silent)
      (write-region "bad entry" nil (file-name-concat rejected "entry.json.retry") nil 'silent)
      (niwa-dispatcher-scan)
      (hello 1 "writer" 'full)
      (should-not (seq-some (lambda (frame) (plist-member frame :gateway)) replies))
      (setq replies nil)
      (hello 2 "owner" 'owner)
      (let ((gateway (plist-get (seq-find (lambda (frame) (equal (plist-get frame :t) "lobby"))
                                          replies) :gateway)))
        (should (equal "missing" (plist-get gateway :state)))
        (should (= 2 (plist-get gateway :rejected))))
      (copy-file niwa-collaboration-lobby-test--heartbeat heartbeat)
      (cl-flet ((poll (expected)
                  (setq replies nil recipients nil)
                  (niwa-dispatcher-scan)
                  (should (equal '(2) recipients))
                  (should (equal "lobby-dispatcher" (plist-get (car replies) :t)))
                  (let ((gateway (plist-get (car replies) :gateway)))
                    (should (equal expected (plist-get gateway :state)))
                    gateway)))
        (let* ((gateway (poll "up"))
               (repo (aref (plist-get gateway :repositories) 0)))
          (should (stringp (plist-get gateway :lastPoll)))
          (should (equal '(:repo "github:FrauH0lle/niwa.el" :lastSuccess "2026-12-01T12:00:00Z"
                           :lastError "" :rateRemaining 42) repo)))
        (setq replies nil)
        (niwa-dispatcher-scan)
        (should-not replies)
        (set-file-times heartbeat (time-subtract (current-time) 91))
        (poll "down")
        (with-temp-file heartbeat
          (insert "{\"supported_schemas\":[2]}"))
        (poll "unsupported")))))

(niwa-deftest niwa-collaboration-lobby/forge-credentials
  (:doc "Only owners receive credential status, including on hosts without a dispatcher")
  (niwa-collaboration-lobby-test--with-relay
    (let ((niwa-dispatcher-inbox-directory nil)
          (niwa-dispatcher-lobby-snapshot nil)
          (niwa-dispatcher--expiry-reports nil)
          (niwa-forge-instances '(("lab" :kind gitlab :base-url "https://lab.example/gitlab"))))
      (hello 1 "writer" 'full)
      (hello 2 "owner" 'owner)
      (setq replies nil recipients nil)
      (niwa-dispatcher-report-forge-expiry '("lab" "gitlab" "https://lab.example/gitlab")
                                           "reader" 42 "2029-01-15")
      (should (equal '(2) recipients))
      (let* ((gateway (plist-get (car replies) :gateway))
             (credential (aref (plist-get gateway :credentials) 0)))
        (should (equal "2029-01-15" (plist-get credential :expiresAt))))
      (should-not (niwa-notice-store-list))
      (setq replies nil)
      (send 1 '(:t "lobby-refresh"))
      (should-not (seq-some (lambda (frame) (plist-member frame :gateway)) replies)))))

(niwa-deftest niwa-collaboration-lobby/thread-counts
  (:doc "event assignments count threads in disjoint buckets in their own workspace")
  (niwa-collaboration-lobby-test--with-relay
    (let* ((niwa-dispatcher-inbox-directory (file-name-concat root "inbox"))
           (niwa-dispatcher-lobby-snapshot nil)
           (id "s-ab1234")
           (other-id "s-ab2345")
           (key (cons (directory-file-name (niwa-workspace-root workspace)) id))
           (other (cons (file-name-concat root "elsewhere") id))
           (base '(:name "Report" :prompt "Report findings" :created-at 1
                   :status paused :preset niwa-implement :overlap skip
                   :policy (:model-provider "test:model" :reasoning-effort nil :permission-mode full-auto)
                   :event (:source "github" :repositories ["FrauH0lle/niwa.el"]
                           :kinds ["pr_opened"] :senders ["dependabot"] :ceiling "report")))
           (entries (mapcar #'json-parse-string '("{\"id\":\"one\"}" "{\"id\":\"two\"}"))))
      (dolist (job-id (list id other-id))
        (niwa-workspace-schedule-create workspace (append (list :id job-id) base)))
      (cl-flet ((record (thread assignment &rest fields)
                  (niwa-dispatcher-update-record
                   thread (lambda (_) (append (list :version 1 :thread thread :state 'open
                                                    :assignments (list (cons assignment (list :waiting entries))))
                                              fields)))))
        (record "waiting" key)
        (record "running" key :run (list :assignment key :state 'starting))
        (record "outside" other)
        (record "ended" key :ended-at 1))
      (niwa-dispatcher-update-record
       "held" (lambda (_) (list :version 1 :thread "held" :state 'open
                                :assignments (list (cons key (list :waiting entries :hold t))))))
      (niwa-dispatcher-scan)
      (hello 1 "writer" 'full)
      (should-not (seq-some (lambda (frame) (plist-member frame :threadCounts)) replies))
      (setq replies nil)
      (hello 2 "owner" 'owner)
      (let ((frame (seq-find (lambda (f) (equal (plist-get f :t) "lobby")) replies)))
        (should (= 2 (length (plist-get frame :schedules))))
        (should (equal [(:id "s-ab1234" :waiting 1 :running 1 :held 1)]
                       (plist-get frame :threadCounts))))
      (setq replies nil)
      (niwa-dispatcher-update-record "running" (lambda (record) (plist-put record :run nil)))
      (niwa-dispatcher-scan)
      (should (equal [(:id "s-ab1234" :waiting 2 :running 0 :held 1)]
                     (plist-get (car replies) :threadCounts))))))

(niwa-deftest niwa-collaboration-lobby/row-turn-state
  (:doc "a live gptel or ACP turn patches writable tiers until its row closes")
  (niwa-collaboration-lobby-test--with-relay
    (let* ((session (niwa-session-create "Phone request" workspace))
           (id (niwa-session-session-id session))
           (buffer (generate-new-buffer " *lobby turn*"))
           (view (generate-new-buffer " *lobby turn view*")))
      (unwind-protect
          (progn
            (setf (niwa-session-root-buffer session) buffer)
            (with-current-buffer view
              (setq-local niwa--data-buffer buffer
                          niwa-view--interaction-marker (copy-marker (point-min)))
              (niwa-view-interaction-initialize))
            (with-current-buffer buffer
              (org-mode)
              (insert "Saved transcript\n")
              (setq-local niwa--session session)
              (setq-local niwa--view-buffer view)
              (niwa-session-artifacts-save session buffer))
            (cl-loop for tier in '(view full owner) for peer from 1 do
                     (hello peer (format "state-%d" peer) tier))
            (cl-labels ((row ()
                          (let ((frame (seq-find (lambda (f) (equal (plist-get f :t) "lobby")) replies)))
                            (aref (plist-get frame :sessions) 0)))
                        (expect (state &optional peers)
                          (setq peers (or peers '(2 3)))
                          (niwa-test--await 2 (format "Lobby state %s did not arrive" state)
                            (>= (length replies) (length peers)))
                          (ert-info ((format "Expected lobby state: %s" state))
                            (should (equal (sort recipients #'<) peers)))
                          (should (equal replies
                                         (make-list (length peers) (list :t "lobby-session-patch"
                                                                        :id id :state state))))
                          (setq replies nil recipients nil)))
              (setq replies nil recipients nil)
              (with-current-buffer buffer
                (let ((request (niwa-request-begin session)))
                  (setf (niwa-request-fsm request)
                        (gptel-make-fsm :info (niwa-request-context request)))))
              (expect "working")
              (send 1 '(:t "lobby-refresh"))
              (should-not (plist-member (row) :state))
              (send 3 '(:t "lobby-refresh"))
              (should (equal "working" (plist-get (row) :state)))
              (setq replies nil recipients nil)
              (let ((host-only (with-current-buffer buffer
                                 (niwa--prompt-user-with-overlay
                                  "Wait" "Host only" "Proceed?" nil #'ignore t))))
                (expect "needs-emacs" '(3))
                (niwa--prompt--settle host-only 'deny)
                (expect "working" '(3)))
              (let ((patch (with-current-buffer buffer
                             (niwa--prompt-user-with-overlay
                              "Review" "Pending patch" "Apply?" nil #'ignore))))
                (with-current-buffer view
                  (overlay-put patch 'niwa--remote '(:options ((approve . "Apply"))))
                  (niwa--prompt-announce patch))
                (expect "needs-you")
                (with-current-buffer view
                  (overlay-put patch 'niwa--remote '(:body "ApplyPatch is being applied." :informational t))
                  (niwa--prompt-announce patch))
                (expect "working")
                (niwa--prompt--settle patch 'applied)
                (accept-process-output nil 0.1)
                (should-not replies))
              (let ((permission (with-current-buffer buffer
                                  (niwa-permission--prompt-async-with-content
                                   "Permit an edit?" nil #'ignore))))
                (expect "needs-you")
                (niwa--prompt--settle permission 'deny-once)
                (expect "working"))
              (let ((answer (with-current-buffer buffer
                              (niwa--prompt-user-with-overlay
                               "Review" "Pending plan" "Proceed?" nil #'ignore))))
                (with-current-buffer view
                  (overlay-put answer 'niwa--remote
                               '(:options ((approve . "Approve")) :options-owner-only t :feedback t))
                  (niwa--prompt-announce answer))
                (expect "needs-you" '(3))
                (send 2 '(:t "lobby-refresh"))
                (should (equal "working" (plist-get (row) :state)))
                (setq replies nil recipients nil)
                (niwa--prompt--settle answer 'deny)
                (expect "working" '(3)))
              (with-current-buffer buffer (niwa-request-end))
              (expect "finished")
              (let ((release (file-name-concat root "release-work"))
                    (niwa-sandbox-mode 'off) outcome)
                (unwind-protect
                    (progn
                      (with-current-buffer buffer
                        (should-not niwa--current-request)
                        (niwa-execution-start-bash
                         (lambda (result) (setq outcome result))
                         :session session :data-buffer buffer :workdir root
                         :command '("sh" "-c" "while [ ! -e release-work ]; do sleep .02; done")
                         :writable-roots (list root)
                         :read-only-p t :timeout-ms 5000 :yield-time-ms 1))
                      (with-timeout (5 (ert-fail "Managed work did not yield"))
                        (while (not outcome) (accept-process-output nil 0.02)))
                      (unless (niwa-execution-working-p session) (ert-fail outcome))
                      (expect "working")
                      (with-temp-file release)
                      (with-timeout (5 (ert-fail "Managed work did not finish"))
                        (while (niwa-execution-working-p session)
                          (accept-process-output nil 0.02)))
                      (expect "finished"))
                  (with-temp-file release)))
              (with-current-buffer buffer
                (let ((request (niwa-request-begin session)))
                  (setf (niwa-request-context request)
                        (plist-put (niwa-request-context request) :external-history t))))
              (expect "working")
              (let ((ask (with-current-buffer buffer
                           (niwa--prompt-user-with-overlay
                            "Ask" "Which scope?" "Respond" nil #'ignore))))
                (with-current-buffer view
                  (overlay-put ask 'niwa--remote (list :answer #'ignore))
                  (dotimes (_ 4) (niwa--prompt-announce ask)))
                (expect "needs-you")
                (niwa--prompt--settle ask 'aborted)
                (expect "working"))
              (cl-letf (((symbol-function 'niwa-workspace-schedule-list)
                         (lambda (_workspace &optional _strict)
                           (with-current-buffer buffer (niwa-request-end))
                           (accept-process-output nil 0.1)
                           nil)))
                (send 3 '(:t "lobby-refresh")))
              (should (equal "finished" (plist-get (row) :state)))
              (should (= 2 (cl-count "lobby-session-patch" replies
                                     :key (lambda (frame) (plist-get frame :t)) :test #'equal)))
              (setq replies nil recipients nil)
              (test-niwa-session-persistence--release-and-kill buffer session)
              (expect nil)))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (niwa-request-end))
          (test-niwa-session-persistence--release-and-kill buffer session))
        (kill-buffer view)))))

(provide 'test-niwa-collaboration-lobby)
;;; test-niwa-collaboration-lobby.el ends here
