;;; test-niwa-phone-request.el --- Phone request chain -*- lexical-binding: t -*-

;;; Commentary:
;; Drive an owner request over sealed lobby and room links with an offline
;; model and forge.  Keep publication, projection, and the Git push real.

;;; Code:

(require 'cl-lib)
(require 'niwa)
(require 'niwa-claude-code)
(require 'niwa-collaboration)
(require 'niwa-collaboration-lobby)
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-transport)
(require 'niwa-presets)
(require 'niwa-propose-checkout)
(require 'niwa-tool-registry)
(require 'niwa-view-stream)
(require 'helpers
         (expand-file-name "helpers" (file-name-directory load-file-name)))
(require 'niwa-collaboration-relay-test-support
         (expand-file-name "niwa-collaboration-relay-test-support" (file-name-directory load-file-name)))
(require 'niwa-propose-publisher-test-support
         (expand-file-name "niwa-propose-publisher-test-support" (file-name-directory load-file-name)))

(defconst niwa-phone-test--acp-peer
  (expand-file-name "fixtures/acp-agent.py" (file-name-directory load-file-name)))

(defun niwa-phone-test--frame (phone type &optional predicate)
  "Wait for a TYPE frame to PHONE optionally matching PREDICATE."
  (or (niwa-relay-test--pump
       (lambda () (seq-find (lambda (frame)
                              (and (equal type (plist-get frame :t))
                                   (or (not predicate) (funcall predicate frame))))
                            (plist-get phone :frames))))
      (ert-fail (list "Phone did not receive frame" type))))

(defun niwa-phone-test--send (phone frame)
  "Send FRAME on PHONE's sealed connection."
  (let ((bound (append frame (list :challenge (plist-get phone :challenge)
                                   :nonce "test-phone" :seq (cl-incf (plist-get phone :seq))))))
    (niwa-relay-test--relay-send-binary
     (plist-get phone :ws)
     (niwa-collaboration--envelope-pack
      0 (niwa-collaboration--seal (plist-get phone :key) (json-encode bound))))))

(defun niwa-phone-test--connect (link device sockets)
  "Connect using LINK as DEVICE and track the socket in the cell SOCKETS."
  (pcase-let* ((`(,room-id ,secret) (split-string (cadr (split-string link "#")) "\\."))
               (raw (niwa-collaboration--base64url-decode secret))
               (key (substring raw 0 32))
               (phone (list :key key :ws nil :frames nil :seq 0 :challenge nil))
               (socket (websocket-open
                        (format "%s/r/%s?role=guest" niwa-collaboration-relay-url room-id)
                        :on-message
                        (lambda (_ws frame)
                          (when (eq 'binary (websocket-frame-opcode frame))
                            (let ((text (niwa-collaboration--unseal
                                         key (cdr (niwa-collaboration--envelope-unpack
                                                   (websocket-frame-payload frame))))))
                              (push (json-parse-string text :object-type 'plist :false-object :json-false)
                                    (plist-get phone :frames))))))))
    (push socket (car sockets))
    (setf (plist-get phone :ws) socket
          (plist-get phone :challenge) (plist-get (niwa-phone-test--frame phone "challenge") :challenge))
    (niwa-phone-test--send
     phone (append (list :t "hello" :proto niwa-collaboration--protocol-version :guestId device
                         :writeToken (niwa-collaboration--base64url (substring raw 32 48)))
                   (when (= (length raw) 64)
                     (list :ownerToken (niwa-collaboration--base64url (substring raw 48))))))
    phone))

(defun niwa-phone-test--acp-launch (release _system mcp _model _effort &rest _)
  "Launch the local model peer with MCP tools, releasing its tool on RELEASE."
  (list :command (executable-find "python3")
        :args (list niwa-phone-test--acp-peer)
        :cwd default-directory :mcp mcp :tool-id-field :claudecode/toolUseId
        :meta `((toolRelease . ,release)
                (toolBatches . [[((name . "Propose")
                                  (args . ((title . "Fix result") (body . "Review the phone request.")))
                                  (id . "phone-proposal"))]]))))

(defun niwa-phone-test--exercise (lobby sockets controls root fork release &optional source)
  "Drive LOBBY using SOCKETS and observe CONTROLS.
Use the forge in ROOT with bare FORK.  Open the model gate at RELEASE.
When SOURCE is the fixture upstream, exercise a recorded source checkout."
  (let* ((owner (niwa-phone-test--connect (plist-get lobby :link-owner) "owner-phone" sockets))
         (full (niwa-phone-test--connect (plist-get lobby :link-full) "full-phone" sockets))
         (request '(:t "new-session" :reqId 10 :name "Phone request"
                       :prompt "Fix the result and propose it." :mode "full-auto"))
         (calls (file-name-concat root "calls")))
    (niwa-phone-test--frame owner "lobby")
    (niwa-phone-test--frame full "lobby")
    (niwa-phone-test--send owner '(:t "push-subscribe" :endpoint "https://push.test/owner"))
    (niwa-phone-test--send full '(:t "push-subscribe" :endpoint "https://push.test/full"))
    (should (niwa-relay-test--pump
             (lambda () (= 2 (cl-count "push-subscribe" (car controls)
                                       :key (lambda (event) (plist-get (cdr event) :t))
                                       :test #'equal)))))
    (niwa-phone-test--send full request)
    (should (eq :json-false (plist-get (niwa-phone-test--frame full "new-session") :ok)))
    (should-not (file-exists-p calls))
    (should (zerop (hash-table-count niwa-collaboration--rooms)))
    (niwa-phone-test--send owner request)
    (let ((reply (niwa-phone-test--frame owner "new-session")))
      (should (eq t (plist-get reply :ok)))
      (let ((room (car (hash-table-values niwa-collaboration--rooms))))
        (should (niwa-relay-test--pump
                 (lambda () (niwa-collaboration--transport-open-p (plist-get room :transport)))))
        (let* ((session (plist-get room :session))
               (session-id (niwa-session-session-id session))
               (wait-row (lambda (frame) (equal (plist-get frame :id) session-id)))
               (room-full (niwa-phone-test--connect (plist-get room :link-full) "full-phone" sockets))
               (published-record-p
                (lambda (record)
                  (let ((presentation (plist-get record :presentation)))
                    (and (equal "Propose" (plist-get presentation :name))
                         (equal "<https://github.com/owner/project/pull/1>"
                                (plist-get presentation :body))))))
               (branch (format "niwa/s/%s" session-id)))
          (when source
            (let* ((workspace (niwa-workspace-root (niwa-session-workspace session)))
                   (input (niwa-propose-publisher-test--private
                           (list :key (list 'session workspace session-id))
                           "github:owner/project/issues/31" source))
                   (private (plist-get input :checkout)))
              (niwa-propose-publisher-test--commit private "Local work" "result" "reviewed\nsecond line\n")
              (setf (niwa-session-source-text-p session) t
                    (niwa-session-working-directory session) private)))
          (niwa-phone-test--send owner '(:t "lobby-refresh"))
          (niwa-phone-test--frame
           owner "lobby" (lambda (frame) (seq-some wait-row (plist-get frame :sessions))))
          (let ((room-owner (unless source
                              (niwa-phone-test--connect (plist-get reply :link) "owner-phone" sockets))))
            (should-not (file-exists-p calls))
            (should (equal "" (niwa-propose-publisher-test--git fork "branch" "--list" "niwa/*")))
            (niwa-propose-publisher-test--write release "go\n")
            (when source
              (condition-case err
                  (niwa-phone-test--frame
                   owner "lobby-session-patch"
                   (lambda (frame) (and (funcall wait-row frame) (equal "needs-you" (plist-get frame :state)))))
                (ert-test-failed
                 (ert-fail (list err (with-current-buffer (plist-get room :data-buffer)
                                       (buffer-substring-no-properties (point-min) (point-max)))))))
              (should-not (file-exists-p (file-name-concat root "writes")))
              (let ((wakes (seq-filter (lambda (event) (equal "push" (plist-get (cdr event) :t)))
                                       (car controls))))
                (should (= 1 (length wakes)))
                (should (equal '("owner-phone") (append (plist-get (cdar wakes) :guestIds) nil))))
              (niwa-phone-test--send owner (list :t "open-session" :reqId 11 :id session-id))
              (let ((opened (niwa-phone-test--frame owner "open-session")))
                (should (eq t (plist-get opened :ok)))
                (setq room-owner (niwa-phone-test--connect (plist-get opened :link) "owner-phone" sockets)))
              (let ((card (niwa-phone-test--frame room-owner "ui-request")))
                (should (eq t (plist-get card :proposal)))
                (should (equal "diff" (plist-get card :bodyKind)))
                (niwa-phone-test--send room-owner (list :t "ui-response" :reqId (plist-get card :reqId) :option 0))))
            (unless (niwa-relay-test--pump
                     (lambda () (file-exists-p (file-name-concat root "writes"))))
              (ert-fail (list "Phone publication did not reach the forge"
                              (with-current-buffer (plist-get room :data-buffer)
                                (buffer-substring-no-properties (point-min) (point-max))))))
            (niwa-phone-test--frame
             owner "lobby-session-patch"
             (lambda (frame) (and (funcall wait-row frame) (equal "finished" (plist-get frame :state)))))
            (should-not (seq-find (lambda (frame) (equal "needs-you" (plist-get frame :state)))
                                  (plist-get full :frames)))
            (dolist (phone (if source (list room-full) (list room-owner room-full)))
              (should-not (seq-find (lambda (frame) (equal "ui-request" (plist-get frame :t)))
                                    (plist-get phone :frames))))
            ;; The row and transcript publish on separate timers.
            (when source
              (niwa-phone-test--frame room-owner "record"
                                      (lambda (frame) (funcall published-record-p (plist-get frame :record)))))
            (websocket-close (plist-get room-owner :ws)))
          (should (equal "reviewed\nsecond line"
                         (niwa-propose-publisher-test--git
                          fork "show" (concat branch ":result"))))
          (should (equal "POST /repos/owner/project/pulls\n"
                         (niwa-propose-publisher-test--read (file-name-concat root "writes"))))
          (let ((resumed (niwa-phone-test--connect (plist-get reply :link) "owner-phone" sockets)))
            (niwa-phone-test--frame
             resumed "snapshot-chunk"
             (lambda (frame) (seq-some published-record-p (plist-get frame :records))))))))))

(defun niwa-phone-test--chain (acp &optional reviewed)
  "Run the owner request chain through gptel, or Claude Code for ACP.
With REVIEWED, require the retained phone approval for source-text runs."
  (niwa-propose-publisher-test--with-forge
   (unless reviewed
     (niwa-propose-publisher-test--commit checkout "Local work" "result" "reviewed\nsecond line\n"))
   (let* ((default-directory (file-name-as-directory checkout))
          (niwa-user-dir (file-name-as-directory (file-name-concat root "niwa")))
          (niwa-workspace--registry (make-hash-table :test #'equal))
          (niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
          (niwa-collaboration--rooms (niwa-test-room-registry))
          (port (niwa-relay-test--free-port))
          (niwa-collaboration-relay-url (format "ws://127.0.0.1:%d" port))
          (niwa-collaboration-remote-interactions t)
          (niwa-test-allow-provider-requests t) ; Only a loopback model is registered.
          (gptel--known-backends nil)
          (gptel--known-presets nil)
          (gptel--known-tools nil)
          (gptel-use-curl t)
          (niwa-default-chat-preset 'implement)
          (niwa-preset--registry nil)
          (niwa-tool--registry (make-hash-table :test #'equal))
          (niwa-tool--resolve-cache (make-hash-table :test #'equal))
          (gptel-model (if acp 'sonnet 'phone-model))
          (gptel-backend
           (if acp (niwa-claude-code-register)
             (gptel-make-openai "Phone model" :key "fixture"
                                :protocol "http" :host (substring endpoint (length "http://"))
                                :endpoint "/v1/chat/completions" :stream nil :models '(phone-model))))
          (niwa-claude-code-directory (file-name-concat root "claude"))
          (kill-emacs-hook nil)
          (release (file-name-concat root "phone-model-release"))
          (sockets (list nil))
          (controls (list nil))
          lobby)
     (niwa-tool-ensure "Propose")
     (niwa-define-preset niwa-implement
       :system "Phone request fixture"
       :tools ((:tool "Propose")))
     (save-window-excursion
       (niwa-relay-test--with-path-capture
        (let ((relay (niwa-relay-test--stub-relay-start
                      (list nil) port
                      (lambda (path text)
                        (push (cons path (niwa-collaboration--frame-decode text)) (car controls))))))
          (cl-letf (((symbol-function 'niwa-claude-code-launch)
                     (apply-partially #'niwa-phone-test--acp-launch release)))
            (unwind-protect
                (progn
                  (setq lobby (niwa-collaboration-lobby-start checkout))
                  (should (niwa-relay-test--pump
                           (lambda () (niwa-collaboration--transport-open-p (plist-get lobby :transport)))))
                  (niwa-phone-test--exercise
                   lobby sockets controls root fork (if acp (concat release "-release") release)
                   (and reviewed upstream)))
              (dolist (socket (car sockets)) (websocket-close socket))
              (dolist (room (hash-table-values niwa-collaboration--rooms))
                (when-let* ((buffer (plist-get room :data-buffer)) ((buffer-live-p buffer)))
                  (niwa-collaboration--discard-created-session room buffer)))
              (when lobby (niwa-collaboration-lobby--stop lobby 'test))
              (niwa-relay-test--stub-relay-stop relay)))))))))

(ert-deftest niwa-phone-request-gptel ()
  (niwa-phone-test--chain nil))

(ert-deftest niwa-phone-request-claude-code-acp ()
  (unless (executable-find "python3") (ert-skip "Python 3 is required for the ACP model peer"))
  (niwa-phone-test--chain t))

(ert-deftest niwa-phone-request-source-text-review ()
  (niwa-phone-test--chain nil t))

(provide 'test-niwa-phone-request)
;;; test-niwa-phone-request.el ends here
