;;; test-niwa-tool-editing.el --- Shared editing tool authority -*- lexical-binding: t; -*-

;;; Commentary:

;; Shared editing tests through the real host and existing public seams.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-tools)
(require 'niwa-artifact-store)
(require 'niwa-collaboration-projection)
(require 'niwa-resource-capf)
(require 'niwa-pipeline)
(require 'niwa-tool-editing)
(require 'niwa-shared-editing)
(require 'niwa-shared-library)
(require 'niwa-transcript-restore)
(require 'niwa-mcp-tools)
(require 'niwa-engine-test-support
         (file-name-concat (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
                           "niwa-engine-test-support"))
(require 'gptel-openai-oauth)
(require 'niwa-roster-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-roster-test-support"))

(defun niwa-tool-editing-test--check-projection (address)
  "Check the guest-visible edit of ADDRESS in the current transcript."
  (let* ((records (niwa-collaboration--canonical-records (current-buffer)))
         (record (seq-find (lambda (entry)
                             (equal "artifact-edit" (plist-get (plist-get entry :presentation) :name)))
                           records))
         (row (plist-get record :presentation)))
    (should (equal "eval" (plist-get record :name)))
    ;; Headers abbreviate long arguments; the result retains the exact link.
    (should (string-search (substring address 0 24) (plist-get row :header)))
    (should (string-search address (plist-get row :body)))
    (should (string-search "Title: Published" (plist-get row :body)))))

(niwa-deftest niwa-tool-editing-turn
  (:quiet t :doc "Create, inspect and edit an artifact through the offered routes")
  (niwa-roster-test--with-engines
    (let ((niwa-shared-editing--runtimes (make-hash-table :test #'equal))
          (niwa-artifact-lease--held (make-hash-table :test #'equal)))
      (unwind-protect
          (progn
            (niwa-tool-render-data-install-provider-adapter)
            (niwa-preset-apply 'niwa-standard)
            (niwa-preset-add-session-tool '(:tool ("niwa" "artifact-create")))
            (pcase-let* ((`(,_ ,created ,view)
                          (niwa-roster-test--probe "artifact-create" '(:kind "whiteboard" :title "Draft") 'native))
                         (_ (should (string-match "artifact://[a-z0-9]+" created)))
                         (address (match-string 0 created))
                         (read (list "read" :file_path address)))
              (should (equal (niwa-session-attached-artifacts session)
                             (list (string-remove-prefix "artifact://" address))))
              (should (string-search "tools://artifact-edit" (nth 2 (niwa-roster-test--turn "Inspect." (list read)))))
              (niwa-define-preset inspect-artifact :parents (niwa-standard) :tools ((:tool "read") (:tool "eval")))
              (niwa-preset-apply 'inspect-artifact)
              (should-not (string-search "artifact-edit" (nth 2 (niwa-roster-test--turn "Inspect." (list read)))))
              (niwa-preset-apply 'niwa-standard)
              (pcase-let ((`(,_ ,_ ,_ ,_ (,full ,page ,history))
                           (niwa-roster-test--turn
                            "Compare views."
                            (list read (append read '(:limit 100))
                                  (list "read" :file_path (concat address "/history"))))))
                (should (string-search "tools://artifact-edit" full))
                (should (string-search "hash" full))
                (should (string-search "Draft" page))
                (should-not (string-search "artifact-edit" (concat page history))))
              (let (overview)
                (niwa-tool-editing-view (niwa-session-attached-artifacts session)
                                        (lambda (value) (setq overview value)))
                (niwa-test--await 10 "Missing overview" overview)
                (let ((hint (plist-get overview :read-hint)))
                  (should (string-search "artifact-edit" (funcall hint)))
                  (let ((niwa-session--read-only-mode t))
                    (should-not (funcall hint)))))
              (let* ((args (list :artifact address :action "rename" :title "Published"))
                     (edited (cadr (niwa-roster-test--probe "artifact-edit" args 'eval))))
                (should (string-search "Published" edited))
                (let ((verified (niwa-roster-test--turn "Verify." (list read))))
                  (should (string-search "Published" (nth 2 verified)))))
              (niwa-tool-editing-test--check-projection address)
              (niwa-session-artifacts-stabilize-gptel-bounds)
              (let ((saved (buffer-substring-no-properties (point-min) (point-max))))
                (with-temp-buffer
                  (insert saved)
                  (delay-mode-hooks (org-mode))
                  (niwa-transcript-restore-properties)
                  (niwa-tool-editing-test--check-projection address)))
              (with-current-buffer view
                (niwa-view--full-rerender)
                (goto-char (niwa-view-transcript-tail))
                (search-backward "artifact-edit: Published · rename · artifact://")
                (search-backward "artifact-create: Draft"))
              (let* ((file (file-name-concat (niwa-session-working-directory session) "board.png"))
                     (args (list :source (concat address "/view.png") :file_path file)))
                (should (string-search "Saved" (cadr (niwa-roster-test--probe "artifact-save-image" args 'eval))))
                (should (file-exists-p file))
                (with-current-buffer view
                  (niwa-view--full-rerender)
                  (goto-char (niwa-view-transcript-tail))
                  (search-backward "board.png")
                  (should (search-backward "artifact-save-image:" (line-beginning-position) t))))
              (niwa-plan-mode-enter session)
              (let* ((file (file-name-concat (niwa-session-working-directory session) "export.png"))
                     (save (list "artifact-save-image" :source (concat address "/view.png") :file_path file))
                     (responses (nth 4 (niwa-roster-test--turn "Check Plan." (list read save)))))
                (should (string-search "Published" (car responses)))
                (should-not (string-search "artifact-edit" (car responses)))
                (should (string-search (if (eq engine 'acp) "lacks its admitted tool" "Unknown tool")
                                       (cadr responses)))
                (should-not (file-exists-p file)))))
        (niwa-tool-render-data-uninstall-provider-adapter)
        (niwa-shared-editing-stop)
        (niwa-artifact-lease-release-all)))))

(niwa-deftest niwa-tool-editing--call
		 (:doc "The real tool pipeline commits authorized edits and fences cancelled work" :quiet t)
		 (let* ((directory (make-temp-file "niwa-editing-tools-" t))
			(workspace (niwa-workspace--create :root directory))
			(session (niwa-session--create :session-id "owner" :save-path directory
							  :workspace workspace :working-directory directory ))
			(buffer (generate-new-buffer " *editing-tools-test*"))
			(niwa-shared-editing--runtimes (make-hash-table :test #'equal))
			(niwa-artifact-lease--held (make-hash-table :test #'equal))
			(niwa-tool--registry (copy-hash-table niwa-tool--registry)))
		   (unwind-protect
		       (with-current-buffer buffer
			 (setq-local niwa--session session)
			 (setf (niwa-session-root-buffer session) buffer)
			 (niwa-tool-editing--register)
			 (let ((tool (niwa-tool-get "artifact-create")) reply (calls 0))
			   (funcall
			    (niwa-pipeline-run-tool-outcome
			     tool (lambda (value) (cl-incf calls) (setq reply value))
			     '(:kind "whiteboard" :title "Cancelled")))
			   (let ((deadline (+ (float-time) 10)))
			     (while (and (or (plist-get (niwa-shared-editing--runtime workspace) :active)
					     (plist-get (niwa-shared-editing--runtime workspace) :queue))
					 (< (float-time) deadline))
			       (accept-process-output nil 0.05)))
			   (should (eq 'cancelled (plist-get reply :reason)))
			   (should (= calls 1))
			   (should-not (niwa-shared-editing-list workspace))
			   (setq reply nil)
			   (niwa-pipeline-run-tool-outcome
			    tool (lambda (value) (setq reply value))
			    '(:kind "document" :title "Accepted"))
			   (let ((deadline (+ (float-time) 10)))
			     (while (and (not reply) (< (float-time) deadline))
			       (accept-process-output nil 0.05)))
			   (should (eq 'success (plist-get reply :status)))
			   (should (= 1 (length (niwa-shared-editing-list workspace))))
			   ;; The model's item is attached to its session.
			   (should (equal (mapcar (lambda (item) (plist-get item :id)) (niwa-shared-editing-list workspace))
					  (niwa-session-attached-artifacts session)))
			   (let (cancel
				 (niwa-artifact-backend-change-hook nil))
			     (setq reply nil calls 0
				   niwa-artifact-backend-change-hook
				   (list (lambda (&rest _) (funcall cancel) (niwa-shared-editing-stop))))
			     (setq cancel
				   (niwa-pipeline-run-tool-outcome
				    tool (lambda (value) (cl-incf calls) (setq reply value))
				    '(:kind "whiteboard" :title "Committed before cancellation")))
			     (let ((deadline (+ (float-time) 10)))
			       (while (and (not reply) (< (float-time) deadline))
				 (accept-process-output nil 0.05)))
			     (should (eq 'success (plist-get reply :status)))
			     (should (= 1 calls))
			     (should (= 2 (length (niwa-shared-editing-list workspace)))))
				   ;; A blank title is refused before anything is queued.
				   (setq reply nil)
				   (niwa-pipeline-run-tool-outcome tool (lambda (value) (setq reply value))
								      '(:kind "document" :title "   "))
				   (let ((deadline (+ (float-time) 10)))
				     (while (and (not reply) (< (float-time) deadline))
				       (accept-process-output nil 0.05)))
				   (should (eq 'error (plist-get reply :status)))
				   (should (string-match-p "1 to 200 characters" (format "%s" (plist-get reply :result))))
				   (should (= 2 (length (niwa-shared-editing-list workspace))))
))
		     (niwa-shared-editing-stop)
		     (niwa-artifact-lease-release-all)
		     (when (buffer-live-p buffer) (kill-buffer buffer))
		     (delete-directory directory t))))

(defmacro niwa-tool-editing-test--with-session (&rest body)
  "Run BODY in a live session buffer with shared tools, then clean up."
  (declare (indent 0))
  `(let* ((directory (make-temp-file "niwa-editing-tools-" t))
          (workspace (niwa-workspace--create :root directory))
          (session (niwa-session--create :session-id "owner" :save-path directory
                                            :workspace workspace :working-directory directory ))
          (buffer (generate-new-buffer " *editing-tools-test*"))
          (niwa-shared-editing--runtimes (make-hash-table :test #'equal))
          (niwa-artifact-lease--held (make-hash-table :test #'equal))
          (niwa-shared-library-directory (file-name-concat directory "libraries"))
          (niwa-tool--registry (copy-hash-table niwa-tool--registry)))
     (unwind-protect
         (with-current-buffer buffer
           (setq-local niwa--session session)
           (setf (niwa-session-root-buffer session) buffer)
           (niwa-tools-register)
           (require 'gptel-request)
           (cl-letf (((symbol-function 'gptel--model-capable-p)
                      (lambda (capability &optional _model) (eq capability 'media)))
                     ((symbol-function 'gptel--model-mime-capable-p)
                      (lambda (_mime &optional _model) t)))
           (cl-labels ((run (name args &optional status metadata)
                         (let (reply)
                           (niwa-pipeline-run-tool-outcome
                            (niwa-tool-get name) (lambda (value) (setq reply value)) args metadata)
                           (let ((deadline (+ (float-time) 10)))
                             (while (and (not reply) (< (float-time) deadline))
                               (accept-process-output nil 0.05)))
                           (unless (eq (or status 'success) (plist-get reply :status))
                             (ert-fail (list name args (plist-get reply :status) (plist-get reply :result))))
                           reply))
                       (text (reply)
                         (let ((result (plist-get reply :result)))
                           (if (stringp result) result (format "%S" result))))
                       (parse (reply) (niwa-shared-editing--parse (plist-get reply :result))))
             ,@body)))
       (niwa-shared-editing-stop)
       (niwa-artifact-lease-release-all)
       (when (buffer-live-p buffer) (kill-buffer buffer))
       (delete-directory directory t))))

(niwa-deftest niwa-tool-editing-inspection-links
  (:doc "Completion offers the applicable inspection roots, not thread or version guesses" :quiet t)
  (niwa-tool-editing-test--with-session
    (niwa-artifact-store-create-meta workspace "site" "index.html")
    (let ((id (plist-get (parse (run "artifact-create" '(:kind "document" :title "Before"))) :id)))
      (dolist (item (list "site" id))
        (let ((prefix (concat "artifact://" item "/")))
          (erase-buffer)
          (insert prefix)
          (let ((links (all-completions "" (nth 2 (niwa-resource-capf)))))
            (dolist (part '("discussions/" "versions/"))
              (should (member (concat prefix part) links)))
            (dolist (part '("history" "elements/" "images/"))
              (should (eq (equal item id) (and (member (concat prefix part) links) t))))))))))

(niwa-deftest niwa-tool-editing-versions
  (:doc "Versions identify saved primary bytes, not current files or hidden writers" :quiet t)
  (niwa-tool-editing-test--with-session
    (niwa-artifact-store-create-meta workspace "site" "index.html")
    (let ((file (niwa-artifact-store-file-path workspace "site" "index.html"))
          (root "artifact://site/versions/"))
      (with-temp-file file (insert "first\nsaved-page\n"))
      (niwa-artifact-store-save-version workspace "site" "owner")
      (with-temp-file file (insert "today"))
      (niwa-artifact-store-save-version workspace "site" "hidden-writer")
      (let* ((listing (text (run "read" (list :file_path root))))
             (link (string-trim (text (run "glob" (list :path root :pattern "1"))))))
        (should (equal link (concat root "1")))
        (should (string-match-p (concat link ".*primary.*[0-9]T.*Z.*17 bytes.*sessions://owner") listing))
        (should-not (string-search "hidden-writer" listing))
        (should (string-search link (text (run "grep" (list :path root :pattern "17 bytes")))))
        (should (string-search (concat link ":2:")
                               (text (run "grep" (list :path link :pattern "saved-page" :output_mode "content")))))
        (should (string-search "page" (text (run "read" (list :file_path link :offset 2 :limit 1 :char_offset 6)))))
        (dolist (n '("0" "01" "3" "1/files"))
          (run "read" (list :file_path (concat root n)) 'error))
        (run "apply-patch" (list :patch (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" link)) 'error)
        (should (string-search "saved-page" (text (run "read" (list :file_path link)))))
        (should (equal "today" (with-temp-buffer (insert-file-contents file) (buffer-string))))
        (let ((index (file-name-concat (niwa-artifact-store-bookkeeping-directory workspace "site")
                                       "versions" "index.eld")))
          (rename-file index (concat index ".outside"))
          (make-symbolic-link (concat index ".outside") index)
          (dolist (path (list root link))
            (let ((error (text (run "read" (list :file_path path) 'error))))
              (should-not (string-search directory error))
              (should-not (string-search "saved-page" error)))))))))

(niwa-deftest niwa-tool-editing-version-text
  (:doc "Saved primary files must be UTF-8 text for read and grep, without changing their bytes" :quiet t)
  (niwa-tool-editing-test--with-session
    (niwa-artifact-store-create-meta workspace "site" "index.html")
    (dolist (bytes (list (concat "private" (unibyte-string #xe9)) "private\0tail"))
      (let* ((n (niwa-artifact-store-record-version workspace "site" nil bytes))
             (link (format "artifact://site/versions/%d" n)))
        (dolist (reply (list (run "read" (list :file_path link) 'error)
                             (run "grep" (list :path link :pattern "private" :output_mode "content") 'error)))
          (should (string-search "not text" (text reply)))
          (should-not (string-search directory (text reply)))
          (should-not (string-search "private" (text reply))))
        (should (equal bytes (with-temp-buffer
                               (set-buffer-multibyte nil)
                               (insert-file-contents-literally (niwa-artifact-store-version-path workspace "site" n))
                               (buffer-string))))))
    (let ((link "artifact://site/versions/3"))
      (niwa-artifact-store-record-version workspace "site" nil "one\ncafé β\n")
      (should (string-search "β" (text (run "read" (list :file_path link :offset 2 :limit 1 :char_offset 5)))))
      (should (string-search (concat link ":2:café β")
                             (text (run "grep" (list :path link :pattern "café" :output_mode "content"))))))))

(niwa-deftest niwa-tool-editing-saved-state
  (:doc "A saved document opens decoded content without restoring it" :quiet t)
  (niwa-tool-editing-test--with-session
    (let* ((id (plist-get (parse (run "artifact-create" '(:kind "document" :title "Before"))) :id))
           (address (concat "artifact://" id))
           (root (concat address "/versions/")))
      (run "artifact-edit" (list :artifact address :action "patch"
                              :changes [(:id "original-block" :after (:type "paragraph"))]))
      (niwa-shared-editing-save-version workspace id)
      (run "artifact-edit" (list :artifact address :action "rename" :title "Today"))
      (let* ((listing (text (run "read" (list :file_path root))))
             (link (progn (should (string-match "artifact://[^[:space:]]+" listing))
                          (match-string 0 listing)))
             (saved (text (run "read" (list :file_path link))))
             (hits (text (run "grep" (list :path link :pattern "original-block" :output_mode "content")))))
        (should (string-search "structured state" listing))
        (should (string-search "Before" saved))
        (should-not (string-search "Today" saved))
        (should (string-search "original-block" saved))
        (should (string-search (concat root "1:") hits))
        (should (string-search "Today" (text (run "read" (list :file_path address)))))
        (should (equal listing (text (run "read" (list :file_path root)))))))))

(niwa-deftest niwa-tool-editing-inspection-boundaries
  (:doc "Cancelled inspection delivers no late data; another workspace cannot follow direct guesses" :quiet t)
  (niwa-tool-editing-test--with-session
    (let* ((id (plist-get (parse (run "artifact-create" '(:kind "document" :title "Private β"))) :id))
           (base (concat "artifact://" id "/"))
           (history (concat base "history"))
           (version (concat base "versions/1"))
           (threads (concat base "discussions/"))
           responses)
      (niwa-shared-editing-save-version workspace id)
      (dolist (call `(("read" :file_path ,version) ("glob" :path ,threads :pattern "*")
                      ("grep" :path ,history :pattern "Private")))
        (funcall (niwa-pipeline-run-tool-outcome
                  (niwa-tool-get (car call)) (lambda (value) (push value responses)) (cdr call))))
      ;; The next successful read follows all three jobs on the same host queue.
      (should (string-search "Private β" (text (run "read" (list :file_path version)))))
      (should (equal '(cancelled cancelled cancelled) (mapcar (lambda (r) (plist-get r :reason)) responses)))
      (run "glob" (list :path history :pattern "*") 'error)
      (run "apply-patch" (list :patch (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" history)) 'error)
      (let* ((other (file-name-concat directory "unrelated"))
             (niwa--session (niwa-session--create :session-id "other" :working-directory other
                                                  :workspace (niwa-workspace--create :root other))))
        (make-directory other)
        (dolist (path (list history version threads (concat threads "general")))
          (dolist (reply (list (run "read" (list :file_path path) 'error)
                               (run "grep" (list :path path :pattern "Private") 'error)))
            (should (string-search "Artifact not found" (text reply)))
            (should-not (string-search "Private" (text reply)))))
        (dolist (path (list threads (concat base "versions/")))
          (run "glob" (list :path path :pattern "*") 'error))))))

(niwa-deftest niwa-tool-editing-html-discussions
  (:doc "HTML discussions expose posted messages, not stored capture or session data" :quiet t)
  (niwa-tool-editing-test--with-session
    (niwa-artifact-store-create-meta workspace "site" "index.html")
    (let* ((file (file-name-concat (niwa-artifact-store-bookkeeping-directory workspace "site") "discussions.json"))
           (root "artifact://site/discussions/")
           (target "0123456789abcdef")
           (thread (concat root target))
           (snapshot (json-serialize
                      `(:discussions [(:id ,target :target (:kind "selection" :label "Intro")
                                       :quote "old words" :session "hidden-session" :resolved t
                                       :context "hidden-excerpt"
                                       :messages [(:id "one" :actor "Ada" :text "posted words")])
                                      (:id "fedcba9876543210" :target (:kind "word" :label "")
                                       :quote "hidden capture" :messages [])]))))
      (should (string-search "No discussions" (text (run "read" (list :file_path root)))))
      (should-not (string-search root (text (run "grep" (list :path root :pattern "posted")))))
      (with-temp-file file (insert snapshot))
      (let ((listing (text (run "read" (list :file_path root))))
            (body (text (run "read" (list :file_path thread)))))
        (should (string-match-p (concat thread ".*resolved.*Intro.*1 message") listing))
        (should (string-search "HTML word" listing))
        (should-not (string-search "posted words" listing))
        (should (equal thread (string-trim (text (run "glob" (list :pattern "012*" :path root))))))
        (should (string-search "current quote unavailable" body))
        (should (string-match-p "Ada.*posted words" body))
        (should (equal thread (string-trim (text (run "grep" (list :path root :glob "012*" :pattern "posted"))))))
        (dolist (path (list root thread))
          (should (equal thread (string-trim (text (run "grep" (list :path path :pattern "posted"))))))
          (should-not (string-search "hidden" (text (run "grep" (list :path path :pattern "hidden" :output_mode "content"))))))
        (should-not (string-search "hidden" (concat listing body)))
        (run "read" (list :file_path (concat root "unknown")) 'error)
        (should (equal snapshot (with-temp-buffer (insert-file-contents file) (buffer-string))))
        (rename-file file (concat file ".outside"))
        (make-symbolic-link (concat file ".outside") file)
        (run "read" (list :file_path thread) 'error)))))

(niwa-deftest niwa-tool-editing-actor
  (:doc "Contribution history distinguishes scheduled and worktree roots from chat" :quiet t)
  (niwa-tool-editing-test--with-session
    (setf (niwa-session-session-id session) "session-12")
    (let* ((id (plist-get (parse (run "artifact-create" '(:kind "document" :title "Draft"))) :id))
           (history (list :file_path (format "artifact://%s/history" id))))
      (dolist (case '((nil t "scheduled run session-12")
                      (worktree nil "worktree session-12")
                      (nil nil "/root")))
        (setf (niwa-session-fork-type session) (car case))
        (setq-local niwa-workspace-schedule--run-active (nth 1 case))
        (run "artifact-edit" (list :artifact (concat "artifact://" id) :action "rename" :title (nth 2 case)))
        (should (string-search (concat " · Agent: " (nth 2 case) " · ")
                               (car (split-string (text (run "read" history)) "\n"))))))))

(niwa-deftest niwa-tool-editing-library-navigation
  (:doc "Library glob matches decoded names and IDs; grep uses exact read lines" :quiet t)
  (niwa-tool-editing-test--with-session
    (make-directory niwa-shared-library-directory)
    (with-temp-file (file-name-concat niwa-shared-library-directory "Brücke #1.excalidrawlib")
      (insert "{\"type\":\"excalidrawlib\",\"version\":2,\"libraryItems\":[{\"id\":\"100% !\",\"name\":\"Truss\","
              "\"elements\":[{\"id\":\"r\",\"type\":\"rectangle\",\"x\":0,\"y\":0,\"width\":80,\"height\":40}]}]}"))
    (let* ((board (parse (run "artifact-create" '(:kind "whiteboard" :title "Bridge"))))
           (root (concat (plist-get board :address) "/library/"))
           (name (string-trim (text (run "glob" (list :path root :pattern "Brücke*")))))
           (item (string-trim (text (run "glob" (list :path name :pattern "100%*"))))))
      (should (equal name (concat root "Br%C3%BCcke%20%231")))
      (should (equal item (concat name "/100%25%20%21/view.png")))
      (should (plist-get (run "read" (list :file_path item)) :media))
      (dolist (path (list root name))
        (let ((page (text (run "read" (list :file_path path))))
              (hit (text (run "grep" (list :path path :pattern "Truss" :output_mode "content")))))
          (should (string-search item page))
          (should (string-match "\\([0-9]+\\)\t1\\. .*Truss" page))
          (should (string-search (concat path ":" (match-string 1 page) ":1. ") hit))))
      (dolist (path (list item (concat root "sheet.png") (concat name "/sheet.png")
                          (concat (plist-get board :address) "/view.png")))
        (dolist (tool '("glob" "grep"))
          (run tool (list :path path :pattern "text") 'error)))
      (copy-file (file-name-concat niwa-shared-library-directory "Brücke #1.excalidrawlib")
                 (file-name-concat niwa-shared-library-directory "view.png.excalidrawlib"))
      (let ((catalog (concat root "view.png")))
        (should (equal catalog (string-trim (text (run "grep" (list :path catalog :pattern "Truss")))))))
      (copy-file (file-name-concat niwa-shared-library-directory "Brücke #1.excalidrawlib")
                 (file-name-concat niwa-shared-library-directory "sheet.png.excalidrawlib"))
      (let* ((sheet (concat root "sheet.png"))
             (catalog (string-trim (text (run "glob" (list :path root :pattern "sheet.png"))))))
        (should (equal catalog (concat sheet "/")))
        (should (string-search (concat "Library: " catalog) (text (run "read" (list :file_path root)))))
        (should (string-search "Truss" (text (run "read" (list :file_path catalog)))))
        (should (equal catalog (string-trim (text (run "grep" (list :path catalog :pattern "Truss"))))))
        (should (equal (concat catalog "100%25%20%21/view.png")
                       (string-trim (text (run "glob" (list :path catalog :pattern "100%*"))))))
        (dolist (png (list sheet (concat catalog "sheet.png")))
          (should (plist-get (run "read" (list :file_path png)) :media))))
      (dolist (path (list root name item (concat root "sheet.png") (concat name "/sheet.png")
                          (concat (plist-get board :address) "/view.png")))
        (run "apply-patch" (list :patch (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" path)) 'error)
        (let* ((other (file-name-concat directory "unrelated"))
               (niwa--session (niwa-session--create :session-id "other" :working-directory other
                                                   :workspace (niwa-workspace--create :root other))))
          (make-directory other t)
          (let ((denied (run "read" (list :file_path path) 'error)))
            (should-not (plist-get denied :media))
            (should (string-search "Artifact not found" (text denied)))))))))

(niwa-deftest niwa-tool-editing-target
  (:quiet t :doc "Reject artifact subresources as editing targets")
  (niwa-tool-editing-test--with-session
    (niwa-artifact-store-create-meta workspace "site" "index.html")
    (let* ((created (parse (run "artifact-create" '(:kind "document" :title "Original"))))
           (address (plist-get created :address))
           (id (plist-get created :id))
           (before (text (run "read" (list :file_path address)))))
      (dolist (target (append (list (list :id id) (list :artifact id)
                                    (list :artifact address :id id)
                                    '(:artifact "artifact://site") '(:artifact "workspace://work/site"))
                              (mapcar (lambda (suffix) (list :artifact (concat address suffix)))
                                      '("/" "/versions/1" "/history" "/elements/a" "/files/index.html"
                                        "/view.png" "/images/i" "#snapshot"))))
        (run "artifact-edit" (append target '(:action "rename" :title "Wrong")) 'error))
      (should (equal before (text (run "read" (list :file_path address))))))))

(niwa-deftest niwa-tool-editing-conflict
  (:quiet t :doc "Reject conflicting edits without replacing the current artifact")
  (niwa-tool-editing-test--with-session
    (let* ((created (parse (run "artifact-create" '(:kind "document" :title "Draft"))))
           (address (plist-get created :address))
           (patch (list :artifact address :action "patch")))
      (cl-labels ((edit (changes &optional status)
                    (parse (run "artifact-edit" (append patch (list :changes changes)) status)))
                  (read-back () (text (run "read" (list :file_path address)))))
        (let* ((first (edit [(:id "p" :after (:type "paragraph"))]))
               (line (aref (plist-get first :changed) 0))
               (hash (substring line 0 12))
               (other (edit [(:id "q" :afterId "p" :after (:type "paragraph"))]))
               (updated (edit `[(:id "p" :hash ,hash :set (:content [(:type "text" :text "New")]))]))
               (before (read-back))
               (conflict (edit `[(:id "r" :after (:type "paragraph"))
                                 (:id "p" :hash ,hash :after :null)] 'error))
               (current (plist-get (aref (plist-get conflict :targets) 0) :line)))
          (should (string-search (aref (plist-get other :changed) 0) before))
          (should (equal "stale" (plist-get conflict :code)))
          (should (equal current (aref (plist-get updated :changed) 0)))
          (should (equal before (read-back)))
          (edit `[(:id "p" :hash ,(substring current 0 12) :after :null)])
          (should-not (string-search "New" (read-back))))))))

(niwa-deftest niwa-tool-editing--edit
  (:doc "The model lists library items through artifact://ID/library/ and inserts one into a board" :quiet t)
  (niwa-tool-editing-test--with-session
    ;; Version 1 libraries hold bare element lists without item ids.
    (make-directory niwa-shared-library-directory t)
    (with-temp-file (file-name-concat niwa-shared-library-directory "Legacy.excalidrawlib")
      (insert "{\"type\":\"excalidrawlib\",\"version\":1,\"library\":[[{\"id\":\"r\",\"type\":\"rectangle\",\"x\":0,\"y\":0,\"width\":80,\"height\":40}]]}"))
    (with-temp-file (file-name-concat niwa-shared-library-directory "Unsupported.excalidrawlib")
      (insert "{\"type\":\"excalidrawlib\",\"version\":99,\"libraryItems\":[]}"))
    (let* ((board (parse (run "artifact-create" '(:kind "whiteboard" :title "Stores"))))
           (id (plist-get board :id))
           (root (concat (plist-get board :address) "/library/"))
           (listing (text (run "read" (list :file_path root))))
           (legacy (and (string-match "\\(Legacy/[^ ]+\\) ·" listing) (match-string 1 listing))))
      (should (string-search "Built-in/builtin-database · " listing))
      (should (string-search "library items; refs are LIBRARY/ITEM-ID" listing))
      (should (string-match-p "Unsupported.*Not an Excalidraw library" listing))
      (should legacy)
      (should (plist-get (run "read" (list :file_path (concat root "Legacy/sheet.png"))) :media))
      ;; One item previews at its ref.
      (should (plist-get (run "read" (list :file_path (concat root legacy "/view.png")))
                         :media))
      (should (string-match-p "No element library Missing"
                              (text (run "read" (list :file_path (concat root "Missing")) 'error))))
      (let* ((inserted (parse (run "artifact-edit" (list :artifact (concat "artifact://" id) :action "insert"
                                                      :item "Built-in/builtin-database" :x 40 :y 60)))))
        (should (equal (concat "artifact://" id) (plist-get board :address)))
        (should (= 4 (length (plist-get inserted :inserted))))
        (should (= 40 (apply #'min (mapcar (lambda (line)
                                              (plist-get (niwa-shared-editing--parse (substring line 13)) :x))
                                            (append (plist-get inserted :changed) nil)))))
        (should (= 1 (length (plist-get (parse (run "artifact-edit" (list :artifact (concat "artifact://" id) :action "insert"
                                                                       :item legacy :x 300 :y 60)))
                                        :inserted))))
        ;; The model colours the canvas and sees the board on it.
        (let ((tinted (run "artifact-edit" (list :artifact (concat "artifact://" id) :action "background" :background "#fffce8"))))
          (should (equal "#fffce8" (plist-get (parse tinted) :background)))
          (should (plist-get tinted :media)))
        (should-not (plist-get (parse (run "artifact-edit" (list :artifact (concat "artifact://" id) :action "background" :background "")))
                               :background))))))

(niwa-deftest niwa-tool-editing-view
  (:doc "read and grep serve artifact:// views; artifact-edit names targets by their hash" :quiet t)
  (niwa-tool-editing-test--with-session
    (should (string-search "No artifacts in this workspace"
                           (text (run "read" '(:file_path "artifact://")))))
    (setq-local niwa--current-request (niwa-request--create :session session))
    (let* ((board (parse (run "artifact-create" '(:kind "whiteboard" :title "Plan"))))
           (id (plist-get board :id))
           (address (plist-get board :address)))
      ;; Created and changed items are versioned when the turn settles; a
      ;; no-op edit is not.
      (should (equal (list (cons workspace id))
                     (niwa-request-edited-artifacts niwa--current-request)))
      (setf (niwa-request-edited-artifacts niwa--current-request) nil)
      (run "artifact-edit" (list :artifact address :action "rename" :title "Plan"))
      (should-not (niwa-request-edited-artifacts niwa--current-request))
      (run "artifact-edit" (list :artifact address :action "patch"
                              :changes (vector (list :id "api" :after (list :type "rectangle" :x 0 :y 0
                                                                            :width 100 :height 50))
                                               (list :id "api-label" :after
                                                     (list :type "text" :x 0 :y 0 :width 0 :height 0
                                                           :text "Billing API" :containerId "api")))))
      (should (equal (list (cons workspace id))
                     (niwa-request-edited-artifacts niwa--current-request)))
      (should (string-search (format "%s\twhiteboard \"Plan\"" address)
                             (text (run "read" '(:file_path "artifact://")))))
      (let* ((overview (text (run "read" (list :file_path address))))
             (hash (and (string-match "\\([0-9a-f]\\{12\\}\\) {\"id\":\"api\"" overview)
                        (match-string 1 overview))))
        (should (string-search "whiteboard \"Plan\" · revision 3 · 2 elements" overview))
        (should hash)
        (let* ((elements (concat address "/elements/"))
               (listing (text (run "read" (list :file_path elements))))
               (first (concat elements "api"))
               (label (concat elements "api-label")))
          (should (string-search elements overview))
          (should (< (string-search (concat hash " " first) listing)
                     (string-search label listing)))
          (should (equal label (string-trim (text (run "glob" (list :path elements :pattern "*-label"))))))
          (should (string-search label (text (run "grep" (list :path elements :pattern "Billing API")))))
          (run "glob" (list :path first :pattern "*") 'error)
          (run "apply-patch" (list :patch (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" first)) 'error))
        (should (string-search "Billing API" (text (run "grep" (list :pattern "Billing" :path address
                                                                      :output_mode "content")))))
        (should (string-search address (text (run "grep" (list :pattern "Billing" :path "artifact://")))))
        (should (string-match-p (concat "hash " hash)
                                (text (run "read" (list :file_path (concat address "/elements/api"))))))
        (should (plist-get (run "read" (list :file_path (concat address "/view.png"))) :media))
        (let ((edited (parse (run "artifact-edit" (list :artifact address :action "patch"
                                                     :changes (vector (list :id "api" :hash hash
                                                                            :set (list :strokeColor "#e03131"))))))))
          (should (= 4 (plist-get edited :revision)))
          (should (string-search "#e03131" (aref (plist-get edited :changed) 0))))
        ;; The hash the model read is stale after its own edit.
        (let ((stale (run "artifact-edit" (list :artifact address :action "patch"
                                             :changes (vector (list :id "api" :hash hash :set (list :x 5))))
                          'error)))
          (should (equal "stale" (plist-get (parse stale) :code)))
          (should (string-search "#e03131" (text stale))))
        (should (string-search "Artifact not found"
                               (text (run "read" '(:file_path "artifact://missing") 'error))))
        (should (string-search "Unknown artifact:// address"
                               (text (run "read" (list :file_path (concat address "/nope")) 'error))))))))

(defmacro niwa-tool-editing-test--with-arrow (&rest body)
  "Run BODY in a durable admitted session with a board holding one arrow.
`png' is the board's view.png address and `rendered' the host's PNG for it,
fetched independently of read.  `call' runs a tool and returns its outcome."
  (declare (indent 0))
  `(niwa-engine-test--with-session
     (let ((niwa-shared-editing--runtimes (make-hash-table :test #'equal))
           (niwa-artifact-lease--held (make-hash-table :test #'equal))
           (niwa-tool--registry (copy-hash-table niwa-tool--registry)))
       (unwind-protect
           (with-current-buffer buffer
             (niwa-tools-register)
             (require 'gptel-request)
             (cl-letf (((symbol-function 'gptel--model-capable-p)
                        (lambda (capability &optional _model) (eq capability 'media)))
                       ((symbol-function 'gptel--model-mime-capable-p)
                        (lambda (_mime &optional _model) t)))
               (cl-labels ((call (name args &optional metadata)
                             (let (outcome)
                               (niwa-pipeline-run-tool-outcome
                                (niwa-tool-get name) (lambda (value) (setq outcome value)) args metadata)
                               (niwa-test--await 10 "Tool did not finish" outcome)
                               outcome)))
                 (let* ((id (plist-get (niwa-shared-editing--parse
                                        (plist-get (call "artifact-create" '(:kind "whiteboard" :title "Plan")) :result))
                                       :id))
                        (address (concat "artifact://" id))
                        (png (concat address "/view.png"))
                        reply rendered)
                   (call "artifact-edit"
                         (list :artifact address :action "patch"
                               :changes (vector (list :id "arrow" :after
                                                      (list :type "arrow" :x 0 :y 0 :width 120 :height 60
                                                            :points [[0 0] [120 60]])))))
                   (niwa-artifact-backend-call (niwa-tool-editing--workspace)
                                               (list :action "view" :id id :part "png")
                                               (lambda (value) (setq reply value)))
                   (niwa-test--await 10 "Host did not render the board" reply)
                   (setq rendered (base64-decode-string (plist-get (plist-get reply :result) :png)))
                   (should (string-prefix-p "\x89PNG" rendered))
                   ,@body))))
         (niwa-shared-editing-stop)
         (niwa-artifact-lease-release-all)))))

(niwa-deftest niwa-tool-editing-view-image-request
  (:doc "A rendered board reaches the provider request as the same image bytes" :quiet t)
  (niwa-tool-editing-test--with-arrow
    ;; Codex: the Responses request body, as gptel serializes it for the transport.
    (let* ((backend (gptel-make-openai-oauth "niwa-test-codex"))
           (result (let (done)    ; the string gptel's tool function hands back
                     (niwa-pipeline-run-tool (niwa-tool-get "read") (lambda (value) (setq done value))
                                             (list :file_path png) '(:tool-use-id "call_1"))
                     (niwa-test--await 10 "Read did not finish" done)
                     done))
           (info (list :backend backend :data (list :input []) :callback #'ignore
                       :tool-use (list (list :id "call_1" :name "read" :args nil :result result))))
           (gptel-backend backend) (gptel-model 'gpt-5.5))
      ;; Niwa's strip-and-attach advice is what `niwa-mode' installs on this seam.
      (niwa-tool-render-data-install-provider-adapter)
      (unwind-protect
          (cl-letf (((symbol-function 'gptel--fsm-transition) #'ignore))
            (gptel--handle-tool-result (gptel-make-fsm :info info)))
        (niwa-tool-render-data-uninstall-provider-adapter))
      (let* ((body (json-parse-string (gptel--json-encode (plist-get info :data)) :object-type 'plist))
             (input (append (plist-get body :input) nil))
             (url (plist-get (seq-find (lambda (part) (equal "input_image" (plist-get part :type)))
                                       (plist-get (cadr input) :content))
                             :image_url)))
        (should (equal "function_call_output" (plist-get (car input) :type)))
        (should-not (string-search "iVBOR" (plist-get (car input) :output))) ; bytes ride in the image part only
        (should (string-prefix-p "data:image/png;base64," url))
        (should (equal rendered (base64-decode-string (substring url (length "data:image/png;base64,")))))))
    ;; Claude Code: the MCP result the bridge serializes to the external agent.  The
    ;; agent's own request to Anthropic is outside Niwa and is not covered here.
    (let (delivered)
      (niwa-mcp-tools-call request buffer (niwa-tool-get "read") (list :file_path png) "toolu_1"
                           (lambda (result _outcome) (setq delivered result)))
      (niwa-test--await 10 "MCP Read did not finish" delivered)
      (let* ((line (niwa-mcp--encode (list :jsonrpc "2.0" :id 1 :result delivered)))
             (content (plist-get (plist-get (json-parse-string line :object-type 'plist) :result) :content))
             (image (aref content 1)))
        (should (equal "image" (plist-get image :type)))
        (should (equal "image/png" (plist-get image :mimeType)))
        (should (equal rendered (base64-decode-string (plist-get image :data))))
        (should-not (string-search (plist-get image :data) (plist-get (aref content 0) :text)))))))

(niwa-deftest niwa-tool-editing-view-image-unsupported
  (:doc "A model without image input is refused the PNG but still reads the overview" :quiet t)
  (niwa-tool-editing-test--with-arrow
    (cl-letf (((symbol-function 'gptel--model-capable-p) (lambda (&rest _) nil)))
      (let ((refused (call "read" (list :file_path png))))
        (should (eq 'error (plist-get refused :status)))
        (should-not (plist-get refused :media))
        (should-not (string-match-p "iVBOR" (format "%s" (plist-get refused :result))))))
    (let ((overview (call "read" (list :file_path (string-remove-suffix "/view.png" png)))))
      (should (eq 'success (plist-get overview :status)))
      (should (string-search "arrow" (plist-get overview :result))))))

(niwa-deftest niwa-tool-editing-view-long-lines
  (:doc "Read recovers long document text without physical line truncation" :quiet t)
  (niwa-tool-editing-test--with-session
    (let* ((created (parse (run "artifact-create" '(:kind "document" :title "Long text"))))
           (id (plist-get created :id))
           (address (concat "artifact://" id))
           (tail "TAIL-SENTINEL")
           (written (concat (make-string 3000 ?x) tail)))
      (run "artifact-edit" (list :artifact address :action "patch"
                              :changes (vector (list :id "long" :after
                                                     (list :type "paragraph"
                                                           :content (vector (list :type "text" :text written)))))))
      (let ((overview (text (run "read" (list :file_path address))))
            (full (text (run "read" (list :file_path (concat address "/elements/long"))))))
        (should (string-search (concat "Read " address "/elements/long") overview))
        (should (string-search tail full))
        (should-not (string-search "[line truncated" full))))))

(niwa-deftest niwa-tool-editing-search-long-lines
  (:doc "grep searches full text beyond overview previews and rendering chunks" :quiet t)
  (niwa-tool-editing-test--with-session
    (setq-local niwa--current-request (niwa-request--create :session session))
    (let* ((id (plist-get (parse (run "artifact-create" '(:kind "document" :title "Search long text"))) :id))
           (address (concat "artifact://" id))
           (needle "CROSSBOUNDARYMARKER"))
      (run "artifact-edit" (list :artifact address :action "patch"
                              :changes (vector (list :id "long" :after
                                                     (list :type "paragraph" :content
                                                           (vector (list :type "text" :text
                                                                         (concat (make-string 3185 ?x) needle))))))))
      (should-not (string-search needle (text (run "read" (list :file_path address)))))
      (let ((start (symbol-function 'niwa-execution-start-helper)) commands)
        (cl-letf (((symbol-function 'niwa-execution-start-helper)
                   (lambda (&rest args)
                     (push (nth 2 args) commands)
                     (apply start args))))
          (dolist (path (list "artifact://" address (concat address "/elements/long")))
            (should (string-search
                     path (text (run "grep" (list :path path :pattern needle
                                                 :output_mode "files_with_matches")))))))
        (dolist (command commands)
          (should (member "--files-with-matches" command))
          (should-not (member "--json" command)))))))

(niwa-deftest niwa-tool-editing-search-files-bounded
  (:doc "File-only shared matching short-circuits within a small helper output budget" :quiet t)
  (niwa-tool-editing-test--with-session
    (setq-local niwa--current-request (niwa-request--create :session session))
    (let* ((id (plist-get (parse (run "artifact-create" '(:kind "document" :title "Bounded files"))) :id))
           (path (concat "artifact://" id "/elements/large")))
      (run "artifact-edit" (list :artifact (concat "artifact://" id) :action "patch"
                              :changes (vector (list :id "large" :after
                                                     (list :type "paragraph" :content
                                                           (vector (list :type "text" :text (make-string 100000 ?x))))))))
      (let* ((niwa-execution-process-output-limit (* 256 1024))
             (hits (text (run "grep" (list :path path :pattern "x{10}" :output_mode "files_with_matches")))))
        (should (string-search path hits))
        (should-not (string-search "partial" hits))))))

(niwa-deftest niwa-tool-editing-search-read-location
  (:doc "grep locations read the actual matching long shared content" :quiet t)
  (niwa-tool-editing-test--with-session
    (setq-local niwa--current-request (niwa-request--create :session session))
    (let* ((id (plist-get (parse (run "artifact-create" '(:kind "document" :title "Locations"))) :id))
           (address (concat "artifact://" id "/elements/long"))
           (needle "LOCATION-NEEDLE"))
      (run "artifact-edit" (list :artifact (concat "artifact://" id) :action "patch"
                              :changes (vector (list :id "long" :after
                                                     (list :type "paragraph" :content
                                                           (vector (list :type "text" :text
                                                                         (concat (make-string 7000 ?x) needle))))))))
      (let ((hits (text (run "grep" (list :path address :pattern needle :output_mode "content")))))
        (should (string-match (concat (regexp-quote address) ":\\([0-9]+\\):") hits))
        (let ((line (string-to-number (match-string 1 hits))))
          (should (string-search needle (text (run "read" (list :file_path address
                                                                :offset line :limit 1))))))))))

(niwa-deftest niwa-tool-editing-search-read-context
  (:doc "Shared search maps later rows, context, modes and overview hits to read" :quiet t)
  (niwa-tool-editing-test--with-session
    (setq-local niwa--current-request (niwa-request--create :session session))
    (let* ((id (plist-get (parse (run "artifact-create" '(:kind "document" :title "Later rows"))) :id))
           (address (concat "artifact://" id)))
      (cl-labels
          ((host (args)
             (let (reply)
               (niwa-shared-editing-call workspace args (lambda (value) (setq reply value)))
               (let ((deadline (+ (float-time) 10)))
                 (while (and (not reply) (< (float-time) deadline)) (accept-process-output nil 0.05)))
               (should-not (plist-get reply :error))
               (should reply)))
           (verify (path needle)
             (let ((hits (text (run "grep" (list :path path :pattern needle :output_mode "content"
                                                :context 1)))))
               (ert-info ((format "grep %S at %s" needle path))
                 (should (string-match "\\(artifact://[^[:space:]]+\\):\\([0-9]+\\):" hits)))
               (let ((target (match-string 1 hits)) (line (string-to-number (match-string 2 hits))))
                 (should (string-search needle (text (run "read" (list :file_path target :offset line :limit 1)))))
                 (should (string-search (format "%s-%d-" target (1- line)) hits))))))
        (host (list :action "discussion-post" :id id :opId "long-message" :messageId "long-message"
                    :actor "Alice" :target '(:kind "whole") :text (make-string 7000 ?x)))
        (host (list :action "discussion-post" :id id :opId "later-message" :messageId "later-message"
                    :actor "Alice" :target '(:kind "whole") :text "LATER-DISCUSSION-NEEDLE"))
        (let* ((root (concat address "/discussions/"))
               (listing (text (run "read" (list :file_path root))))
               (thread (string-trim (text (run "glob" (list :pattern "gen*" :path root))))))
          (should (equal thread (concat root "general")))
          (should (string-match-p (concat thread ".*open.*whole item.*2 messages") listing))
          (dolist (pattern '("whole item" "2 messages"))
            (should (equal thread (string-trim (text (run "grep" (list :path root :pattern pattern)))))))
          (should-not (string-search "LATER-DISCUSSION-NEEDLE" listing))
          (should (string-search "Alice" (text (run "read" (list :file_path thread)))))
          (verify root "LATER-DISCUSSION-NEEDLE")
          (verify thread "LATER-DISCUSSION-NEEDLE")
          (run "read" (list :file_path (concat root "missing")) 'error)
          (run "apply-patch" (list :patch (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" thread)) 'error)
          (should (equal listing (text (run "read" (list :file_path root))))))
        (run "artifact-edit" (list :artifact address :action "rename" :title "SHORT-HISTORY-NEEDLE"))
        (run "artifact-edit" (list :artifact address :action "patch"
                                :changes (vconcat
                                          (cl-loop for n below 100 collect
                                                   (list :id (format "history-object-%04d" n)
                                                         :after '(:type "paragraph"))))))
        (verify (concat address "/history") "SHORT-HISTORY-NEEDLE")
        (run "artifact-edit" (list :artifact address :action "patch"
                                :changes (vector (list :id "long" :after
                                                       (list :type "paragraph" :content
                                                             (vector (list :type "text" :text
                                                                           (concat (make-string 7000 ?x) "OVERVIEW-NEEDLE"))))))))
        (verify address "OVERVIEW-NEEDLE")
        (let ((path (concat address "/elements/long")))
          (should (string-search path (text (run "grep" (list :path address :pattern "OVERVIEW-NEEDLE")))))
          (should (string-search path (text (run "grep" (list :path address :pattern "OVERVIEW-NEEDLE"
                                                              :glob "long")))))
          (should (string-search (concat path ":1")
                                 (text (run "grep" (list :path address :pattern "OVERVIEW-NEEDLE" :output_mode "count")))))
          (let ((hits (text (run "grep" (list :path path :pattern "OVERVIEW-NEEDLE"
                                             :output_mode "content" :context 1 :-A 3 :-B 2)))))
            (should (string-match (concat (regexp-quote path) ":\\([0-9]+\\):") hits))
            (let ((line (string-to-number (match-string 1 hits))))
              (should (string-search (format "%s-%d-" path (+ line 3)) hits))
              (should (string-search (format "%s-%d-" path (- line 2)) hits))))
          (should (string-search "OVERVIEW-NEEDLE"
                                 (text (run "grep" (list :path path :pattern "OVERVIEW-NEEDLE"
                                                        :output_mode "content" :-n :json-false))))))))))

(defconst niwa-tool-editing-test--png-base64
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
  "A valid 1x1 PNG.")

(defconst niwa-tool-editing-test--jpeg-base64
  "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDABALDA4MChAODQ4SERATGCgaGBYWGDEjJR0oOjM9PDkzODdASFxOQERXRTc4UG1RV19iZ2hnPk1xeXBkeFxlZ2P/2wBDARESEhgVGC8aGi9jQjhCY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2P/wAARCAADAAQDASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDnaKKK88+vP//Z"
  "A valid 4x3 JPEG.")

(defconst niwa-tool-editing-test--webp-base64
  "UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA"
  "A valid 1x1 WebP.")

(defun niwa-tool-editing-test--write (path content)
  "Write the unibyte CONTENT to PATH, creating its directory; return PATH."
  (make-directory (file-name-directory path) t)
  (let ((coding-system-for-write 'no-conversion))
    (with-temp-file path
      (set-buffer-multibyte nil)
      (insert content)))
  path)

(defun niwa-tool-editing-test--png (path)
  "Write the sample PNG to PATH and return PATH."
  (niwa-tool-editing-test--write
   path (base64-decode-string niwa-tool-editing-test--png-base64)))

(defun niwa-tool-editing-test--bytes (path)
  "Return PATH's content as a unibyte string."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally path)
    (buffer-string)))

(defun niwa-tool-editing-test--file-id (edited)
  "Return the fileId in the first changed line of the parsed edit result EDITED."
  (let ((line (aref (plist-get edited :changed) 0)))
    (and (string-match "\"fileId\":\"\\([0-9a-f]\\{40\\}\\)\"" line)
         (match-string 1 line))))

(niwa-deftest niwa-tool-editing--image
  (:doc "artifact-edit image brings a file or readable resource image into a board or document" :quiet t)
  ,test
  (test)
  :doc "puts a workspace file on a board, where it reads back as an image"
  (niwa-tool-editing-test--with-session
    (let* ((file (niwa-tool-editing-test--png (file-name-concat directory "plot.png")))
           (link (file-name-concat directory "link.png"))
           (id (plist-get (parse (run "artifact-create" '(:kind "whiteboard" :title "Plots"))) :id))
           (edit (run "artifact-edit" (list :artifact (concat "artifact://" id) :action "image" :source file :x 40 :y 50 :width 200)))
           (line (aref (plist-get (parse edit) :changed) 0))
           (file-id (niwa-tool-editing-test--file-id (parse edit))))
      (should file-id)
      (should (string-search "\"type\":\"image\"" line))
      (should (string-search "\"x\":40" line))
      (should (string-search "\"width\":200" line))
      (should (plist-get edit :media))
      (should (plist-get (run "read" (list :file_path (format "artifact://%s/images/%s" id file-id)))
                         :media))
      ;; A symlink to an image is read through to the image.
      (make-symbolic-link file link)
      (should (equal file-id
                     (niwa-tool-editing-test--file-id
                      (parse (run "artifact-edit" (list :artifact (concat "artifact://" id) :action "image" :source link
                                                     :x 0 :y 0))))))))
  :doc "stores JPEG and WebP images as they are, from an sessions://current/executions/output/ address or a path"
  (niwa-tool-editing-test--with-session
    (let* ((id (plist-get (parse (run "artifact-create" '(:kind "whiteboard" :title "Photos"))) :id))
           (webp (niwa-tool-editing-test--write
                  (file-name-concat directory "pic.webp")
                  (base64-decode-string niwa-tool-editing-test--webp-base64))))
      (niwa-tool-editing-test--write
       (file-name-concat directory "tool-results" "photo.jpg")
       (base64-decode-string niwa-tool-editing-test--jpeg-base64))
      (cl-loop for (source mime) in `(("sessions://current/executions/output/photo.jpg" "image/jpeg") (,webp "image/webp"))
               for file-id = (niwa-tool-editing-test--file-id
                              (parse (run "artifact-edit" (list :artifact (concat "artifact://" id) :action "image" :source source
                                                             :x 0 :y 0))))
               do (should file-id)
               (should (equal mime (plist-get
                                    (car (plist-get
                                          (run "read" (list :file_path (format "artifact://%s/images/%s" id file-id)))
                                          :media))
                                    :mime))))))
  :doc "puts a sessions://current/work/ image after a chosen document block, described, and a second at the end"
  (niwa-tool-editing-test--with-session
    (niwa-tool-editing-test--png (file-name-concat directory "local" "plot.png"))
    (let* ((id (plist-get (parse (run "artifact-create" '(:kind "document" :title "Report"))) :id))
           (first-block
            (let ((overview (text (run "read" (list :file_path (concat "artifact://" id))))))
              (should (string-match "\"id\":\"\\([^\"]+\\)\"" overview))
              (match-string 1 overview)))
           (head (parse (run "artifact-edit" (list :artifact (concat "artifact://" id) :action "image" :source "sessions://current/work/plot.png"
                                                :alt "Plot" :afterId first-block)))))
      (should (string-search "\"alt\":\"Plot\"" (aref (plist-get head :changed) 0)))
      (run "artifact-edit" (list :artifact (concat "artifact://" id) :action "image" :source "sessions://current/work/plot.png"))
      (let* ((overview (text (run "read" (list :file_path (concat "artifact://" id)))))
             (images (format "artifact://%s/images/" id))
             (source (string-trim (text (run "glob" (list :path images :pattern "img-*"))))))
        (should (string-match-p (concat images "img-[a-f0-9]\\{12\\}\\'") source))
        (should (string-search source (text (run "read" (list :file_path images)))))
        (should (plist-get (run "read" (list :file_path source)) :media))
        (should (= 2 (with-temp-buffer
                       (insert overview)
                       (how-many (regexp-quote source) (point-min)))))
        (should (< (string-match "\"type\":\"paragraph\"" overview)
                   (string-match "\"type\":\"image\"" overview))))))
  :doc "copies an image between shared items by address, keeping its content-addressed file"
  (niwa-tool-editing-test--with-session
    (let* ((file (niwa-tool-editing-test--png (file-name-concat directory "plot.png")))
           (one (plist-get (parse (run "artifact-create" '(:kind "whiteboard" :title "One"))) :id))
           (two (plist-get (parse (run "artifact-create" '(:kind "whiteboard" :title "Two"))) :id))
           (added (parse (run "artifact-edit" (list :artifact (concat "artifact://" one) :action "image" :source file :x 0 :y 0))))
           (file-id (niwa-tool-editing-test--file-id added))
           (images (format "artifact://%s/images/" one))
           (source (string-trim (text (run "glob" (list :path images :pattern "*")))))
           (copied (parse (run "artifact-edit" (list :artifact (concat "artifact://" two) :action "image" :x 0 :y 0 :source source))))
           (snapshot (parse (run "artifact-edit" (list :artifact (concat "artifact://" two) :action "image" :x 300 :y 0
                                                    :source (format "artifact://%s/view.png" one))))))
      (should (equal (concat images file-id) source))
      (should (string-search source (text (run "read" (list :file_path images)))))
      (dolist (path (list images source))
        (run "grep" (list :pattern "." :path path) 'error)
        (run "apply-patch" (list :patch (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" path)) 'error))
      (should (equal file-id (niwa-tool-editing-test--file-id copied)))
      (should-not (equal file-id (niwa-tool-editing-test--file-id snapshot)))
      ;; Bytes retained for undo are no longer embedded in the current board.
      (let ((undo (parse (run "artifact-edit" (list :artifact (concat "artifact://" one) :action "revert" :transaction (plist-get added :contribution)))))
            (before (text (run "read" (list :file_path (concat "artifact://" two))))))
        (should (string-search "No images" (text (run "read" (list :file_path images)))))
        (run "read" (list :file_path source) 'error)
        (run "artifact-edit" (list :artifact (concat "artifact://" two) :action "image" :source source) 'error)
        (should (equal before (text (run "read" (list :file_path (concat "artifact://" two))))))
        (run "artifact-edit" (list :artifact (concat "artifact://" one) :action "revert" :transaction (plist-get undo :contribution)))
        (should (plist-get (run "read" (list :file_path source)) :media)))))
  :doc "explains what is wrong with a source that is no usable image and changes nothing"
  (niwa-tool-editing-test--with-session
    (let* ((id (plist-get (parse (run "artifact-create" '(:kind "whiteboard" :title "Refusals"))) :id))
           (refuse (lambda (source)
                     (text (run "artifact-edit" (list :artifact (concat "artifact://" id) :action "image" :source source :x 0 :y 0)
                                'error))))
           (notes (niwa-tool-editing-test--write
                   (file-name-concat directory "local" "notes.txt") "plain text"))
           (huge (niwa-tool-editing-test--write
                  (file-name-concat directory "huge.png") (make-string 4800000 ?x)))
           (gif (niwa-tool-editing-test--write
                 (file-name-concat directory "anim.gif") "GIF89a\1\0\1\0")))
      (should (string-search "File not found" (funcall refuse (file-name-concat directory "missing.png"))))
      (should (string-search "is a directory" (funcall refuse directory)))
      (should (string-search "Not a supported image" (funcall refuse notes)))
      (should (string-search "Not a supported image" (funcall refuse "sessions://current/work/notes.txt")))
      (should (string-search "Not a supported image" (funcall refuse gif)))
      (should (string-search "limited to" (funcall refuse huge)))
      (should (string-search "not an image: it reads as text"
                             (funcall refuse (concat "artifact://" id))))
      (should (string-search "needs source"
                             (text (run "artifact-edit" (list :artifact (concat "artifact://" id) :action "image") 'error))))
      (should (string-search "0 elements" (text (run "read" (list :file_path (concat "artifact://" id))))))))
)

(niwa-deftest niwa-tool-editing--save-image
  (:doc "artifact-save-image writes a shared image to a new file" :quiet t)
  ,test
  (test)
  :doc "saves an embedded image and the board as drawn, creating folders and never overwriting"
  (niwa-tool-editing-test--with-session
    (setq-local niwa--current-request
                (niwa-request--create :session session
                                         :file-snapshots (make-hash-table :test #'equal)))
    (let* ((file (niwa-tool-editing-test--png (file-name-concat directory "plot.png")))
           (id (plist-get (parse (run "artifact-create" '(:kind "whiteboard" :title "Plots"))) :id))
           (file-id (niwa-tool-editing-test--file-id
                     (parse (run "artifact-edit" (list :artifact (concat "artifact://" id) :action "image" :source file :x 0 :y 0)))))
           (source (format "artifact://%s/images/%s" id file-id))
           (out (file-name-concat directory "exports" "saved.png"))
           (view (file-name-concat directory "exports" "board.png")))
      (should (string-search "Saved" (text (run "artifact-save-image" (list :source source :file_path out)))))
      (should (equal (niwa-tool-editing-test--bytes file)
                     (niwa-tool-editing-test--bytes out)))
      ;; Rewind restores the absence the snapshot recorded.
      (should (null (gethash out (niwa-request-file-snapshots niwa--current-request) 'unrecorded)))
      (should (string-search "already exists"
                             (text (run "artifact-save-image" (list :source source :file_path out) 'error))))
      (should (equal (niwa-tool-editing-test--bytes file)
                     (niwa-tool-editing-test--bytes out)))
      (run "artifact-save-image" (list :source (format "artifact://%s/view.png" id) :file_path view))
      (should (equal "\211PNG" (substring (niwa-tool-editing-test--bytes view) 0 4)))))
  :doc "saves a document's image by the key its source shows"
  (niwa-tool-editing-test--with-session
    (let* ((file (niwa-tool-editing-test--png (file-name-concat directory "plot.png")))
           (id (plist-get (parse (run "artifact-create" '(:kind "document" :title "Report"))) :id))
           (out (file-name-concat directory "from-doc.png")))
      (run "artifact-edit" (list :artifact (concat "artifact://" id) :action "image" :source file))
      (let ((overview (text (run "read" (list :file_path (concat "artifact://" id))))))
        (should (string-match (format "\"src\":\"artifact://%s/images/\\(img-[0-9a-f]+\\)\"" id) overview))
        (run "artifact-save-image" (list :source (format "artifact://%s/images/%s" id (match-string 1 overview))
                                     :file_path out)))
      (should (equal (niwa-tool-editing-test--bytes file)
                     (niwa-tool-editing-test--bytes out)))))
  :doc "refuses sources it cannot serve, missing images, and protected state"
  (niwa-tool-editing-test--with-session
    (let* ((id (plist-get (parse (run "artifact-create" '(:kind "whiteboard" :title "Empty"))) :id))
           (out (file-name-concat directory "never.png"))
           (refuse (lambda (source)
                     (text (run "artifact-save-image" (list :source source :file_path out) 'error)))))
      (dolist (source (list "sessions://current/work/plot.png" "/etc/hostname" (concat "artifact://" id)
                            (format "artifact://%s/versions/1" id) (format "artifact://%s/elements/a" id)
                            "artifact://site/files/index.html"))
        (should (string-search "artifact-save-image reads artifact://" (funcall refuse source))))
      (should (string-search "No image" (funcall refuse (format "artifact://%s/images/missing" id))))
      (let ((niwa-protected-paths (list (cons out 'read-only))))
        (should (string-search "Protected state"
                               (funcall refuse (format "artifact://%s/view.png" id)))))
      (should-not (file-exists-p out)))))

(niwa-deftest niwa-tool-editing--register
  (:doc "Shared tools serialize through the provider schema with correct optional arguments")
  (let ((niwa-tool--registry (make-hash-table :test #'equal))
        (gptel--known-tools nil))
    (niwa-tool-editing--register)
    (dolist (spec '(("artifact-create" ["kind" "title"])
                    ("artifact-edit" ["artifact" "action"])
                    ("artifact-save-image" ["source" "file_path"])))
      (let* ((tool (niwa-tool-gptel-tool (niwa-tool-get (car spec))))
             (encoded (json-serialize (gptel--parse-tools nil (list tool))
                                      :null-object nil :false-object :json-false))
             (decoded (json-parse-string encoded :object-type 'plist :array-type 'array))
             (parameters (plist-get (plist-get (aref decoded 0) :function) :parameters))
             (properties (plist-get parameters :properties)))
        (should (equal (plist-get parameters :required) (cadr spec)))
        (cl-loop for (_name argument) on properties by #'cddr
                 do (should (stringp (plist-get argument :description))))
        (pcase (car spec)
          ("artifact-create"
           (should (equal (plist-get (plist-get properties :kind) :enum)
                          ["whiteboard" "document"])))
          ("artifact-edit"
           (should (equal (plist-get (plist-get properties :changes) :items) '(:type "object")))
           (should (equal (plist-get (plist-get properties :action) :enum)
                          ["patch" "insert" "image" "rename" "background" "revert"]))
           (let ((source (plist-get properties :source)))
             (should (stringp (plist-get source :description)))
             (should-not (plist-member source :access)))))))))

(niwa-deftest niwa-tool-editing--summaries
  (:doc "The tools cockpit finds shared tools by what people call shared items")
  (let ((niwa-tool--registry (make-hash-table :test #'equal))
        (gptel--known-tools nil)
        (session (niwa-skills-test--make-session)))
    (niwa-tool-editing--register)
    (setf (niwa-session-tool-catalog session)
          (mapcar (lambda (name)
                    (let ((tool (niwa-tool-get name)))
                      (cons (list (niwa-tool-category tool) name)
                            (niwa-tool-summary tool))))
                  '("artifact-create" "artifact-edit")))
    (dolist (query '("whiteboard" "shared" "document"))
      (let ((contracts (niwa-tools-catalog-contracts session query)))
        (should (string-search "(niwa-call-tool \"artifact-create\"" contracts))
        (should (string-search "(niwa-call-tool \"artifact-edit\"" contracts))))))

(niwa-deftest niwa-tool-editing--restore-nulls
  (:doc "Lower gptel's lossless null marker in model-supplied args before host encoding")
  (let ((shape (list :type "rectangle" :x 0 :y 0 :width 10 :height 10)))
    (should (equal (niwa-tool-editing--restore-nulls
                    (list :id "a" :before :null :after shape))
                   (list :id "a" :before nil :after shape)))
    (should (equal (niwa-tool-editing--restore-nulls
                    (list :changes (vconcat (list (list :id "a" :before :null :after shape)))))
                   (list :changes (vconcat (list (list :id "a" :before nil :after shape))))))
    (should (equal (niwa-tool-editing--restore-nulls "null") "null"))
    (should (equal (niwa-tool-editing--restore-nulls (list :a 1 :b [1 2] :c :json-false))
                   (list :a 1 :b [1 2] :c :json-false)))
    (should (equal (niwa-tool-editing--restore-nulls
                    '(:box (710 143 85 1) :points ((1 2) (3 4))))
                   '(:box [710 143 85 1] :points [[1 2] [3 4]])))
    (should (eq (niwa-tool-editing--restore-nulls (make-symbol ":null")) nil))
    (should (eq (niwa-tool-editing--restore-nulls :null) nil))))

(provide 'test-niwa-tool-editing)
;;; test-niwa-tool-editing.el ends here
