;;; test-niwa-resource-mcp.el --- MCP resource provider tests -*- lexical-binding: t -*-

;;; Commentary:

;; Focused tests for the MCP resource-address provider.

;;; Code:

(require 'mcp)
(require 'mcp-hub)
(require 'niwa-execution)
(require 'niwa-pipeline)
(require 'niwa-resource)
(require 'niwa-tools)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

(defun test-niwa-resource-mcp--call (success name &rest args)
  "Run NAME with ARGS and return its text after checking SUCCESS."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome
     (niwa-tool-ensure name) (lambda (value) (setq outcome value)) args)
    (niwa-test--await 10 "MCP resource tool did not settle" outcome)
    (ert-info ((format "%s %S: %S" name args outcome))
      (should (eq success (eq 'success (plist-get outcome :status))))
      (plist-get outcome :result))))

(niwa-deftest niwa-resource-mcp-catalog
  (:doc "Read exposes only known status, then only the selected server's metadata")
  (with-temp-buffer
    (niwa-tools-register)
    (let ((servers '((:name "docs/é" :status connected :tools [(:name "Publish")]
                     :resources [(:uri "db:one" :name "Entry" :description "First\nrow")
                                 (:uri "db:two" :name "Other")])
                    (:name "offline" :status disconnected :resources [(:uri "stale")])
                    (:name "second" :status connected :resources [(:uri "private")])))
          calls)
      (cl-letf (((symbol-function 'mcp-hub-get-servers) (lambda () servers))
                ((symbol-function 'mcp-read-resource) (lambda (&rest args) (push args calls))))
        (let ((root (test-niwa-resource-mcp--call t "read" :file_path "mcp://")))
          (should (string-match "mcp://docs%2F%C3%A9" root))
          (let* ((server (match-string 0 root))
                 (page (test-niwa-resource-mcp--call t "read" :file_path server :limit 1)))
            (should (string-match-p "docs/é.*connected" root))
            (should (string-match-p "offline.*disconnected" root))
            (should-not (string-match-p "Entry\\|private\\|stale\\|Publish" root))
            (should (string-match-p "mcp://docs%2F%C3%A9/db%3Aone.*Entry.*First row.*db:one" page))
            (should-not (string-match-p "Other\\|private\\|stale\\|Publish" page))
            (should (string-search "Other" (test-niwa-resource-mcp--call
                                             t "read" :file_path server :offset 2)))))
        (should-not calls)))))

(niwa-deftest niwa-resource-mcp-glob
  (:doc "glob follows logical names to the exact URI on the current connection")
  (with-temp-buffer
    (niwa-tools-register)
    (let* ((mcp-server-connections (make-hash-table :test #'equal))
           (name "S/é%2F#*")
           (uri "db:///a %2F?x=☃#*[]")
           (servers `((:name ,name :status connected
                       :resources ((:name "Map/A" :uri ,uri)
                                   (:name "Other" :uri "Map/B" :description "Map/C")))
                      (:name "else" :status connected :resources ((:uri ,uri :name "Map/D")))))
           calls)
      (puthash name 'old mcp-server-connections)
      (puthash "else" 'wrong mcp-server-connections)
      (cl-letf (((symbol-function 'mcp-hub-get-servers) (lambda () servers))
                ((symbol-function 'mcp-read-resource)
                 (lambda (connection requested)
                   (push (list connection requested) calls)
                   '(:contents [(:text "new body")]))))
        (let* ((server (string-trim (test-niwa-resource-mcp--call
                                     t "glob" :path "mcp://" :pattern "S*")))
               (address (string-trim (test-niwa-resource-mcp--call
                                      t "glob" :path server :pattern "map/?"))))
          (should (equal server "mcp://S%2F%C3%A9%252F%23%2A"))
          (should (equal address (concat server "/db%3A%2F%2F%2Fa%20%252F%3Fx%3D%E2%98%83%23%2A%5B%5D")))
          (test-niwa-resource-mcp--call nil "glob" :path address :pattern "*")
          (should-not calls)
          (puthash name 'new mcp-server-connections)
          (should (string-search "new body" (test-niwa-resource-mcp--call t "read" :file_path address)))
          (should (equal calls (list (list 'new uri)))))))))

(niwa-deftest niwa-resource-mcp-grep
  (:doc "grep matches advertised fields, with links and line numbers from read")
  (with-temp-buffer
    (niwa-tools-register)
    (let ((servers '((:name "docs" :status connected :tools [(:name "Publish")]
                     :resources [(:uri "test:1" :name "Entry" :description "café")
                                 (:uri "test:2" :name "Second" :description "Go\nhere")])
                    (:name "other" :status connected :resources [(:uri "foreign")])))
          calls)
      (cl-letf (((symbol-function 'mcp-hub-get-servers) (lambda () servers))
                ((symbol-function 'mcp-read-resource)
                 (lambda (&rest args) (push args calls) '(:contents [(:text "body")]))))
        (cl-labels ((search-catalog (path pattern &rest args)
                      (string-trim (apply #'test-niwa-resource-mcp--call t "grep"
                                          :path path :pattern pattern args))))
          (let ((server (search-catalog "mcp://" "docs")))
            (should (equal server "mcp://docs"))
            (should (equal (search-catalog "mcp://" "Entry|foreign") "No matches found"))
            (should (equal (search-catalog server "body|Publish|foreign") "No matches found"))
            (should (equal (search-catalog server "café") "mcp://docs/test%3A1"))
            (should (equal (search-catalog server "second" :-i t) "mcp://docs/test%3A2"))
            (should (equal (search-catalog server "test:[12]" :output_mode "count") "mcp://docs:2"))
            (let* ((hit (search-catalog server "test:[12]" :output_mode "content" :offset 1))
                   (line (test-niwa-resource-mcp--call t "read" :file_path server :offset 2)))
              (should (string-match "\\`mcp://docs:2:\\(mcp://docs/test%3A2.*Go here.*test:2\\)" hit))
              (should (string-search (match-string 1 hit) line)))
            (test-niwa-resource-mcp--call nil "grep" :path "mcp://docs/test%3A1" :pattern ".")
            (should-not calls)))))))

(niwa-deftest niwa-resource-mcp-read-options
  (:doc "Read rejects invalid text options without contacting the MCP server")
  (with-temp-buffer
    (niwa-tools-register)
    (let ((mcp-server-connections (make-hash-table :test #'equal))
          (link "mcp://docs/db%3Aone") calls)
      (puthash "docs" 'current mcp-server-connections)
      (cl-letf (((symbol-function 'mcp-hub-get-servers)
                 (lambda () '((:name "docs" :status connected))))
                ((symbol-function 'mcp-read-resource)
                 (lambda (&rest args)
                   (push args calls)
                   '(:contents [(:text "first\nsecond\nthird")]))))
        (dolist (options '((:pages "1") (:offset -1) (:limit -1) (:max_width 100)
                           (:char_offset -1) (:char_offset 1 :limit 2)))
          (apply #'test-niwa-resource-mcp--call nil "read" :file_path link options))
        (test-niwa-resource-mcp--call nil "read" :file_path "MCP://docs/db%3Aone" :pages "1")
        (should-not calls)
        (let ((page (test-niwa-resource-mcp--call
                     t "read" :file_path link :offset 2 :limit 1)))
          (should (string-search "second" page))
          (should-not (string-match-p "first\\|third" page))
          (should (equal calls '((current "db:one")))))))))

(niwa-deftest niwa-resource-mcp-bounds
  (:doc "Catalog and body pages stay bounded; missing servers never fall back")
  (with-temp-buffer
    (niwa-tools-register)
    (let* ((mcp-server-connections (make-hash-table :test #'equal))
           (servers `((:name "docs" :status connected
                       :resources ,(cl-loop for i from 1 to 101 collect
                                            (list :name "Entry" :uri (format "ref:%d" i))))
                      (:name "empty" :status connected)
                      (:name "offline" :status stop :resources [(:uri "ref:1")])))
           calls)
      (puthash "docs" 'current mcp-server-connections)
      (puthash "offline" 'stale mcp-server-connections)
      (cl-letf (((symbol-function 'mcp-hub-get-servers) (lambda () servers))
                ((symbol-function 'mcp-read-resource)
                 (lambda (&rest args)
                   (push args calls)
                   (list :contents (vector (list :text (concat (make-string 2000 ?é) "tail")))))))
        (dolist (server '("mcp://gone" "mcp://offline"))
          (test-niwa-resource-mcp--call nil "read" :file_path (concat server "/ref%3A1"))
          (test-niwa-resource-mcp--call nil "glob" :path server :pattern "*")
          (test-niwa-resource-mcp--call nil "grep" :path server :pattern "ref"))
        (should (string-search "No MCP resources" (test-niwa-resource-mcp--call
                                                   t "read" :file_path "mcp://empty")))
        (should (string-search "No matches" (test-niwa-resource-mcp--call
                                             t "grep" :path "mcp://empty" :pattern ".")))
        (let ((page (test-niwa-resource-mcp--call t "glob" :path "mcp://docs" :pattern "Entry")))
          (should (string-search "mcp://docs/ref%3A100" page))
          (should (string-search "truncated" page))
          (should-not (string-search "ref%3A101" page)))
        (should (equal "mcp://docs/ref%3A101"
                       (string-trim (test-niwa-resource-mcp--call
                                     t "grep" :path "mcp://docs" :pattern "Entry" :offset 100))))
        (should-not calls)
        (let* ((link "mcp://docs/ref%3A101")
               (page (test-niwa-resource-mcp--call t "read" :file_path link)))
          (should (string-search "char_offset" page))
          (should-not (string-search "tail" page))
          (should (string-search "tail" (test-niwa-resource-mcp--call
                                         t "read" :file_path link :char_offset 2000)))
          (should (equal calls '((current "ref:101") (current "ref:101")))))))))

(niwa-deftest niwa-resource-mcp-cancel
  (:doc "Cancelling grep stops the child and releases its local catalog copy")
  (with-temp-buffer
    (niwa-tools-register)
    (let* ((root (make-temp-file "niwa-mcp-test-" t))
           (temporary-file-directory (file-name-as-directory root))
           outcomes stopped)
      (unwind-protect
          (cl-letf (((symbol-function 'mcp-hub-get-servers)
                     (lambda () '((:name "docs" :status connected))))
                    ((symbol-function 'niwa-execution-start-one-shot)
                     (lambda (finish &rest _)
                       (lambda ()
                         (setq stopped t)
                         (funcall finish '(:exit-code -1 :output ""))))))
            (let ((cancel (niwa-pipeline-run-tool-outcome
                           (niwa-tool-ensure "grep") (lambda (value) (push value outcomes))
                           '(:path "mcp://" :pattern "docs"))))
              (should (directory-files-recursively root "entries"))
              (funcall cancel)
              (funcall cancel)
              (should stopped)
              (should (equal (mapcar (lambda (row) (plist-get row :reason)) outcomes) '(cancelled)))
              (should-not (directory-files root nil "^niwa-"))))
        (delete-directory root t)))))

(niwa-deftest niwa-resource-mcp-restrictions
  (:doc "Direct guesses cannot turn patterns, dot components or patches into reads")
  (with-temp-buffer
    (niwa-tools-register)
    (let ((mcp-server-connections (make-hash-table :test #'equal)) calls)
      (puthash "docs" 'current mcp-server-connections)
      (cl-letf (((symbol-function 'mcp-hub-get-servers)
                 (lambda () '((:name "docs" :status connected))))
                ((symbol-function 'mcp-read-resource)
                 (lambda (&rest args) (push args calls) '(:contents [(:text "body")]))))
        (dolist (tail '("*" "[ab]" "{a,b}" "a?query" "x#fragment" "uri/extra" "uri/"
                        "." "%2E%2e" "%00" "%FF" "%xx" "uri%"))
          (test-niwa-resource-mcp--call nil "read" :file_path (concat "mcp://docs/" tail)))
        (test-niwa-resource-mcp--call
         nil "apply-patch" :patch "*** Begin Patch\n*** Delete File: mcp://docs/uri\n*** End Patch")
        (test-niwa-resource-mcp--call nil "grep" :path "mcp://" :pattern "." :glob "*")
        (test-niwa-resource-mcp--call nil "grep" :path "mcp://docs" :pattern "." :type "md")
        (should-not calls)))))

(niwa-deftest niwa-resource-mcp-invalid-advertisement
  (:doc "An empty native URI must not redirect a catalog hit to a server listing")
  (with-temp-buffer
    (niwa-tools-register)
    (cl-letf (((symbol-function 'mcp-hub-get-servers)
               (lambda () '((:name "docs" :status connected :resources [(:uri "" :name "Map")])))))
      (test-niwa-resource-mcp--call nil "read" :file_path "mcp://docs")
      (test-niwa-resource-mcp--call nil "glob" :path "mcp://docs" :pattern "Map")
      (test-niwa-resource-mcp--call nil "grep" :path "mcp://docs" :pattern "Map"))))

(niwa-deftest niwa-resource-mcp-provider ()
  ,test
  (test)
  :doc "lists MCP metadata and reads fresh text through the mention seam"
  (let* ((server "srv/name")
         (uri "file:///a b?x#frag")
         (connection (make-symbol "mcp-connection"))
         (connections (make-hash-table :test #'equal))
         (servers (list (list :name server :status 'connected
                              :resources
                              (list (list :uri uri :name "Example")))))
         (calls 0)
         (address (format "mcp://%s/%s"
                          (niwa-resource-encode-component server)
                          (niwa-resource-encode-component uri))))
    (puthash server connection connections)
    (cl-letf (((symbol-function 'mcp-hub-get-servers)
               (lambda () servers))
              ((symbol-function 'mcp-read-resource)
               (lambda (_connection _uri)
                 (cl-incf calls)
                 (list :contents
                       (vector (list :type "text" :text "one")
                               (list :type "text" :text "two"))))))
      (let ((mcp-server-connections connections))
        (let* ((listing
                (niwa-resource-execute
                 (niwa-resource-prepare 'read "mcp://" nil)))
               (resources
                (niwa-resource-execute
                 (niwa-resource-prepare
                  'read (format "mcp://%s"
                                (niwa-resource-encode-component server))
                  nil)))
               (attempt (niwa-resource-prepare 'read address nil)))
          (should (string-match-p "mcp://srv%2Fname"
                                  (plist-get listing :result)))
          (should (string-match-p (regexp-quote address)
                                  (plist-get resources :result)))
          (should (equal "one\ntwo"
                         (plist-get
                          (niwa-resource-execute attempt) :result)))
          (let ((fresh (niwa-resource-prepare 'read address nil)))
            (should (equal "one\ntwo"
                           (plist-get
                            (niwa-resource-execute fresh) :result))))
          (should (= 2 calls))))))
  :doc "rejects unknown MCP servers without falling back to all-server listing"
  (cl-letf (((symbol-function 'mcp-hub-get-servers) (lambda () nil)))
    (should-error
     (niwa-resource-execute
      (niwa-resource-prepare 'read "mcp://unknown" nil)))))

(niwa-deftest niwa-resource-execute/mcp-diagnostics ()
  ,test
  (test)
  :doc "connection and provider failures identify the authored resource"
  (let* ((address "mcp://server/resource")
         (mcp-server-connections (make-hash-table :test #'equal))
         servers)
    (cl-letf (((symbol-function 'mcp-hub-get-servers) (lambda () servers))
              ((symbol-function 'mcp-read-resource) (lambda (&rest _) (error "Provider failure"))))
      (dolist (entry '((nil "Unknown MCP server")
                       (((:name "server" :status disconnected)) "not connected")
                       (((:name "server" :status connected)) "No active MCP connection")))
        (setq servers (car entry))
        (let ((failure (should-error
                        (niwa-resource-execute (niwa-resource-prepare 'read address nil)))))
          (should (string-search (cadr entry) (cadr failure)))
          (should (string-search address (cadr failure)))))
      (puthash "server" t mcp-server-connections)
      (let ((failure (should-error
                      (niwa-resource-execute (niwa-resource-prepare 'read address nil)))))
        (should (string-search "Provider failure" (cadr failure)))
        (should (string-search address (cadr failure))))))
  :doc "successful empty and non-text MCP responses explain the text-only surface"
  (let ((mcp-server-connections (make-hash-table :test #'equal)) response)
    (puthash "server" t mcp-server-connections)
    (cl-letf (((symbol-function 'mcp-hub-get-servers)
               (lambda () '((:name "server" :status connected))))
              ((symbol-function 'mcp-read-resource) (lambda (&rest _) response)))
      (dolist (entry '(((:contents []) "returned no content")
                       ((:contents [(:blob "AAAA")]) "exposes text content only")))
        (setq response (car entry))
        (let ((text (plist-get
                     (niwa-resource-execute
                      (niwa-resource-prepare 'read "mcp://server/resource" nil)) :result)))
          (should (string-search (cadr entry) text))
          (should (string-search "mcp://server/resource" text)))))))

(provide 'test-niwa-resource-mcp)
;;; test-niwa-resource-mcp.el ends here
