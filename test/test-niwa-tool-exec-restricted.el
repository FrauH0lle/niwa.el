;;; test-niwa-tool-exec-restricted.el --- Restricted Eval acceptance -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the child Eval modes through the tool implementation and Bubblewrap.

;;; Code:

(require 'niwa-tool-exec)
(require 'niwa-read-restriction)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file)) "helpers"))

(defun niwa-tool-exec-restricted-test--eval (mode expression)
  "Run Eval MODE with EXPRESSION and return its tool result."
  (let (reply)
    (niwa-tool-exec--eval
     (lambda (value) (setq reply value))
     (list :mode mode :expression (prin1-to-string expression) :yield_time_ms 10000))
    (with-timeout (12 (error "Eval timed out"))
      (while (null reply) (accept-process-output nil 0.02)))
    (plist-get reply :result)))

(defun niwa-tool-exec-restricted-test--fixture (fn)
  "Call FN in an isolated workspace with proven Bubblewrap support."
  (let ((probe (niwa-sandbox-read-restriction-probe)))
    (unless (plist-get probe :available) (ert-skip (plist-get probe :reason))))
  (let* ((area (make-temp-file "restricted-eval-test-" t))
         (root (file-name-concat area "workspace/"))
         (ordinary (niwa-session--create :working-directory root
                                        :workspace (niwa-workspace--create :root root)))
         (restricted (niwa-session--create :working-directory root :source-text-p t
                                          :workspace (niwa-session-workspace ordinary)))
         (niwa-sandbox-mode 'required)
         (default-directory root))
    (unwind-protect
        (progn (make-directory root) (funcall fn root area ordinary restricted))
      (niwa-execution-teardown-session restricted)
      (niwa-execution-teardown-session ordinary)
      (delete-directory area t))))

(defun niwa-tool-exec-restricted-test--boundary (mode)
  "Check the same environment and read boundary through Eval MODE."
  (niwa-tool-exec-restricted-test--fixture
   (lambda (root area ordinary restricted)
     (let* ((allowed (file-name-concat root "readme"))
            (denied (file-name-concat root "secret"))
            (outside (file-name-concat area "another-workspace/readme"))
            (hidden (file-name-concat root ".niwa/sessions/sibling/secret"))
            (extra (file-name-concat area "extra"))
            (extra-file (file-name-concat extra "readme"))
            (credential (file-name-concat extra ".ssh/key"))
            (notice (file-name-concat extra "state/niwa/notices/notice"))
            (alias (file-name-concat root "credential-link"))
            (niwa-read-restriction-host-denials (list denied))
            (niwa-read-restriction-workspace-roots (list (list root extra)))
            (process-environment (copy-sequence process-environment))
            (paths (list allowed extra-file denied outside hidden credential notice))
            (form `(list (getenv "NIWA_TEST_CANARY")
                         (mapcar (lambda (path)
                                   (condition-case nil
                                       (with-temp-buffer
                                         (insert-file-contents path) (buffer-string))
                                     (file-error :denied)))
                                 ',(append paths (list alias)))))
            (environment '(list (getenv "HOME") (getenv "TMPDIR")
                                (file-writable-p (getenv "HOME"))
                                (file-writable-p (getenv "TMPDIR")))))
       (cl-loop for path in paths
                for text in '("allowed" "extra" "secret" "outside" "sibling" "key" "notice")
                do (make-directory (file-name-directory path) t)
                (write-region text nil path nil 'silent))
       (make-symbolic-link credential alias)
       (setenv "NIWA_TEST_CANARY" "host-value")
       (setenv "HOME" extra)
       (setenv "XDG_STATE_HOME" (file-name-concat extra "state"))
       ;; Keep this approved-home fixture on the exact-mask path.
       (let ((policy (niwa-read-restriction-paths restricted)))
         (dolist (denial (append (plist-get policy :denials) (plist-get policy :opaque-roots)))
           (when (and (file-in-directory-p denial extra) (not (file-exists-p denial))
                      (not (string-suffix-p "/niwa-gateway/config.json" denial)))
             (make-directory denial t))))
       (let ((niwa--session ordinary))
         ;; Ordinary confinement also masks .ssh; establish the readable payload independently.
         (let ((niwa-sandbox-mode 'off))
           (should (string-search (concat "Result:\n(\"host-value\" (\"allowed\" \"extra\" "
                                          "\"secret\" \"outside\" \"sibling\" \"key\" \"notice\" \"key\"))")
                                  (niwa-tool-exec-restricted-test--eval "fresh" form))))
         (should (string-search (concat "Result:\n(\"host-value\" (\"allowed\" \"extra\" "
                                        "\"secret\" \"outside\" \"sibling\" :denied \"notice\" :denied))")
                                (niwa-tool-exec-restricted-test--eval mode form))))
       (let ((niwa--session restricted))
         (should (string-search (concat "Result:\n(nil (\"allowed\" \"extra\" "
                                        ":denied :denied :denied :denied :denied :denied))")
                                (niwa-tool-exec-restricted-test--eval mode form)))
         (should (string-search "Result:\n(\"/run/niwa/home\" \"/run/niwa/tmp\" t t)"
                                (niwa-tool-exec-restricted-test--eval mode environment))))))))

(ert-deftest niwa-tool-exec-restricted-fresh-environment-and-reads ()
  (niwa-tool-exec-restricted-test--boundary "fresh"))

(ert-deftest niwa-tool-exec-restricted-sandbox-environment-and-reads ()
  (niwa-tool-exec-restricted-test--boundary "sandbox"))

(ert-deftest niwa-tool-exec-restricted-skills-and-read-only-memory ()
  (niwa-tool-exec-restricted-test--fixture
   (lambda (root area _ordinary restricted)
     (let* ((niwa--session restricted)
            (niwa-user-dir (file-name-concat area "user"))
            (niwa-memory-dirs (list (file-name-concat niwa-user-dir "memory")
                                    (file-name-concat area ".agents/memory")
                                    (file-name-concat area "custom/memory")))
            (skill (file-name-concat root ".niwa/skills/example/SKILL.md"))
            (memory (mapcar (lambda (dir) (file-name-concat dir "note.md"))
                            (append (list (file-name-concat root ".niwa/memory")
                                          (file-name-concat root ".agents/memory"))
                                    niwa-memory-dirs))))
       (dolist (path (cons skill memory))
         (make-directory (file-name-directory path) t)
         (write-region "visible" nil path nil 'silent))
       (dolist (mode '("fresh" "sandbox"))
         (should (string-search
                  "Result:\n\"visible\""
                  (niwa-tool-exec-restricted-test--eval
                   mode `(with-temp-buffer (insert-file-contents ,skill) (buffer-string)))))
         (should (string-search
                  "Result:\n(\"visible\" \"visible\" \"visible\" \"visible\" \"visible\")"
                  (niwa-tool-exec-restricted-test--eval
                   mode `(mapcar (lambda (path)
                                   (condition-case nil
                                       (progn (write-region "changed" nil path nil 'silent)
                                              :writable)
                                     (file-error
                                      (with-temp-buffer (insert-file-contents path) (buffer-string)))))
                                 ',memory)))))))))

(ert-deftest niwa-tool-exec-restricted-provider-key-is-host-only ()
  (niwa-tool-exec-restricted-test--fixture
   (lambda (root _area ordinary restricted)
     (let* ((key-file (file-name-concat root "provider.netrc"))
            (auth-sources (list key-file))
            (auth-source-do-cache nil)
            (process-environment (copy-sequence process-environment))
            (key "synthetic-provider-canary")
            (form `(list (getenv "OPENAI_API_KEY") (file-readable-p ,key-file))))
       (write-region (format "machine provider.test login apikey password %s\n" key)
                     nil key-file nil 'silent)
       (setenv "OPENAI_API_KEY" key)
       (let ((niwa--session ordinary) (niwa-sandbox-mode 'off))
         (should (string-search (format "Result:\n(%S t)" key)
                                (niwa-tool-exec-restricted-test--eval "fresh" form))))
       (setf (niwa-session-source-text-unattended-p restricted) t)
       (let ((niwa--session restricted))
         (should (string-search "Result:\n(nil nil)"
                                (niwa-tool-exec-restricted-test--eval "fresh" form))))))))

(ert-deftest niwa-tool-exec-restricted-sandbox-restarts-when-policy-changes ()
  (niwa-tool-exec-restricted-test--fixture
   (lambda (root _area _ordinary restricted)
     (let* ((niwa--session restricted)
            (path (file-name-concat root "readme"))
            (form `(condition-case nil
                       (with-temp-buffer (insert-file-contents ,path) (buffer-string))
                     (file-error :denied))))
       (write-region "visible" nil path nil 'silent)
       (should (string-search "Result:\n\"visible\""
                              (niwa-tool-exec-restricted-test--eval "sandbox" form)))
       (let ((niwa-read-restriction-host-denials (list path)))
         (should (string-search "Result:\n:denied"
                                (niwa-tool-exec-restricted-test--eval "sandbox" form))))))))

(ert-deftest niwa-tool-exec-restricted-sandbox-restarts-when-denial-materializes ()
  (niwa-tool-exec-restricted-test--fixture
   (lambda (root _area _ordinary restricted)
     (let* ((niwa--session restricted)
            (path (file-name-concat root "later-secret"))
            (niwa-read-restriction-host-denials (list path))
            (form `(condition-case nil
                       (with-temp-buffer (insert-file-contents ,path) (buffer-string))
                     (file-error :denied))))
       (should (string-search "Result:\n:denied"
                              (niwa-tool-exec-restricted-test--eval "sandbox" form)))
       (write-region "secret" nil path nil 'silent)
       (should (equal "secret" (with-temp-buffer (insert-file-contents path) (buffer-string))))
       (should (string-search "Result:\n:denied"
                              (niwa-tool-exec-restricted-test--eval "sandbox" form)))))))

(ert-deftest niwa-tool-exec-restricted-eval-refuses-unavailable-backend ()
  (niwa-tool-exec-restricted-test--fixture
   (lambda (root _area ordinary restricted)
     (let* ((exec-path (list root))
            (niwa-sandbox--probe-cache nil)
            (niwa-sandbox-mode 'best-effort))
       (let ((niwa--session restricted))
         (dolist (mode '("fresh" "sandbox"))
           (let ((reply (niwa-tool-exec-restricted-test--eval mode 42)))
             (should (string-search "'bwrap' is not installed" reply))
             (should-not (string-search "Result:\n42" reply)))))
       (let ((niwa--session ordinary))
         (should (string-search "Result:\n42"
                                (niwa-tool-exec-restricted-test--eval "fresh" 42))))))))

(provide 'test-niwa-tool-exec-restricted)
;;; test-niwa-tool-exec-restricted.el ends here
