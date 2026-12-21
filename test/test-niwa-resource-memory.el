;;; test-niwa-resource-memory.el -- Curated memory operations -*- lexical-binding: t -*-

;;; Commentary:

;; Follow index and search links through the normal file tools.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-resource)
(require 'niwa-system)
(require 'niwa-tool-fs-read)
(require 'niwa-tool-fs-search)

(defun test-niwa-resource-memory--call (context op address &rest options)
  "Run OP on ADDRESS in CONTEXT with OPTIONS and return the delivered text."
  (let* ((args (append (list (if (eq op 'read) :file_path :path) address) options))
         (attempt (niwa-resource-prepare op address context))
         (niwa-resource-current-attempts (list (cons address attempt)))
         result)
    (funcall (pcase op
               ('read #'niwa-tool-fs-read)
               ('glob #'niwa-tool-fs-search-glob)
               ('grep #'niwa-tool-fs-search-grep))
             (lambda (value) (setq result value)) args)
    (niwa-test--await 10 "Memory tool did not deliver" result)
    (should-not (eq (plist-get result :status) 'error))
    (plist-get result :result)))

(niwa-deftest niwa-resource-execute/memory-visibility
    (:vars* ((root (make-temp-file "niwa-visible-memory-" t))
             (workspace (niwa-workspace--create :root root))
             (context (list :workspace workspace))
             (first (file-name-concat root "first/.agents/memory"))
             (second (file-name-concat root "second/.agents/memory"))
             (base (concat "memory://" (niwa-resource-memory-root-key second) "/")))
     :before-each (progn
                    (make-directory second t)
                    (with-temp-file (file-name-concat second "MEMORY.md")
                      (insert "- [Visible](topic.md) - summary")))
     :after-each (delete-directory root t))
  ,test
  (test)
  :doc "a failed local root cannot transfer its alias to another root"
  (let ((niwa-memory-dirs '("first/.agents/memory" "second/.agents/memory"))
        (resolve (symbol-function 'file-truename)))
    (make-directory first t)
    (with-temp-file (file-name-concat first "MEMORY.md") (insert "first"))
    (cl-letf (((symbol-function 'file-truename)
               (lambda (path &rest args)
                 (if (equal first (directory-file-name path))
                     (signal 'file-error '("Permission denied"))
                   (apply resolve path args)))))
      (dolist (text (list (plist-get (niwa-system--memory-observation workspace nil) :body)
                          (test-niwa-resource-memory--call context 'read "memory://")))
        (should (string-search base text))
        (should (string-search "unavailable" text))
        (should-not (string-search "memory://local-agents/" text)))
      (should-error (niwa-resource-prepare 'read "memory://local-agents/" context)
                    :type 'niwa-resource-error)
      (let ((niwa-memory-dirs '("first/.agents/memory")))
        (should (string-search "unavailable" (test-niwa-resource-memory--call context 'read "memory://")))))
    (should (string-search base (plist-get (niwa-system--memory-observation workspace nil) :body))))
  :doc "a remote workspace uses the same global digest for discovery and lookup during an outage"
  (niwa-test--with-local-shell-tramp '("memory-visibility")
    (let ((niwa-memory-dirs (list first second))
          (resolve (symbol-function 'file-truename)))
      (setf (niwa-workspace-root workspace) (concat "/niwamock:memory-visibility:" root))
      (make-directory first t)
      (with-temp-file (file-name-concat first "MEMORY.md") (insert "first"))
      (cl-letf (((symbol-function 'file-truename)
                 (lambda (path &rest args)
                   (if (equal first (directory-file-name path))
                       (signal 'file-error '("Permission denied"))
                     (apply resolve path args)))))
        (let ((prompt (plist-get (niwa-system--memory-observation workspace nil) :body)))
          (should (string-search base prompt))
          (should-not (string-search "memory://global-agents/" prompt))
          (should (string-search "[Visible]" (test-niwa-resource-memory--call context 'read base)))))))
  :doc "a symlinked root cannot advertise an unreadable topic"
  (let ((niwa-memory-dirs '("first/.agents/memory")))
    (make-directory (file-name-directory first) t)
    (make-symbolic-link second first)
    (dolist (text (list (plist-get (niwa-system--memory-observation workspace nil) :body)
                        (test-niwa-resource-memory--call context 'read "memory://")))
      (should (string-search "unavailable" text))
      (should-not (string-search "[Visible]" text)))))

(niwa-deftest niwa-resource-execute/curated-memory ()
  ,test
  (test)
  :doc "orders duplicate topics by configuration and qualifies each link without rewriting the index"
  (let* ((root (make-temp-file "niwa-curated-" t))
         (context (list :workspace (niwa-workspace--create :root root)))
         (niwa-memory-dirs '(".agents/memory" ".niwa/memory"))
         (first "memory://local-agents/")
         (second "memory://local-niwa/")
         (topic "caf%C3%A9%20%23%25.md"))
    (unwind-protect
        (progn
          (should (string-search "niwa://docs/memory.md"
                                 (test-niwa-resource-memory--call context 'read "memory://")))
          (dolist (dir niwa-memory-dirs)
            (make-directory (file-name-concat root dir) t)
            (with-temp-file (file-name-concat root dir "MEMORY.md")
              (insert "- [Same](caf%C3%A9%20%23%25.md) - summary [reference](#section)\n"
                      "- [Nested](./nested/file.md): other\n"
                      "- [Bad](../outside.md) - ignored\n"))
            (with-temp-file (file-name-concat root dir "caf\u00e9 #%.md")
              (insert "Body in " dir "\n")))
          (let ((prompt (plist-get (niwa-system--memory-observation (plist-get context :workspace) nil) :body)))
            (should (< (string-search first prompt) (string-search second prompt)))
            (should (= 2 (cl-count (concat "- [Same](" topic ")") (split-string prompt "\n") :test #'equal)))
            (should (string-search "[Nested](nested/file.md)" prompt))
            (should-not (string-search "outside.md" prompt))
            (should-not (string-search "summary" prompt))
            (should-not (string-search root prompt))
            (dolist (base (list first second))
              (should (string-search "Body in" (test-niwa-resource-memory--call context 'read (concat base topic))))))
          (let ((text (test-niwa-resource-memory--call context 'read "memory://")))
            (should (< (string-search (concat first topic) text)
                       (string-search (concat second topic) text)))
            (should-not (string-search root text))
            (should-not (string-search "Body in" text))
            (should (string-search "[reference](#section)" text))
            (should (string-search (concat first "nested/file.md") text))
            (let ((page (test-niwa-resource-memory--call context 'read "memory://" :offset 3 :limit 1 :char_offset 2)))
              (should (string-search (concat first topic) page))
              (should-not (string-search "Nested" page))
              (should-not (string-search second page)))
            (should (string-search "memory://journal/" text))
            (cl-mapc
             (lambda (base dir)
               (let ((source (test-niwa-resource-memory--call context 'read base)))
                 (should (string-search (concat base "MEMORY.md") source))
                 (should (string-match "(\\(memory://[^)]+\\))" source))
                 (should (string-search
                          (concat "Body in " dir)
                          (test-niwa-resource-memory--call context 'read (match-string 1 source))))
                 (should (string-search "[Same](caf%C3%A9%20%23%25.md)"
                                        (test-niwa-resource-memory--call
                                         context 'read (concat base "MEMORY.md"))))))
             (list first second) niwa-memory-dirs))
          (dolist (base (list "memory://" first second))
            (let ((glob (test-niwa-resource-memory--call context 'glob base :pattern "caf*.md"))
                  (grep (test-niwa-resource-memory--call context 'grep base
                                                        :pattern "Body in" :output_mode "content")))
              (cl-mapc
               (lambda (source dir)
                 (let ((address (concat source topic)))
                   (if (or (equal source base) (equal base "memory://"))
                       (progn
                         (should (string-search address glob))
                         (should (string-match-p
                                  (concat (regexp-quote address) "\\(?:\t[^\n:]+\\)?"
                                          (regexp-quote (concat ":1:Body in " dir))) grep)))
                     (should-not (string-search address glob))
                     (should-not (string-search address grep)))))
               (list first second) niwa-memory-dirs))))
      (niwa-execution-teardown-all)
      (delete-directory root t))))

(provide 'test-niwa-resource-memory)
;;; test-niwa-resource-memory.el ends here
