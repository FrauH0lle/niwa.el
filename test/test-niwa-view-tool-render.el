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
(require 'niwa-view-disclosure)
(require 'niwa-view-redraw)
(require 'niwa-view-render)
(require 'niwa-view-stream)
(require 'niwa-view-table)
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

(niwa-deftest niwa-view-render-body-page
  (:vars ((gptel--known-tools nil)
          (niwa-tool--registry (make-hash-table :test #'equal))
          (niwa-view-render-page-bytes 128))
   :before-each (niwa-tools-register))
  ,test (test)
  :doc "a page request selects only the addressed read child"
  (niwa-view-test--with-buffers
    (with-current-buffer view-buf
      (let ((inhibit-read-only t)
            (niwa-view-render--page-readers '((1 1 ("b")))))
        (dolist (id '("a" "b"))
          (niwa-view--insert-child-call-block
           (list :tool "read" :id id :status 'success
                 :args (list :file_path (concat id ".el"))
                 :result (concat (make-string 127 ?x) "\n" id "-only\n"))
           '(1 . 8) nil))
        (should-not (string-search "a-only" (buffer-string)))
        (goto-char (point-min))
        (should (search-forward "b-only" nil t))
        (should (equal '(1 1 ("b")) (get-text-property (1- (point)) 'niwa-view-body-address)))
        (should (= 1 (get-text-property (1- (point)) 'niwa-view-body-page)))
        (should (= 2 (plist-get (niwa-view-render-body-size) :count)))
        (niwa-view-render-sweep-bodies)
        (should (= 2 (plist-get (niwa-view-render-body-size) :count)))
        (niwa-view-render-toggle-child-call)
        (should-not (niwa-view-render--body '(1 1 ("b"))))
        (should (niwa-view-render--body '(1 1 ("a")))))))
  :doc "traversal indexes each cut once and materializes only requested chunks"
  (with-temp-buffer
    (let ((body (make-string (* 16 128) ?x))
          (cut (symbol-function 'niwa-view-render--page-end)) (cuts 0))
      (cl-letf (((symbol-function 'niwa-view-render--page-end)
                 (lambda (start end) (cl-incf cuts) (funcall cut start end))))
        (dotimes (index 16)
          (let* ((address (list 1 index nil))
                 (niwa-view-render--page-readers (list address))
                 (page (niwa-view-render-body-page body '(1 . 8)))
                 (start (text-property-any 0 (length page) 'niwa-view-body-page index page)))
            (should (< (length page) 320))
            (should start)
            (should (= (* index 128) (get-text-property start 'niwa-view-response-base page)))
            (should (= (+ start 128) (next-single-property-change
                                      start 'niwa-view-body-page page (length page))))))
        (should (= 16 cuts))
        (should (eq body (plist-get (niwa-view-render--body '(1 1 nil)) :text)))
        (should (equal '(:count 1 :bytes 2048 :chunks 16) (niwa-view-render-body-size)))
        (niwa-view-render-body-page (make-string 256 ?y) '(1 . 8))
        (should (= 18 cuts))
        (should (= 2 (plist-get (niwa-view-render-body-size) :chunks)))
        (niwa-view-render-sweep-bodies)
        (should-not (niwa-view-render--body '(1 0 nil))))))
  :doc "a code button in an expanded tool copies its full fenced block"
  (niwa-view-test--with-buffers
    (with-current-buffer view-buf
      (let ((inhibit-read-only t) (kill-ring nil) (inhibit-message t) (interprogram-cut-function nil)
            (code (concat "(message \"" (make-string 300 ?x) "\")")))
        (niwa-view--render-expanded-body
         (list :header "Header" :body (concat "```elisp\n" code "\n```\n")) '(1 . 8))
        (let ((pos (text-property-not-all (point-min) (point-max) 'niwa-view-code-block-range nil)))
          (should pos)
          (button-activate (button-at pos))
          (should (equal (car kill-ring) code))))))
  :doc "an old code button never copies from a different body at its address"
  (niwa-view-test--with-buffers
    (with-current-buffer view-buf
      (let ((inhibit-read-only t) (kill-ring nil) (inhibit-message t) (interprogram-cut-function nil))
        (niwa-view--render-expanded-body
         (list :header "Header" :body (concat "```elisp\n(message t)\n```\n" (make-string 300 ?x))) '(1 . 8))
        (let ((pos (text-property-not-all (point-min) (point-max) 'niwa-view-code-block-range nil)))
          (should pos)
          (niwa-view-render-body-page (make-string 300 ?y) '(1 . 8))
          (button-activate (button-at pos))
          (should (equal '("(message t)") kill-ring))))))
  :doc "a changed data buffer or budget cannot serve obsolete offsets"
  (niwa-view-test--with-buffers
    (with-current-buffer view-buf
      (niwa-view-render-body-page (make-string 256 ?x) '(1 . 8))
      (let ((niwa-view-render-page-bytes 256))
        (should-not (niwa-view-render--body '(1 0 nil))))
      (niwa-view-render-body-page (make-string 256 ?x) '(1 . 8))
      (with-current-buffer data-buf (insert "changed"))
      (should-not (niwa-view-render--body '(1 0 nil)))))
  :doc "forward search from the second read cannot wrap into the first child"
  (niwa-view-test--with-buffers
    (niwa-view-test--insert-data
     data-buf
     (concat "#+begin_tool\n(:name \"ToolCall\" :args (:expression \"(list 1 2)\"))\n\nreturned\n"
             (niwa-tool-render-data-format
              `(:kind ptc :outcome completed
                :calls ((:id "nested/1" :tool "read" :status success
                         :args (:file_path "a.el") :result ,(concat (make-string 128 ?a) "first-only"))
                        (:id "nested/2" :tool "read" :status success
                         :args (:file_path "b.el") :result ,(concat (make-string 128 ?b) "second-only"))))
              "nested")
             "#+end_tool\n") '(tool . "nested"))
    (with-current-buffer view-buf
      (niwa-view--full-rerender)
      (dolist (label '("ToolCall: 2 calls" "read: a.el" "read: b.el"))
        (goto-char (point-min))
        (search-forward label)
        (niwa-view-toggle-section))
      (let ((isearch-forward t))
        (goto-char (point-min))
        (search-forward "read: b.el")
        (should-not (funcall (isearch-search-fun) "first-only" nil t))
        (goto-char (point-min))
        (search-forward "read: b.el")
        (should (funcall (isearch-search-fun) "second-only" nil t))
        (should (equal '("nested/2") (nth 2 (get-text-property (1- (point)) 'niwa-view-body-address)))))))
  :doc "repeated redraws of a resident read reuse its prepared rendering and index"
  (niwa-view-test--with-buffers
    (niwa-view-test--insert-data
     data-buf (concat "#+begin_tool\n(:name \"read\" :args nil)\n\n"
                      (make-string 1024 ?x) "\n#+end_tool\n") '(tool . "large-call"))
    (with-current-buffer view-buf
      (niwa-view--full-rerender)
      (goto-char (text-property-any (point-min) (point-max) 'niwa-view-type 'tool-summary))
      (niwa-view-toggle-section)
      (let ((original (niwa-view-render--body '(1 0 nil))))
        (should original)
        (dotimes (index 8)
          (let ((niwa-view-render-page-target (list 1 index nil)))
            (niwa-view--full-rerender)
            (should (eq original (niwa-view-render--body niwa-view-render-page-target)))
            (should (text-property-any (point-min) (point-max) 'niwa-view-body-page index)))))))
  :doc "isearch matches across a multiline cut without re-preparing a read per gap"
  (niwa-view-test--with-buffers
    (niwa-view-test--insert-data
     data-buf (concat "#+begin_tool\n(:name \"read\" :args nil)\n\n"
                      (make-string 1024 ?x) "\n" (make-string 100 ?a) "first\nsecond"
                      (make-string 100 ?b) "\n#+end_tool\n") '(tool . "large-call"))
    (with-current-buffer view-buf
      (niwa-view--full-rerender)
      (goto-char (text-property-any (point-min) (point-max) 'niwa-view-type 'tool-summary))
      (let ((isearch-forward t) (prepare (symbol-function 'niwa-view--prepare-tool-segment))
            (calls 0))
        (cl-letf (((symbol-function 'niwa-view--prepare-tool-segment)
                   (lambda (&rest args) (cl-incf calls) (apply prepare args))))
          (niwa-view-toggle-section)
          (should-not (string-search "first" (buffer-string)))
          (should (funcall (isearch-search-fun) "first\nsecond" nil t))
          (should (equal "first\nsecond" (match-string-no-properties 0)))
          (should (= 1 calls))
          (niwa-view-toggle-section)
          (should (zerop (plist-get (niwa-view-render-body-size) :count))))))))

(niwa-deftest niwa-view-render-body-page/stream
  (:doc "an expanded live or newly settled read is searchable without a full projection")
  (niwa-view-test--with-buffers
    (with-current-buffer view-buf
      (let ((niwa-view-render-page-bytes 64) (isearch-forward t))
        (niwa-view-stream-begin-turn niwa-view--status-marker
                                     (with-current-buffer data-buf (copy-marker (point-min))))
        (niwa-view-test--insert-data
         data-buf (concat "#+begin_tool\n(:name \"read\" :args nil)\n\nFIRST"
                          (make-string 130 ?x) "MIDDLE" (make-string 150 ?y) "LAST\n#+end_tool\n")
         '(tool . "streamed"))
        (niwa-view-render-live-update data-buf)
        (goto-char (text-property-any (point-min) (point-max) 'niwa-view-type 'tool-summary))
        (niwa-view-toggle-section)
        (when ,settled
          (with-current-buffer data-buf
            (niwa-view-stream-render-response (point-min) (point-max))))
        (should (string-search "FIRST" (buffer-string)))
        (should-not (string-search "MIDDLE" (buffer-string)))
        (should (text-property-not-all (point-min) (point-max) 'niwa-view-page-gap nil))
        (goto-char (point-min))
        (should (isearch-search-string "MIDDLE" nil t))
        (should (equal "MIDDLE" (match-string-no-properties 0))))))
  (settled)
  nil
  t)

(niwa-deftest niwa-view-render-body-page/whitespace
  (:doc "ordinary Isearch matches lax whitespace in resident and omitted read chunks")
  (dolist (niwa-view-render-page-bytes '(1500 64))
    (niwa-view-test--with-buffers
      (niwa-view-test--insert-data
       data-buf (concat "#+begin_tool\n(:name \"read\" :args nil)\n\n"
                        (make-string 230 ?x) "MARKER    END" (make-string 120 ?y) "\n#+end_tool\n")
       '(tool . "whitespace"))
      (with-current-buffer view-buf
        (niwa-view--full-rerender)
        (goto-char (text-property-any (point-min) (point-max) 'niwa-view-type 'tool-summary))
        (niwa-view-toggle-section)
        (let ((isearch-forward ,forward) (isearch-lax-whitespace t))
          (should (eq (= niwa-view-render-page-bytes 64) (not (string-search "MARKER" (buffer-string)))))
          (goto-char (if isearch-forward (point-min) (point-max)))
          (ert-info ((format "Budget %d, forward %S" niwa-view-render-page-bytes isearch-forward))
            (should (isearch-search-string "MARKER END" nil t))
            (should (equal "MARKER    END" (match-string-no-properties 0))))))))
  (forward)
  t
  nil)

(niwa-deftest niwa-view-render-body-page/search-rendered-disclosure
  (:doc "Isearch preserves rendered matches after a link and across the read header")
  (let* ((body (if (memq ',kind '(link cut))
                   (concat (make-string (if (eq ',kind 'cut) 127 128) ?x) "[Text](https://example.com)\nTARGET\n")
                 (concat "FIRST" (make-string 214 ?x) "TARGET\n")))
         (query (pcase ',kind
                  ('link "TARGET")
                  ('cut "Text\nTARGET")
                  ('regexp "read.*\nFIRST.*TARGET")
                  ('literal (concat "lines)\nFIRST" (make-string 62 ?x)))))
         expected)
    (dolist (niwa-view-render-page-bytes '(1500 64))
      (niwa-view-test--with-buffers
        (niwa-view-test--insert-data
         data-buf (concat "#+begin_tool\n(:name \"read\" :args nil)\n\n"
                          body (make-string 130 ?y) "\n#+end_tool\n") '(tool . "rendered"))
        (with-current-buffer view-buf
          (niwa-view--full-rerender)
          (goto-char (text-property-any (point-min) (point-max) 'niwa-view-type 'tool-summary))
          (niwa-view-toggle-section)
          (let ((isearch-forward ,forward) (isearch-regexp (eq ',kind 'regexp)))
            (goto-char (if isearch-forward (point-min) (point-max)))
            (ert-info ((format "%s, budget %d, forward %S" ',kind niwa-view-render-page-bytes isearch-forward))
              (should (eq (= niwa-view-render-page-bytes 64) (not (string-search "TARGET" (buffer-string)))))
              (when (eq ',kind 'cut)
                (let ((niwa-view-render-page-target '(1 2 nil)))
                  (niwa-view--full-rerender)
                  (should (string-search "Text\nTARGET" (buffer-string)))
                  (should-not (string-search "example.com" (buffer-string))))
                (goto-char (point-min)) (niwa-view--full-rerender)
                (goto-char (if isearch-forward (point-min) (point-max))))
              (should (isearch-search-string query nil t))
              (if expected
                  (should (equal expected (match-string-no-properties 0)))
                (setq expected (match-string-no-properties 0)))))))))
  (kind forward)
  link t
  link nil
  cut t
  cut nil
  regexp t
  regexp nil
  literal t
  literal nil)

(defmacro niwa-view-tool-test--with-read (budget result &rest body)
  "Run BODY in a view with RESULT expanded at page BUDGET."
  (declare (indent 2))
  `(niwa-view-test--with-buffers
     (niwa-view-test--insert-data
      data-buf (concat "#+begin_tool\n(:name \"read\" :args nil)\n\n" ,result "\n#+end_tool\n")
      '(tool . "decorated-read"))
     (with-current-buffer view-buf
       (let ((niwa-view-render-page-bytes ,budget))
         (niwa-view--full-rerender)
         (goto-char (text-property-any (point-min) (point-max) 'niwa-view-type 'tool-summary))
         (niwa-view-toggle-section)
         ,@body))))

(niwa-deftest niwa-view-render-body-page/panel-label
  (:doc "Isearch finds a generated language label in an omitted read chunk")
  (dolist (budget '(1500 64))
    (niwa-view-tool-test--with-read budget
        (concat (make-string 90 ?x) "\n```elisp\n(message \"code\")\n```\nThe end!" (make-string 120 ?x))
      (let ((isearch-forward ,forward))
        (goto-char (if isearch-forward (point-min) (point-max)))
        (ert-info ((format "Budget %d, forward %S" budget isearch-forward))
          (should (eq (= budget 64) (not (string-search "elisp" (buffer-string)))))
          (should (isearch-search-string "elisp" nil t))
          (should (equal "elisp" (match-string-no-properties 0)))))))
  (forward)
  t
  nil)

(niwa-deftest niwa-view-render-body-page/table-selection
  (:doc "redrawing an expanded read preserves both endpoints of a table cell selection")
  (niwa-view-tool-test--with-read 64
      (concat (make-string 128 ?x) "\n| Foo | Bar |\n|---|---|\n| One | Two |\n\n" (make-string 120 ?y))
    (let ((niwa-view-render-page-target '(1 2 nil))) (niwa-view--full-rerender))
    (goto-char (point-min))
    (search-forward ,cell)
    (set-mark (match-beginning 0))
    (setq mark-active t)
    (niwa-view--full-rerender)
    (should mark-active)
    (should (equal ,cell (buffer-substring-no-properties (mark) (point)))))
  (cell)
  "One"
  "Two")

(niwa-deftest niwa-view-render-body-page/folded-stash
  (:doc "a folded turn releases the complete decorated read, including code button references")
  (niwa-view-tool-test--with-read 64
      (concat "```elisp\n(message \"code\")\n```\n" (make-string 600 ?x))
    (should (text-property-not-all (point-min) (point-max) 'niwa-view-code-block-range nil))
    (should (= 1 (plist-get (niwa-view-render-body-size) :count)))
    (goto-char (point-min)) (search-forward "Assistant")
    (niwa-view-toggle-section)
    (should (zerop (plist-get (niwa-view-render-body-size) :count)))
    (let ((stash (get-text-property (point) 'niwa-view-stash)))
      (should (stringp stash))
      (should-not (text-property-not-all 0 (length stash) 'niwa-view-code-display nil stash)))))

(niwa-deftest niwa-view-render-body-page/wide-table
  (:doc "a complete wide table in one read chunk keeps ordinary aligned wrapping")
  (let ((cell (concat (make-string 120 ?x) "LAST")))
    (dolist (budget '(1500 256))
      (niwa-view-tool-test--with-read budget
          (concat "Intro\n\n| Left | Right |\n|---|---|\n| " cell " | TOKEN |\n\n" (make-string 180 ?y))
        (save-window-excursion
          (set-window-buffer (selected-window) view-buf)
          (set-window-start (selected-window) (point-min))
          (niwa-view-table-rerender (selected-window))
          (ert-info ((format "Budget %d" budget))
            (let ((text (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-search "Left" text))
              (should (string-search "│" text))
              (should-not (string-search cell text)))))))))

(defun niwa-view-tool-test--copied-code ()
  "Activate the first visible copy button and return its clipboard text."
  (let ((pos (text-property-not-all (point-min) (point-max) 'niwa-view-code-block-range nil))
        (kill-ring nil) (inhibit-message t) (interprogram-cut-function nil))
    (should pos)
    (button-activate (button-at pos))
    (car kill-ring)))

(niwa-deftest niwa-view-render-body-page/copy-visible-code
  (:doc "copy uses the visible read panel despite multibyte offsets or body eviction")
  (let* ((code (if (eq ',kind 'inside) "(message \"\u00f1\")" "(message \"code\")"))
         (result (concat (when (eq ',kind 'before) "H\u00e9llo world\n")
                         "```elisp\n" code "\n```\n" (make-string 140 ?y))))
    (dolist (budget ',budgets)
      (niwa-view-tool-test--with-read budget result
        (ert-info ((format "%s, budget %d" ',kind budget))
          (should (equal code (niwa-view-tool-test--copied-code)))
          (when (eq ',kind 'fold)
            (should (eql (= budget 64) (> (plist-get (niwa-view-render-body-size) :count) 0)))
            (goto-char (point-min)) (search-forward "Assistant")
            (niwa-view-toggle-section)
            (should (zerop (plist-get (niwa-view-render-body-size) :count)))
            (niwa-view-toggle-section)
            (should (string-search code (buffer-string)))
            (should (equal code (niwa-view-tool-test--copied-code))))))))
  (kind budgets)
  inside (1500 64)
  before (1500 64)
  fold (1500)
  fold (64))

(niwa-deftest niwa-view-render-body-page/panel-newlines
  (:doc "the code line ending and closing panel newline are distinct reader positions")
  (let ((result (concat (make-string 90 ?x) "\n```elisp\n(message \"code\")\n```\nThe end!"
                        (make-string 120 ?y))))
    (dolist (budget '(1500 64))
      (niwa-view-tool-test--with-read budget result
        (let ((isearch-forward (not (eq ',kind 'reverse)))
              (query (if (eq ',kind 'select) "(message \"code\")\n" "\nThe end!")))
          (goto-char (if isearch-forward (point-min) (point-max)))
          (ert-info ((format "%s, budget %d" ',kind budget))
            (should (isearch-search-string query nil t))
            (should (equal query (match-string-no-properties 0)))
            (when (eq ',kind 'select)
              (set-mark (match-beginning 0))
              (setq mark-active t)
              (niwa-view--full-rerender)
              (should mark-active)
              (should (equal query (buffer-substring-no-properties (mark) (point))))))))))
  (kind)
  select
  forward
  reverse)

(niwa-deftest niwa-view-render-body-page/atomic-markdown
  (:doc "oversized read decorations stay whole and scrolling reveals the following chunk")
  (let* ((content (concat "FIRST" (make-string 180 ?x) "LAST"))
         (block (pcase ',kind
                  ('table (concat "| Left | Right |\n|---|---|\n"
                                  (mapconcat (lambda (n) (format "| row-%03d | item |" n))
                                             (number-sequence 1 32) "\n")))
                  ('link (concat "[" content "](https://example.com)"))
                  ('code (concat "```elisp\n" content "\n```")))))
    (save-window-excursion
      (niwa-view-tool-test--with-read 64 (concat block "\n\nAFTER\n" (make-string 160 ?y))
        (set-window-buffer (selected-window) view-buf)
        (goto-char (point-min))
        (should (search-forward (if (eq ',kind 'table) "row-032" content) nil t))
        (should (zerop (get-text-property (1- (point)) 'niwa-view-body-page)))
        (when (eq ',kind 'code) (should (equal content (niwa-view-tool-test--copied-code))))
        (should-not (string-search "AFTER" (buffer-string)))
        (set-window-start nil (line-beginning-position) t)
        (niwa-view-render-page-update view-buf)
        (cl-loop repeat 100 while niwa-view-render--batch do
                 (niwa-view-render--batch-step view-buf niwa-view-render--batch))
        (should-not niwa-view-render--batch)
        (should (string-search "AFTER" (buffer-string)))
        (when (eq ',kind 'table)
          (goto-char (point-min))
          (search-forward "row-032")
          (set-mark (match-beginning 0))
          (setq mark-active t)
          (niwa-view--full-rerender)
          (should mark-active)
          (should (equal "row-032" (buffer-substring-no-properties (mark) (point))))))))
  (kind)
  table
  code
  link)

(niwa-deftest niwa-view-render-body-page/path-button
  (:doc "a plain path stays one button even when decoration leaves text offsets unchanged")
  (let ((file (make-temp-file (make-string 80 ?a) nil ".el")))
    (unwind-protect
        (dolist (budget '(1500 64))
          (niwa-view-tool-test--with-read budget (concat file "\n" (make-string 140 ?x))
            (goto-char (point-min))
            (should (search-forward file nil t))
            (let ((button (button-at (match-beginning 0))))
              (should button)
              (should (equal file (button-get button 'niwa-view-path)))
              (should (equal file (button-label button))))))
      (delete-file file))))

(provide 'test-niwa-view-tool-render)
;;; test-niwa-view-tool-render.el ends here
