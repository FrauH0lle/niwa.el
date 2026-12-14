;;; test-niwa-browser-server.el --- Loopback viewer tests -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the HTTP and WebSocket boundaries over real loopback sockets.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-browser-server)

(defmacro niwa-browser-test--wait (condition)
  "Wait briefly for CONDITION while serving both ends of a connection."
  `(with-timeout (3 (ert-fail ',condition))
     (while (not ,condition) (accept-process-output nil 0.01))))

(defun niwa-browser-test--connect (origin)
  "Connect to ORIGIN and collect raw response bytes."
  (make-network-process
   :name "niwa-browser-test" :family 'ipv4 :host "127.0.0.1"
   :service (string-to-number (car (last (split-string origin ":"))))
   :coding 'binary :noquery t :sentinel #'ignore
   :filter (lambda (process bytes)
             (process-put process :reply (concat (process-get process :reply) bytes)))))

(defun niwa-browser-test--get (origin path &optional headers host)
  "Fetch PATH from ORIGIN with optional HEADERS and HOST override."
  (let ((client (niwa-browser-test--connect origin)))
    (unwind-protect
        (progn
          (process-send-string
           client (concat "GET " path " HTTP/1.1\r\nHost: " (or host (substring origin 7))
                          "\r\n" headers "\r\n"))
          (niwa-browser-test--wait (not (process-live-p client)))
          (process-get client :reply))
      (delete-process client))))

(defun niwa-browser-test--join (origin id)
  "Open a real guest socket for ID on ORIGIN."
  (let ((ws (websocket-open
             (concat "ws" (substring origin 4) "/r/" id "?role=guest")
             :custom-header-alist (list (cons "Origin" origin)))))
    (niwa-browser-test--wait (eq (websocket-ready-state ws) 'open))
    ws))

(niwa-deftest niwa-browser-server-register
  (:vars* ((id "Room_1234-ab") opened messages closed
           (origin (niwa-browser-server-register
                    id (lambda (ws) (push ws opened))
                    (lambda (ws frame) (push (cons ws frame) messages))
                    (lambda (ws) (push ws closed)))))
   :after-each (niwa-browser-server-unregister id))
  ,test
  (test)
  :doc "Only packaged assets are public, with per-document policies and exact bytes"
  (progn
    (should (string-match-p "\\`http://127\\.0\\.0\\.1:[1-9][0-9]*\\'" origin))
    (should (equal [127 0 0 1] (substring (process-contact niwa-browser-server--listener :local) 0 4)))
    (dolist (entry '(("/?local" "index.html" "text/html" "frame-ancestors 'none'")
                     ("/shared-editor.html" "shared-editor.html" "text/html" "connect-src 'none'")
                     ("/artifact-frame.html" "artifact-frame.html" "text/html" "sandbox allow-scripts")
                     ("/icon.png" "icon.png" "image/png" "script-src 'self'")
                     ("/viewer.js" "viewer.js" "text/javascript" "script-src 'self'")))
      (pcase-let* ((`(,path ,name ,type ,policy) entry)
                   (reply (niwa-browser-test--get origin path))
                   (end (string-match "\r\n\r\n" reply))
                   (header (substring reply 0 end)))
        (should (string-prefix-p "HTTP/1.1 200 " header))
        (should (string-search (concat "Content-Type: " type) header))
        (should (string-search "Content-Security-Policy: default-src 'none'" header))
        (should (string-search policy header))
        (should (equal (substring reply (+ end 4))
                       (with-temp-buffer
                         (set-buffer-multibyte nil)
                         (insert-file-contents-literally
                          (file-name-concat niwa-browser-server--directory name))
                         (buffer-string))))))
    (dolist (path '("/../main.go" "//index.html" "/%2e%2e/README.md" "/unknown.js" "/viewer.js~"))
      (should (string-prefix-p "HTTP/1.1 404" (niwa-browser-test--get origin path))))
    (should (string-prefix-p "HTTP/1.1 403" (niwa-browser-test--get origin "/" nil "localhost"))))

  :doc "An unlisted file beside viewer assets cannot be served even via a listed symlink"
  (let* ((niwa-browser-server--directory (make-temp-file "niwa-viewer-" t))
         (extra (file-name-concat niwa-browser-server--directory "extra.js")))
    (unwind-protect
        (progn
          (with-temp-file extra (insert "not a viewer asset"))
          (make-symbolic-link extra (file-name-concat niwa-browser-server--directory "viewer.js"))
          (dolist (path '("/extra.js" "/viewer.js"))
            (should (string-prefix-p "HTTP/1.1 404" (niwa-browser-test--get origin path)))))
      (delete-directory niwa-browser-server--directory t)))

  :doc "Guest route requires the exact Host, Origin and room before upgrade"
  (let* ((path (concat "/r/" id "?role=guest"))
         (base (concat "Upgrade: websocket\r\nConnection: Upgrade\r\n"
                       "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n"))
         (valid (concat base "Origin: " origin "\r\n")))
    (dolist (args (list (list path base) (list path valid "localhost")
                        (list path (concat base "Origin: null\r\n"))
                        (list path (concat valid "oRiGiN: https://example.org\r\n"))
                        (list path (concat valid "Host: localhost\r\n"))
                        (list (concat "/r/" id "?role=host") valid)
                        (list (downcase path) valid)))
      (should (string-prefix-p "HTTP/1.1 4" (apply #'niwa-browser-test--get origin args))))
    (should-not opened)
    (should-not closed))

  :doc "The connection cap and absolute header deadline cover incomplete requests"
  (let ((niwa-browser-server--connection-limit 1)
        (first (niwa-browser-test--connect origin)) second)
    (unwind-protect
        (progn
          (process-send-string first "GET / HTTP/1.1\r\n")
          (niwa-browser-test--wait niwa-browser-server--clients)
          (niwa-browser-test--wait (process-get (car niwa-browser-server--clients) :request))
          (setq second (niwa-browser-test--connect origin))
          (niwa-browser-test--wait (not (process-live-p second)))
          (let* ((client (car niwa-browser-server--clients))
                 (timer (process-get client :deadline)))
            (should (memq timer timer-list))
            (process-send-string first "Host: ")
            (niwa-browser-test--wait (string-suffix-p "Host: " (process-get client :request)))
            (should (eq timer (process-get client :deadline)))
            (cancel-timer timer)
            (timer-activate (timer-set-time timer (current-time)))
            (niwa-browser-test--wait (not (process-live-p first))))
          (should-not niwa-browser-server--clients)
          (should (string-prefix-p "HTTP/1.1 431"
                                   (niwa-browser-test--get origin "/" (make-string 16384 ?x)))))
      (delete-process first)
      (when second (delete-process second))))

  :doc "Masked fragments become one binary message and release the first-message deadline"
  (let* ((guest (niwa-browser-test--join origin id))
         (server (car opened))
         (client (websocket-conn server)))
    (should (equal origin (websocket-origin server)))
    (should (process-get client :deadline))
    (websocket-send guest (make-websocket-frame :opcode 'binary :payload (unibyte-string 0 255)))
    (niwa-browser-test--wait (process-get client :parts))
    (should-not messages)
    (websocket-send guest (make-websocket-frame :opcode 'continuation :payload "xyz" :completep t))
    (niwa-browser-test--wait messages)
    (should-not (process-get client :deadline))
    (should (eq (caar messages) server))
    (let ((frame (cdar messages)))
      (should (eq (websocket-frame-opcode frame) 'binary))
      (should (websocket-frame-completep frame))
      (should (equal (websocket-frame-payload frame) (concat (unibyte-string 0 255) "xyz"))))
    (process-send-string (websocket-conn guest) (unibyte-string #x82))
    (niwa-browser-test--wait (process-get client :deadline))
    ;; Declared size alone exceeds the relay limit, without sending the payload.
    (process-send-string (websocket-conn guest) (unibyte-string #xff 0 0 0 0 0 32 0 1))
    (niwa-browser-test--wait (not (process-live-p (websocket-conn guest))))
    (should (equal closed opened))
    (should (= (length messages) 1))))

(niwa-deftest niwa-browser-server--filter
  (:doc "A yielding callback cannot reorder buffered messages or deliver after close")
  (let ((id "socket-order") guest seen closed)
    (cl-labels ((encode (payload)
                  (websocket-encode-frame
                   (make-websocket-frame :opcode 'binary :payload payload :completep t) t))
                (receive (ws frame)
                  (let ((payload (websocket-frame-payload frame)))
                    (when (equal payload "a")
                      (process-send-string (websocket-conn guest)
                                           (concat (encode "c") (encode "d")))
                      (accept-process-output nil 0.02))
                    (push payload seen)
                    (when (equal payload "c") (websocket-close ws)))))
      (unwind-protect
          (let ((origin (niwa-browser-server-register
                         id #'ignore #'receive (lambda (ws) (push ws closed)))))
            (setq guest (niwa-browser-test--join origin id))
            (process-send-string (websocket-conn guest) (concat (encode "a") (encode "b")))
            (niwa-browser-test--wait (not (websocket-openp guest)))
            (should (equal (reverse seen) '("a" "b" "c")))
            (should (= (length closed) 1)))
        (niwa-browser-server-unregister id)))))

(niwa-deftest niwa-browser-server-unregister
  (:doc "Unregister only closes that room, then stops the last listener and pending sockets")
  (let* ((one "room-one-01") (two "room-two-02") closed pending
         (origin (niwa-browser-server-register one #'ignore #'ignore
                                               (lambda (ws) (push ws closed))))
         (listener niwa-browser-server--listener))
    (unwind-protect
        (progn
          (should (equal origin (niwa-browser-server-register two #'ignore #'ignore #'ignore)))
          (should-error (niwa-browser-server-register one #'ignore #'ignore #'ignore))
          (let ((a (niwa-browser-test--join origin one))
                (b (niwa-browser-test--join origin one))
                (c (niwa-browser-test--join origin two)))
            (niwa-browser-server-unregister one)
            (niwa-browser-test--wait (not (or (websocket-openp a) (websocket-openp b))))
            (should (= (length closed) 2))
            (should (websocket-openp c))
            (setq pending (niwa-browser-test--connect origin))
            (niwa-browser-test--wait (= 2 (length niwa-browser-server--clients)))
            (niwa-browser-server-unregister two)
            (niwa-browser-test--wait (not (or (process-live-p pending) (websocket-openp c))))
            (should-not (process-live-p listener))
            (should-not niwa-browser-server--clients)))
      (niwa-browser-server-unregister one)
      (niwa-browser-server-unregister two)
      (when pending (delete-process pending)))))

(provide 'test-niwa-browser-server)
;;; test-niwa-browser-server.el ends here
