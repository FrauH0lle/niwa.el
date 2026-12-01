;;; niwa-dispatcher-lobby-test-support.el --- Dispatcher lobby wire fixture -*- lexical-binding: t; -*-

;;; Commentary:

;; Admit owner and full guests on the real relay and read their sealed replies.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'json)
(require 'seq)
(require 'niwa-collaboration-lobby)
(require 'niwa-collaboration-transport)
(require 'niwa-notice-store)
(require 'niwa-sleep)
(require 'niwa-collaboration-relay-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name byte-compile-current-file))
                           "niwa-collaboration-relay-test-support"))

(defconst niwa-dispatcher-lobby-test--relay-source
  (expand-file-name "../relay/" (file-name-directory (or load-file-name buffer-file-name))))

(defvar niwa-dispatcher-lobby-test--fixture nil
  "Active fixture's lobby, owner and full peer, and observed push controls.")

(defconst niwa-dispatcher-lobby-test--owner "owner-guest")
(defconst niwa-dispatcher-lobby-test--full "full-guest")

(defun niwa-dispatcher-lobby-test--join (link guest-id)
  "Dial bearer LINK as GUEST-ID and return its socket, frames and sender."
  (pcase-let* ((`(,origin ,fragment) (split-string link "/#"))
               (`(,room ,secret) (split-string fragment "\\."))
               (tokens (niwa-collaboration--base64url-decode secret))
               (key (substring tokens 0 32))
               (frames (list nil))
               (seq 0)
               (ws (websocket-open
                    (format "ws%s/r/%s?role=guest" (substring origin 4) room)
                    :on-message
                    (lambda (_ws frame)
                      (when (eq 'binary (websocket-frame-opcode frame))
                        (push (niwa-collaboration--frame-decode
                               (niwa-collaboration--unseal key (substring (websocket-frame-payload frame) 4)))
                              (car frames)))))))
    (condition-case err
        (let* ((hello (should (niwa-relay-test--pump (lambda () (caar frames)))))
               (challenge (plist-get hello :challenge))
               (send (lambda (type &rest fields)
                       (let* ((frame (append (list :t type :seq (cl-incf seq) :nonce guest-id
                                                   :challenge challenge) fields))
                              (sealed (niwa-collaboration--seal key (json-encode frame))))
                         (websocket-send ws (make-websocket-frame
                                             :opcode 'binary :completep t
                                             :payload (niwa-collaboration--envelope-pack 0 sealed)))))))
          (should (equal (plist-get hello :t) "challenge"))
          (should (stringp challenge))
          (apply send "hello" :proto niwa-collaboration--protocol-version :guestId guest-id
                 :writeToken (niwa-collaboration--base64url (substring tokens 32 48))
                 (when (> (length tokens) 48)
                   (list :ownerToken (niwa-collaboration--base64url (substring tokens 48)))))
          (funcall send "push-subscribe" :endpoint (format "https://127.0.0.1/%s" guest-id))
          (list ws frames send))
      ((error quit) (websocket-close ws) (signal (car err) (cdr err))))))

(defun niwa-dispatcher-lobby-test--frames (peer type)
  "Return PEER's decoded frames of TYPE, newest first."
  (seq-filter (lambda (frame) (equal (plist-get frame :t) type)) (caadr peer)))

(defun niwa-dispatcher-lobby-test--call (root workspace body)
  "Run BODY with a relay built under ROOT and the lobby of WORKSPACE."
  (let* ((directory (make-temp-file (file-name-concat root "relay-") t))
         (binary (file-name-concat directory "relay"))
         (port (niwa-relay-test--free-port))
         (niwa-collaboration-relay-url (format "ws://127.0.0.1:%d" port))
         (niwa-collaboration-relay-host-token nil)
         (niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
         (niwa-workspace--registry (copy-hash-table niwa-workspace--registry))
         (kill-emacs-hook (copy-sequence kill-emacs-hook))
         (niwa-sleep-inhibit nil)
         relay lobby owner full subscribed pushes)
    (let ((observe (lambda (ws text)
                     (when (eq ws (plist-get (plist-get lobby :transport) :ws))
                       (let ((control (niwa-collaboration--frame-decode text)))
                         (pcase (plist-get control :t)
                           ("push-subscribe" (push (plist-get control :guestId) subscribed))
                           ("push" (push control pushes))))))))
      (unwind-protect
          (progn
            (with-temp-buffer
              (setq default-directory niwa-dispatcher-lobby-test--relay-source)
              (unless (eq 0 (call-process "go" nil t nil "build" "-mod=readonly" "-modcacherw" "-o" binary "."))
                (error "Relay build failed: %s" (buffer-string))))
            (setq relay (make-process :name "niwa-dispatcher-test-relay" :noquery t
                                      :command (list binary "-addr" (format "127.0.0.1:%d" port)
                                                     "-vapid-key-file" (file-name-concat directory "vapid.pem"))
                                      :filter #'ignore :sentinel #'ignore))
            (should (niwa-relay-test--pump
                     (lambda ()
                       (should (process-live-p relay))
                       (ignore-errors
                         (delete-process (open-network-stream "niwa-relay-ready" nil "127.0.0.1" port))
                         t))))
            (setq lobby (niwa-collaboration-lobby-start
                         (if (stringp workspace) workspace (niwa-workspace-root workspace))))
            (should (niwa-relay-test--pump
                     (lambda () (niwa-collaboration--transport-open-p (plist-get lobby :transport)))))
            ;; Loopback push URLs cannot pass the relay's public-address check.
            (add-function :after (symbol-function 'websocket-send-text) observe)
            (setq owner (niwa-dispatcher-lobby-test--join (plist-get lobby :link-owner)
                                                         niwa-dispatcher-lobby-test--owner)
                  full (niwa-dispatcher-lobby-test--join (plist-get lobby :link-full)
                                                        niwa-dispatcher-lobby-test--full))
            (should (niwa-relay-test--pump
                     (lambda () (and (member niwa-dispatcher-lobby-test--owner subscribed)
                                     (member niwa-dispatcher-lobby-test--full subscribed)
                                     (niwa-dispatcher-lobby-test--frames owner "owner-notices")
                                     (niwa-dispatcher-lobby-test--frames full "lobby")))))
            (let ((niwa-dispatcher-lobby-test--fixture
                   (list lobby owner full (lambda () (prog1 pushes (setq pushes nil))))))
              (funcall body)))
        (remove-function (symbol-function 'websocket-send-text) observe)
        (dolist (peer (list owner full)) (when peer (websocket-close (car peer))))
        (when lobby (niwa-collaboration-lobby--stop lobby 'user-stop))
        (when relay (delete-process relay))
        (delete-directory directory t)))))

(cl-defmacro niwa-dispatcher-lobby-test--with-lobby ((root workspace) &body body)
  "Run BODY with a real WORKSPACE lobby and relay built under temporary ROOT."
  (declare (indent 1))
  `(niwa-dispatcher-lobby-test--call ,root ,workspace (lambda () ,@body)))

(defun niwa-dispatcher-lobby-test--assert-notice (thread text &optional no-push)
  "Assert that THREAD's stored TEXT is owner-only and wakes only the owner.
With NO-PUSH, assert that no new push was sent since the previous check."
  (pcase-let* ((`(,lobby ,owner ,full ,take-pushes) niwa-dispatcher-lobby-test--fixture)
               (root (plist-get lobby :directory))
               (notice (should (seq-find (lambda (n) (equal (plist-get n :thread) thread))
                                         (niwa-notice-store-list root))))
               (cause (should (seq-find (lambda (c) (equal (plist-get c :text) text))
                                        (plist-get notice :causes))))
               (full-listings (length (niwa-dispatcher-lobby-test--frames full "lobby"))))
    (setcar (cadr owner) nil)
    (funcall (nth 2 owner) "lobby-refresh")
    (dotimes (_ 2) (funcall (nth 2 full) "lobby-refresh"))
    (let ((snapshot (should (niwa-relay-test--pump
                             (lambda () (car (niwa-dispatcher-lobby-test--frames owner "owner-notices")))))))
      (should (equal (plist-get snapshot :nonce) niwa-dispatcher-lobby-test--owner))
      (let* ((group (seq-find (lambda (item) (equal (plist-get item :workspace) root))
                              (plist-get snapshot :groups)))
             (row (seq-find (lambda (item) (equal (plist-get item :id) (plist-get notice :id)))
                            (plist-get group :notices))))
        (should (seq-some (lambda (item) (and (equal (plist-get item :text) text)
                                             (equal (plist-get item :key) (plist-get cause :key))))
                          (plist-get row :causes)))))
    ;; The second listing proves the full peer finished its first refresh.
    (should (niwa-relay-test--pump
             (lambda () (= (length (niwa-dispatcher-lobby-test--frames full "lobby")) (+ full-listings 2)))))
    (should-not (niwa-dispatcher-lobby-test--frames full "owner-notices"))
    (should (equal (funcall take-pushes)
                   (unless no-push `((:t "push" :guestIds (,niwa-dispatcher-lobby-test--owner))))))))

(provide 'niwa-dispatcher-lobby-test-support)
;;; niwa-dispatcher-lobby-test-support.el ends here
