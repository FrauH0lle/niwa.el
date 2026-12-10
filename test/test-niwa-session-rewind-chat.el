;;; test-niwa-session-rewind-chat.el --- Checked Chat Rewind -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise attribution through real ApplyPatch writes and published Rewind.

;;; Code:

(require 'niwa-session-test-support
         (file-name-concat
          (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-session-test-support"))
(require 'ediff)
(require 'niwa-change)
(require 'niwa-chat)
(require 'niwa-mcp-tools)
(require 'niwa-patch-review)
(require 'niwa-pipeline)
(require 'niwa-session-persistence)
(require 'niwa-session-rewind)
(require 'niwa-session-rewind-review)
(require 'niwa-tool-patch)
(require 'niwa-turn)
(require 'niwa-workspace-snapshot)

(defun niwa-test-rewind-chat--workspace (engine &optional timeout)
  "Exercise the real Git workspace review via ENGINE, optionally forcing TIMEOUT."
  (unless (executable-find "git") (ert-skip "Git is unavailable"))
  (pcase-let* ((`(,workspace . ,dir) (test-niwa-session-persistence--make-tempdir-workspace))
               (niwa-sessions-directory (file-name-concat dir "conversations"))
               (niwa-workspace-snapshot-directory (make-temp-file "niwa-rewind-state-" t))
               (niwa-workspace-snapshot--timeout (if timeout 0 niwa-workspace-snapshot--timeout))
               (gptel-backend (test-niwa-session-persistence--agent-backend))
               (gptel-model 'test-model)
               (session (niwa-session-create "main" workspace))
               (buffer (generate-new-buffer " *workspace-rewind*"))
               (mixed (file-name-concat dir "mixed.txt"))
               (exact (file-name-concat dir "exact.txt"))
               (human (file-name-concat dir "human.txt"))
               (shell (file-name-concat dir "untracked.txt"))
               (read-bytes #'niwa-session-artifacts-read-file-raw)
               (dirty nil) (review nil))
    (unwind-protect
        (with-current-buffer buffer
          (setq default-directory dir)
          (org-mode)
          (setq-local niwa--session session niwa--workspace workspace)
          (setf (niwa-session-root-buffer session) buffer
                (niwa-session-permission-mode session) 'full-auto)
          (gptel-mode 1)
          (niwa-session-artifacts-save session buffer)
          (write-region "ignored.txt\n" nil ".gitignore" nil 'silent)
          (write-region "committed\n" nil human nil 'silent)
          (write-region "tool=old\nshell=old\n" nil mixed nil 'silent)
          (write-region "exact=old\n" nil exact nil 'silent)
          (with-temp-buffer
            (dolist (args '(("init" "-q") ("add" "human.txt" "mixed.txt" "exact.txt" ".gitignore")
                            ("-c" "user.email=test@localhost" "-c" "user.name=test" "-c" "commit.gpgsign=false"
                             "commit" "--no-verify" "-qm" "fixture")))
              (should (zerop (apply #'call-process "git" nil t nil args)))))
          (write-region "human=dirty\n" nil human nil 'silent)
          (write-region "untracked before\n" nil shell nil 'silent)
          (write-region "ignored before\n" nil "ignored.txt" nil 'silent)
          (write-region (make-string (1+ niwa-workspace-snapshot--max-bytes) ?x) nil "large.txt" nil 'silent)
          (let* ((index (funcall read-bytes ".git/index"))
                 (head (funcall read-bytes ".git/HEAD"))
                 (refs (directory-files-recursively ".git/refs" "."))
                 (ref-bytes (mapcar read-bytes refs))
                 (objects (directory-files-recursively ".git/objects" "."))
                 (request (niwa-request-begin session))
                 (fsm (if (eq engine 'acp) request
                        (gptel-make-fsm :info (list :buffer buffer :niwa-request-id (niwa-request-id request))))))
            (unless timeout (should (plist-get (niwa-request-context request) :workspace-before)))
            (should (string-prefix-p "Applied patch" (niwa-test-rewind-chat--patch engine mixed "tool=old" "tool=new")))
            (should (string-prefix-p "Applied patch" (niwa-test-rewind-chat--patch engine exact "exact=old" "exact=new")))
            (with-temp-buffer
              (should (zerop (call-process
                              "sh" nil t nil "-c"
                              "printf 'tool=new\\nshell=new\\n' > mixed.txt; printf 'untracked after\\n' > untracked.txt; printf 'ignored after\\n' > ignored.txt"))))
            (write-region "large after\n" nil "large.txt" t 'silent)
            (niwa-request-note-untracked-effect request "Bash" "Outside exact tool records")
            (niwa-test-rewind-chat--human-save human "human=dirty" "human=saved")
            (insert "Rewind this turn\n" (propertize "Done.\n" 'gptel 'response))
            (niwa--turn-commit fsm)
            (niwa--turn-save fsm)
            (should (plist-get (niwa-engine-info fsm) :niwa-turn-saved))
            (unless timeout
              (should (plist-get (niwa-request-context request) :workspace-after))
              (should (niwa-workspace-snapshot-turns session 1))
              (should (niwa-workspace-snapshot-available-p session 1)))
            (niwa-request-end)
            (let* ((rows (niwa-session-rewind-review-plan session 1))
                   (candidates (seq-filter (lambda (row) (plist-get row :candidate)) rows)))
              (setq review (niwa-session-rewind-review-create session (list :file-plan rows :surviving-turns 0 :discarded-turns 1)))
              (if timeout
                  (progn (should-not candidates)
                         (should (string-search "Bash and Eval edits are uncovered" (with-current-buffer review (buffer-string)))))
                (should (equal (mapcar (lambda (row) (plist-get row :path)) candidates) (list human mixed shell)))
                (should (equal (mapcar (lambda (row) (plist-get row :after-text)) candidates)
                               '("human=dirty\n" "tool=new\nshell=old\n" "untracked before\n")))
                (should (string-search "Other workspace differences — unselected" (with-current-buffer review (buffer-string))))
                (setq dirty (find-file-noselect shell))
                (with-current-buffer dirty (goto-char (point-max)) (insert "unsaved\n"))
                (should (seq-some (lambda (row) (equal (plist-get row :reason) "Visiting buffer has unsaved edits"))
                                  (niwa-session-rewind-review-plan session 1)))
                (should (with-current-buffer dirty (buffer-modified-p))))
              (should (= 1 (cl-count-if (lambda (row) (and (plist-get row :after) (not (plist-get row :candidate)))) rows))))
            (should (equal index (funcall read-bytes ".git/index")))
            (should (equal head (funcall read-bytes ".git/HEAD")))
            (should (equal ref-bytes (mapcar read-bytes refs)))
            (should (equal objects (directory-files-recursively ".git/objects" ".")))
            (should (equal "human=saved\n" (funcall read-bytes human)))
            (should (equal "untracked after\n" (funcall read-bytes shell)))
            (when timeout
              (let ((niwa-workspace-snapshot--timeout 2.0))
                (should-not (plist-get (niwa-request-context (niwa-request-begin session)) :workspace-before))
                (niwa-request-end)))))
      (when dirty (with-current-buffer dirty (set-buffer-modified-p nil)) (kill-buffer dirty))
      (when review (kill-buffer review))
      (kill-buffer buffer)
      (delete-directory dir t)
      (delete-directory niwa-workspace-snapshot-directory t))))

(niwa-deftest niwa-workspace-snapshot-capture
  ()
  ,test
  (test)
  :doc "finds Bash-style and human saves in a dirty Git workspace via gptel"
  (niwa-test-rewind-chat--workspace 'gptel)
  :doc "finds the same unselected differences via ACP"
  (niwa-test-rewind-chat--workspace 'acp)
  :doc "keeps exact evidence and skips later captures in the timed-out session"
  (niwa-test-rewind-chat--workspace 'gptel t))

(defun niwa-test-rewind-chat--patch (engine path old new)
  "Apply PATH's OLD to NEW line replacement via ENGINE's real adapter."
  (unless (niwa-tool-get "ApplyPatch") (niwa-tool-patch-register))
  (let* ((tool (niwa-tool-get "ApplyPatch"))
         (patch (format "*** Begin Patch\n*** Update File: %s\n@@\n-%s\n+%s\n*** End Patch"
                        path old new))
         (deadline (+ (float-time) 10)) reply)
    (if (eq engine 'acp)
        (niwa-mcp-tools-call niwa--current-request (current-buffer) tool (list :patch patch)
                             new (lambda (_result outcome) (setq reply (plist-get outcome :result))))
      (funcall (gptel-tool-function (niwa-tool-gptel-tool tool))
               (lambda (text) (setq reply text)) patch))
    (while (and (not reply) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (should (stringp reply))
    reply))

(defun niwa-test-rewind-chat--human-save (path &optional old new)
  "Replace OLD with NEW and save PATH, defaulting to an unrelated change."
  (let ((buffer (find-file-noselect path)))
    (unwind-protect
        (with-current-buffer buffer
          (goto-char (point-min))
          (search-forward (or old "human=old"))
          (replace-match (or new "human=saved") t t)
          (save-buffer))
      (kill-buffer buffer))))

(defun niwa-test-rewind-chat--run (engine timing &optional reopen)
  "Exercise real writes and Rewind via ENGINE at save TIMING.
With REOPEN, reload the settled conversation from its published head."
  (pcase-let* ((`(,workspace . ,dir) (test-niwa-session-persistence--make-tempdir-workspace))
               (gptel-backend (test-niwa-session-persistence--agent-backend))
               (gptel-model 'test-model)
               (session (niwa-session-create "main" workspace))
               (buffer (generate-new-buffer " *chat-rewind*"))
               (mixed (file-name-concat dir "mixed.txt"))
               (known (file-name-concat dir "known.txt"))
               (human (file-name-concat dir "human.txt"))
               (legacy (file-name-concat dir "legacy.txt"))
               (draft nil) (review nil) (other-review nil)
               (bytes #'niwa-session-artifacts-read-file-raw)
               (patch (lambda (path from to)
                        (niwa-test-rewind-chat--patch engine path from to)))
               (baseline (symbol-function 'niwa-tool-patch-capture-baseline))
               (commit (symbol-function 'niwa-change-commit))
               (display (symbol-function 'display-buffer)))
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (setq default-directory dir)
            (org-mode)
            (setq-local niwa--session session niwa--workspace workspace)
            (setf (niwa-session-root-buffer session) buffer
                  (niwa-session-permission-mode session) 'full-auto)
            (gptel-mode 1)
            (niwa-session-artifacts-save session buffer)
            (write-region "a=old\nhuman=old\nb=old\n" nil mixed nil 'silent)
            (let ((coding-system-for-write 'utf-8-dos))
              (write-region "known=old\n" nil known nil 'silent))
            (write-region "human=old\n" nil human nil 'silent)
            (niwa-request-begin session)
            (should (string-prefix-p "Applied patch" (funcall patch mixed "a=old" "a=new")))
            (when (eq timing 'between) (niwa-test-rewind-chat--human-save mixed))
            (cl-letf (((symbol-function 'niwa-change-commit)
                       (lambda (&rest args)
                         (when (eq timing 'before-commit) (niwa-test-rewind-chat--human-save mixed))
                         (prog1 (apply commit args)
                           (when (eq timing 'after-commit) (niwa-test-rewind-chat--human-save mixed)))))
                      ((symbol-function 'niwa-tool-patch-capture-baseline)
                       (lambda (proposal)
                         (funcall baseline proposal)
                         (when (eq timing 'reviewed)
                           (niwa-patch-review--adopt-hunks
                            proposal (car (plist-get proposal :operations))
                            "a=new\nhuman=saved\nb=new\n")))))
              (let ((reply (funcall patch mixed "b=old" "b=new")))
                (if (eq timing 'before-commit)
                    (should (string-match-p "File changed before the transaction" reply))
                  (should (string-prefix-p "Applied patch" reply)))))
            (niwa-test-rewind-chat--human-save human)
            (should (string-prefix-p "Applied patch" (funcall patch known "known=old" "known=new")))
            (should (string-prefix-p "Applied patch" (funcall patch known "known=new" "known=final")))
            ;; This record has the old schema but no operation-time proof.
            (puthash legacy "original\n" (niwa-request-file-snapshots niwa--current-request))
            (write-region "legacy\n" nil legacy nil 'silent)
            (insert "Rewind this turn\n" (propertize "Done.\n" 'gptel 'response))
            (setf (niwa-session-turn-count session) 1)
            (niwa-session-artifacts-save session buffer t)
            (niwa-request-end)
            (let ((settled (copy-tree (assq 1 (niwa-session-file-snapshots session)))))
              (should (integerp (plist-get (cdr (assoc known (cdr settled))) :operation-mode)))
              (when (memq timing '(between reviewed after-commit))
                (let* ((entry (cdr (assoc mixed (cdr settled))))
                       (backup (plist-get entry :backup-name)))
                  (should (plist-get entry :operation-gap))
                  ;; A file held for review still has its ordinary checkpoint.
                  (should (equal (funcall bytes mixed)
                                 (niwa-session-artifacts-read-backup session backup)))))
              (niwa-request-begin session)
              (niwa-session-artifacts-save session buffer nil t)
              (niwa-request-end)
              (should (equal settled (assq 1 (niwa-session-file-snapshots session)))))
            (when (memq timing '(human-preimage suffix net-preimage))
              (when (eq timing 'suffix) (niwa-test-rewind-chat--human-save mixed))
              (niwa-request-begin session)
              (should (string-prefix-p "Applied patch" (funcall patch mixed "b=new" "b=latest")))
              (when (eq timing 'net-preimage)
                (niwa-test-rewind-chat--human-save mixed "b=latest" "b=new"))
              (insert "Rewind this turn too\n" (propertize "Done.\n" 'gptel 'response))
              (setf (niwa-session-turn-count session) 2)
              (niwa-session-artifacts-save session buffer t)
              (niwa-request-end)))
          (pcase timing
            ('after-settlement (niwa-test-rewind-chat--human-save mixed))
            ('human-preimage (niwa-test-rewind-chat--human-save mixed "b=latest" "b=new"))
            ('dirty
             (setq draft (find-file-noselect mixed))
             (with-current-buffer draft (goto-char (point-max)) (insert "unsaved\n"))))
          (when reopen
            (let ((path (niwa-session-save-path session)))
              (test-niwa-session-persistence--release-and-kill buffer session)
              (setq buffer (niwa-session-persistence-restore path nil nil workspace)
                    session (buffer-local-value 'niwa--session buffer)))
            ;; An open review from another session named main must not be reused.
            (setq other-review
                  (niwa-session-rewind-review-create
                   (niwa-session--create :name "main")
                   '(:surviving-turns 2 :discarded-turns 1
                     :file-plan ((:path "/other-workspace/future.el" :reason "Other session"))))))
          (should (equal (pcase timing
                           ('before-commit "a=new\nhuman=saved\nb=old\n")
                           ((or 'dirty 'human-preimage 'net-preimage) "a=new\nhuman=old\nb=new\n")
                           ('suffix "a=new\nhuman=saved\nb=latest\n")
                           (_ "a=new\nhuman=saved\nb=new\n"))
                         (funcall bytes mixed)))
          (let ((target (cl-find 1 (mapcar #'cdr (niwa-session-rewind--prompt-candidates session))
                                 :key (lambda (item) (plist-get item :cum-turn))))
                (mixed-before (funcall bytes mixed))
                (focus (selected-window))
                (source (window-buffer (selected-window)))
                (head (plist-get (niwa-session-publication session) :head)))
            (save-window-excursion
              (cl-letf (((symbol-function 'niwa-change-commit)
                         (lambda (&rest _) (ert-fail "Rewind must not write checkout files")))
                        ((symbol-function 'read-char-choice)
                         (lambda (&rest _) (ert-fail "Rewind must not offer force")))
                        ((symbol-function 'display-buffer)
                         (lambda (target &rest args)
                           (when-let* ((shown (get-buffer target))
                                       ((eq (buffer-local-value 'major-mode shown)
                                            'niwa-session-rewind-review-mode)))
                             (setq review shown))
                           (apply display target args)))
                        ((symbol-function 'yes-or-no-p) (lambda (_prompt) t)))
                (should-not (niwa-session-rewind-rewind buffer target 'before 'files #'ignore))
                (should (equal head (plist-get (niwa-session-publication session) :head)))
                (should (equal "known=final\r\n" (funcall bytes known)))
                (should (niwa-session-rewind-rewind buffer target 'before 'files)))
              (should (eq focus (selected-window)))
              (should (eq source (window-buffer focus))))
            (should (buffer-live-p review))
            (when other-review
              (should-not (eq review other-review))
              (with-current-buffer other-review
                (should (string-search "/other-workspace/future.el" (buffer-string)))))
            (with-current-buffer review
              (should-not buffer-file-name)
              (should buffer-read-only)
              (should (string-search "No checkout files" (buffer-string)))
              (should (string-search (concat "Not prepared: " legacy) (buffer-string)))
              (should (string-search (concat (if (eq timing 'suffix) "Prepared (not applied): "
                                                "Not prepared: ") mixed)
                                     (buffer-string)))
              (when (eq timing 'suffix)
                (should (string-search "turns 2; Turn 1 and older held" (buffer-string)))
                (search-forward mixed)
                (should (equal "a=new\nhuman=saved\nb=new\n"
                               (plist-get (button-get (button-at (1- (point))) 'niwa-rewind-entry)
                                          :after-text))))
              (goto-char (point-min))
              (search-forward known)
              (should (equal "known=old\n"
                             (plist-get (button-get (button-at (1- (point))) 'niwa-rewind-entry) :after-text))))
            (should (= 0 (niwa-session-turn-count session)))
            (should (equal mixed-before (funcall bytes mixed)))
            (should (equal "known=final\r\n" (funcall bytes known)))
            (should (equal "human=saved\n" (funcall bytes human)))
            (should (equal "legacy\n" (funcall bytes legacy)))
            (when draft
              (with-current-buffer draft
                (should (buffer-modified-p))
                (should (equal (concat mixed-before "unsaved\n") (buffer-string)))))
            (when (eq timing 'suffix)
              (cl-letf (((symbol-function 'niwa-change-commit)
                         (lambda (&rest _) (ert-fail "Redo must not write checkout files"))))
                (should (niwa-session-rewind-restore-head session buffer head)))
              (should (= 2 (niwa-session-turn-count session)))
              (should (buffer-live-p review))
              (should (equal "known=final\r\n" (funcall bytes known)))
              (should (equal mixed-before (funcall bytes mixed))))))
      (when (buffer-live-p review) (kill-buffer review))
      (when (buffer-live-p other-review) (kill-buffer other-review))
      (when (buffer-live-p draft)
        (with-current-buffer draft (set-buffer-modified-p nil))
        (kill-buffer draft))
      (test-niwa-session-persistence--release-and-kill buffer session)
      (delete-directory dir t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-session-rewind-chat (:quiet t)
  ,test
  (test)
  :doc "holds an interleaved save and legacy history after reopen through gptel"
  (niwa-test-rewind-chat--run 'gptel 'between t)
  :doc "holds the same interleaving through ACP's admitted tool adapter"
  (niwa-test-rewind-chat--run 'acp 'between)
  :doc "refuses a stale ApplyPatch plan when a human saves immediately before commit"
  (niwa-test-rewind-chat--run 'gptel 'before-commit)
  :doc "does not attribute a human save after commit but before the tool callback"
  (niwa-test-rewind-chat--run 'gptel 'after-commit)
  :doc "leaves a save after settlement alone without fuzzy matching"
  (niwa-test-rewind-chat--run 'gptel 'after-settlement)
  :doc "holds a human save matching the latest preimage instead of reversing older writes"
  (niwa-test-rewind-chat--run 'gptel 'human-preimage)
  :doc "does not skip a newest operation when a human saves its preimage before settlement"
  (niwa-test-rewind-chat--run 'gptel 'net-preimage)
  :doc "prepares only the proven suffix across an intervening human save; Redo touches no file"
  (niwa-test-rewind-chat--run 'gptel 'suffix)
  :doc "does not authorize reversing a user's revision of a proposed patch"
  (niwa-test-rewind-chat--run 'gptel 'reviewed)
  :doc "leaves dirty disk and buffer states unchanged while preparing another file"
  (niwa-test-rewind-chat--run 'gptel 'dirty))

(niwa-deftest niwa-session-rewind-review--compare
  (:quiet t :doc "native Ediff copies one difference into a visiting buffer without saving")
  (let* ((dir (make-temp-file "niwa-review-ediff-" t))
         (path (file-name-concat dir "source.txt"))
         (middle (mapconcat (lambda (n) (format "Middle line %d" n)) (number-sequence 1 12) "\n"))
         (before (format "one=new\n%s\ntwo=new\n" middle))
         (after (format "one=old\n%s\ntwo=old\n" middle))
         (partial (format "one=old\n%s\ntwo=new\n" middle))
         (encode (lambda (text) (encode-coding-string text 'utf-8-dos)))
         (ediff-window-setup-function #'ediff-setup-windows-plain)
         (ediff-keep-variants t)
         source review control proposal
         (ediff-startup-hook (list (lambda () (setq control (current-buffer))))))
    (unwind-protect
        (save-window-excursion
          (let ((coding-system-for-write 'utf-8-dos))
            (write-region before nil path nil 'silent))
          (setq source (find-file-noselect path))
          (let* ((state (niwa-change-snapshot path))
                 (candidate (plist-put (copy-sequence state) :bytes (funcall encode after))))
            (setq review (niwa-session-rewind-review-create
                          (niwa-session--create :name "Ediff fixture")
                          (list :surviving-turns 0 :discarded-turns 1 :file-plan
                                (list (list :path path :before state :after candidate
                                            :before-text (niwa-session-rewind-review--text state)
                                            :after-text (niwa-session-rewind-review--text candidate)
                                            :turns '(1)))))))
          (switch-to-buffer review)
          (search-forward path)
          (let ((button (button-at (1- (point)))))
            (with-current-buffer source
              (goto-char (point-max))
              (insert "typed after review\n"))
            (should-error (button-activate button) :type 'user-error)
            (with-current-buffer source
              (should (buffer-modified-p))
              (should (string-suffix-p "typed after review\n" (buffer-string)))
              (delete-region (line-beginning-position 0) (point-max))
              (set-buffer-modified-p nil))
            (button-activate button))
          (should (buffer-live-p control))
          (with-current-buffer control
            (should (eq major-mode 'ediff-mode))
            (should (eq source ediff-buffer-A))
            (setq proposal ediff-buffer-B))
          (with-current-buffer proposal
            (should-not buffer-file-name)
            (should (equal after (buffer-string))))
          (with-current-buffer source
            (should-not (buffer-modified-p))
            (should (equal before (buffer-string))))
          (with-current-buffer control
            (should (= 2 ediff-number-of-differences))
            (ediff-copy-B-to-A 1))
          (with-current-buffer source
            (should (buffer-modified-p))
            (should (equal partial (buffer-string))))
          (should (equal (funcall encode before) (niwa-session-artifacts-read-file-raw path)))
          (with-current-buffer control
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
              (ediff-quit nil)))
          (should-not (buffer-live-p proposal))
          (with-current-buffer source (save-buffer))
          (should (equal (funcall encode partial) (niwa-session-artifacts-read-file-raw path))))
      (when (buffer-live-p control)
        (with-current-buffer control
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))) (ediff-quit nil))))
      (dolist (buffer (list source review proposal))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer)))
      (delete-directory dir t))))

;;; test-niwa-session-rewind-chat.el ends here
