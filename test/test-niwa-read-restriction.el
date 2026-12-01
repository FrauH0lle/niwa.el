;;; test-niwa-read-restriction.el --- Restricted Bash tests -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the child filesystem through real Bubblewrap launches.

;;; Code:

(require 'niwa-execution)
(require 'niwa-read-restriction)
(require 'niwa-sandbox)
(require 'niwa-session-codec)
(require 'niwa-session-fork)
(require 'niwa-structs)
(require 'niwa-workspace-identity)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

(defvar niwa-dispatcher-inbox-directory)

(defun niwa-read-restriction-test--write (path)
  "Write the control content at PATH."
  (make-directory (file-name-directory path) t)
  (write-region "control\n" nil path nil 'silent)
  path)

(defun niwa-read-restriction-test--run (session script &rest args)
  "Run Bash SCRIPT with ARGS in a real confined child for SESSION."
  (let* ((root (niwa-workspace-root (niwa-session-workspace session)))
         (niwa-sandbox-mode 'required)
         (result (niwa-execution-run-one-shot
                  :session session :name "restricted-read-test" :timeout 5
                  :workdir root :writable-roots (list root temporary-file-directory)
                  :command (append (list "bash" "-c" script "bash-test") args))))
    (should (eq (plist-get (plist-get result :sandbox-facts) :sandbox) 'bubblewrap))
    (should-not (plist-get result :error))
    result))

(defun niwa-read-restriction-test--read (session path)
  "Return whether a real confined child for SESSION reads PATH's content."
  (let* ((result (niwa-read-restriction-test--run session "cat -- \"$1\"" path))
         (status (plist-get result :exit-code))
         (output (plist-get result :output)))
    (should (memq status '(0 1)))
    (should (eq (eq status 0) (and (string-match-p "control\n" output) t)))
    (eq status 0)))

(defun niwa-read-restriction-test--require-bubblewrap ()
  "Skip with the reason if usable Bubblewrap is absent."
  (let ((probe (niwa-sandbox-read-restriction-probe)))
    (unless (plist-get probe :available) (ert-skip (plist-get probe :reason)))))

(ert-deftest niwa-read-restriction-confined-workspace-only ()
  (niwa-read-restriction-test--require-bubblewrap)
  (let* ((parent (make-temp-file "niwa-restricted-bash-" t))
         (root (file-name-concat parent "workspace"))
         (workspace (niwa-workspace--create :root root))
         (ordinary (niwa-session--create :workspace workspace))
         (restricted (niwa-session--create :workspace workspace :source-text-p t)))
    (unwind-protect
        (let ((inside (niwa-read-restriction-test--write (file-name-concat root "readme")))
              (outside (niwa-read-restriction-test--write
                        (file-name-concat parent "other-workspace" "readme"))))
          (should (niwa-read-restriction-test--read restricted inside))
          (should (niwa-read-restriction-test--read ordinary outside))
          (should-not (niwa-read-restriction-test--read restricted outside)))
      (delete-directory parent t))))

(ert-deftest niwa-read-restriction-confined-bash-environment ()
  (niwa-read-restriction-test--require-bubblewrap)
  (let* ((root (make-temp-file "niwa-restricted-env-" t))
         (workspace (niwa-workspace--create :root root))
         (ordinary (niwa-session--create :workspace workspace))
         (restricted (niwa-session--create :workspace workspace :source-text-p t))
         (process-environment (copy-sequence process-environment))
         (script (concat "printf 'CANARY=%s HOME=%s\\n' \"${NIWA_TEST_CANARY-unset}\" \"$HOME\"; "
                         "test -d \"$HOME\" && test -w \"$HOME\" && test -d \"$TMPDIR\" && "
                         "test -w \"$TMPDIR\" && test \"$HOME\" != \"$TMPDIR\"")))
    (unwind-protect
        (progn
          (setenv "NIWA_TEST_CANARY" "host-value")
          (should (string-match-p "CANARY=host-value"
                                  (plist-get (niwa-read-restriction-test--run ordinary script)
                                             :output)))
          (let ((result (niwa-read-restriction-test--run restricted script)))
            (should (string-match-p "CANARY=unset HOME=/run/niwa/home\n"
                                    (plist-get result :output)))
            (should (equal 0 (plist-get result :exit-code)))))
      (delete-directory root t))))

(ert-deftest niwa-read-restriction-refuses-when-backend-lost ()
  (niwa-read-restriction-test--require-bubblewrap)
  (let* ((area (make-temp-file "niwa-restricted-probe-" t))
         (root (file-name-concat area "workspace"))
         (bin (file-name-concat area "bin"))
         (wrapper (file-name-concat bin "bwrap"))
         (workspace (niwa-workspace--create :root root))
         (ordinary (niwa-session--create :workspace workspace))
         (restricted (niwa-session--create :workspace workspace :source-text-p t))
         (bwrap (executable-find "bwrap"))
         (bash (executable-find "bash"))
         (niwa-sandbox-mode 'best-effort))
    (unwind-protect
        (progn
          (make-directory root)
          (make-directory bin)
          (cl-labels ((run (session)
                        (niwa-execution-run-one-shot
                         :session session :name "restricted-probe-test" :timeout 5
                         :workdir root :writable-roots (list root temporary-file-directory)
                         :command (list bash "-c" "printf launched"))))
            ;; Prime the ordinary cache too; it cannot authorize a restricted launch.
            (should (plist-get (niwa-sandbox-probe) :available))
            (should (equal "launched" (plist-get (run restricted) :output)))
            (let ((exec-path (list bin)))
              (dolist (reason '("'bwrap' is not installed" "Bubblewrap probe failed"))
                (let* ((refused (run restricted))
                       (facts (plist-get refused :sandbox-facts)))
                  (should (plist-get facts :refused))
                  (should (string-search reason (plist-get facts :reason)))
                  (should-not (string-search "launched" (or (plist-get refused :output) ""))))
                (let ((niwa-sandbox--probe-cache nil))
                  (should (equal "launched" (plist-get (run ordinary) :output))))
                (unless (file-exists-p wrapper)
                  (write-region (format "#!/bin/sh\nexec %s --niwa-invalid-option \"$@\"\n"
                                        (shell-quote-argument bwrap)) nil wrapper nil 'silent)
                  (set-file-modes wrapper #o700))))))
      (delete-directory area t))))

(ert-deftest niwa-read-restriction-confined-workspace-state ()
  (niwa-read-restriction-test--require-bubblewrap)
  (let* ((root (make-temp-file "niwa-restricted-state-" t))
         (workspace (niwa-workspace--create :root root))
         (own (file-name-concat root ".niwa/sessions/own"))
         (ordinary (niwa-session--create :workspace workspace))
         (restricted (niwa-session--create :workspace workspace :source-text-p t
                                          :save-path own)))
    (unwind-protect
        (progn
          (dolist (path (list (file-name-concat own "file")
                              (file-name-concat root ".niwa/skills/skill")))
            (should (niwa-read-restriction-test--read
                     restricted (niwa-read-restriction-test--write path))))
          (dolist (name '(".niwa/memory/note" ".agents/memory/note" ".niwa/sessions/sibling/file"))
            (let ((path (niwa-read-restriction-test--write (file-name-concat root name))))
              (should (niwa-read-restriction-test--read ordinary path))
              (should-not (niwa-read-restriction-test--read restricted path))
              (when (string-match-p "/memory/" name)
                (let ((niwa-read-restriction-workspace-roots
                       (list (list root (file-name-directory path)))))
                  (should (niwa-read-restriction-test--read restricted path)))))))
      (delete-directory root t))))

(ert-deftest niwa-read-restriction-confined-host-denials-win ()
  (niwa-read-restriction-test--require-bubblewrap)
  (let* ((parent (make-temp-file "niwa-restricted-policy-" t))
         (root (file-name-concat parent "workspace"))
         (extra (file-name-concat parent "extra"))
         (state (file-name-concat extra ".local/state"))
         (auth-sources (list (file-name-concat extra "auth-source.txt")))
         (niwa-dispatcher-inbox-directory (file-name-concat extra "inbox"))
         (niwa-read-restriction-host-denials (list (file-name-concat extra "private")))
         (workspace (niwa-workspace--create :root root))
         (ordinary (niwa-session--create :workspace workspace))
         (restricted (niwa-session--create :workspace workspace :source-text-p t))
         (process-environment (copy-sequence process-environment)))
    (unwind-protect
        (progn
          (make-directory root)
          (setenv "HOME" extra)
          (setenv "XDG_STATE_HOME" state)
          (let ((path (niwa-read-restriction-test--write (file-name-concat extra "readme"))))
            (should (niwa-read-restriction-test--read ordinary path))
            (should-not (niwa-read-restriction-test--read restricted path))
            (let ((niwa-read-restriction-workspace-roots (list (list root extra))))
              (should (niwa-read-restriction-test--read restricted path))
              (dolist (name '("private/file" ".authinfo.local" "auth-source.txt"
                              ".codex/auth.json" ".claude/login" ".niwa/memory/note"
                              ".niwa/lobbies.eld" "inbox/new/entry" "dispatcher/thread/file"
                              ".config/git/key" ".config/niwa-gateway/config.json"
                              ".config/niwa-gateway/token" ".local/state/niwa/notices/notice"))
                (let* ((denied (niwa-read-restriction-test--write (file-name-concat extra name)))
                       (alias (file-name-concat root "link")))
                  (make-symbolic-link denied alias t)
                  (dolist (path (list denied alias))
                    (should (niwa-read-restriction-test--read ordinary path))
                    (should-not (niwa-read-restriction-test--read restricted path))))))))
      (delete-directory parent t))))

(ert-deftest niwa-read-restriction-clear-requires-owner-card ()
  (niwa-read-restriction-test--require-bubblewrap)
  (let* ((parent (make-temp-file "niwa-restricted-clear-" t))
         (root (file-name-concat parent "workspace"))
         (workspace (niwa-workspace--create :root root))
         (owner (niwa-session--create :workspace workspace :source-text-p t))
         (unattended (niwa-session--create :workspace workspace :source-text-p t
                                          :source-text-unattended-p t)))
    (unwind-protect
        (let ((outside (niwa-read-restriction-test--write (file-name-concat parent "outside"))))
          (make-directory root)
          (should-error (niwa-read-restriction--clear owner 'reviewer))
          (should-error (niwa-read-restriction--clear unattended 'owner-card))
          (should-not (niwa-read-restriction-test--read owner outside))
          (should-not (niwa-read-restriction-test--read unattended outside))
          (should-not (niwa-read-restriction-test--read
                       (niwa-session-fork-clone-session unattended 'fork) outside))
          (niwa-read-restriction--clear owner 'owner-card)
          (should (niwa-read-restriction-test--read owner outside))
          (should-not (niwa-read-restriction-test--read unattended outside)))
      (delete-directory parent t))))

(ert-deftest niwa-read-restriction-persists-and-malformed-values-stay-restricted ()
  (niwa-read-restriction-test--require-bubblewrap)
  (let* ((parent (make-temp-file "niwa-restricted-restore-" t))
         (root (file-name-concat parent "workspace")))
    (unwind-protect
        (progn
          (make-directory root)
          (let* ((workspace (niwa-workspace--create :root root :type 'project
                                                   :id (niwa-workspace-identity-ensure root)))
                 (outside (niwa-read-restriction-test--write (file-name-concat parent "outside")))
                 (session (niwa-session--create
                           :workspace workspace :execution-target (niwa-execution-target-create root)
                           :session-id "test-2026-12-01T00-00-0000" :name "test"
                           :permission-mode 'edits :sandbox-mode 'required :authority-mode 'portable
                           :source-text-p t :source-text-unattended-p t))
                 (sidecar (niwa-session-codec-serialize session)))
            (should (eq (plist-get sidecar :source-text-policy) 'unattended))
            (dolist (policy '(unattended invalid nil))
              (let* ((raw (plist-put (copy-sequence sidecar) :source-text-policy policy))
                     (restored (plist-get (niwa-session-codec-deserialize raw workspace) :session)))
                (should-error (niwa-read-restriction--clear restored 'owner-card))
                (should-not (niwa-read-restriction-test--read restored outside))))
            (cl-remf sidecar :source-text-policy)
            (should (niwa-read-restriction-test--read
                     (plist-get (niwa-session-codec-deserialize sidecar workspace) :session)
                     outside))))
      (delete-directory parent t))))

(ert-deftest niwa-read-restriction-workspace-and-skills-stay-read-only ()
  (niwa-read-restriction-test--require-bubblewrap)
  (let* ((root (make-temp-file "niwa-restricted-write-" t))
         (workspace (niwa-workspace--create :root root))
         (ordinary (niwa-session--create :workspace workspace))
         (restricted (niwa-session--create :workspace workspace :source-text-p t)))
    (unwind-protect
        (dolist (name '("plain" ".niwa/skills/skill"))
          (let ((path (niwa-read-restriction-test--write (file-name-concat root name))))
            (should (= (plist-get (niwa-read-restriction-test--run
                                   restricted "printf restricted > \"$1\"" path)
                                  :exit-code)
                       1))
            (should (niwa-read-restriction-test--read restricted path))
            (should (= (plist-get (niwa-read-restriction-test--run
                                   ordinary "printf ordinary > \"$1\"" path)
                                  :exit-code)
                       0))
            (with-temp-buffer
              (insert-file-contents path)
              (should (equal (buffer-string) "ordinary")))))
      (delete-directory root t))))

(provide 'test-niwa-read-restriction)
;;; test-niwa-read-restriction.el ends here
