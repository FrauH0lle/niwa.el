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
                      "- [Nested](./nested/file.md) - other\n"))
            (with-temp-file (file-name-concat root dir "caf\u00e9 #%.md")
              (insert "Body in " dir "\n")))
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
