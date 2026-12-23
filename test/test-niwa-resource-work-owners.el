;;; test-niwa-resource-work-owners.el --- Working resource owners -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise working-file handoffs through registered tools in real sessions.

;;; Code:

(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-chat)
(require 'niwa-execution)
(require 'niwa-execution-test-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-execution-test-helpers"))
(require 'niwa-pipeline)
(require 'niwa-plan-handoff)
(require 'niwa-session-durability)
(require 'niwa-tools)
(require 'niwa-view-markdown)

(defun niwa-work-test--visit (address)
  "Visit ADDRESS like a transcript link; return (FILE READ-ONLY TEXT) and close it."
  (save-window-excursion
    (let ((buffer (or (niwa-view--visit-resource address) (get-buffer (format "*%s*" address)))))
      (prog1 (with-current-buffer buffer (list buffer-file-name buffer-read-only (buffer-string)))
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer)))))

(defun niwa-work-test--call (ok name &rest args)
  "Run NAME with ARGS and check whether it succeeded as expected by OK."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome
     (niwa-tool-ensure name) (lambda (value) (setq outcome value)) args)
    (niwa-test--await 10 "Working operation did not settle" outcome)
    (ert-info ((format "%s %S: %S" name args outcome))
      (should (eq ok (eq 'success (plist-get outcome :status))))
      (plist-get outcome :result))))

(niwa-deftest niwa-resource-work-handoff
  (:doc "A shared handoff survives its author's session and opens the same bytes" :quiet t)
  (niwa-coordination-test--with-workspace
    (let ((author (niwa--chat-buffer "Author" t workspace))
          (peer (niwa--chat-buffer "Peer" t workspace))
          (address "workspace://work/%CE%B2%23%25.md"))
      (with-current-buffer author
        (should (string-search "workspace://work/" (niwa-work-test--call t "read" :file_path "workspace://")))
        (niwa-work-test--call t "apply-patch" :patch
                              (format "*** Begin Patch\n*** Add File: %s\n+# Here\n+handoff text\n*** End Patch" address))
        (let ((save (niwa-session-save-path niwa--session)))
          (kill-buffer author)
          (delete-directory save t)))
      (with-current-buffer peer
        (dolist (result (list (niwa-work-test--call t "read" :file_path "workspace://work/")
                              (niwa-work-test--call t "glob" :path "workspace://work/" :pattern "*.md")
                              (niwa-work-test--call t "grep" :path "workspace://work/" :pattern "handoff")))
          (should (string-search address result)))
        (should (string-search "handoff text" (niwa-work-test--call t "read" :file_path address :offset 2 :limit 1)))
        (niwa-work-test--call nil "read" :file_path "work://shared/")))))

(niwa-deftest niwa-resource-work-private
  (:doc "Only the caller can discover, search or change its own private files" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((author (niwa--chat-buffer "Author" t workspace))
           (peer (niwa--chat-buffer "Peer" t workspace))
           (root (concat "sessions://" (niwa-session-session-id (buffer-local-value 'niwa--session author))))
           (address (concat root "/work/secret.md")))
      (with-current-buffer author
        (should (string-search (concat root "/work/") (niwa-work-test--call t "read" :file_path "sessions://current")))
        (niwa-work-test--call t "apply-patch" :patch
                              "*** Begin Patch\n*** Add File: sessions://current/work/secret.md\n+secret\n*** End Patch")
        (niwa-work-test--call t "apply-patch" :patch
                              "*** Begin Patch\n*** Add File: sessions://current/plans/draft.md\n+secret plan\n*** End Patch")
        (dolist (result (list (niwa-work-test--call t "read" :file_path "sessions://current/work/")
                              (niwa-work-test--call t "glob" :path "sessions://current/work/" :pattern "*.md")
                              (niwa-work-test--call t "grep" :path "sessions://current/work/" :pattern "secret")))
          (should-not (string-search "draft.md" result))
          (should (string-search address result))))
      (with-current-buffer peer
        (should-not (string-search (concat root "/work/") (niwa-work-test--call t "read" :file_path root)))
        (niwa-work-test--call nil "read" :file_path address)
        (niwa-work-test--call nil "glob" :path (concat root "/work/") :pattern "*")
        (niwa-work-test--call nil "grep" :path address :pattern "secret")
        (niwa-work-test--call nil "apply-patch" :patch
                              (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" address)))
      (with-current-buffer author
        (should (string-search "secret" (niwa-work-test--call t "read" :file_path address)))))))

(niwa-deftest niwa-resource-work-plans
  (:doc "Coordination can inspect but not change drafts and published acceptance" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((author (niwa--chat-buffer "Author" t workspace))
           (peer (niwa--chat-buffer "Peer" t workspace))
           (owner (buffer-local-value 'niwa--session author))
           (root (concat "sessions://" (niwa-session-session-id owner)))
           (plans (concat root "/plans/"))
           (draft (concat plans "draft.md"))
           archive)
      (with-current-buffer author
        (niwa-work-test--call t "apply-patch" :patch
                              "*** Begin Patch\n*** Add File: sessions://current/plans/draft.md\n+draft text\n*** End Patch")
        ;; The owner edits its draft in place.
        (pcase-let ((`(,file ,read-only ,_) (niwa-work-test--visit draft)))
          (should (string-suffix-p "/local/plans/draft.md" file))
          (should-not read-only))
        (should-not (niwa-session-plan-metadata owner))
        (should-not (niwa-session-goal owner))
        (should (string-search "draft.md" (niwa-work-test--call t "read" :file_path plans)))
        (niwa-plan-accept "archived choice" owner author)
        (setq archive (concat plans (file-name-nondirectory
                                     (plist-get (niwa-session-plan-metadata owner) :accepted-path))))
        (pcase-let ((`(,file ,read-only ,text) (niwa-work-test--visit archive)))
          (should-not file)
          (should read-only)
          (should (string-search "archived choice" text)))
        (niwa-work-test--call nil "apply-patch" :patch
                              (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" archive))
        (niwa-work-test--call nil "read" :file_path (concat root "/work/plans/draft.md")))
      (with-current-buffer peer
        ;; A peer previews the same draft without write access.
        (pcase-let ((`(,file ,read-only ,text) (niwa-work-test--visit draft)))
          (should-not file)
          (should read-only)
          (should (string-search "draft text" text)))
        (should (string-search plans (niwa-work-test--call t "read" :file_path root)))
        (let ((listing (niwa-work-test--call t "read" :file_path plans)))
          (dolist (item (list "draft available" "accepted" "execution" archive draft))
            (should (string-search item listing))))
        (should (string-search "archived choice" (niwa-work-test--call t "read" :file_path archive)))
        (should (string-search archive (niwa-work-test--call t "grep" :path plans :pattern "archived")))
        (should (string-search draft (niwa-work-test--call t "glob" :path plans :pattern "*.md")))
        (niwa-work-test--call nil "apply-patch" :patch
                              (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" draft))
        (should (string-search "draft text" (niwa-work-test--call t "read" :file_path draft)))
        (niwa-coordination-register-task workspace (niwa-session-session-id niwa--session) t)
        (niwa-work-test--call nil "read" :file_path draft)
        (niwa-work-test--call nil "grep" :path plans :pattern "draft"))
      ;; Publishing a draft that is open for editing makes saving it fail like apply-patch.
      (with-current-buffer author
        (niwa-work-test--call t "apply-patch" :patch
                              "*** Begin Patch\n*** Add File: sessions://current/plans/later.md\n+draft\n*** End Patch")
        (let ((buffer (save-window-excursion (niwa-view--visit-resource (concat plans "later.md")))))
          (unwind-protect
              (with-current-buffer buffer
                (should-not buffer-read-only)
                (niwa-plan-write-current "# Published\n" owner author "local/plans/later.md")
                (revert-buffer t t)
                (goto-char (point-max))
                (insert "shadow\n")
                (should (string-search "immutable" (error-message-string (should-error (save-buffer)))))
                (let ((file buffer-file-name)
                      (copy (make-temp-file "niwa-plan-copy-" nil ".md")))
                  (should (equal "# Published\n" (with-temp-buffer (insert-file-contents file) (buffer-string))))
                  ;; The edits can still be written elsewhere.
                  (unwind-protect
                      (progn (write-file copy)
                             (should (equal "# Published\nshadow\n"
                                            (with-temp-buffer (insert-file-contents copy) (buffer-string)))))
                    (delete-file copy))))
            (with-current-buffer buffer (set-buffer-modified-p nil))
            (kill-buffer buffer))))
      ;; A resumed owner is a new session struct; its publication still guards the old buffer.
      (with-current-buffer author
        (niwa-work-test--call t "apply-patch" :patch
                              "*** Begin Patch\n*** Add File: sessions://current/plans/resumed.md\n+draft\n*** End Patch")
        (niwa--ensure-chat-preset author)
        (should (niwa-session-artifacts-save owner author nil t)))
      (let ((buffer (with-current-buffer author
                      (save-window-excursion (niwa-view--visit-resource (concat plans "resumed.md")))))
            (directory (niwa-session-save-path owner))
            restored)
        (unwind-protect
            (progn
              (test-niwa-session-persistence--release-and-kill author owner)
              (setq restored (niwa-session-persistence-restore directory))
              (let ((resumed (buffer-local-value 'niwa--session restored)))
                (should-not (eq owner resumed))
                (niwa-plan-write-current "# Resumed\n" resumed restored "local/plans/resumed.md"))
              (with-current-buffer buffer
                (revert-buffer t t)
                (insert "shadow\n")
                (should (string-search "immutable" (error-message-string (should-error (save-buffer)))))))
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer)
          (when (buffer-live-p restored)
            (test-niwa-session-persistence--release-and-kill
             restored (buffer-local-value 'niwa--session restored))))))))

(niwa-deftest niwa-resource-work-saved-plan
  (:doc "Saved plans use the verified publication, not fixed cache bytes" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((author (niwa--chat-buffer "Author" t workspace))
           (peer (niwa--chat-buffer "Peer" t workspace))
           (owner (buffer-local-value 'niwa--session author))
           (plans (format "sessions://%s/plans/" (niwa-session-session-id owner)))
           archive)
      (niwa--ensure-chat-preset author)
      (with-current-buffer author
        (niwa-plan-accept "published choice" owner author)
        (should (niwa-session-artifacts-save owner author nil t))
        (setq archive (plist-get (niwa-session-plan-metadata owner) :accepted-path)))
      (let (kill-buffer-query-functions)
        (kill-buffer (buffer-local-value 'niwa--view-buffer author))
        (kill-buffer author))
      (let ((cache (file-name-concat (niwa-session-save-path owner) archive)))
        (make-directory (file-name-directory cache) t)
        (with-temp-file cache (insert "stale cache")))
      (with-current-buffer peer
        (let ((link (concat plans (file-name-nondirectory archive)))
              (listing (niwa-work-test--call t "read" :file_path plans)))
          (should (string-search "Saved plans" listing))
          (should (string-search "draft none" listing))
          (should (string-search "acceptance: accepted" listing))
          (should (string-search link listing))
          (should (string-search "published choice" (niwa-work-test--call t "read" :file_path link)))
          (should (string-search link (niwa-work-test--call t "grep" :path plans :pattern "published")))
          (should-not (get-buffer (niwa-session-buffer-name "Author" workspace))))))))

(niwa-deftest niwa-resource-work-plan-alias
  (:doc "A linked plans directory cannot turn private work into a coordination document" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((author (niwa--chat-buffer "Author" t workspace))
           (peer (niwa--chat-buffer "Peer" t workspace))
           (owner (buffer-local-value 'niwa--session author))
           (plans (format "sessions://%s/plans/" (niwa-session-session-id owner))))
      (with-current-buffer author
        (niwa-work-test--call t "apply-patch" :patch
                              "*** Begin Patch\n*** Add File: sessions://current/work/private/note.md\n+secret\n*** End Patch")
        (let ((local (file-name-concat (niwa-session-save-path owner) "local")))
          (make-symbolic-link (file-name-concat local "private") (file-name-concat local "plans"))
          (should (file-regular-p (file-name-concat local "plans/note.md")))))
      (with-current-buffer peer
        (niwa-work-test--call nil "read" :file_path (concat plans "note.md"))
        (niwa-work-test--call nil "grep" :path plans :pattern "secret")))))

(niwa-deftest niwa-resource-work-managed-plan
  (:doc "Patch edits drafts, not the current publication or its accepted archive" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Owner" t workspace)
      (let ((draft "sessions://current/plans/draft.md")
            (current "sessions://current/plans/current.md"))
        (niwa-work-test--call t "apply-patch" :patch
                              (format "*** Begin Patch\n*** Add File: %s\n+old\n*** End Patch" draft))
        (niwa--ensure-chat-preset (current-buffer))
        (should (niwa-session-artifacts-save niwa--session (current-buffer) nil t))
        (niwa-work-test--call t "apply-patch" :patch
                              (format "*** Begin Patch\n*** Update File: %s\n@@\n-old\n+revised\n*** End Patch" draft))
        (should (string-search "revised" (niwa-work-test--call t "read" :file_path draft)))
        (should-not (niwa-session-plan-metadata niwa--session))
        (niwa-plan-accept "snapshot" niwa--session (current-buffer))
        (should (niwa-session-artifacts-save niwa--session (current-buffer) nil t))
        (let* ((before (copy-tree (niwa-session-plan-metadata niwa--session)))
               (archive (niwa-plan-resource-address (plist-get before :accepted-path) niwa--session))
               (publication (copy-tree (plist-get (niwa-session-publication niwa--session) :artifacts)))
               (save (niwa-session-save-path niwa--session))
               launched)
          (cl-letf (((symbol-function 'niwa-plan-handoff-start) (lambda (&rest _) (setq launched t))))
            (dolist (link (list current archive))
              (let* ((logical (concat "local/plans/" (file-name-nondirectory link)))
                     (snapshot (niwa-session-artifacts-read-artifact niwa--session logical t))
                     (cache (file-name-concat save logical))
                     (bytes (and (file-exists-p cache) (niwa-session-artifacts-read-file-raw cache))))
                (should (string-search "snapshot" snapshot))
                (dolist (change (list (format "*** Update File: %s\n@@\n-snapshot\n+shadow" link)
                                      (format "*** Add File: %s\n+shadow" link)
                                      (format "*** Update File: %s\n*** Move to: sessions://current/plans/shadow.md" link)
                                      (format "*** Update File: %s\n*** Move to: %s" draft link)))
                  (let ((result (niwa-work-test--call nil "apply-patch" :patch
                                                      (format "*** Begin Patch\n%s\n*** End Patch" change))))
                    (should (string-search "immutable" result))
                    (should (string-search draft result))))
                (should (equal snapshot (niwa-session-artifacts-read-artifact niwa--session logical t)))
                (should (equal bytes (and (file-exists-p cache) (niwa-session-artifacts-read-file-raw cache))))
                (should (string-search "snapshot" (niwa-work-test--call t "read" :file_path link)))
                ;; Published and accepted snapshots stay virtual previews.
                (pcase-let ((`(,file ,read-only ,text) (niwa-work-test--visit link)))
                  (should-not file)
                  (should read-only)
                  (should (string-search "snapshot" text))))))
          (should-not launched)
          (should (string-search "revised" (niwa-work-test--call t "read" :file_path draft)))
          (should-not (file-exists-p (file-name-concat save "local/plans/shadow.md")))
          (should (equal publication (plist-get (niwa-session-publication niwa--session) :artifacts)))
          (should (equal before (niwa-session-plan-metadata niwa--session)))
          (should-not (niwa-session-goal niwa--session)))))))

(niwa-deftest niwa-resource-work-target
  (:doc "Roster membership alone does not grant another target's plan contents" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((author (niwa--chat-buffer "Author" t workspace))
           (owner (buffer-local-value 'niwa--session author))
           (target (niwa-session-execution-target owner))
           (root (format "sessions://%s" (niwa-session-session-id owner)))
           (plans (concat root "/plans/")))
      (with-current-buffer author
        (niwa-work-test--call t "apply-patch" :patch
                              "*** Begin Patch\n*** Add File: sessions://current/plans/draft.md\n+secret\n*** End Patch"))
      (with-current-buffer (niwa--chat-buffer "Peer" t workspace)
        (should (string-search "secret" (niwa-work-test--call t "read" :file_path (concat plans "draft.md"))))
        (dolist (identity '(nil "another target"))
          (cl-letf (((niwa-execution-target-incarnation target) identity))
            (let ((text (niwa-work-test--call t "read" :file_path root)))
              (should (string-search "isolation: unknown" text))
              (should-not (string-search plans text)))
            (niwa-work-test--call nil "read" :file_path (concat plans "draft.md"))
            (niwa-work-test--call nil "glob" :path plans :pattern "*")
            (niwa-work-test--call nil "grep" :path plans :pattern "secret")
            (should (equal identity (niwa-execution-target-incarnation target)))))))))

(niwa-deftest niwa-resource-work-delivery
  (:quiet t :doc "Withdraw pending plan matches after cancellation, target change or audience loss")
  (niwa-coordination-test--with-workspace
    (let* ((author (niwa--chat-buffer "Author" t workspace))
           (owner (buffer-local-value 'niwa--session author))
           (target (niwa-session-execution-target owner))
           (plans (format "sessions://%s/plans/" (niwa-session-session-id owner)))
           (start (symbol-function 'niwa-execution-start-helper)))
      (with-current-buffer author
        (niwa-work-test--call t "apply-patch" :patch
                              "*** Begin Patch\n*** Add File: sessions://current/plans/draft.md\n+secret match\n*** End Patch"))
      (with-current-buffer (niwa--chat-buffer "Peer" t workspace)
        (dolist (action '(deliver cancel replace revoke))
          (let (pending outcomes)
            (cl-letf (((symbol-function 'niwa-execution-start-helper)
                       (lambda (deliver &rest args)
                         (apply start (lambda (value) (setq pending (lambda () (funcall deliver value)))) args))))
              (let ((cancel (niwa-pipeline-run-tool-outcome
                             (niwa-tool-ensure "grep") (lambda (value) (push value outcomes))
                             (list :pattern "match" :path plans :output_mode "content"))))
                (niwa-test--await 10 "Missing pending plan match" pending)
                (should-not outcomes)
                (pcase action
                  ('cancel (funcall cancel))
                  ('revoke (niwa-coordination-set-external-origin niwa--session t)))
                (cl-letf (((niwa-execution-target-incarnation target)
                           (if (eq action 'replace) "replaced" (niwa-execution-target-incarnation target))))
                  (with-current-buffer author (funcall pending)))
                (should (= (length outcomes) 1))
                (pcase action
                  ('deliver (should (string-search "secret match" (plist-get (car outcomes) :result))))
                  ('cancel (should (eq 'cancelled (plist-get (car outcomes) :reason))))
                  (_ (should (eq 'error (plist-get (car outcomes) :status)))
                     (should-not (string-search "secret" (plist-get (car outcomes) :result)))))))))))))

(niwa-deftest niwa-resource-work-remote
  (:quiet t :doc "Patch and reopen shared work on the original local-shell TRAMP target")
  (niwa-coordination-test--with-workspace
    (niwa-test--with-local-shell-tramp '("handoff")
      (let* ((native (file-name-concat root "target"))
             (remote (concat "/niwamock:handoff:" native))
             (project (test-niwa-session-persistence--make-workspace remote))
             (niwa-session-durability--disclosed-targets (make-hash-table :test #'equal))
             (link "workspace://work/share.md"))
        (with-current-buffer (niwa--chat-buffer "Author" t project)
          (puthash (niwa-execution-target-identity (niwa-session-execution-target niwa--session))
                   t niwa-session-durability--disclosed-targets)
          (niwa-work-test--call t "apply-patch" :patch
                                (format "*** Begin Patch\n*** Add File: %s\n+remote note\n*** End Patch" link)))
        (should (file-regular-p (file-name-concat native ".niwa/shared/share.md")))
        (with-current-buffer (niwa--chat-buffer "Reader" t project)
          (should (string-search "remote note" (niwa-work-test--call t "read" :file_path link))))
        (with-current-buffer (niwa--chat-buffer "Local" t workspace)
          (niwa-work-test--call nil "read" :file_path link))))))

(niwa-deftest niwa-resource-work-plan-patch
  (:quiet t :doc "Limit Plan patches to the current session’s work and plans")
  (niwa-coordination-test--with-workspace
    (let ((peer (niwa--chat-buffer "Peer" t workspace)))
      (with-current-buffer (niwa--chat-buffer "Owner" t workspace)
        (let ((foreign (format "sessions://%s/work/file.md"
                               (niwa-session-session-id (buffer-local-value 'niwa--session peer)))))
          (should (string-search "does not support"
                                 (niwa-work-test--call nil "apply-patch" :patch
                                                       "*** Begin Patch\n*** Delete File: sessions://current/tasks/1\n*** End Patch")))
          (dolist (mode '(sticky inherited))
            (setf (niwa-session-plan-mode niwa--session) (eq mode 'sticky))
            (let ((niwa--current-request (and (eq mode 'inherited)
                                              (niwa-request--create :session niwa--session :plan-read-only t))))
              (dolist (target (list "source.el" "workspace://work/file.md" foreign
                                    (format "sessions://current/work/%s.md" mode)
                                    (format "sessions://current/plans/%s.md" mode)))
                (let ((allowed (string-prefix-p "sessions://current/" target)))
                  (niwa-work-test--call allowed "apply-patch" :patch
                                        (format "*** Begin Patch\n*** Add File: %s\n+draft\n*** End Patch" target))
                  (when allowed
                    (should (string-search "draft" (niwa-work-test--call t "read" :file_path target)))))))))))))

(niwa-deftest niwa-resource-work-mixed
  (:quiet t :doc "Sticky and inherited Plan reject both directions of a mixed move atomically")
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Owner" t workspace)
      (let ((private "sessions://current/work/file.md") (shared "workspace://work/share.md"))
        (niwa-work-test--call t "apply-patch" :patch
                              (format "*** Begin Patch\n*** Add File: %s\n+private\n*** Add File: %s\n+shared\n*** End Patch"
                                      private shared))
        (dolist (mode '(sticky inherited))
          (setf (niwa-session-plan-mode niwa--session) (eq mode 'sticky))
          (let ((niwa--current-request (and (eq mode 'inherited) (niwa-request--create :plan-read-only t))))
            (dolist (source (list private shared))
              (let ((dest (concat (if (equal private source) shared private) ".new")))
                (should (string-search
                         "Plan patches"
                         (niwa-work-test--call
                          nil "apply-patch" :patch
                          (format "*** Begin Patch\n*** Add File: sessions://current/plans/new.md\n+partial\n*** Update File: %s\n*** Move to: %s\n*** End Patch" source dest))))
                (niwa-work-test--call nil "read" :file_path dest)))
            (should (string-search "private" (niwa-work-test--call t "read" :file_path private)))
            (should (string-search "shared" (niwa-work-test--call t "read" :file_path shared)))
            (should-not (file-exists-p (file-name-concat (niwa-session-save-path niwa--session) "local/plans")))))))))

(niwa-deftest niwa-resource-work-plan-bounds
  (:quiet t :doc "Nested plan search emits exact owner links; missing files are not empty collections")
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Owner" t workspace)
      (let* ((dir (format "sessions://%s/plans/notes" (niwa-session-session-id niwa--session)))
             (file (concat dir "/a%23b.md")))
        (niwa-work-test--call t "apply-patch" :patch
                              (format "*** Begin Patch\n*** Add File: %s\n+first\n+second\n+third\n*** End Patch" file))
        (let ((text (niwa-work-test--call t "read" :file_path file :offset 2 :limit 1)))
          (should (string-search "second" text))
          (should-not (string-search "first" text))
          (should-not (string-search "third" text)))
        (dolist (path (list dir file))
          (should (string-search file (niwa-work-test--call t "grep" :path path :pattern "second")))
          (should (string-search file (niwa-work-test--call t "glob" :path path :pattern "*.md"))))
        (niwa-work-test--call nil "glob" :path (concat dir "/missing.md") :pattern "*")))))

(niwa-deftest niwa-resource-work-transaction
  (:quiet t :doc "Ordinary and private edits share unsaved-buffer rejection and post-write rollback")
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Owner" t workspace)
      (let* ((work "sessions://current/work/edit.txt")
             (plain (file-name-concat (niwa-workspace-root workspace) "plain.txt"))
             (patch (format "*** Begin Patch\n*** Update File: plain.txt\n@@\n-old\n+new\n*** Update File: %s\n@@\n-old\n+new\n*** End Patch" work))
             visiting written)
        (niwa-work-test--call t "apply-patch" :patch
                              (format "*** Begin Patch\n*** Add File: plain.txt\n+old\n*** Add File: %s\n+old\n*** End Patch" work))
        (let ((private (file-name-concat (niwa-session-save-path niwa--session) "local/edit.txt")))
          (unwind-protect
              (progn
                (setq visiting (find-file-noselect private))
                (with-current-buffer visiting (insert "unsaved"))
                (should (string-search "unsaved" (niwa-work-test--call nil "apply-patch" :patch patch)))
                (should (equal "old\n" (niwa-test--read-file plain)))
                (with-current-buffer visiting
                  (should (string-search "unsaved" (buffer-string)))
                  (revert-buffer t t)
                  (add-hook 'before-change-functions
                            (lambda (&rest _)
                              (setq written (mapcar #'niwa-test--read-file (list plain private)))
                              (error "Test sync failure")) nil t))
                (niwa-work-test--call nil "apply-patch" :patch patch)
                (should (equal '("new\n" "new\n") written))
                (should (equal '("old\n" "old\n") (mapcar #'niwa-test--read-file (list plain private)))))
            (when (buffer-live-p visiting)
              (with-current-buffer visiting (set-buffer-modified-p nil))
              (kill-buffer visiting))))))))

(provide 'test-niwa-resource-work-owners)
;;; test-niwa-resource-work-owners.el ends here
