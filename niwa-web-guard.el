;;; niwa-web-guard.el --- Guarded HTTP transport for web tools -*- lexical-binding: t -*-

;;; Commentary:

;; Restricted sessions fetch the web through `scripts/niwa-web-guard.py',
;; one isolated helper per hop on the Emacs host.  The helper dials the
;; host Emacs parsed, refusing a URL its own parser reads differently,
;; refuses any non-public address, connects to exactly the vetted one,
;; verifies TLS against the URL's host name, and uses no proxy.  It never
;; follows a redirect: `niwa-web-guard-retrieve' leaves a url-http
;; compatible response buffer, so the caller decides every hop and each
;; hop is resolved and vetted again.  There is no fallback to url.el.

;;; Code:

(require 'cl-lib)
(require 'mail-utils)
(require 'niwa-utilities)
(require 'url-expand)
(require 'url-parse)

;; `url-http'
(defvar url-http-content-type)
(defvar url-http-data)
(defvar url-http-end-of-headers)
(defvar url-http-extra-headers)
(defvar url-http-method)
(defvar url-http-response-status)

(defvar niwa-web-guard--script
  (file-name-concat
   (niwa-library-source-directory (or load-file-name buffer-file-name))
   "scripts" "niwa-web-guard.py")
  "Helper that performs one guarded HTTP request.")

(defvar niwa-web-guard--timeout 30
  "Socket timeout in seconds for one guarded hop.")

(defvar niwa-web-guard--probe-timeout 1.0
  "Maximum seconds to wait for the offline helper self-check.")

(defmacro niwa-web-guard--on-host (&rest body)
  "Run BODY with the Emacs host's defaults, not workspace-local ones.
A buffer-local variable `exec-path' or `process-environment', or a
buffer's directory, such as direnv's, must not choose or configure the
helper."
  (declare (indent 0) (debug t))
  `(let ((default-directory (file-name-directory niwa-web-guard--script))
         (exec-path (default-value 'exec-path))
         (process-environment (default-value 'process-environment)))
     ,@body))

;;;###autoload
(defun niwa-web-guard-available-p ()
  "Return non-nil when guarded web retrieval can run on the Emacs host."
  (niwa-web-guard--on-host
    (condition-case nil
        (when-let* (((not (file-remote-p niwa-web-guard--script)))
                    (python (executable-find "python3"))
                    ((file-readable-p niwa-web-guard--script)))
          (let ((deadline (+ (float-time) niwa-web-guard--probe-timeout))
                (ready "niwa-web-guard ready\n")
                (reply "") process remaining)
            (unwind-protect
                (progn
                  (setq process
                        (make-process
                         :name "niwa-web-guard-probe" :noquery t
                         :connection-type 'pipe :coding 'binary
                         :command (list python "-I" niwa-web-guard--script "--self-check")
                         :sentinel #'ignore
                         :filter (lambda (_ chunk)
                                   (setq reply
                                         (when (and reply (<= (+ (length reply) (length chunk))
                                                              (length ready)))
                                           (concat reply chunk))))))
                  (while (and (> (setq remaining (- deadline (float-time))) 0)
                              (or (accept-process-output process remaining nil 1)
                                  (process-live-p process))))
                  (and (eq (process-status process) 'exit)
                       (zerop (process-exit-status process))
                       (equal reply ready)))
              (when process (delete-process process)))))
      (error nil))))

(defun niwa-web-guard--start (url request callback cbargs)
  "Run the helper on REQUEST for URL; return its response buffer.
CALLBACK receives the url.el STATUS and CBARGS in that buffer when the
helper exits, unless the buffer was killed first."
  (let ((buffer (generate-new-buffer " *niwa-web-guard*"))
        (object (url-generic-parse-url url)))
    (with-current-buffer buffer
      (set-buffer-multibyte nil)
      ;; Owners find and release their buffers through these arguments.
      (setq-local url-callback-arguments (cons nil cbargs))
      (setq-local url-current-object object))
    (let ((process
           (niwa-web-guard--on-host
             (make-process
              :name "niwa-web-guard" :buffer buffer :noquery t
              :connection-type 'pipe :coding 'binary
              :command (list (executable-find "python3") "-I" niwa-web-guard--script)
              :sentinel
              (lambda (process _event)
                (when (and (memq (process-status process) '(exit signal))
                           (buffer-live-p buffer))
                  (with-current-buffer buffer
                    (apply callback (niwa-web-guard--status (process-exit-status process))
                           cbargs))))))))
      (process-send-string
       process
       (encode-coding-string
        (json-serialize
         (append request
                 ;; The helper dials what Emacs parsed and authorized.
                 (list :url url :scheme (url-type object)
                       :host (string-remove-suffix
                              "]" (string-remove-prefix "[" (or (url-host object) "")))
                       :port (url-port object) :timeout niwa-web-guard--timeout)))
        'utf-8))
      (process-send-eof process))
    buffer))

(defun niwa-web-guard--status (exit)
  "Return the url.el status of the helper response in this buffer.
EXIT is the helper's exit status."
  (goto-char (point-min))
  (cond
   ((not (eql exit 0))
    (list :error (list 'error (string-trim (decode-coding-string (buffer-string) 'utf-8)))))
   ((not (looking-at "HTTP/1\\.1 \\([0-9]\\{3\\}\\) "))
    ;; A check-only request succeeds with no response at all.
    (unless (zerop (buffer-size))
      (list :error (list 'error "Malformed guarded response"))))
   (t
    (let ((code (string-to-number (match-string 1))))
      (if (not (search-forward "\n\n" nil t))
          (list :error (list 'error "Malformed guarded response"))
        (setq-local url-http-response-status code)
        (setq-local url-http-end-of-headers (copy-marker (1- (point))))
        (let ((location (save-restriction
                          (narrow-to-region (point-min) (point))
                          (setq-local url-http-content-type
                                      (mail-fetch-field "content-type"))
                          (mail-fetch-field "location"))))
          (cond
           ((and location (<= 300 code 399))
            ;; Prepare the next hop the way url-http does.
            (when (memq code '(302 303))
              (setq-local url-http-method "GET")
              (setq-local url-http-data nil))
            (list :error (list 'error 'http-redirect-limit
                               (url-expand-file-name location url-current-object))))
           ((>= code 400) (list :error (list 'error 'http code))))))))))

(defun niwa-web-guard-retrieve (url callback cbargs &optional _silent _inhibit-cookies)
  "Retrieve URL over one guarded hop, like `url-retrieve' without redirects.
The request uses `url-request-method', `url-request-data',
`url-request-extra-headers' and `url-mime-accept-string'.  CALLBACK
receives (STATUS . CBARGS) in the response buffer, which carries the
url-http variables a redirect or body parser reads.  A redirect is
reported as url-http's `http-redirect-limit' error, never followed."
  (let* ((method (or url-request-method "GET"))
         (headers (cl-remove "Authorization" url-request-extra-headers
                             :key #'car :test #'equal))
         (buffer (niwa-web-guard--start
                  url
                  (list :method method
                        :data (if url-request-data
                                  (base64-encode-string url-request-data t)
                                :null)
                        :headers (vconcat
                                  (mapcar (lambda (header) (vector (car header) (cdr header)))
                                          (append
                                           url-request-extra-headers
                                           (and url-mime-accept-string
                                                (list (cons "Accept" url-mime-accept-string)))
                                           (list (cons "User-Agent"
                                                       (format "URL/Emacs Emacs/%s"
                                                               emacs-version)))))))
                  callback cbargs)))
    (with-current-buffer buffer
      (setq-local url-http-method method)
      (setq-local url-http-data url-request-data)
      (setq-local url-http-extra-headers headers))
    buffer))

(defun niwa-web-guard-check (url callback cbargs)
  "Vet URL's host without connecting; return the check's buffer.
CALLBACK receives (STATUS . CBARGS) like `niwa-web-guard-retrieve', with
a nil STATUS when every address of the host is public."
  (niwa-web-guard--start url '(:check t) callback cbargs))

(provide 'niwa-web-guard)
;;; niwa-web-guard.el ends here
