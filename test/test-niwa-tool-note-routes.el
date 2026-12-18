;;; test-niwa-tool-note-routes.el --- Note actions on both engines -*- lexical-binding: t -*-

;;; Commentary:
;; Follow a creation receipt through inspection, discovery and editing.

;;; Code:

(require 'niwa-roster-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-roster-test-support"))
(require 'niwa-persistence)

(niwa-deftest niwa-tool-note-write/routes
  (:quiet t :doc "Exercise note creation and inspection through the offered routes")
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (should-not (niwa-tool-ensure "NoteWrite"))
    (let ((route ',route)
          (file (file-name-concat root "review.txt"))
          (niwa--instruction-states (make-hash-table :test #'equal))
          (niwa-instruction-store--dirty nil)
          (post-command-hook (copy-sequence post-command-hook)))
      (niwa-preset-add-session-tool (if (eq route 'native) 'notes '(:discoverable notes)))
      (write-region "marked\n" nil file nil 'silent)
      (unwind-protect
          (pcase-let* ((create '(:operations [(:action "create" :file_path "review.txt" :start_line 1)]))
                       (`(,schema ,receipt ,view) (niwa-roster-test--probe "note-write" create route)))
            (when schema
              (let* ((params (plist-get schema (if (eq engine 'acp) :inputSchema :parameters)))
                     (ops (plist-get (plist-get params :properties) :operations))
                     (props (plist-get (plist-get ops :items) :properties)))
                (should (plist-get props :note))
                (should-not (plist-get props :id))
                (should (equal ["create" "edit" "close" "delete" "send"]
                               (plist-get (plist-get props :action) :enum)))))
            (ert-info (receipt) (should (string-match "workspace://notes/[a-f0-9-]+" receipt)))
            (pcase-let* ((address (match-string 0 receipt))
                         (`(,_ ,_ ,_ ,_ (,listing ,page ,document))
                          (niwa-roster-test--turn
                           "Inspect the new note."
                           `(("read" :file_path "workspace://notes/")
                             ("read" :file_path ,address :limit 2)
                             ("read" :file_path ,address))))
                         (edit (list :operations (vector (list :action "edit" :note address :text "Finding")))))
              (should (string-search address listing))
              (should-not (string-search "note-write" listing))
              (should-not (string-search "note-write" page))
              (ert-info (document)
                (should (string-search "tools://note-write" document))
                (should (string-match-p "[Ee]dit.*tags" document))
                (should-not (string-match-p "close\\|send" document)))
              (let ((reply (cadr (niwa-roster-test--probe "note-write" edit route))))
                (should (string-search (concat "edit-text Note #1 " address) reply)))
              (with-current-buffer view
                (niwa-view--full-rerender)
                (goto-char (niwa-view-transcript-tail))
                (search-backward (concat "note-write: edit " address))
                (niwa-view-toggle-section)
                (should (search-forward "edit-text Note #1" (niwa-view-transcript-tail) t))
                (search-backward "note-write: create review.txt:1"))
              (when (eq route 'native)
                (let* ((read `("read" :file_path ,address))
                       (calls (list read (cons "note-write" edit))))
                  (let ((niwa-protected-paths (list (cons file 'inaccessible))))
                    (pcase-let ((`(,hidden ,failure) (nth 4 (niwa-roster-test--turn "Check access." calls))))
                      (should (string-search "source access restricted" hidden))
                      (should-not (string-search "tools://note-write" hidden))
                      (should (string-search "source is unavailable" failure))))
                  (niwa-plan-mode-enter session)
                  (pcase-let ((`(,restricted ,failure) (nth 4 (niwa-roster-test--turn "Check Plan." calls))))
                    (should (string-search "Finding" restricted))
                    (should-not (string-search "tools://note-write" restricted))
                    (should (string-match-p "[Rr]ead-only" failure)))
                  (niwa-plan-mode-exit session)))
              (let* ((operations `[(:action "edit" :note ,address :tags ["review"])
                                   (:action "close" :note ,address)
                                   (:action "edit" :note ,address :text "Too late")])
                     (failure (cadr (niwa-roster-test--probe "note-write" (list :operations operations) route))))
                (ert-info (failure)
                  (should (string-search "No open note" failure))
                  (should (string-search "Completed effects (do not repeat):" failure))
                  (should (< (string-search (concat "tags Note #1 " address) failure)
                             (string-search (concat "close Note #1 " address) failure)))
                  (should-not (string-search "edit-text" failure))))
              (kill-buffer (find-buffer-visiting file))
              (niwa--clear-instruction-state (niwa-session-workspace session))
              (let ((saved (car (nth 4 (niwa-roster-test--turn "Check the note." `(("read" :file_path ,address)))))))
                (dolist (part '("closed (done)" "Tags: review" "Finding"))
                  (should (string-search part saved)))
                (should-not (string-match-p "Too late\\|tools://note-write" saved)))))
        (when-let* ((source (find-buffer-visiting file))) (kill-buffer source)))))
  (route)
  native
  eval)

(niwa-deftest niwa-tool-note-write/retained
  (:quiet t :doc "Keep a retained reviewer’s note access create-only")
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (let ((file (file-name-concat root "review.txt"))
          (niwa--instruction-states (make-hash-table :test #'equal))
          (niwa-instruction-store--dirty nil)
          (post-command-hook (copy-sequence post-command-hook))
          (niwa-agent-conversation-save-debounce 0)
          (role (niwa-agent--create :name "auditor" :description "Review code" :frozen-p t
                                    :system-prompt "Report the requested evidence."
                                    :tools '((:tool ("niwa" "read")) (:tool ("niwa" "note-write"))))))
      (write-region "marked\n" nil file nil 'silent)
      (unwind-protect
          (let ((receipt (car (nth 4 (niwa-roster-test--turn
                                      "Record a finding."
                                      '(("note-write" :operations [(:action "create" :file_path "review.txt"
                                                                    :start_line 1 :text "Original")])) nil role)))))
            (ert-info (receipt) (should (string-match "workspace://notes/[a-f0-9-]+" receipt)))
            (pcase-let* ((address (match-string 0 receipt))
                         (`(,names ,_ ,_ ,_ (,before ,failure ,after))
                          (niwa-roster-test--turn
                           "Check the finding."
                           `(("read" :file_path ,address)
                             ("note-write" :operations [(:action "edit" :note ,address :text "Changed")])
                             ("read" :file_path ,address)) nil "/root/auditor")))
              (should (member "note-write" names))
              (should (string-search "Original" before))
              (should-not (string-search "tools://note-write" before))
              (should (string-match-p "[Rr]ead-only" failure))
              (should (string-search "Original" after))
              (should-not (string-search "Changed" after))))
        (when-let* ((source (find-buffer-visiting file))) (kill-buffer source))))))

(provide 'test-niwa-tool-note-routes)
;;; test-niwa-tool-note-routes.el ends here
