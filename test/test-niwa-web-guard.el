;;; test-niwa-web-guard.el --- Tests for niwa-web-guard.el -*- lexical-binding: t -*-

;;; Commentary:

;; One guarded HTTP hop through the real helper.  The fixture
;; `niwa-web-guard-front.py' runs it with front.example resolving to a
;; chosen address, still vetted, whose connection reaches a local server.

;;; Code:

(require 'niwa-web-guard)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

(defconst test-niwa-web-guard--front
  (file-name-concat (file-name-directory
                     (or buffer-file-name load-file-name byte-compile-current-file))
                    "niwa-web-guard-front.py")
  "Fixture running the guard with one fake public front.")

(defmacro test-niwa-web-guard--with-front (address base &rest body)
  "Run BODY with front.example resolving to ADDRESS, served at local BASE."
  (declare (indent 2))
  `(let ((niwa-web-guard--script test-niwa-web-guard--front)
         (process-environment
          (cons (format "NIWA_WEB_GUARD_TEST_FRONT=front.example %s %s"
                        ,address (car (last (split-string ,base ":"))))
                process-environment)))
     ,@body))

(defun test-niwa-web-guard--hop (url)
  "Run one guarded hop for URL; return its status and url-http state."
  (let (result)
    (niwa-web-guard-retrieve
     url
     (lambda (status token)
       (setq result
             (list :status status :token token
                   :code (bound-and-true-p url-http-response-status)
                   :type (bound-and-true-p url-http-content-type)
                   :method (bound-and-true-p url-http-method)
                   :headers (bound-and-true-p url-http-extra-headers)
                   :body (and (bound-and-true-p url-http-end-of-headers)
                              (buffer-substring (1+ url-http-end-of-headers)
                                                (point-max)))))
       (kill-buffer))
     '(token))
    (niwa-test--await 10 "guarded hop" result)
    result))

(defun test-niwa-web-guard--refusal (url)
  "Return the error message of a guarded hop for URL."
  (cadr (plist-get (plist-get (test-niwa-web-guard--hop url) :status) :error)))

(niwa-deftest niwa-web-guard-available-p ()
  ,test
  (test)
  :doc "needs python3 from the Emacs host's own exec-path"
  (progn
    (skip-unless (executable-find "python3"))
    (should (niwa-web-guard-available-p))
    (with-temp-buffer
      (setq-local exec-path nil)
      (should (niwa-web-guard-available-p)))
    (cl-letf (((symbol-function 'executable-find) #'ignore))
      (should-not (niwa-web-guard-available-p))))

  :doc "rejects a readable helper that cannot confirm readiness"
  (let ((niwa-web-guard--script (make-temp-file "niwa-guard-" nil ".py")))
    (unwind-protect
        (progn
          (skip-unless (executable-find "python3"))
          (dolist (source '("" "raise ImportError('broken helper')\n"))
            (write-region source nil niwa-web-guard--script nil 'silent)
            (should-not (niwa-web-guard-available-p))))
      (delete-file niwa-web-guard--script)))

  :doc "times out and reaps a helper that does not finish"
  (let ((niwa-web-guard--script
         (make-temp-file "niwa-guard-" nil ".py" "import time\ntime.sleep(30)\n"))
        (niwa-web-guard--probe-timeout 0.3)
        (start (float-time)))
    (unwind-protect
        (progn
          (skip-unless (executable-find "python3"))
          (should-not (niwa-web-guard-available-p))
          (should (< 0.25 (- (float-time) start) 3))
          (should-not (get-process "niwa-web-guard-probe")))
      (delete-file niwa-web-guard--script))))

(niwa-deftest niwa-web-guard-retrieve ()
  ,test
  (test)
  :doc "returns a url-http response from a public front with the request's method"
  (let (requests)
    (niwa-test-http
     (lambda (request) (push request requests)
       '("200 OK" "Content-Type: text/plain; charset=utf-8\r\n" "front body"))
     (lambda (base)
       (test-niwa-web-guard--with-front "93.184.215.14" base
         (let* ((url-request-method "POST")
                (url-request-data "x")
                (hop (test-niwa-web-guard--hop "http://front.example/path?q=1")))
           (should-not (plist-get hop :status))
           (should (eq 'token (plist-get hop :token)))
           (should (equal '(200 "text/plain; charset=utf-8" "front body")
                          (list (plist-get hop :code) (plist-get hop :type)
                                (plist-get hop :body))))))))
    (should (equal '("POST /path?q=1 HTTP/1.1") requests)))

  :doc "reports a redirect without following it, switching a 302 to GET without Authorization"
  (let (requests)
    (niwa-test-http
     (lambda (request) (push request requests)
       '("302 Found" "Location: /next\r\n" "redirect body"))
     (lambda (base)
       (test-niwa-web-guard--with-front "93.184.215.14" base
         (let* ((url-request-method "POST")
                (url-request-extra-headers '(("Authorization" . "secret") ("X-A" . "b")))
                (hop (test-niwa-web-guard--hop "http://front.example/start")))
           (should (equal '(:error (error http-redirect-limit "http://front.example/next"))
                          (plist-get hop :status)))
           (should (equal '("GET" (("X-A" . "b")) "")
                          (list (plist-get hop :method) (plist-get hop :headers)
                                (plist-get hop :body))))))))
    (should (= 1 (length requests))))

  :doc "an HTTP error status is an http error"
  (niwa-test-http
   (lambda (_) '("500 Internal Server Error" "" "failed"))
   (lambda (base)
     (test-niwa-web-guard--with-front "93.184.215.14" base
       (should (equal '(:error (error http 500))
                      (plist-get (test-niwa-web-guard--hop "http://front.example/") :status))))))

  :doc "refuses loopback, private, special and mapped addresses before connecting"
  (let (requests)
    (niwa-test-http
     (lambda (request) (push request requests) '("200 OK" "" "reached"))
     (lambda (base)
       (let ((port (car (last (split-string base ":")))))
         (dolist (url (list base (format "http://localhost:%s/" port)
                            (format "http://[::1]:%s/" port)))
           (ert-info (url)
             (should (string-search "non-public" (test-niwa-web-guard--refusal url))))))
       (dolist (address '("10.0.0.1" "127.0.0.1" "169.254.169.254" "100.64.0.1"
                          "192.168.10.1" "192.0.2.1" "198.51.100.7" "224.0.0.1" "0.0.0.0"
                          "255.255.255.255" "::ffff:8.8.8.8" "::ffff:127.0.0.1"
                          "2002:808:808::1" "2001:0:4136:e378:8000:63bf:3fff:fdd2"
                          "2001:db8::1" "64:ff9b::808:808" "fe80::1" "fc00::1"
                          "ff0e::1" "::"))
         (ert-info (address)
           (test-niwa-web-guard--with-front address base
             (should (string-search "non-public"
                                    (test-niwa-web-guard--refusal "http://front.example/"))))))
       ;; Positive controls: the same front serves for public addresses.
       (dolist (address '("8.8.8.8" "2606:4700:4700::1111"))
         (test-niwa-web-guard--with-front address base
           (should (equal "reached" (plist-get (test-niwa-web-guard--hop
                                                "http://front.example/")
                                               :body)))))))
    (should (= 2 (length requests))))

  :doc "refuses a URL whose authority Python reads differently, before resolving"
  (niwa-test-http
   (lambda (_) '("200 OK" "" "reached"))
   (lambda (base)
     (test-niwa-web-guard--with-front "8.8.8.8" base
       (should (string-prefix-p
                "Unsupported URL"
                (test-niwa-web-guard--refusal "http://user@other.invalid@front.example/")))))))

(provide 'test-niwa-web-guard)
;;; test-niwa-web-guard.el ends here
