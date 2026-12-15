;;; niwa-browser-server.el --- Loopback viewer endpoint -*- lexical-binding: t -*-

;;; Commentary:

;; Share a single ephemeral HTTP listener between local rooms.  Only the
;; packaged viewer is public.  The transport still owns guest admission,
;; encryption and routing; neither the loopback address nor Origin is a key.

;;; Code:

(require 'cl-lib)
(require 'niwa-utilities)
(require 'websocket)

(defvar niwa-browser-server--listener nil)
(defvar niwa-browser-server--clients nil)
(defvar niwa-browser-server--rooms nil)

(defconst niwa-browser-server--directory
  (file-name-concat
   (niwa-library-source-directory (or load-file-name buffer-file-name))
   "relay" "viewer"))

(defconst niwa-browser-server--assets
  '("artifact-frame.html" "attachments.css" "attachments.js" "composer.js"
    "icon.png" "icon.svg" "index.html" "manifest.json" "markdown.LICENSE.txt"
    "markdown.js" "markdown.js.LEGAL.txt" "notifications.js" "qrcode.LICENSE.txt"
    "qrcode.js" "renderer.js" "service-worker.js" "shared-editor-layout.css"
    "shared-editor.LICENSE.txt" "shared-editor.css" "shared-editor.html"
    "shared-editor.js" "transport.js" "viewer-agent.css" "viewer-agent.js"
    "viewer-appearance.js" "viewer-artifact-discussions.js" "viewer-artifact.css"
    "viewer-artifact.js" "viewer-attention.css" "viewer-background.css"
    "viewer-background.js" "viewer-board-copy.js" "viewer-decisions.css"
    "viewer-discussions.css" "viewer-discussions.js" "viewer-dock.css"
    "viewer-editing.js" "viewer-files.js" "viewer-github.js" "viewer-goal.js"
    "viewer-header.js" "viewer-history.js" "viewer-host-account.js"
    "viewer-host.js" "viewer-lobby.js" "viewer-model-defaults.js" "viewer-name.js"
    "viewer-nav.js" "viewer-panel.css" "viewer-pinned-prompt.js"
    "viewer-presence.js" "viewer-publication.js" "viewer-requests.js"
    "viewer-room.css" "viewer-session.css" "viewer-session.js" "viewer-sheets.css"
    "viewer-store.js" "viewer-task.css" "viewer-task.js" "viewer-theme.css"
    "viewer.css" "viewer.js" "wordmark.svg")
  "Exact names, never a directory listing of a working checkout.")

(defun niwa-browser-server--policy (name)
  "Return the Content Security Policy for asset NAME."
  (pcase name
    ("artifact-frame.html"
     (concat "default-src 'none'; script-src 'unsafe-inline'; "
             "style-src 'unsafe-inline'; img-src data: blob:; media-src data: blob:; "
             "font-src data:; frame-ancestors 'self'; base-uri 'none'; "
             "form-action 'none'; sandbox allow-scripts"))
    ("shared-editor.html"
     (concat "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; "
             "img-src data:; font-src data:; connect-src 'none'; object-src 'none'; "
             "frame-src 'none'; frame-ancestors 'self'; base-uri 'none'; form-action 'none'"))
    (_ (concat "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; "
               "img-src 'self' blob:; connect-src 'self'; worker-src 'self'; "
               "manifest-src 'self'; object-src 'none'; frame-src 'self'; "
               "frame-ancestors 'none'; base-uri 'none'; form-action 'none'"))))

(defun niwa-browser-server--reply (client status &optional name body)
  "Send CLIENT one response with STATUS and optional asset NAME and BODY."
  (let ((type (pcase (and name (file-name-extension name))
                ("html" "text/html; charset=utf-8") ("css" "text/css")
                ("js" "text/javascript") ("json" "application/json")
                ("png" "image/png") ("svg" "image/svg+xml") (_ "text/plain"))))
    (process-send-string
     client (concat "HTTP/1.1 " status "\r\nConnection: close\r\nCache-Control: no-store\r\n"
                    "X-Content-Type-Options: nosniff\r\nContent-Type: " type "\r\n"
                    "Content-Security-Policy: " (niwa-browser-server--policy name) "\r\n"
                    "Content-Length: " (number-to-string (length body)) "\r\n\r\n" body))
    (delete-process client)))

(defun niwa-browser-server--serve (client target)
  "Serve CLIENT the packaged asset at TARGET or a blank 404."
  (let* ((path (car (split-string target "[?]")))
         (name (if (equal path "/") "index.html" (substring path 1)))
         (file (and (member name niwa-browser-server--assets)
                    (file-name-concat niwa-browser-server--directory name))))
    (if (and file (not (file-symlink-p file)) (file-regular-p file))
        (niwa-browser-server--reply
         client "200 OK" name
         (with-temp-buffer
           (set-buffer-multibyte nil)
           (insert-file-contents-literally file)
           (buffer-string)))
      (niwa-browser-server--reply client "404 Not Found"))))

(defun niwa-browser-server--host ()
  "Return the exact authority of the active listener."
  (format "127.0.0.1:%d" (process-contact niwa-browser-server--listener :service)))

(defun niwa-browser-server--deadline (client seconds)
  "Set CLIENT's deadline in SECONDS or clear it for nil."
  (when-let* ((timer (process-get client :deadline)))
    (cancel-timer timer))
  (process-put client :deadline (and seconds (run-at-time seconds nil #'delete-process client))))

(defun niwa-browser-server--upgrade (client room headers)
  "Upgrade CLIENT for ROOM only after validating HEADERS."
  (let ((origin (concat "http://" (niwa-browser-server--host)))
        (key (cdr (assoc "sec-websocket-key" headers))))
    (if (not (and (equal origin (cdr (assoc "origin" headers)))
                  (equal "websocket" (downcase (or (cdr (assoc "upgrade" headers)) "")))
                  (member "upgrade" (split-string
                                     (downcase (or (cdr (assoc "connection" headers)) ""))
                                     "[ \t]*,[ \t]*"))
                  (equal "13" (cdr (assoc "sec-websocket-version" headers)))
                  (string-match-p "\\`[A-Za-z0-9+/]\\{22\\}==\\'" (or key ""))))
        (niwa-browser-server--reply client "403 Forbidden")
      (let ((ws (websocket-inner-create
                 :conn client :server-conn niwa-browser-server--listener :server-p t
                 :url (car room) :origin origin :ready-state 'open
                 :accept-string (websocket-calculate-accept key)
                 ;; The sentinel owns close delivery, including abrupt EOF.
                 :on-close #'ignore)))
        (process-send-string client (websocket-get-server-response ws nil nil))
        (process-put client :room room)
        (process-put client :websocket ws)
        (niwa-browser-server--deadline client 10)
        (funcall (plist-get (cdr room) :on-open) ws)))))

(defun niwa-browser-server--request (client request)
  "Dispatch one complete HTTP/1.1 GET REQUEST from CLIENT."
  (let* ((case-fold-search nil)
         (lines (split-string (substring request 0 -4) "\r\n"))
         (target (and (string-match "\\`GET \\(/[^[:space:][:cntrl:]]*\\) HTTP/1\\.1\\'" (car lines))
                      (match-string 1 (car lines))))
         (room (assoc target niwa-browser-server--rooms))
         headers)
    (dolist (line (cdr lines))
      (if (not (string-match "\\`\\([A-Za-z0-9_-]+\\):[ \t]*\\([^\r\n]*\\)\\'" line))
          (setq target nil)
        (let ((name (downcase (match-string 1 line))))
          (when (assoc name headers) (setq target nil))
          (push (cons name (string-trim-right (match-string 2 line))) headers))))
    (cond
     ((or (not target) (assoc "transfer-encoding" headers) (assoc "content-length" headers))
      (niwa-browser-server--reply client "400 Bad Request"))
     ((not (equal (niwa-browser-server--host) (cdr (assoc "host" headers))))
      (niwa-browser-server--reply client "403 Forbidden"))
     (room (niwa-browser-server--upgrade client room headers))
     ((assoc "upgrade" headers) (niwa-browser-server--reply client "404 Not Found"))
     (t (niwa-browser-server--serve client target)))))

(defconst niwa-browser-server--message-limit (* 2 1024 1024))

(defun niwa-browser-server--frame (client ws frame)
  "Handle one masked FRAME from CLIENT, delivering whole messages to WS."
  (let ((opcode (websocket-frame-opcode frame))
        (parts (process-get client :parts)))
    (cond
     ((eq opcode 'close) (delete-process client))
     ((memq opcode '(ping pong))
      (funcall (websocket-process-frame ws frame)))
     ((not (eq opcode (if parts 'continuation 'binary)))
      (signal 'websocket-unparseable-frame nil))
     ((not (websocket-frame-completep frame))
      ;; The byte bound alone cannot limit a stream of empty fragments.
      (when (>= (length parts) 256) (signal 'websocket-unparseable-frame nil))
      (push (websocket-frame-payload frame) parts)
      (process-put client :parts parts)
      (process-put client :size (+ (or (process-get client :size) 0) (length (car parts)))))
     (t
      (when parts
        (process-put client :parts nil)
        (process-put client :size 0)
        (setf (websocket-frame-opcode frame) 'binary
              (websocket-frame-payload frame)
              (apply #'concat (nreverse (cons (websocket-frame-payload frame) parts)))
              (websocket-frame-length frame) (length (websocket-frame-payload frame))))
      (niwa-browser-server--deadline client nil)
      (funcall (plist-get (cdr (process-get client :room)) :on-message) ws frame)))))

(defun niwa-browser-server--read-frame (client data)
  "Read one frame from DATA, limiting CLIENT's message before unmasking."
  (catch 'websocket-incomplete-frame
    (websocket-ensure-length data 2)
    (unless (and (zerop (logand (aref data 0) #x70))
                 (/= 0 (logand (aref data 1) #x80)))
      (signal 'websocket-unparseable-frame nil))
    (pcase-let ((`(,size . ,width)
                 (websocket-get-payload-len (substring data 1 (min 10 (length data))))))
      (pcase (websocket-get-opcode data)
        ((or 'ping 'pong 'close)
         (unless (and (<= size 125) (>= (aref data 0) 128))
           (signal 'websocket-unparseable-frame nil)))
        ((or 'binary 'continuation)
         (when (> (+ size (or (process-get client :size) 0)) niwa-browser-server--message-limit)
           (signal 'websocket-frame-too-large nil)))
        (_ (signal 'websocket-unparseable-frame nil)))
      (websocket-ensure-length data (+ 5 width size))
      (websocket-read-frame data))))

(defun niwa-browser-server--frames (client ws bytes)
  "Read WS frames from CLIENT's BYTES, bounding even unfinished messages."
  (let ((data (concat (websocket-inflight-input ws) bytes)) frame)
    (while (and (process-live-p client) (setq frame (niwa-browser-server--read-frame client data)))
      (setq data (substring data (websocket-frame-length frame)))
      (niwa-browser-server--frame client ws frame))
    (setf (websocket-inflight-input ws) (and (process-live-p client) data))
    (when (and (process-live-p client) (not (process-get client :deadline))
               (or (not (string-empty-p data)) (process-get client :parts)))
      (niwa-browser-server--deadline client 10))))

(defun niwa-browser-server--http (client bytes)
  "Collect CLIENT's request BYTES up to the header terminator."
  (let ((request (concat (process-get client :request) bytes)))
    (cond
     ((> (length request) 16384)
      (niwa-browser-server--reply client "431 Request Header Fields Too Large"))
     ((string-match "\r\n\r\n" request)
      (process-put client :request nil)
      (if (= (match-end 0) (length request))
          (niwa-browser-server--request client request)
        (niwa-browser-server--reply client "400 Bad Request")))
     (t (process-put client :request request)))))

(defun niwa-browser-server--filter (client bytes)
  "Receive CLIENT's BYTES before or after upgrade."
  ;; A callback may yield.  Finish this chunk before reading the next.
  (set-process-filter client t)
  (condition-case err
      (unwind-protect
          (if-let* ((ws (process-get client :websocket)))
              (niwa-browser-server--frames client ws bytes)
            (niwa-browser-server--http client bytes))
        (when (process-live-p client)
          (set-process-filter client #'niwa-browser-server--filter)))
    (error
     (delete-process client)
     (unless (memq (car err) '(websocket-unparseable-frame websocket-frame-too-large file-error))
       (niwa-diagnostic-message 'global "Viewer connection failed: %s" (car err))))))

(defun niwa-browser-server--sentinel (client _event)
  "Release CLIENT's timer and notify its owner once."
  (unless (process-live-p client)
    (setq niwa-browser-server--clients (delq client niwa-browser-server--clients))
    (niwa-browser-server--deadline client nil)
    (when-let* ((ws (process-get client :websocket)))
      (process-put client :websocket nil)
      (setf (websocket-ready-state ws) 'closed)
      (condition-case err
          (funcall (plist-get (cdr (process-get client :room)) :on-close) ws)
        (error (niwa-diagnostic-message 'global "Viewer close failed: %s" (car err)))))))

(defconst niwa-browser-server--connection-limit 24)

(defun niwa-browser-server--accept (_server client _event)
  "Limit concurrent sockets and start CLIENT's HTTP deadline."
  (if (>= (length niwa-browser-server--clients) niwa-browser-server--connection-limit)
      (delete-process client)
    (push client niwa-browser-server--clients)
    (set-process-sentinel client #'niwa-browser-server--sentinel)
    (niwa-browser-server--deadline client 5)))

(defun niwa-browser-server-register (id on-open on-message on-close)
  "Register room ID and return its loopback HTTP origin, without a slash.
ID must be a unique relay room identifier (10-64 URL-safe base64 characters).
ON-OPEN and ON-CLOSE receive a WebSocket.  ON-MESSAGE receives that
socket and a complete binary `websocket-frame'."
  (let ((path (format "/r/%s?role=guest" id)))
    (unless (and (stringp id) (string-match-p "\\`[A-Za-z0-9_-]\\{10,64\\}\\'" id)
                 (not (assoc path niwa-browser-server--rooms)))
      (error "Invalid or duplicate local room"))
    (unless (process-live-p niwa-browser-server--listener)
      (unless (file-regular-p (file-name-concat niwa-browser-server--directory "index.html"))
        (error "Packaged viewer not found"))
      (setq niwa-browser-server--listener
            (make-network-process
             :name "niwa-browser" :host "127.0.0.1" :family 'ipv4 :service t
             :server t :coding 'binary :noquery t :log #'niwa-browser-server--accept
             :filter #'niwa-browser-server--filter)))
    (push (list path :on-open on-open :on-message on-message :on-close on-close)
          niwa-browser-server--rooms)
    (concat "http://" (niwa-browser-server--host))))

(defun niwa-browser-server-unregister (id)
  "Close all peers for ID, stopping the listener with its last room."
  (when-let* ((room (assoc (format "/r/%s?role=guest" id) niwa-browser-server--rooms)))
    (setq niwa-browser-server--rooms (delq room niwa-browser-server--rooms))
    (let ((last (null niwa-browser-server--rooms)))
      (when last
        (delete-process niwa-browser-server--listener)
        (setq niwa-browser-server--listener nil))
      (dolist (client (copy-sequence niwa-browser-server--clients))
        (when (or last (eq room (process-get client :room)))
          (delete-process client))))))

(provide 'niwa-browser-server)
;;; niwa-browser-server.el ends here
