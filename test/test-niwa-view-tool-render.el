;;; test-niwa-view-tool-render.el --- Tool presentation coverage -*- lexical-binding: t -*-

;;; Commentary:
;; Check display results from the shipped catalog, without executing calls.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-tools)
(require 'niwa-view)
(require 'niwa-view-render)
(require 'niwa-view-tool-render)
(require 'niwa-collaboration-projection)

(niwa-deftest niwa-view--render-tool-call/receipts
  (:vars ((gptel--known-tools nil)
          (niwa-tool--registry (make-hash-table :test #'equal)))
   :before-each (niwa-tools-register))
  ,test (test)
  :doc "schedule shows the recorded time and an expanded receipt, not JSON"
  (let* ((call '(:name "schedule" :args (:action "create")
                       :result "{\"created\":{\"target\":\"session\",\"time\":\"14:30\",\"note\":\"Review\"}}"))
         (row (niwa-view--render-tool-call call (current-buffer) t))
         (display (niwa-collaboration-tool-presentation call)))
    (should (equal "schedule: created session wake-up · 14:30" (plist-get row :header)))
    (should (equal (plist-get row :header) (plist-get display :header)))
    (should (string-search "Note: Review" (plist-get display :body)))
    (should-not (plist-get row :body)))

  :doc "all built-ins register renderers; receipt rows agree across clients"
  (progn
    (dolist (entry niwa-tool--builtin-registrars)
      (dolist (name (butlast entry 2))
        (ert-info (name) (should (niwa-tool-renderer (niwa-tool-get name))))))
    (pcase-dolist (`(,name ,args ,result ,summary ,body)
                   '(("delegate" (:action "report")
                      "{\"state\":\"blocked\",\"task_session\":\"T1\",\"question\":\"Where?\"}"
                      "report · blocked" "Question: Where?")
                     ("inbox" (:action "subscribe") "{\"thread\":\"thread-7\",\"subscribed\":true}"
                      "subscribe" "Thread: thread-7")
                     ("goal-create" nil "{\"goal\":{\"objective\":\"Ship it\",\"status\":\"active\",\"token_budget\":5000}}"
                      "Ship it" "Token Budget: 5000")
                     ("goal-update" (:status "complete") "Goal complete.\n\nPartial report"
                      "complete" "Partial report")
                     ("note-write" (:operations [(:action "create") (:action "close")])
                      "created note-1\nclosed note-2" "2 operations" "closed note-2")
                     ("note-write" (:operations [(:action "create") (:action "create")])
                      "create Note #1 workspace://notes/a\ncreate Note #2 workspace://notes/b"
                      "2 notes created" "Note #2")
                     ("grep" (:pattern "foo" :output_mode "count") "file:27" "counts by file" "file:27")
                     ("grep" (:pattern "foo" :output_mode "content" :context 1)
                      "file\n1:foo\n2-bar" "3 output lines" "2-bar")
                     ("notify" (:text "Check logs") "Duplicate notice suppressed."
                      "suppressed" "Duplicate notice suppressed.")
                     ("artifact-create" (:kind "document") "{\"title\":\"Plan\",\"revision\":1}"
                      "Plan" "Revision: 1")
                     ("artifact-edit" (:action "patch") "{\"title\":\"Plan\",\"changed\":[\"line\"],\"deleted\":[\"a\"]}"
                      "2 changes" "line")
                     ("artifact-save-image" (:file_path "a.png") "Saved preview to a.png (PNG, 42 bytes)"
                      "a.png" "42 bytes")))
      (ert-info (name)
        (let* ((call (list :name name :args args :result result))
               (row (niwa-view--render-tool-call call (current-buffer)))
               (display (niwa-collaboration-tool-presentation call)))
          (should (string-search summary (plist-get row :header)))
          (should-not (string-search "(1 line)" (plist-get row :header)))
          (with-temp-buffer
            (niwa-view-mode)
            (let ((inhibit-read-only t))
              (niwa-view--render-expanded-body row '(1 . 10)))
            (should (string-search body (buffer-string))))
          (should (equal (plist-get display :header) (plist-get row :header)))
          (should (equal (plist-get display :body) (plist-get row :body)))))))
  :doc "malformed or unexpected receipts retain all diagnostics"
  (dolist (result '("{\"created\":{\"target\":\"session\"},\"error\":\"diagnostic\"}"
                    "{\"created\":{\"target\":\"session\"},\"cancelled\":{\"target\":\"session\"}}"
                    "{\"created\":"))
    (let ((row (niwa-collaboration-tool-presentation (list :name "schedule" :result result))))
      (should (equal result (plist-get row :body)))))
  :doc "an oversized receipt stays intact locally and bounded in the viewer"
  (let* ((text (make-string 51000 ?a))
         (result (json-serialize (list :goal (list :objective text))))
         (call (list :name "goal-create" :result result))
         (display (niwa-collaboration-tool-presentation call)))
    (should (equal result (plist-get (niwa-view--render-tool-call call nil) :body)))
    (should (plist-get display :truncated))
    (should (< (length (plist-get display :body)) 50000)))
  :doc "fallback reflects running and cancelled states rather than a diagnostic prefix"
  (dolist (status '(running cancelled))
    (let* ((call (list :name "mcp_lookup" :result "Error: quoted" :render-data (list :status status)))
           (row (niwa-collaboration-tool-presentation call))
           (local (niwa-view--render-tool-call call nil)))
      (should (eq status (plist-get local :status)))
      (should (string-search "●" (niwa-view--rendering-header-line local)))
      (should (equal (symbol-name status) (plist-get row :status)))
      (should (equal (format "mcp_lookup (%s)" status) (plist-get row :header)))))
  :doc "fallback labels remain one line and count interior blank lines"
  (dolist (pair '(("a\n\nb\n" . "3 lines") ("" . "no output")))
    (let* ((call (list :name "mcp_lookup" :args '(:query "two\nwords") :result (car pair)))
           (display (niwa-collaboration-tool-presentation call)))
      (should (equal (format "mcp_lookup: two words (%s)" (cdr pair))
                     (plist-get display :header)))))
  :doc "singular file and match counts; Goal completion reflects partial verification"
  (pcase-dolist (`(,name ,result ,label)
                 '(("grep" "a.el" "(1 matching file)") ("glob" "a.el" "(1 file)")
                   ("goal-update" "Goal complete.\n\nReport" "partial verification")))
    (let ((row (niwa-view--render-tool-call
                (list :name name :args '(:pattern "test" :status "complete") :result result) nil)))
      (should (string-search label (plist-get row :header)))))
  :doc "a real web-fetch child owns only the matching literal Eval row"
  (let* ((child '(:tool "web-fetch" :id "child" :status success :result "Fetched text"
                        :args (:url "https://example.org/?private")))
         (data (list :kind 'eval :status 'success :direct-tool "web-fetch" :calls (list child)))
         (args '(:expression "(niwa-call-tool \"web-fetch\" :url \"https://example.org/?private\")"))
         (call (list :name "eval" :args args :render-data data :result "Result: wrapped")))
    (let ((display (niwa-collaboration-tool-presentation call)))
      (should (string-prefix-p "web-fetch: example.org" (plist-get display :header)))
      (should (equal "Fetched text" (plist-get display :body))))
    (with-temp-buffer
      (niwa-view-mode)
      (let ((inhibit-read-only t))
        (niwa-view--render-expanded-body (niwa-view--render-tool-call call nil) '(1 . 10)))
      (should (string-search "✓ web-fetch: example.org" (buffer-string)))
      (should (string-search "Fetched text" (buffer-string)))
      (should-not (string-search "Result: wrapped" (buffer-string))))
    (dolist (variant (list '(:args (:expression "(niwa-call-tool \"web-fetch\" :url url)"))
                           (list :render-data (append '(:status error) data))
                           (list :render-data (append '(:state running) data))
                           (list :render-data (append (list :calls (list child child)) data))))
      (let ((outer (append variant call)))
        (dolist (row (list (niwa-view--render-tool-call outer nil)
                           (niwa-collaboration-tool-presentation outer)))
          (should (string-prefix-p "eval:" (plist-get row :header)))
          (should (equal "Result: wrapped" (plist-get row :body))))))))

(provide 'test-niwa-view-tool-render)
;;; test-niwa-view-tool-render.el ends here
