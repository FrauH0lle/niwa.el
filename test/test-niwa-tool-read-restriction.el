;;; test-niwa-tool-read-restriction.el --- Restricted native tool tests -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the registered native tools and their confined search helpers.

;;; Code:

(require 'niwa-execution)
(require 'niwa-permission-queue)
(require 'niwa-pipeline)
(require 'niwa-sandbox)
(require 'niwa-tool-fs)
(require 'niwa-tool-web)
(require 'niwa-tools)
(require 'mcp)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

(defconst niwa-tool-read-restriction-test--mcp-fixture
  (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                    "fixtures/toolcall-mcp.py"))

(defun niwa-tool-read-restriction-test--call (name args &optional category)
  "Run registered NAME in CATEGORY with ARGS and return its provider result."
  (let (result)
    (niwa-pipeline-run-tool (niwa-tool-get name category) (lambda (value) (setq result value)) args)
    (niwa-test--await 10 "registered tool settlement" result)
    (should (stringp result))
    result))

(defun niwa-tool-read-restriction-test--raw-probe (tool)
  "Dispatch raw MCP TOOL through gptel's actual tool-use handler."
  (let* ((gptel-confirm-tool-calls nil)
         (call (list :name "Probe" :id "probe" :args '(:payload (:flag t :label "raw-echo"))))
         (fsm (gptel-make-fsm :state 'TOOL :table '((TOOL . ((t . TRET))))
                              :handlers '((TRET ignore))
                              :info (list :buffer (current-buffer) :backend 'fixture
                                          :tools (list tool) :tool-use (list call)))))
    (gptel--handle-tool-use fsm)
    (niwa-test--await 10 "raw gptel tool settlement" (plist-get call :result))
    (plist-get call :result)))

(ert-deftest niwa-tool-read-restriction-direct-paths ()
  (let* ((parent (make-temp-file "niwa-native-restriction-" t))
         (root (file-name-concat parent "project"))
         (workspace (niwa-workspace--create :root root :id root :type 'project))
         (session (niwa-session--create :workspace workspace :working-directory root
                                        :touched-files (make-hash-table :test #'equal)
                                        :permission-mode 'full-auto))
         (allowed (file-name-concat root "allowed.txt"))
         (outside (file-name-concat parent "other-workspace" "outside.txt"))
         (state (file-name-concat root ".niwa" "sessions" "other-session" "transcript.txt"))
         (mount (file-name-concat root "git" "HOST" "mount.txt"))
         (credential (file-name-concat root "credentials" "credential.txt"))
         (denied (list outside state mount credential))
         (niwa-read-restriction-host-denials (list (file-name-directory mount)))
         (auth-sources (list credential)))
    (unwind-protect
        (with-temp-buffer
          (dolist (path (cons allowed denied))
            (make-directory (file-name-directory path) t)
            (write-region (format "sentinel-%s\n" (file-name-base path)) nil path nil 'silent))
          (setq default-directory (file-name-as-directory root))
          (setq-local niwa--session session)
          (niwa-tool-fs--register)
          (dolist (path denied)
            (should (string-search (concat "sentinel-" (file-name-base path))
                                   (niwa-tool-read-restriction-test--call
                                    "Read" (list :file_path path)))))
          (setf (niwa-session-source-text-p session) t)
          (should (string-search "sentinel-allowed"
                                 (niwa-tool-read-restriction-test--call
                                  "Read" (list :file_path allowed))))
          (setf (niwa-session-permission-mode session) 'ask)
          (dolist (path denied)
            (should (string-match-p "Restricted read boundary"
                                    (niwa-tool-read-restriction-test--call
                                     "Read" (list :file_path path)))))
          (should-not (niwa-session-permission-queue session)))
      (niwa-permission-queue-abort-all session)
      (delete-directory parent t))))

(ert-deftest niwa-tool-read-restriction-search-traversal ()
  (let ((probe (niwa-sandbox-probe)))
    (unless (and (plist-get probe :available) (plist-get probe :mount-proc))
      (ert-skip (or (plist-get probe :reason) "Bubblewrap with private proc unavailable"))))
  (let* ((parent (make-temp-file "niwa-native-search-" t))
         (root (file-name-concat parent "project"))
         (own (file-name-concat root ".niwa" "sessions" "own"))
         (workspace (niwa-workspace--create :root root :id root :type 'project))
         (session (niwa-session--create :workspace workspace :working-directory root
                                        :save-path own
                                        :permission-mode 'full-auto))
         (denial "git/H[O]ST")
         (denied (list "git/H[O]ST/mount.txt" ".niwa/sessions/other-session/transcript.txt"
                       "credential.txt" "../other-workspace/outside.txt"))
         (niwa-read-restriction-host-denials (list (file-name-concat root denial)))
         (auth-sources (list (file-name-concat root "credential.txt"))))
    (unwind-protect
        (with-temp-buffer
          (dolist (name (cons "visible.txt" denied))
            (let ((file (expand-file-name name root)))
              (make-directory (file-name-directory file) t)
              (write-region "BOUNDARY-SENTINEL\n" nil file nil 'silent)))
          (make-directory (file-name-concat own "local") t)
          (write-region "BOUNDARY-SENTINEL\n" nil (file-name-concat own "local" "own.txt") nil 'silent)
          (make-symbolic-link "../other-workspace" (file-name-concat root "escape"))
          (setq default-directory (file-name-as-directory root))
          (setq-local niwa--session session)
          (niwa-tool-fs--register)
          (dolist (tool '("Glob" "Grep"))
            (let ((args (list :pattern (if (equal tool "Glob") "*.txt" "BOUNDARY-SENTINEL"))))
              (setf (niwa-session-source-text-p session) nil)
              (dolist (name denied)
                (let* ((path (expand-file-name (or (file-name-directory name) ".") root))
                       (result (niwa-tool-read-restriction-test--call tool (append args (list :path path)))))
                  (should (string-search (file-name-nondirectory name) result))))
              (setf (niwa-session-source-text-p session) t)
              (let ((result (niwa-tool-read-restriction-test--call tool args)))
                (should (string-search "visible.txt" result))
                (should (string-search ":sandbox bubblewrap :filesystem restricted-read" result))
                (dolist (name denied)
                  (should-not (string-search (file-name-nondirectory name) result))))
              (should (string-search "work://own.txt"
                                     (niwa-tool-read-restriction-test--call
                                      tool (append args '(:path "work://")))))
              (dolist (path (cons "escape" (mapcar (lambda (name)
                                                     (or (file-name-directory name) name))
                                                   denied)))
                (should (string-search "Restricted read boundary"
                                       (niwa-tool-read-restriction-test--call
                                        tool (append args (list :path path))))))))
          (should-not (niwa-session-permission-queue session)))
      (niwa-permission-queue-abort-all session)
      (delete-directory parent t))))

(ert-deftest niwa-tool-read-restriction-external-admission ()
  (let ((mcp-server-connections (make-hash-table :test #'equal))
        (mcp-server-wait-initial-time 0)
        (server "restriction-fixture")
        (gptel--known-tools (copy-tree gptel--known-tools))
        (niwa-tool--registry (copy-hash-table niwa-tool--registry))
        (session (niwa-session--create :permission-mode 'full-auto))
        (requests 0))
    (unwind-protect
        (with-temp-buffer
          (setq-local niwa--session session)
          (niwa-tool-web--register)
          (mcp-connect-server server :command "python3"
                              :args (list niwa-tool-read-restriction-test--mcp-fixture)
                              :syncp t :timeout 3)
          (let* ((raw (apply #'gptel-make-tool :category server (mcp-make-text-tool server "Probe" t)))
                 (wrapped (niwa-tool--register-wrap :source raw :read-only-p t)))
            (niwa-test-http
             (lambda (_request)
               (cl-incf requests)
               '("200 OK" "Content-Type: text/html\r\n"
                 "<html><body>fixture body<div class='result'><h2 class='result__title'><a class='result__a' href='https://example.com/'>fixture title</a></h2></div></body></html>"))
             (lambda (url)
               (let ((niwa-tool-web--search-url (concat url "/?q=")))
                 (dolist (entry `(("WebFetch" "niwa-web" (:url ,url) "fixture body")
                                  ("WebSearch" "niwa-web" (:query "fixture") "fixture title")
                                  ("Probe" ,(niwa-tool-category wrapped)
                                   (:payload (:flag t :label "echo")) "echo")))
                   (pcase-let ((`(,name ,category ,args ,expected) entry))
                     (setf (niwa-session-source-text-p session) nil)
                     (should (string-search expected
                                            (niwa-tool-read-restriction-test--call name args category)))
                     (setf (niwa-session-source-text-p session) t)
                     (should (string-search "Restricted read boundary"
                                            (niwa-tool-read-restriction-test--call
                                             name args category)))))
                 (should (= requests 2)))))
            (setf (niwa-session-source-text-p session) nil)
            (should (string-search "raw-echo" (niwa-tool-read-restriction-test--raw-probe raw)))
            (setf (niwa-session-source-text-p session) t)
            (should (string-search "Restricted read boundary"
                                   (niwa-tool-read-restriction-test--raw-probe raw))))
          (should-not (niwa-session-permission-queue session)))
      (niwa-permission-queue-abort-all session)
      (mcp-stop-server server))))

(provide 'test-niwa-tool-read-restriction)
;;; test-niwa-tool-read-restriction.el ends here
