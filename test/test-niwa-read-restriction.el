;;; test-niwa-read-restriction.el --- Restricted Bash tests -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the child filesystem through real Bubblewrap launches.

;;; Code:

(require 'niwa-execution)
(require 'json)
(require 'niwa-read-restriction)
(require 'niwa-sandbox)
(require 'niwa-session-codec)
(require 'niwa-session-fork)
(require 'niwa-structs)
(require 'niwa-system)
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
  "Skip with the reason if the restricted child backend is unavailable."
  (let ((probe (niwa-sandbox-read-restriction-probe)))
    (unless (plist-get probe :available) (ert-skip (plist-get probe :reason)))))

(ert-deftest niwa-read-restriction-hides-forge-paths-inside-workspace ()
  (niwa-read-restriction-test--require-bubblewrap)
  (let* ((root (make-temp-file "niwa-restricted-forge-" t))
         (niwa-dispatcher-inbox-directory (file-name-concat root "inbox"))
         (config (file-name-concat root "gateway-config.json"))
         (niwa-read-restriction-gateway-config-files (list config))
         (workspace (niwa-workspace--create :root root))
         (session (niwa-session--create :workspace workspace :source-text-p t)))
    (unwind-protect
        (let* ((control (niwa-read-restriction-test--write (file-name-concat root "readme")))
               (pat (niwa-read-restriction-test--write (file-name-concat root "pat")))
               (app-key (niwa-read-restriction-test--write (file-name-concat root "app.pem")))
               (private (niwa-read-restriction-test--write (file-name-concat root "forge/private")))
               (socket (file-name-concat root "forge/forge.sock"))
               (model (niwa-read-restriction-test--write (file-name-concat root "model/model.sock")))
               (token (niwa-read-restriction-test--write (file-name-concat root "model/poll-token")))
               (key (niwa-read-restriction-test--write (file-name-concat root "model/model-key")))
               (alias (file-name-concat root "pat-alias")))
          (make-symbolic-link pat alias)
          (dolist (name '("inbox" "dispatcher" "grants" "grants-status"))
            (make-directory (file-name-concat root name)))
          (with-temp-file config
            (insert (json-serialize
                     `((sources . [((token_file . ,token))])
                       (broker . ((socket . ,model)
                                  (model_key_file . ,key)
                                  (forge . ((socket . ,socket)
                                            (pat_file . ,alias)
                                            (app_key_file . ,app-key)))))))))
          (let ((policy (niwa-read-restriction-paths session)))
            (should (equal control (niwa-read-restriction-check-path control policy)))
            (should (niwa-read-restriction-test--read session control))
            (dolist (path (list pat app-key private))
              (should (file-readable-p path))
              (should-error (niwa-read-restriction-check-path path policy))
              (should-not (niwa-read-restriction-test--read session path))))
          (delete-file config)
          (with-temp-file (file-name-concat niwa-dispatcher-inbox-directory "gateway.json")
            (insert (json-serialize `((broker . ((socket . ,model) (forge_socket . ,socket)))))))
          (let* ((niwa-read-restriction-gateway-config-files nil)
                 (policy (niwa-read-restriction-paths session)))
            (should (equal control (niwa-read-restriction-check-path control policy)))
            (should (niwa-read-restriction-test--read session control))
            (should-error (niwa-read-restriction-check-path private policy))
            (should-not (niwa-read-restriction-test--read session private))))
      (delete-directory root t))))

(niwa-deftest niwa-execution-run-one-shot/restricted (:before-each (niwa-read-restriction-test--require-bubblewrap))
  ,test
  (test)
  :doc "reads the current workspace but not another workspace"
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
      (delete-directory parent t)))
  :doc "cannot connect to a pre-existing Unix socket despite seeing its inode"
  (let* ((root (make-temp-file "niwa-restricted-socket-" t))
         (workspace (niwa-workspace--create :root root))
         (restricted (niwa-session--create :workspace workspace :source-text-p t))
         (socket (file-name-concat root "test.sock"))
         (script (concat "test -S \"$1\" || exit 3; python3 -c "
                         "'import socket, sys; socket.socket(socket.AF_UNIX).connect(sys.argv[1])' \"$1\""))
         server)
    (unwind-protect
        (progn
          (setq server (make-network-process :name "niwa-restricted-test-server" :family 'local
                                             :service socket :server t :noquery t
                                             :log (lambda (_ client _message) (delete-process client))))
          (with-temp-buffer
            (should (= 0 (call-process "bash" nil t nil "-c" script "test" socket))))
          (let ((result (niwa-read-restriction-test--run restricted script socket)))
            (should (= 1 (plist-get result :exit-code)))
            (should (string-search "PermissionError" (plist-get result :output)))))
      (when server (delete-process server))
      (delete-directory root t)))
  :doc "hides both broker stores and the advertised socket inside readable roots"
  (let* ((root (make-temp-file "niwa-restricted-broker-" t))
         (niwa-dispatcher-inbox-directory (file-name-concat root "inbox"))
         (workspace (niwa-workspace--create :root root))
         (restricted (niwa-session--create :workspace workspace :source-text-p t))
         (socket (file-name-concat root "model.sock"))
         server)
    (unwind-protect
        (progn
          (setq server (make-network-process :name "niwa-broker-test-server" :family 'local
                                             :service socket :server t :noquery t))
          (make-directory niwa-dispatcher-inbox-directory)
          (make-directory (file-name-concat root "dispatcher"))
          (with-temp-file (file-name-concat niwa-dispatcher-inbox-directory "gateway.json")
            (insert (json-serialize `((broker . ((socket . ,socket)))))))
          (let* ((grant (niwa-read-restriction-test--write (file-name-concat root "grants/one.json")))
                 (status (niwa-read-restriction-test--write (file-name-concat root "grants-status/one.json")))
                 (control (niwa-read-restriction-test--write (file-name-concat root "control")))
                 (policy (niwa-read-restriction-paths restricted))
                 (script "cat \"$1\" && ! cat \"$2\" && ! cat \"$3\" && ! test -S \"$4\""))
            (should (file-exists-p grant))
            (should (file-exists-p status))
            (should (zerop (call-process "bash" nil nil nil "-c" "test -S \"$1\"" "test" socket)))
            (should (equal control (niwa-read-restriction-check-path control policy)))
            (dolist (path (list grant status socket))
              (should-error (niwa-read-restriction-check-path path policy)))
            (let ((result (niwa-read-restriction-test--run restricted script control grant status socket)))
              (should (string-search "control\n" (plist-get result :output)))
              (should (zerop (plist-get result :exit-code))))))
      (when server (delete-process server))
      (delete-directory root t)))
  :doc "clears the host environment and gives private writable scratch"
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
      (delete-directory root t)))
  :doc "never falls back to direct execution after losing Bubblewrap"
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
      (delete-directory area t)))
  :doc "reads its own files and skills but not sibling state"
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
          (dolist (name '(".niwa/shared/note" ".niwa/sessions/sibling/file"))
            (let ((path (niwa-read-restriction-test--write (file-name-concat root name))))
              (should (niwa-read-restriction-test--read ordinary path))
              (should-not (niwa-read-restriction-test--read restricted path)))))
      (delete-directory root t)))
  :doc "reads workspace and configured global memory without write access"
  (let* ((parent (make-temp-file "niwa-restricted-memory-" t))
         (root (file-name-concat parent "workspace"))
         (home (file-name-concat parent "home"))
         (niwa-user-dir (file-name-concat home ".niwa"))
         (niwa-memory-dirs (list (file-name-concat niwa-user-dir "memory")
                                 (file-name-concat home ".agents/memory")
                                 (file-name-concat home "custom/context")))
         (workspace (niwa-workspace--create :root root))
         (ordinary (niwa-session--create :workspace workspace))
         (restricted (niwa-session--create :workspace workspace :source-text-p t))
         (process-environment (copy-sequence process-environment)))
    (unwind-protect
        (progn
          (setenv "HOME" home)
          (dolist (dir (append (list (file-name-concat root ".niwa/memory")
                                     (file-name-concat root ".agents/memory"))
                               niwa-memory-dirs))
            (let ((path (niwa-read-restriction-test--write (file-name-concat dir "note"))))
              (should (niwa-read-restriction-test--read restricted path))
              (should (= (plist-get (niwa-read-restriction-test--run
                                     restricted "printf changed > \"$1\"" path)
                                    :exit-code)
                         1))
              (should (niwa-read-restriction-test--read restricted path))))
          (dolist (name '(".niwa/shared/note" ".niwa/sessions/other" ".niwa/credentials"
                          ".agents/private" "custom/private" ".authinfo"))
            (let ((path (niwa-read-restriction-test--write (file-name-concat home name))))
              (should (niwa-read-restriction-test--read ordinary path))
              (should-not (niwa-read-restriction-test--read restricted path)))))
      (delete-directory parent t)))
  :doc "keeps masked paths and their aliases unreadable under approved roots"
  (let* ((parent (make-temp-file "niwa-restricted-policy-" t))
         (root (file-name-concat parent "workspace"))
         (extra (file-name-concat parent "extra"))
         (niwa-user-dir (file-name-concat extra ".niwa"))
         (niwa-memory-dirs (list (file-name-concat niwa-user-dir "memory")))
         (state (file-name-concat extra ".local/state"))
         (auth-sources (list (file-name-concat extra "auth-source.txt")))
         (niwa-dispatcher-inbox-directory (file-name-concat extra "inbox"))
         (niwa-read-restriction-host-denials (list (file-name-concat extra "private")
                                                 (file-name-concat extra ".niwa/memory/private")))
         (workspace (niwa-workspace--create :root root))
         (ordinary (niwa-session--create :workspace workspace))
         (restricted (niwa-session--create :workspace workspace :source-text-p t))
         (process-environment (copy-sequence process-environment)))
    (unwind-protect
        (progn
          (make-directory root)
          (setenv "HOME" extra)
          (setenv "XDG_STATE_HOME" state)
          (let* ((path (niwa-read-restriction-test--write (file-name-concat extra "readme")))
                 (files (mapcar
                         (lambda (name)
                           (niwa-read-restriction-test--write (file-name-concat extra name)))
                         '("private/file" ".authinfo.local" "auth-source.txt"
                           ".codex/auth.json" ".claude/login" ".niwa/memory/private"
                           ".niwa/lobbies.eld" "inbox/new/entry" "dispatcher/thread/file"
                           ".config/git/key"
                           ".config/niwa-gateway/token" ".local/state/niwa/notices/notice"))))
            (should (niwa-read-restriction-test--read ordinary path))
            (should-not (niwa-read-restriction-test--read restricted path))
            (let ((niwa-read-restriction-workspace-roots (list (list root extra))))
              ;; Exercise exact masks, not the ancestor fallback for missing paths.
              (dolist (denial (remove (file-name-concat extra ".config/niwa-gateway/config.json")
                                      (plist-get (niwa-read-restriction-paths restricted) :denials)))
                (when (and (file-in-directory-p denial extra) (not (file-exists-p denial)))
                  (make-directory denial t)))
              (should (niwa-read-restriction-test--read restricted path))
              (dolist (denied files)
                (let ((alias (file-name-concat root "link")))
                  (make-symbolic-link denied alias t)
                  (dolist (path (list denied alias))
                    (should (niwa-read-restriction-test--read ordinary path))
                    (should-not (niwa-read-restriction-test--read restricted path))))))))
      (delete-directory parent t)))
  :doc "denies configured gateway and forge credentials outside gateway state"
  (let* ((parent (make-temp-file "niwa-restricted-gateway-" t))
         (root (file-name-concat parent "project"))
         (config (file-name-concat parent "config"))
         (gateway (file-name-concat config "niwa-gateway/config.json"))
         (token (file-name-concat root "token"))
         (sibling (file-name-concat root "sibling-token"))
         (alias (file-name-concat root "link"))
         (pat (file-name-concat root "pat"))
         (key (file-name-concat root "app.pem"))
         (key-alias (file-name-concat root "app-link"))
         (openai (file-name-concat root "openai.key"))
         (bot (file-name-concat root "gitlab-bot"))
         (apply (file-name-concat root "gitlab-apply"))
         (apply-alias (file-name-concat root "apply-link"))
         (workspace (niwa-workspace--create :root root))
         (restricted (niwa-session--create :workspace workspace :source-text-p t))
         (ordinary (niwa-session--create :workspace workspace))
         (process-environment (copy-sequence process-environment)))
    (unwind-protect
        (progn
          (setenv "XDG_CONFIG_HOME" config)
          (dolist (path (list token sibling pat key openai bot apply))
            (niwa-read-restriction-test--write path)
            (should (niwa-read-restriction-test--read restricted path)))
          (make-symbolic-link token alias)
          (make-symbolic-link key key-alias)
          (make-symbolic-link apply apply-alias)
          (make-directory (file-name-directory gateway) t)
          (with-temp-file gateway
            (insert (json-serialize
                     `((sources . [((token_file . ,alias)) ((token_file . ,sibling))])
                       (broker . ((socket . ,(file-name-concat config "model.sock"))
                                  (openai_key_file . ,openai)
                                  (forge . ((socket . ,(file-name-concat config "forge/forge.sock"))
                                            (pat_file . ,pat) (app_key_file . ,key-alias)
                                            (instances
                                             . ((git.example.org
                                                 . ((token_file . ,bot)
                                                    (apply_token_files
                                                     . ((group/sub/project . ,apply-alias)))))))))))))))
          (let ((policy (niwa-read-restriction-paths restricted)))
            (dolist (path (list token alias sibling pat key key-alias openai bot apply apply-alias))
              (should-error (niwa-read-restriction-check-path path policy))
              (should-not (niwa-read-restriction-test--read restricted path))
              (should (niwa-read-restriction-test--read ordinary path))))
          (should (niwa-read-restriction-test--read
                   restricted (niwa-read-restriction-test--write (file-name-concat root "readme"))))
          (dolist (forge '("\"forge\":{\"pat_file\":\"relative\"}"
                           "\"forge\":{\"app_key_file\":{}}"
                           "\"forge\":{\"instances\":[]}"
                           "\"forge\":{\"instances\":{\"a\":{\"apply_token_files\":{\"g/p\":{}}}}}"
                           "\"Forge\":{}"
                           "\"forge\":{},\"forge\":{}"))
            (with-temp-file gateway
              (insert (format "{\"sources\":[{\"token_file\":%s}],\"broker\":{\"socket\":%s,\"model_key_file\":%s,%s}}"
                              (json-serialize alias)
                              (json-serialize (file-name-concat config "model.sock"))
                              (json-serialize (file-name-concat config "model.key")) forge)))
            (should-error (niwa-read-restriction-paths restricted)))
          (write-region "{}" nil gateway nil 'silent)
          (let ((result (niwa-sandbox-prepare '("true") root (list root) nil nil 'required nil nil nil restricted)))
            (should (eq 'refused (plist-get result :state)))
            (should (string-search "credential path" (plist-get result :error)))))
      (delete-directory parent t)))
  :doc "reads approved project files, skills and memory but not private state"
  (let* ((parent (make-temp-file "niwa-restricted-project-" t))
         (root (file-name-concat parent "project"))
         (extra (file-name-concat parent "extra"))
         (workspace (niwa-workspace--create :root root))
         (ordinary (niwa-session--create :workspace workspace))
         (restricted (niwa-session--create :workspace workspace :source-text-p t)))
    (unwind-protect
        (progn
          (make-directory root)
          (let* ((plain (niwa-read-restriction-test--write (file-name-concat extra "readme")))
                 (niwa-read-restriction-workspace-roots
                  (list (list root extra (file-name-concat extra ".niwa/shared")))))
            (make-directory (file-name-concat extra ".niwa"))
            (should (niwa-read-restriction-test--read restricted plain))
            (dolist (name '(".niwa/memory/topic" ".niwa/skills/skill" ".agents/memory/topic"))
              (should (niwa-read-restriction-test--read
                       restricted (niwa-read-restriction-test--write (file-name-concat extra name)))))
            (dolist (name '(".niwa/shared/note" ".niwa/sessions/other" ".niwa/private"))
              (let ((path (niwa-read-restriction-test--write (file-name-concat extra name))))
                (should (niwa-read-restriction-test--read ordinary path))
                (should-not (niwa-read-restriction-test--read restricted path))))))
      (delete-directory parent t)))
  :doc "keeps workspace files and skills read-only"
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

(niwa-deftest niwa-sandbox-prepare/restricted (:before-each (niwa-read-restriction-test--require-bubblewrap))
  ,test
  (test)
  :doc "fails closed when the guard cannot be applied"
  (let* ((root (make-temp-file "niwa-restricted-no-guard-" t))
         (workspace (niwa-workspace--create :root root))
         (restricted (niwa-session--create :workspace workspace :source-text-p t))
         (niwa-sandbox--landlock-script (file-name-concat root "guard.py")))
    (unwind-protect
        (progn
          (write-region "raise SystemExit('guard unavailable')\n"
                        nil niwa-sandbox--landlock-script nil 'silent)
          (let ((result (niwa-sandbox-prepare '("true") root (list root) nil nil 'off nil nil nil restricted)))
            (should (eq 'refused (plist-get result :state)))
            (should (string-search "guard unavailable" (plist-get result :error)))
            (should-not (plist-get result :command))))
      (delete-directory root t)))
  :doc "does not expose late denied files or shared notes to a running child"
  (let* ((root (make-temp-file "niwa-restricted-late-" t))
         (workspace (niwa-workspace--create :root root))
         (restricted (niwa-session--create :workspace workspace :source-text-p t))
         (denied (file-name-concat root "cache/late/credential"))
         (allowed (file-name-concat root "allowed"))
         (memory (file-name-concat root ".niwa/memory/topic"))
         (shared (file-name-concat root ".niwa/shared/note"))
         (niwa-read-restriction-host-denials (list denied))
         child)
    (unwind-protect
        (with-temp-buffer
          (make-directory (file-name-concat root "cache"))
          (niwa-read-restriction-test--write allowed)
          (niwa-read-restriction-test--write memory)
          (let* ((default-directory (file-name-as-directory root))
                 (command (list "bash" "-c"
                                (concat "printf 'ready\\n'; read -r go || exit 2; "
                                        "cat -- \"$1\" \"$2\" || exit 3; shift 2; "
                                        "for path; do if cat -- \"$path\" 2>/dev/null; then exit 1; fi; done")
                                "bash-test" allowed memory denied shared))
                 (preparation (niwa-sandbox-prepare command root (list root)
                                                    nil nil 'required nil nil nil restricted))
                 (deadline (+ (float-time) 5)))
            (should (eq (plist-get preparation :state) 'confined))
            (setq child (make-process :name "niwa-restricted-late-test" :buffer (current-buffer)
                                      :command (plist-get preparation :command)
                                      :connection-type 'pipe :sentinel #'ignore :noquery t))
            (while (and (process-live-p child) (< (float-time) deadline)
                        (not (string-search "ready\n" (buffer-string))))
              (accept-process-output child 0.05))
            (should (string-search "ready\n" (buffer-string)))
            (dolist (path (list denied shared))
              (should-not (file-exists-p path))
              (niwa-read-restriction-test--write path))
            (process-send-string child "go\n")
            (while (and (process-live-p child) (< (float-time) deadline))
              (accept-process-output child 0.05))
            (should (eq (process-status child) 'exit))
            (should (= (process-exit-status child) 0))))
      (when (and child (process-live-p child)) (delete-process child))
      (delete-directory root t))))

(niwa-deftest niwa-read-restriction--clear (:before-each (niwa-read-restriction-test--require-bubblewrap))
  ,test
  (test)
  :doc "only accepts an owner card in an interactive session"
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

(niwa-deftest niwa-session-codec-deserialize/restricted (:before-each (niwa-read-restriction-test--require-bubblewrap))
  ,test
  (test)
  :doc "persists the policy and treats malformed stamps as restricted"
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

(provide 'test-niwa-read-restriction)
;;; test-niwa-read-restriction.el ends here
