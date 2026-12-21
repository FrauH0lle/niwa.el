;;; test-niwa-github-onboarding.el --- Owner GitHub connect -*- lexical-binding: t; -*-

;;; Commentary:

;; Each repository has its own binding, checkout and connection.  The binding
;; record holds no credential, selection accepts only choices the helper
;; verified and checks out in one step beside existing workspace files, a path
;; that is taken is never replaced, and only an owner link whose token matches
;; reaches the helper.

;;; Code:

(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name)) "helpers"))
(require 'ert)
(require 'cl-lib)
(require 'niwa-collaboration)
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-invitation)
(require 'niwa-connector-settings)
(require 'niwa-github-onboarding)
(require 'niwa-workspace-inbox)
(require 'niwa-workspace-writer)

(defmacro niwa-github-test--with-workspace (replies &rest body)
  "Run BODY with a temporary workspace.
Helper calls consume REPLIES in order and are recorded in `requests'."
  (declare (indent 1) (debug t))
  `(let* ((root (file-name-as-directory (make-temp-file "niwa-gh-" t)))
          (workspace (niwa-workspace--create :type 'project :root root :id "gh-test"))
          (niwa-github-onboarding--flows (make-hash-table :test #'equal))
          (niwa-github-onboarding--timers (make-hash-table :test #'equal))
          (niwa-github-onboarding--selections (make-hash-table :test #'equal))
          (niwa-github-onboarding--renewals (make-hash-table :test #'equal))
          (niwa-github-onboarding--resuming (make-hash-table :test #'equal))
          (niwa-github-onboarding-app-directory "/run/niwa-github")
          (replies ,replies)
          (requests nil)
          (result nil))
     (unwind-protect
         (cl-letf (((symbol-function 'niwa-github-onboarding--run)
                    (lambda (request callback)
                      (push request requests)
                      (funcall callback (pop replies)))))
           (cl-flet ((act (frame) (niwa-github-onboarding-act workspace frame (lambda (r) (setq result r)))))
             ,@body))
       (maphash (lambda (_ timer) (cancel-timer timer)) niwa-github-onboarding--timers)
       (delete-directory root t))))

(defconst niwa-github-test--choices
  '[(:installation_id 42 :account "acme" :repository_id 400 :full_name "acme/widget" :private t)
    (:installation_id 42 :account "acme" :repository_id 501 :full_name "acme/gadget" :private nil)])

(defconst niwa-github-test--verified
  `(:ok t :status "ok" :user (:id 11 :login "tester") :choices ,niwa-github-test--choices))

(defun niwa-github-test--bound (id name)
  "Return the helper's bind reply for repository ID named NAME."
  `(:ok t :installation_id 42 :gaps [] :repository (:id ,id :full_name ,name :private t)
    :bot (:login "garden[bot]" :id 91)))

(defconst niwa-github-test--head (make-string 40 ?a))

(defun niwa-github-test--verify (workspace)
  "Give WORKSPACE a verified flow offering both repositories."
  (puthash (niwa-workspace-state-dir workspace)
           (list :user '(:id 11 :login "tester") :expires (+ (float-time) 600)
                 :choices niwa-github-test--choices)
           niwa-github-onboarding--flows))

(defun niwa-github-test--bind (workspace &optional id checked-out)
  "Store a verified binding of repository ID (default 400) for WORKSPACE.
With CHECKED-OUT the record also says it is checked out."
  (let ((id (or id 400)))
    (niwa-github-onboarding--write
     workspace (append (list :version 1 :github_user '(:id 11 :login "tester") :installation_id 42
                             :repository (list :id id :full_name (if (= id 400) "acme/widget" "acme/gadget"))
                             :bot '(:login "garden[bot]" :id 91) :bind_id (format "b%d" id))
                       (when checked-out (list :checkout (list :status "ready" :head niwa-github-test--head)))))))

(defun niwa-github-test--first-row (workspace)
  "Return the first projected GitHub row for WORKSPACE."
  (aref (plist-get (niwa-github-onboarding--status workspace) :rows) 0))

(defun niwa-github-test--frame (workspace id action &rest extra)
  "Return the targeted ACTION frame for repository ID with its current generation in WORKSPACE."
  (append (list :action action :repository id
                :generation (plist-get (niwa-github-onboarding--read workspace id) :bind_id))
          extra))

(defun niwa-github-test--git (directory &rest args)
  "Run git ARGS in DIRECTORY and return its trimmed output."
  (with-temp-buffer
    (let ((default-directory (file-name-as-directory directory)))
      (unless (zerop (apply #'process-file "git" nil t nil "-c" "user.name=t" "-c" "user.email=t@example.com" args))
        (error "Git %S failed: %s" args (buffer-string)))
      (string-trim (buffer-string)))))

(defun niwa-github-test--checkout (path origin)
  "Make PATH a Git checkout with one commit and the remote ORIGIN."
  (make-directory path t)
  (niwa-github-test--git path "init" "-q" "-b" "main")
  (with-temp-file (file-name-concat path "a.txt") (insert "one"))
  (niwa-github-test--git path "add" "-A")
  (niwa-github-test--git path "commit" "-q" "-m" "one")
  (niwa-github-test--git path "remote" "add" "origin" origin))

(ert-deftest niwa-github-onboarding-one-click-binds-and-checks-out-each-verified-choice ()
  (niwa-github-test--with-workspace
      (list '(:ok t :device_code "dev123" :user_code "ABCD-1234" :verification_uri "https://github.com/login/device"
              :expires_in 900 :interval 0 :install_url "https://github.com/apps/garden/installations/new")
            niwa-github-test--verified
            (niwa-github-test--bound 400 "acme/widget") (list :ok t :path "x" :head niwa-github-test--head)
            (niwa-github-test--bound 501 "acme/gadget") (list :ok t :path "x" :head niwa-github-test--head))
    (act '(:action "begin"))
    (should (equal (plist-get result :userCode) "ABCD-1234"))
    (should-not (string-match-p "dev123" (prin1-to-string result)))
    (act '(:action "poll"))
    (should (equal (plist-get (plist-get result :verified) :user) '(:id 11 :login "tester")))
    (should (= 2 (length (plist-get (plist-get result :verified) :choices))))
    (should-not (niwa-github-onboarding-binding workspace 400))
    ;; A pair the helper did not verify is refused before any helper call.
    (act '(:action "select" :installation 42 :repository 999))
    (should (eq (plist-get result :ok) :json-false))
    (should (= 4 (length replies)))
    ;; One selection binds and checks out in one step: no directory is asked for.
    (act '(:action "select" :installation 42 :repository 400))
    (should (equal (mapcar (lambda (r) (plist-get r :op)) (reverse requests)) '("begin" "poll" "bind" "clone")))
    (should (equal (plist-get (car requests) :destination) (file-name-concat (directory-file-name root) "github-400")))
    (should (equal (plist-get (car requests) :binding) '(:installation_id 42 :repository_id 400 :full_name "acme/widget")))
    (let ((row (aref (plist-get result :rows) 0))
          (binding (niwa-github-onboarding-binding workspace 400))
          (file (niwa-github-onboarding--file workspace 400)))
      (should (equal (plist-get row :checkout) "github-400"))
      (should (equal (plist-get row :generation) (plist-get (niwa-github-onboarding--read workspace 400) :bind_id)))
      (should (equal (plist-get binding :user-id) 11))
      (should (equal (plist-get binding :bot-login) "garden[bot]"))
      (should (equal (plist-get (plist-get binding :checkout) :head) niwa-github-test--head))
      (should (= #o600 (file-modes file)))
      (should (string-suffix-p "state/github-onboarding/400/binding.json" file))
      (should-not (string-match-p "token\\|secret\\|key" (with-temp-buffer (insert-file-contents file) (buffer-string)))))
    ;; A second repository of the same installation is independent: its own record, folder and connection.
    (niwa-github-test--verify workspace)
    (act '(:action "select" :installation 42 :repository 400))
    (should (string-match-p "already connected" (plist-get result :error)))
    (should (equal (mapcar (lambda (c) (plist-get c :repository_id))
                           (plist-get (plist-get (niwa-github-onboarding--status workspace) :verified) :choices))
                   '(501)))
    (act '(:action "select" :installation 42 :repository 501))
    (should (equal (plist-get (car requests) :destination) (file-name-concat (directory-file-name root) "github-501")))
    (should (equal (mapcar (lambda (row) (list (plist-get row :id) (plist-get row :checkout)))
                           (plist-get result :rows))
                   '((400 "github-400") (501 "github-501"))))
    (should-not (equal (plist-get (niwa-github-onboarding--read workspace 400) :bind_id)
                       (plist-get (niwa-github-onboarding--read workspace 501) :bind_id)))))

(niwa-deftest niwa-github-onboarding--status/large-installation ()
  (niwa-github-test--with-workspace nil
    (let ((choices (vconcat (cl-loop for id from 1 to 10000 collect
                                     (list :installation_id 42 :account "acme" :repository_id id
                                           :full_name (format "acme/repository-%05d" id) :private t)))))
      (should (> (string-bytes (json-serialize choices)) 1048576))
      (setq replies (list (list :ok t :status "ok" :user '(:login "tester" :id 11) :choices choices)
                          (niwa-github-test--bound 10000 "acme/repository-10000")
                          (list :ok t :head niwa-github-test--head)))
      (puthash (niwa-workspace-state-dir workspace)
               (list :device-code "code" :expires (+ (float-time) 60) :next 0) niwa-github-onboarding--flows)
      (act '(:action "poll"))
      (should (< (string-bytes (json-serialize result :false-object :json-false)) 1048576))
      (should (= 100 (plist-get (plist-get result :verified) :pages)))
      (act '(:action "status" :page 99))
      (should (< (string-bytes (json-serialize result :false-object :json-false)) 1048576))
      (should (= 10000 (plist-get (aref (plist-get (plist-get result :verified) :choices) 99) :repository_id)))
      (act '(:action "select" :installation 42 :repository 10000))
      (should (equal "github-10000" (plist-get (aref (plist-get result :rows) 0) :checkout))))))

(ert-deftest niwa-github-onboarding-checks-out-beside-existing-workspace-files ()
  (niwa-github-test--with-workspace
      (list (niwa-github-test--bound 400 "acme/widget") (list :ok t :path "x" :head niwa-github-test--head))
    ;; A populated workspace, with its own AGENTS.md and state, is not a reason to refuse or to move anything.
    (with-temp-file (file-name-concat root "AGENTS.md") (insert "mine"))
    (make-directory (file-name-concat root ".niwa" "state") t)
    (niwa-github-test--verify workspace)
    (act '(:action "select" :installation 42 :repository 400))
    (should (equal (plist-get (car requests) :destination) (file-name-concat (directory-file-name root) "github-400")))
    (should (equal (with-temp-buffer (insert-file-contents (file-name-concat root "AGENTS.md")) (buffer-string)) "mine"))
    (should (file-directory-p (file-name-concat root ".niwa" "state")))))

(ert-deftest niwa-github-onboarding-never-takes-an-occupied-or-symbolic-destination ()
  (dolist (kind '(empty-directory symlink dangling-symlink file other-checkout symlinked-root))
    (niwa-github-test--with-workspace (list (niwa-github-test--bound 400 "acme/widget"))
      (let ((path (file-name-concat root "github-400")) (real root) outside)
        (pcase kind
          ('empty-directory (make-directory path))
          ('symlink (setq outside (make-temp-file "niwa-gh-out-" t)) (make-symbolic-link outside path))
          ('dangling-symlink (make-symbolic-link "/nonexistent/niwa-gh" path))
          ('file (with-temp-file path (insert "mine")))
          ('other-checkout (niwa-github-test--checkout path "https://github.com/acme/other.git"))
          ('symlinked-root
           (let ((link (concat (directory-file-name root) "-link")))
             (make-symbolic-link root link)
             (setq outside link root (file-name-as-directory link)
                   workspace (niwa-workspace--create :type 'project :root root :id "gh-test")))))
        (unwind-protect
            (progn
              (niwa-github-test--verify workspace)
              (act '(:action "select" :installation 42 :repository 400))
              ;; Only the bind call happened; the destination was reported and left alone.
              (should (equal (mapcar (lambda (r) (plist-get r :op)) requests) '("bind")))
              (should (eq (plist-get result :ok) :json-false))
              (should-not (plist-get (niwa-github-onboarding-binding workspace 400) :checkout))
              (pcase kind
                ('empty-directory (should (equal (directory-files path nil "\\`[^.]") nil)))
                ('file (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string)) "mine")))
                ('other-checkout (should (file-exists-p (file-name-concat path "a.txt"))))))
          (when (eq kind 'symlinked-root) (delete-file outside) (setq root real))
          (when (eq kind 'symlink) (delete-file path) (delete-directory outside t)))))))

(ert-deftest niwa-github-onboarding-retry-checkout-preserves-an-existing-exact-checkout ()
  (niwa-github-test--with-workspace
      (list (niwa-github-test--bound 400 "acme/widget") '(:ok :json-false :error "GitHub onboarding failed")
            (list :ok t :path "x" :head niwa-github-test--head))
    (niwa-github-test--verify workspace)
    ;; An interrupted clone leaves the binding with no checkout and a retry on its row.
    (act '(:action "select" :installation 42 :repository 400))
    (should (eq (plist-get result :ok) :json-false))
    (let ((row (niwa-github-test--first-row workspace)))
      (should (equal (plist-get row :repository) "acme/widget"))
      (should-not (plist-get row :checkout)))
    (act (niwa-github-test--frame workspace 400 "clone"))
    (should (equal (plist-get (car requests) :op) "clone"))
    (should (equal (plist-get (aref (plist-get result :rows) 0) :checkout) "github-400"))
    ;; Once checked out there is nothing to retry.
    (act (niwa-github-test--frame workspace 400 "clone"))
    (should (string-match-p "already checked out" (plist-get result :error))))
  ;; A checkout that is exactly this repository is reused read-only: local edits stay.
  (niwa-github-test--with-workspace nil
    (let ((path (file-name-concat root "github-400")))
      (niwa-github-test--checkout path "https://github.com/acme/widget.git")
      (with-temp-file (file-name-concat path "a.txt") (insert "edited"))
      (niwa-github-test--bind workspace)
      (act (niwa-github-test--frame workspace 400 "clone"))
      (should-not requests)
      (should (equal (plist-get (plist-get (niwa-github-onboarding-binding workspace 400) :checkout) :head)
                     (niwa-github-test--git path "rev-parse" "HEAD")))
      (should (equal (with-temp-buffer (insert-file-contents (file-name-concat path "a.txt")) (buffer-string)) "edited"))))
  ;; Another repository, or an unborn one, at that path is reported and never reset or replaced.
  (dolist (origin '("https://github.com/acme/other.git" nil))
    (niwa-github-test--with-workspace nil
      (let ((path (file-name-concat root "github-400")))
        (if origin (niwa-github-test--checkout path origin)
          (make-directory path) (niwa-github-test--git path "init" "-q" "-b" "main"))
        (niwa-github-test--bind workspace)
        (act (niwa-github-test--frame workspace 400 "clone"))
        (should-not requests)
        (should (string-match-p "not a checkout of acme/widget" (plist-get result :error)))
        (should-not (plist-get (niwa-github-onboarding-binding workspace 400) :checkout))))))

(ert-deftest niwa-github-onboarding-gaps-and-unknown-actions-bind-nothing ()
  (niwa-github-test--with-workspace
      (list '(:ok t :installation_id 42 :gaps ["contents"]))
    (niwa-github-test--verify workspace)
    (act '(:action "select" :installation 42 :repository 400))
    (should (equal (plist-get result :status) "gaps"))
    (should-not (niwa-github-onboarding-binding workspace 400))
    (act '(:action "explode"))
    (should (eq (plist-get result :ok) :json-false))))

(ert-deftest niwa-github-onboarding-refuses-to-take-over-a-manual-connection-name ()
  (niwa-github-test--with-workspace (list (niwa-github-test--bound 400 "acme/widget"))
    (cl-letf (((symbol-function 'niwa-connections--names) (lambda (_w) '("github-400")))
              ((symbol-function 'niwa-connections--snapshot) (lambda (&rest _) (cons "rev" (make-hash-table :test #'equal)))))
      (niwa-github-test--verify workspace)
      (act '(:action "select" :installation 42 :repository 400))
      (should (string-match-p "not made by GitHub connect" (plist-get result :error)))
      (should-not requests)
      (should-not (niwa-github-onboarding-binding workspace 400)))))

(ert-deftest niwa-github-onboarding-unreadable-record-blocks-a-new-binding ()
  (niwa-github-test--with-workspace nil
    (make-directory (niwa-github-onboarding--directory workspace 400) t)
    (with-temp-file (niwa-github-onboarding--file workspace 400) (insert "{broken"))
    (niwa-github-test--verify workspace)
    (act '(:action "select" :installation 42 :repository 400))
    (should (string-match-p "unreadable" (plist-get result :error)))
    (should-not requests)
    (should (equal (plist-get (niwa-github-onboarding--status workspace) :rows) []))))

(defmacro niwa-github-test--held (&rest body)
  "Run BODY with helper calls held; `release' answers the oldest one."
  (declare (indent 0) (debug t))
  `(let (held)
     (cl-letf (((symbol-function 'niwa-github-onboarding--run)
                (lambda (request callback) (setq held (append held (list (cons request callback)))))))
       (cl-flet ((release (reply) (funcall (cdr (pop held)) reply)))
         ,@body))))

(niwa-deftest niwa-github-onboarding--run-flow/replaced-by-failed-begin ()
  (dolist (action '("begin" "poll"))
    (niwa-github-test--with-workspace nil
      (niwa-github-test--held
        (let ((key (niwa-workspace-state-dir workspace)))
          (puthash key (list :device-code "old" :expires (+ (float-time) 60) :next 0) niwa-github-onboarding--flows)
          (act (list :action action))
          (act '(:action "begin"))
          (setq held (reverse held))
          (release '(:ok :json-false :error "Verification failed"))
          (should (equal (plist-get result :error) "Verification failed"))
          (release (if (equal action "begin") '(:ok t :device_code "old" :expires_in 60 :interval 5)
                     niwa-github-test--verified))
          (should (string-match-p "Another verification" (plist-get result :error)))
          (should-not (gethash key niwa-github-onboarding--flows)))))))

(ert-deftest niwa-github-onboarding-the-latest-selection-wins-whatever-order-the-helper-answers ()
  (dolist (order '(oldest-first newest-first))
    (niwa-github-test--with-workspace nil
      (niwa-github-test--held
        (niwa-github-test--verify workspace)
        (let ((select '(:action "select" :installation 42 :repository 400)) older newer)
          (niwa-github-onboarding-act workspace select (lambda (r) (setq older r)))
          (niwa-github-onboarding-act workspace select (lambda (r) (setq newer r)))
          (when (eq order 'newest-first) (setq held (reverse held)))
          (release (niwa-github-test--bound 400 "acme/widget"))
          (release (niwa-github-test--bound 400 "acme/widget"))
          (release (list :ok t :path "x" :head niwa-github-test--head))
          ;; Whichever answer arrives first, only the newer selection binds.
          (should (niwa-github-onboarding-binding workspace 400))
          (should (eq (plist-get older :ok) :json-false))
          (should (string-match-p "Another selection" (plist-get older :error))))))))

(ert-deftest niwa-github-onboarding-late-clone-after-disconnect-records-nothing ()
  (niwa-github-test--with-workspace nil
    (let ((answer (list :ok t :path "x" :head niwa-github-test--head)))
      (niwa-github-test--bind workspace)
      (niwa-github-test--held
        (act (niwa-github-test--frame workspace 400 "clone"))
        (act (niwa-github-test--frame workspace 400 "disconnect"))
        (release answer)
        (should (eq (plist-get result :ok) :json-false))
        (should-not (niwa-github-onboarding-binding workspace 400))
        ;; A binding made since is not given the old clone either.
        (niwa-github-test--bind workspace)
        (act (niwa-github-test--frame workspace 400 "clone"))
        (niwa-github-onboarding--write workspace (plist-put (niwa-github-onboarding--read workspace 400) :bind_id "new"))
        (release answer)
        (should (eq (plist-get result :ok) :json-false))
        (should-not (plist-get (niwa-github-onboarding-binding workspace 400) :checkout))))))

(ert-deftest niwa-github-onboarding-actions-for-a-replaced-or-missing-binding-are-refused ()
  (niwa-github-test--with-workspace nil
    (niwa-github-test--bind workspace 400 t)
    (dolist (action '("pause" "resume" "watch" "disconnect" "clone"))
      (act (list :action action :repository 400 :generation "old"))
      (should (string-match-p "changed" (plist-get result :error)))
      (act (list :action action :repository 999 :generation "b400"))
      (should (string-match-p "no longer connected" (plist-get result :error))))
    (should (niwa-github-onboarding-binding workspace 400))
    (should-not requests)))

(ert-deftest niwa-github-onboarding-watch-waits-for-renewal-and-failure-is-visible ()
  (niwa-github-test--with-workspace
      (list '(:ok :json-false :error "GitHub request failed: HTTP 403") '(:ok t) '(:ok t))
    (let* (created bound changes
           (niwa-connector-status-changed-functions (list (lambda (ws) (push ws changes)))))
      (cl-letf (((symbol-function 'niwa-connections--browser-connectors) (lambda () [(:name "github" :schema "s")]))
                ((symbol-function 'niwa-connections--browser-action)
                 (lambda (_w frame reply) (push frame created) (setq bound niwa-connections--bind-id)
                   (funcall reply '(:ok t)))))
        (niwa-github-test--bind workspace 400 t)
        (act (niwa-github-test--frame workspace 400 "watch"))
        (should (eq (plist-get result :ok) :json-false))
        (should-not created)
        (should (equal changes (list workspace)))
        (should (zerop (hash-table-count niwa-github-onboarding--timers)))
        (let ((renewal (plist-get (niwa-github-test--first-row workspace) :renewal)))
          (should (eq (plist-get renewal :ok) :json-false))
          (should (string-match-p "403" (plist-get renewal :error))))
        (act (niwa-github-test--frame workspace 400 "watch" :accept "digest"))
        (let ((frame (car created)))
          (should (equal (plist-get frame :name) "github-400"))
          (should (equal (plist-get frame :accept) "digest"))
          (should (equal (gethash "allow_users" (plist-get frame :values)) [11]))
          (should (equal (gethash "repository" (plist-get frame :values)) "acme/widget"))
          ;; Onboarded replies need approval; the watcher is never given write access.
          (should (equal (gethash "reply_permission" (gethash "outbox" (plist-get frame :values))) "reviewed")))
        ;; The connection records the generation it was accepted for.
        (should (equal bound "b400"))
        (should (= 1 (hash-table-count niwa-github-onboarding--timers)))
        (should (eq (plist-get (gethash (niwa-github-onboarding--key workspace 400) niwa-github-onboarding--renewals) :ok) t))
        ;; Watching needs the checkout.
        (niwa-github-test--bind workspace 501)
        (act (niwa-github-test--frame workspace 501 "watch"))
        (should (string-match-p "Check out" (plist-get result :error)))))))

(ert-deftest niwa-github-onboarding-watch-after-reauthorisation-resumes-the-paused-connection ()
  (niwa-github-test--with-workspace (list '(:ok t) '(:ok t))
    (let (frames enabled (saved '(:ok t)))
      (cl-letf (((symbol-function 'niwa-connections--browser-connectors) (lambda () [(:name "github" :schema "s")]))
                ((symbol-function 'niwa-connections--names) (lambda (_w) '("github-400")))
                ((symbol-function 'niwa-connections--snapshot)
                 (lambda (&rest _) (let ((config (make-hash-table :test #'equal)))
                                     (puthash "bind_id" "older" config) (cons "rev1" config))))
                ((symbol-function 'niwa-connections--set-enabled)
                 (lambda (_w connection flag &rest _) (push (list connection flag) enabled)))
                ((symbol-function 'niwa-connections--browser-action)
                 (lambda (_w frame reply) (push frame frames) (funcall reply saved))))
        (niwa-github-test--bind workspace 400 t)
        ;; A review the owner has not accepted leaves the connection paused.
        (setq saved '(:ok :json-false :accept (:digest "d")))
        (act (niwa-github-test--frame workspace 400 "watch"))
        (should-not enabled)
        (setq saved '(:ok t))
        (act (niwa-github-test--frame workspace 400 "watch" :accept "d"))
        (let ((frame (car frames)))
          (should (equal (plist-get frame :action) "save"))
          (should (equal (plist-get frame :rev) "rev1"))
          (should-not (plist-get frame :connector))
          (should (equal (gethash "allow_users" (plist-get frame :values)) [11])))
        (should (equal enabled '(("github-400" t))))
        (should (= 1 (hash-table-count niwa-github-onboarding--timers)))))))

(ert-deftest niwa-github-onboarding-late-renewal-after-disconnect-restarts-nothing ()
  (niwa-github-test--with-workspace nil
    (let (created enabled)
      (cl-letf (((symbol-function 'niwa-connections--browser-connectors) (lambda () [(:name "github" :schema "s")]))
                ((symbol-function 'niwa-connections--names) (lambda (_w) '("github-400")))
                ((symbol-function 'niwa-connections--instance) #'ignore)
                ((symbol-function 'niwa-connections--snapshot)
                 (lambda (&rest _) (let ((config (make-hash-table :test #'equal)))
                                     (puthash "bind_id" "older" config) (cons "rev" config))))
                ((symbol-function 'niwa-connections--set-enabled)
                 (lambda (_w _c flag &rest _) (push flag enabled)))
                ((symbol-function 'niwa-connections--browser-action)
                 (lambda (_w frame reply) (push frame created) (funcall reply '(:ok t)))))
        (niwa-github-test--held
          (niwa-github-test--bind workspace 400 t)
          (act (niwa-github-test--frame workspace 400 "watch"))
          (act (niwa-github-test--frame workspace 400 "disconnect"))
          (setq enabled nil)
          (release '(:ok t))
          (should (eq (plist-get result :ok) :json-false))
          (should-not created)
          (should-not enabled)
          (should (zerop (hash-table-count niwa-github-onboarding--timers)))
          ;; A timer renewal that lands after the disconnect records nothing either.
          (niwa-github-test--bind workspace 400 t)
          (niwa-github-onboarding-renew workspace 400)
          (act (niwa-github-test--frame workspace 400 "disconnect"))
          (release '(:ok t))
          (should-not (gethash (niwa-github-onboarding--key workspace 400) niwa-github-onboarding--renewals)))))))

(defmacro niwa-github-test--with-connections (names &rest body)
  "Run BODY with NAMES as connections that GitHub connect made, recording lifecycle calls.
`calls' collects (CONNECTION ENABLED BINDING-STILL-THERE) per `set-enabled' and
`stale' makes it signal a stale revision."
  (declare (indent 1) (debug t))
  `(let (calls stale)
     (cl-letf (((symbol-function 'niwa-connections--names) (lambda (_w) ,names))
               ((symbol-function 'niwa-connections--instance) #'ignore)
               ((symbol-function 'niwa-connections--status) (lambda (&rest _) "Watching"))
               ((symbol-function 'niwa-connections--snapshot)
                (lambda (_w connection)
                  (let ((config (make-hash-table :test #'equal)))
                    (puthash "bind_id" (format "b%d" (niwa-github-onboarding--id connection)) config)
                    (puthash "enabled" (not (member (list connection nil) (mapcar #'butlast calls))) config)
                    (cons (format "rev-%d" (length calls)) config))))
               ((symbol-function 'niwa-connections--set-enabled)
                (lambda (_w connection flag &rest _)
                  (when stale (signal 'niwa-connections-stale nil))
                  (push (list connection flag
                              (and (niwa-github-onboarding-binding workspace (niwa-github-onboarding--id connection)) t))
                        calls))))
       ,@body)))

(ert-deftest niwa-github-onboarding-disconnect-pauses-only-its-watcher-before-forgetting ()
  (niwa-github-test--with-workspace nil
    (niwa-github-test--with-connections '("github-400" "github-501")
      (niwa-github-test--bind workspace 400 t)
      (niwa-github-test--bind workspace 501 t)
      (niwa-github-onboarding--arm workspace 400)
      (niwa-github-onboarding--arm workspace 501)
      (act (niwa-github-test--frame workspace 400 "disconnect"))
      ;; The watcher stopped while the binding still existed, then only that binding went.
      (should (equal calls '(("github-400" nil t))))
      (should-not (niwa-github-onboarding-binding workspace 400))
      (should (niwa-github-onboarding-binding workspace 501))
      (should (plist-get result :remains))
      (should (equal (mapcar (lambda (row) (plist-get row :id)) (plist-get result :rows)) '(501)))
      ;; B keeps renewing; A's renewal and checkout record are gone.
      (should (gethash (niwa-github-onboarding--key workspace 501) niwa-github-onboarding--timers))
      (should-not (gethash (niwa-github-onboarding--key workspace 400) niwa-github-onboarding--timers))
      (should-not (file-exists-p (niwa-github-onboarding--directory workspace 400))))))

(ert-deftest niwa-github-onboarding-disconnect-reports-a-failed-stop-and-keeps-the-binding ()
  (niwa-github-test--with-workspace nil
    (niwa-github-test--with-connections '("github-400")
      (setq stale t)
      (niwa-github-test--bind workspace 400 t)
      (niwa-github-onboarding--arm workspace 400)
      (act (niwa-github-test--frame workspace 400 "disconnect"))
      (should (eq (plist-get result :ok) :json-false))
      (should (string-match-p "Could not pause" (plist-get result :error)))
      (should-not (plist-get result :remains))
      ;; Nothing was forgotten: the owner can retry, and renewal keeps running.
      (should (niwa-github-onboarding-binding workspace 400))
      (should (= 1 (hash-table-count niwa-github-onboarding--timers))))))

(ert-deftest niwa-github-onboarding-pause-and-resume-act-on-one-connection ()
  (niwa-github-test--with-workspace (list '(:ok :json-false :error "GitHub request failed: HTTP 403") '(:ok t))
    (niwa-github-test--with-connections '("github-400" "github-501")
      (niwa-github-test--bind workspace 400 t)
      (niwa-github-test--bind workspace 501 t)
      (niwa-github-onboarding--arm workspace 400)
      (niwa-github-onboarding--arm workspace 501)
      (act (niwa-github-test--frame workspace 400 "pause" :rev "rev-0"))
      (should (equal calls '(("github-400" nil t))))
      ;; Pausing stops renewal but keeps the binding; the other repository is untouched.
      (should-not (gethash (niwa-github-onboarding--key workspace 400) niwa-github-onboarding--timers))
      (should (gethash (niwa-github-onboarding--key workspace 501) niwa-github-onboarding--timers))
      (should (niwa-github-onboarding-binding workspace 400))
      ;; A failed renewal leaves it paused and never enables it.
      (act (niwa-github-test--frame workspace 400 "resume" :rev "rev-1"))
      (should (string-match-p "403" (plist-get result :error)))
      (should (equal calls '(("github-400" nil t))))
      (should-not (gethash (niwa-github-onboarding--key workspace 400) niwa-github-onboarding--timers))
      ;; Renewal first, then the same connection is enabled and renewal runs again.
      (act (niwa-github-test--frame workspace 400 "resume" :rev "rev-1"))
      (should (equal (mapcar (lambda (r) (plist-get r :op)) (reverse requests)) '("renew" "renew")))
      (should (equal (car calls) '("github-400" t t)))
      (should (gethash (niwa-github-onboarding--key workspace 400) niwa-github-onboarding--timers)))))

(ert-deftest niwa-github-onboarding-resume-is-refused-once-the-binding-is-gone ()
  (niwa-github-test--with-workspace nil
    (let ((config (make-hash-table :test #'equal)))
      (puthash "bind_id" "b400" config)
      ;; The connection was accepted for generation b400, but the binding is gone or was replaced.
      (cl-letf (((symbol-function 'niwa-connections--snapshot) (lambda (&rest _) (cons "rev" config)))
                ((symbol-function 'niwa-workspace-writer-require) #'ignore))
        (should (niwa-connections--binding-lost-p workspace "github-400" config))
        (should-error (niwa-connections--set-enabled workspace "github-400" t) :type 'user-error)
        (niwa-github-test--bind workspace)
        (should-not (niwa-connections--binding-lost-p workspace "github-400" config))
        (niwa-github-onboarding--write workspace (plist-put (niwa-github-onboarding--read workspace 400) :bind_id "other"))
        (should (niwa-connections--binding-lost-p workspace "github-400" config))
        ;; A connection made by hand records no generation and is never blocked.
        (should-not (niwa-connections--binding-lost-p workspace "github-400" (make-hash-table :test #'equal)))))))

(defconst niwa-github-test--source
  (expand-file-name ".." (file-name-directory (or load-file-name buffer-file-name)))
  "Root of the checkout under test.")

(defun niwa-github-test--connection-file (workspace connection &optional bind-id enabled)
  "Write CONNECTION's file in WORKSPACE, recording BIND-ID when given."
  (let ((file (niwa-connections--file workspace connection)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      (insert (json-serialize (append (list :connector "github" :enabled (if (eq enabled :paused) :false t)
                                            :values (let ((values (make-hash-table :test #'equal)))
                                                      (puthash "repository" "acme/widget" values)
                                                      values))
                                      (when bind-id (list :bind_id bind-id))))))))

(defmacro niwa-github-test--with-installed-connection (state &rest body)
  "Run BODY with the real GitHub connector and a connection of repository 400.
STATE is nil for an accepted, watching connection or `:paused'.  `syncs' collects
the names the connection lifecycle started; renewals are answered from the
workspace's replies."
  (declare (indent 1) (debug t))
  `(niwa-github-test--with-workspace (list '(:ok t) '(:ok t) '(:ok t))
     (let ((niwa-user-dir (file-name-as-directory (make-temp-file "niwa-user-" t))) syncs)
       (unwind-protect
           (cl-letf (((symbol-function 'niwa-workspace-writer-require) #'ignore)
                     ((symbol-function 'niwa-connector-stop)
                      (lambda (_w _name &optional done) (when done (funcall done))))
                     ((symbol-function 'niwa-connections--sync) (lambda (_w name) (push name syncs))))
             (niwa-connector-install (expand-file-name "connectors/github" niwa-github-test--source))
             (niwa-github-test--bind workspace 400 t)
             (niwa-github-test--connection-file workspace "github-400" "b400" ,state)
             ,@body)
         (delete-directory niwa-user-dir t)))))

(defun niwa-github-test--enabled (workspace connection)
  "Return the saved enabled flag of CONNECTION in WORKSPACE."
  (gethash "enabled" (cdr (niwa-connections--snapshot workspace connection))))

(defun niwa-github-test--connections-action (workspace connection label)
  "Press LABEL in CONNECTION's row of the Emacs Connections list for WORKSPACE."
  (with-temp-buffer
    (cl-letf (((symbol-function 'niwa-connections) #'ignore))
      (niwa-connections--row workspace connection)
      (goto-char (point-min))
      (search-forward label)
      (push-button (1- (point))))))

(ert-deftest niwa-github-onboarding-generic-pause-and-resume-use-the-repository-lifecycle ()
  (niwa-github-test--with-installed-connection nil
    (let ((rev (car (niwa-connections--snapshot workspace "github-400")))
          (frame (lambda (action)
                   (list :name "github-400" :action action
                         :rev (car (niwa-connections--snapshot workspace "github-400"))))))
      (niwa-github-onboarding--arm workspace 400)
      ;; The browser connection sheet's Pause stops renewal too.
      (let (reply)
        (niwa-connections--browser-action workspace (funcall frame "pause") (lambda (r) (setq reply r)))
        (should (eq t (plist-get reply :ok))))
      (should (eq :false (niwa-github-test--enabled workspace "github-400")))
      (should-not (gethash (niwa-github-onboarding--key workspace 400) niwa-github-onboarding--timers))
      ;; Resume resolves the repository from the connection, renews, enables, then arms.
      (let (reply)
        (niwa-connections--browser-action workspace (funcall frame "resume") (lambda (r) (setq reply r)))
        (should (eq t (plist-get reply :ok)))
        (should (equal (plist-get (car requests) :binding)
                       '(:installation_id 42 :repository_id 400 :full_name "acme/widget")))
        (should (eq t (niwa-github-test--enabled workspace "github-400")))
        (should (gethash (niwa-github-onboarding--key workspace 400) niwa-github-onboarding--timers)))
      ;; The Emacs list takes the same path: Pause stops renewal.
      (niwa-github-test--connections-action workspace "github-400" "Pause")
      (should (eq :false (niwa-github-test--enabled workspace "github-400")))
      (should-not (gethash (niwa-github-onboarding--key workspace 400) niwa-github-onboarding--timers))
      ;; Resume from Emacs renews first and then arms.
      (setq requests nil)
      (niwa-github-test--connections-action workspace "github-400" "Resume")
      (should (equal (mapcar (lambda (r) (plist-get r :op)) requests) '("renew")))
      (should (eq t (niwa-github-test--enabled workspace "github-400")))
      (should (gethash (niwa-github-onboarding--key workspace 400) niwa-github-onboarding--timers))
      (ignore rev))))

(ert-deftest niwa-github-onboarding-delayed-emacs-resume-refreshes-in-place ()
  (niwa-github-test--with-installed-connection :paused
    (let ((other (generate-new-buffer " *niwa-other*")) held)
      (unwind-protect
          (save-window-excursion
            (cl-letf (((symbol-function 'niwa-github-onboarding--run)
                       (lambda (request callback) (push request requests) (setq held callback))))
              (niwa-connections workspace)
              (let ((list (get-buffer "*niwa connections*")))
                (with-current-buffer list
                  (goto-char (point-min))
                  (search-forward "Resume")
                  (push-button (1- (point))))
                (should (equal (mapcar (lambda (r) (plist-get r :op)) requests) '("renew")))
                ;; The renewal is slow; the user moves on to another buffer.
                (switch-to-buffer other)
                (funcall held '(:ok t))
                ;; Finishing neither takes the window back nor renews a second time.
                (should (eq (window-buffer (selected-window)) other))
                (should (equal (mapcar (lambda (r) (plist-get r :op)) requests) '("renew")))
                (should (eq t (niwa-github-test--enabled workspace "github-400")))
                (with-current-buffer list
                  (should (string-match-p "Pause" (buffer-string)))
                  (should-not (string-match-p "Resume" (buffer-string)))))))
        (kill-buffer other)
        (when-let* ((list (get-buffer "*niwa connections*"))) (kill-buffer list))))))

(ert-deftest niwa-github-onboarding-resume-mints-one-token-and-only-when-needed ()
  (niwa-github-test--with-installed-connection nil
    (let ((frame (lambda (&rest rest)
                   (append (list :name "github-400" :action "resume"
                                 :rev (car (niwa-connections--snapshot workspace "github-400")))
                           rest)))
          reply)
      ;; Already watching: refused before any token is minted.
      (niwa-connections--browser-action workspace (funcall frame) (lambda (r) (setq reply r)))
      (should-not (eq t (plist-get reply :ok)))
      (should-not requests)
      ;; The repository panel's Resume needs a revision.
      (niwa-github-test--connection-file workspace "github-400" "b400" :paused)
      (niwa-github-onboarding-act workspace (niwa-github-test--frame workspace 400 "resume")
                                  (lambda (r) (setq reply r)))
      (should (string-match-p "Reload" (plist-get reply :error)))
      (should-not requests)
      ;; A second Resume while the first still renews does not renew again.
      (let ((rev (car (niwa-connections--snapshot workspace "github-400"))) held)
        (cl-letf (((symbol-function 'niwa-github-onboarding--run)
                   (lambda (request callback) (push request requests) (setq held callback))))
          (niwa-github-onboarding-resume-connection workspace "github-400" rev #'ignore)
          (should-error (niwa-github-onboarding-resume-connection workspace "github-400" rev #'ignore)
                        :type 'user-error)
          (should (equal (mapcar (lambda (r) (plist-get r :op)) requests) '("renew")))
          (funcall held '(:ok t))
          (should (eq t (niwa-github-test--enabled workspace "github-400"))))))))

(ert-deftest niwa-github-onboarding-resume-refuses-a-stale-revision-before-renewing ()
  (niwa-github-test--with-installed-connection :paused
    (should-error (niwa-github-onboarding-resume-connection workspace "github-400" "old" #'ignore)
                  :type 'user-error)
    (should-not requests)))

(ert-deftest niwa-github-onboarding-resume-flag-clears-when-renewal-cannot-start ()
  (niwa-github-test--with-installed-connection :paused
    (let ((rev (car (niwa-connections--snapshot workspace "github-400"))))
      (cl-letf (((symbol-function 'niwa-github-onboarding-renew)
                 (lambda (&rest _) (signal 'file-missing '("Searching for program" "helper")))))
        (should-error (niwa-github-onboarding-resume-connection workspace "github-400" rev #'ignore)
                      :type 'file-missing))
      (should (zerop (hash-table-count niwa-github-onboarding--resuming)))
      ;; It can be tried again.
      (niwa-github-onboarding-resume-connection workspace "github-400" rev #'ignore)
      (should (eq t (niwa-github-test--enabled workspace "github-400"))))))

(ert-deftest niwa-github-onboarding-run-ends-when-the-helper-cannot-start-or-loses-its-buffer ()
  (let ((niwa-github-onboarding-command '("/nonexistent/niwa-helper")) replies)
    (niwa-github-onboarding--run '(:op "renew") (lambda (r) (push r replies)))
    (should (= 1 (length replies)))
    (should (eq :json-false (plist-get (car replies) :ok)))
    (should-not (cl-some (lambda (b) (string-prefix-p " *niwa-github" (buffer-name b))) (buffer-list))))
  (let ((niwa-github-onboarding-command '("sleep" "30")) replies)
    (niwa-github-onboarding--run '(:op "renew") (lambda (r) (push r replies)))
    (let ((process (get-process "niwa-github-onboarding")))
      (should process)
      (kill-buffer (process-buffer process))
      (with-timeout (5 nil) (while (null replies) (accept-process-output nil 0.05))))
    (should (= 1 (length replies)))
    (should (eq :json-false (plist-get (car replies) :ok)))))

(ert-deftest niwa-github-onboarding-rejected-resume-arms-no-renewal ()
  (niwa-github-test--with-installed-connection :paused
    ;; The connection belongs to an older binding: the renewal works, but enabling is refused.
    (niwa-github-test--connection-file workspace "github-400" "older" :paused)
    (let (reply)
      (niwa-connections--browser-action
       workspace (list :name "github-400" :action "resume"
                       :rev (car (niwa-connections--snapshot workspace "github-400")))
       (lambda (r) (setq reply r)))
      (should (equal (mapcar (lambda (r) (plist-get r :op)) requests) '("renew")))
      (should-not (eq t (plist-get reply :ok)))
      (should (eq :false (niwa-github-test--enabled workspace "github-400")))
      (should (zerop (hash-table-count niwa-github-onboarding--timers)))
      (should-not (gethash (niwa-github-onboarding--key workspace 400) niwa-github-onboarding--renewals)))))

(niwa-deftest niwa-github-onboarding--status/shared-settings-snapshot (:quiet t)
  (niwa-github-test--with-installed-connection :paused
    (niwa-github-test--bind workspace 501 t)
    (niwa-github-test--connection-file workspace "github-501" "b501" :paused)
    (let ((read-all (symbol-function 'niwa-workspace-inbox--settings-read-all)) (reads 0))
      (cl-letf (((symbol-function 'niwa-workspace-inbox--settings-read-all)
                 (lambda (ws) (cl-incf reads) (funcall read-all ws))))
        (should (= 2 (length (plist-get (niwa-github-onboarding--status workspace) :rows))))
        (should (= 1 reads))))))

(niwa-deftest niwa-github-onboarding--begin/failed-recheck ()
  (niwa-github-test--with-workspace (list '(:ok :json-false :error "Verification unavailable"))
    (niwa-github-test--verify workspace)
    (act '(:action "begin"))
    (should (equal "Verification unavailable" (plist-get result :error)))
    (act '(:action "status"))
    (should-not (plist-get result :verified))))

(niwa-deftest niwa-github-onboarding--row/paused-policy-change (:quiet t)
  (niwa-github-test--with-installed-connection :paused
    (let* ((name "github-400")
           (config (cdr (niwa-connections--snapshot workspace name)))
           (values (gethash "values" config))
           (package (niwa-connector-read-package (niwa-connector--installed-root "github")))
           admission
           (niwa-connector-status-changed-functions
            (list (lambda (ws) (setq admission (plist-get (niwa-github-test--first-row ws) :admission))))))
      (puthash "allow_users" [15] values)
      (niwa-connections--save workspace name config (niwa-connections--form-effective package values) #'ignore)
      (should (equal "Allowed account IDs: 15" admission)))))

(niwa-deftest niwa-github-onboarding--row/accepted-admission-and-live-reads (:quiet t)
  (niwa-github-test--with-installed-connection nil
    (let* ((name "github-400")
           (package (niwa-connector-read-package (niwa-connector--installed-root "github")))
           (values (json-parse-string
                    "{\"repository\":\"acme/widget\",\"allow_users\":[11,12],\"block_users\":[12],\"allow_collaborators\":true}"))
           (process (make-pipe-process :name "niwa-watch-test" :noquery t))
           (instance (make-niwa-connector--instance :workspace workspace :phase 'configured :process process :package package
                                                    :configuration (json-parse-string "{\"ok\":true,\"can_read\":true}")))
           (niwa-connector--instances (make-hash-table :test #'equal))
           changes
           (niwa-connector-status-changed-functions (list (lambda (ws) (push ws changes)))))
      (unwind-protect
          (progn
            (niwa-workspace-inbox-commit-settings workspace name (niwa-connections--form-effective package values))
            (puthash (niwa-connector--key workspace name) instance niwa-connector--instances)
            (should (eq :json-false (plist-get (niwa-github-test--first-row workspace) :watching)))
            (niwa-connector--dispatch instance process "{\"type\":\"poll_health\",\"ok\":null}")
            (let ((row (niwa-github-test--first-row workspace)))
              (should (eq :json-false (plist-get row :watching)))
              (should (equal "No feeds enabled" (plist-get row :status))))
            (niwa-connector--dispatch instance process "{\"type\":\"poll_health\",\"ok\":true}")
            (let ((row (niwa-github-test--first-row workspace)))
              (should (eq t (plist-get row :watching)))
              (should (equal (plist-get row :admission)
                             "Allowed account IDs: 11, 12; also verified collaborators; blocked IDs (always excluded): 12")))
            (niwa-connector--dispatch instance process "{\"type\":\"poll_health\",\"ok\":false}")
            (let ((row (niwa-github-test--first-row workspace)))
              (should (eq :json-false (plist-get row :watching)))
              (should (string-prefix-p "Last poll failed" (plist-get row :status))))
            (niwa-connector--dispatch instance process "{\"type\":\"poll_health\",\"ok\":true}")
            (should (eq t (plist-get (niwa-github-test--first-row workspace) :watching)))
            (should (equal changes (make-list 4 workspace)))
            (delete-process process)
            (let ((row (niwa-github-test--first-row workspace)))
              (should (eq t (plist-get row :enabled)))
              (should (eq :json-false (plist-get row :watching)))
              (should (equal "Reconnecting" (plist-get row :status)))))
        (when (process-live-p process) (delete-process process))))))

(ert-deftest niwa-github-onboarding-row-offers-watching-for-a-retained-connection ()
  (niwa-github-test--with-installed-connection :paused
    ;; The connection was accepted for the binding it has.
    (let ((row (niwa-github-test--first-row workspace)))
      (should (stringp (plist-get row :rev)))
      (should (equal (plist-get row :status) "Paused")))
    ;; After a disconnect and a new connect the old connection is only retained: no revision to
    ;; resume at, and watching needs the owner's review again.
    (niwa-github-onboarding--write workspace (plist-put (niwa-github-onboarding--read workspace 400) :bind_id "new"))
    (let ((row (niwa-github-test--first-row workspace)))
      (should-not (plist-get row :rev))
      (should-not (eq t (plist-get row :watching)))
      (should (equal (plist-get row :status) "Not watching"))
      (should (equal (plist-get row :generation) "new")))))

(ert-deftest niwa-github-onboarding-target-revalidates-the-checkout ()
  (niwa-github-test--with-workspace nil
    (let ((path (file-name-concat root "github-400")))
      (niwa-github-test--bind workspace 400 t)
      (niwa-github-test--connection-file workspace "github-400" "b400")
      ;; The saved checkout flag alone is not enough.
      (should-error (niwa-github-onboarding-target workspace "github-400") :type 'user-error)
      (niwa-github-test--checkout path "https://github.com/acme/widget.git")
      (should (equal (plist-get (niwa-github-onboarding-target workspace "github-400") :repository) "acme/widget"))
      ;; Another repository behind the same folder is refused for launch and staging.
      (niwa-github-test--git path "remote" "set-url" "origin" "https://github.com/acme/gadget.git")
      (should-error (niwa-github-onboarding-target workspace "github-400") :type 'user-error)
      (niwa-github-test--git path "remote" "set-url" "origin" "https://github.com/acme/widget")
      (should (niwa-github-onboarding-target workspace "github-400"))
      ;; A folder that is not itself a Git top level is refused too.
      (delete-directory (file-name-concat path ".git") t)
      (should-error (niwa-github-onboarding-target workspace "github-400") :type 'user-error))))

(ert-deftest niwa-github-onboarding-target-signals-for-a-lost-managed-binding ()
  (niwa-github-test--with-workspace nil
    (let ((path (file-name-concat root "github-400")))
      (niwa-github-test--checkout path "https://github.com/acme/widget.git")
      (niwa-github-test--bind workspace 400 t)
      (niwa-github-test--connection-file workspace "github-400" "b400")
      (should (niwa-github-onboarding-target workspace "github-400"))
      ;; A replaced or deleted binding must not send the task to the workspace root.
      (niwa-github-onboarding--write workspace (plist-put (niwa-github-onboarding--read workspace 400) :bind_id "other"))
      (should-error (niwa-github-onboarding-target workspace "github-400") :type 'user-error)
      (delete-file (niwa-github-onboarding--file workspace 400))
      (should-error (niwa-github-onboarding-target workspace "github-400") :type 'user-error)
      ;; Connections that were never onboarded keep their ordinary behavior.
      (niwa-github-test--connection-file workspace "github-400")
      (should-not (niwa-github-onboarding-target workspace "github-400"))
      (niwa-github-test--connection-file workspace "other" "b400")
      (should-not (niwa-github-onboarding-target workspace "other"))
      (should-not (niwa-github-onboarding-target workspace "absent")))))

(ert-deftest niwa-github-onboarding-connector-gets-the-publish-helper-environment ()
  (niwa-github-test--with-workspace nil
    (let* ((niwa-user-dir (file-name-as-directory (make-temp-file "niwa-user-" t)))
           (niwa-github-onboarding-command
            (list "env" "NIWA_GITHUB_APP_CLIENT_ID=client" "NIWA_GITHUB_APP_KEY=/nonexistent/key.pem"
                  "python3" "-B" (expand-file-name "connectors/github/connector/onboarding.py"
                                                   niwa-github-test--source)))
           (other (niwa-connector-read-package
                   (expand-file-name "test/fixtures/recording-connector" niwa-github-test--source)))
           (start (lambda (package connection)
                    (let (seen log)
                      (cl-letf (((symbol-function 'make-process)
                                 (lambda (&rest args)
                                   (setq seen process-environment
                                         log (with-current-buffer (get-buffer (plist-get args :name)) (buffer-string)))
                                   (error "Stop"))))
                        (niwa-connector-start workspace connection package (make-hash-table :test #'equal) #'ignore))
                      (cons seen log)))))
      (unwind-protect
          (progn
            (niwa-connector-install (expand-file-name "connectors/github" niwa-github-test--source))
            (let ((github (niwa-connector-read-package (niwa-connector--installed-root "github"))))
              ;; Nothing is added before the owner has bound a repository.
              (niwa-github-test--connection-file workspace "github-400" "b400")
              (should-not (cl-find "NIWA_GITHUB_PUBLISH_COMMAND" (car (funcall start github "github-400"))
                                   :test #'string-prefix-p))
              (niwa-github-test--bind workspace 400 t)
              (niwa-github-test--bind workspace 501 t)
              (niwa-github-test--connection-file workspace "github-501" "b501")
              (niwa-github-test--connection-file workspace "other" "b400")
              (should-not (niwa-github-onboarding--connector-environment workspace "other" github))
              ;; A package that is not the installed GitHub connector gets nothing, whatever the
              ;; connection is called.
              (should-not (niwa-github-onboarding--connector-environment workspace "github-400" other))
              ;; A connection whose accepted generation is not the binding's, or that records none
              ;; (installed by hand), never gets a binding, whatever its name.
              (niwa-github-test--connection-file workspace "github-400" "older")
              (should-not (niwa-github-onboarding--connector-environment workspace "github-400" github))
              (niwa-github-test--connection-file workspace "github-400")
              (should-not (niwa-github-onboarding--connector-environment workspace "github-400" github))
              (niwa-github-test--connection-file workspace "github-400" "b400")
              ;; Each connection is given only its own binding file.
              (let* ((process-environment (car (funcall start github "github-400")))
                     (command (json-parse-string (getenv "NIWA_GITHUB_PUBLISH_COMMAND") :array-type 'list))
                     (reply (json-serialize
                             '(:type "reply" :send_id "s" :body "x"
                               :destination "https://api.github.com/repos/other/repo/issues/1/comments"))))
                (should (equal (getenv "NIWA_GITHUB_BINDING") (niwa-github-onboarding--file workspace 400)))
                (should (equal (car (last command))
                               (expand-file-name "connectors/github/connector/publish.py"
                                                 niwa-github-test--source)))
                ;; The approved reply reaches publish.py's reply path, which refuses another
                ;; repository before any token is minted.
                (with-temp-buffer
                  (should (zerop (apply #'call-process-region reply nil (car command) nil t nil
                                        (cdr command))))
                  (should (equal (json-parse-string (buffer-string) :object-type 'plist)
                                 '(:state "not_sent" :error "Not a reply to the bound repository")))))
              (let ((process-environment (car (funcall start github "github-501"))))
                (should (equal (getenv "NIWA_GITHUB_BINDING") (niwa-github-onboarding--file workspace 501))))
              ;; A failing environment function is named in the connection's log, and the
              ;; connector still starts without its variables.
              (let ((niwa-connector-environment-functions
                     (list (lambda (&rest _) (error "Broken hook")))))
                (let ((result (funcall start github "github-400")))
                  (should (string-match-p "Environment function .* failed: Broken hook" (cdr result)))
                  (should-not (cl-find "NIWA_GITHUB_PUBLISH_COMMAND" (car result) :test #'string-prefix-p))))))
        (delete-directory niwa-user-dir t)))))

(ert-deftest niwa-github-onboarding-restart-renews-only-bound-watched-managed-repositories ()
  (niwa-github-test--with-workspace (list '(:ok t) '(:ok t))
    (niwa-github-onboarding-resume workspace)
    (should-not requests)
    (niwa-github-test--bind workspace 400 t)
    (niwa-github-test--bind workspace 501 t)
    (niwa-github-test--bind workspace 502 t)
    ;; 400 is watched, 501 is paused, 502 has a connection made by hand under its name.
    (niwa-github-test--connection-file workspace "github-400" "b400")
    (niwa-github-test--connection-file workspace "github-501" "b501" :paused)
    (niwa-github-test--connection-file workspace "github-502")
    (niwa-github-onboarding-resume workspace)
    (should (= 1 (length requests)))
    (should (equal (plist-get (car requests) :op) "renew"))
    (should (equal (plist-get (plist-get (car requests) :binding) :repository_id) 400))
    (should (equal (plist-get (car requests) :directory) "/run/niwa-github"))
    (should (= 1 (hash-table-count niwa-github-onboarding--timers)))
    (niwa-github-onboarding-resume workspace)
    ;; Never a second timer.
    (should (= 1 (hash-table-count niwa-github-onboarding--timers)))))

(ert-deftest niwa-github-onboarding-helper-plumbing-and-failures ()
  (let ((niwa-github-onboarding-command nil) reply)
    (niwa-github-onboarding--run '(:op "begin") (lambda (r) (setq reply r)))
    (should (eq (plist-get reply :ok) :json-false)))
  (let ((niwa-github-onboarding-command
         (list "python3" "-I" "-c" "import json,sys; print(json.dumps(dict(ok=True,echo=json.load(sys.stdin)['op'])))"))
        reply)
    (niwa-github-onboarding--run '(:op "begin") (lambda (r) (setq reply r)))
    (with-timeout (10 (ert-fail "helper did not answer")) (while (null reply) (accept-process-output nil 0.05)))
    (should (equal (plist-get reply :echo) "begin")))
  (let ((niwa-github-onboarding-command (list "python3" "-I" "-c" "print('not json')")) reply)
    (niwa-github-onboarding--run '(:op "begin") (lambda (r) (setq reply r)))
    (with-timeout (10 (ert-fail "helper did not answer")) (while (null reply) (accept-process-output nil 0.05)))
    (should (eq (plist-get reply :ok) :json-false))))

(ert-deftest niwa-github-onboarding-lobby-frame-splits-host-and-workspace-owner ()
  (let (sent acted)
    (cl-letf (((symbol-function 'niwa-collaboration--guest)
               (let ((guests (list 'host (list :owner t :peer 'host) 'workspace (list :owner t :peer 'workspace)
                                   'guest (list :writable t :peer 'guest))))
                 (lambda (_l peer) (plist-get guests peer))))
              ((symbol-function 'niwa-collaboration-host-authority-p) (lambda (_l guest) (eq (plist-get guest :peer) 'host)))
              ((symbol-function 'niwa-collaboration--peer-credentials) (lambda (_l _p) '(nil "tok")))
              ((symbol-function 'niwa-collaboration--owner-token-proved-p)
               (lambda (_l _p frame) (equal (plist-get frame :ownerToken) "tok")))
              ((symbol-function 'niwa-collaboration--request-id-p) #'stringp)
              ((symbol-function 'niwa-collaboration--send-guarded) (lambda (_l _p frame) (push frame sent)))
              ((symbol-function 'niwa-github-onboarding-act)
               (lambda (workspace frame reply)
                 (push (cons workspace (plist-get frame :action)) acted)
                 (funcall reply '(:ok t :rows [] :verified (:user (:login "host")))))))
      (let ((frame (lambda (action &optional token)
                     (list :t "github-onboarding" :action action :reqId "r1" :ownerToken (or token "tok")))))
        (niwa-github-onboarding-lobby-frame '(:workspace a) 'guest (funcall frame "status"))
        (niwa-github-onboarding-lobby-frame '(:workspace a) 'workspace (funcall frame "status" "bad"))
        (should-not acted)
        (should-not sent)
        ;; A workspace owner sees and pauses its own workspace's repositories, without the host's accounts.
        (dolist (action '("status" "pause" "resume"))
          (niwa-github-onboarding-lobby-frame '(:workspace a) 'workspace (funcall frame action)))
        (should (equal (nreverse acted) '((a . "status") (a . "pause") (a . "resume"))))
        (should (cl-every (lambda (reply) (and (plist-get reply :restricted) (not (plist-member reply :verified)))) sent))
        ;; Connecting, checking out, watching and disconnecting stay with the host owner.
        (setq acted nil sent nil)
        (dolist (action '("begin" "poll" "select" "clone" "watch" "disconnect"))
          (niwa-github-onboarding-lobby-frame '(:workspace a) 'workspace (funcall frame action)))
        (should-not acted)
        (should (= 6 (length sent)))
        (should (cl-every (lambda (reply) (eq (plist-get reply :ok) :json-false)) sent))
        (setq sent nil)
        (niwa-github-onboarding-lobby-frame '(:workspace a) 'host (funcall frame "begin"))
        (should (equal acted '((a . "begin"))))
        (should-not (plist-get (car sent) :restricted))
        (should (plist-member (car sent) :verified))))))

(provide 'test-niwa-github-onboarding)
;;; test-niwa-github-onboarding.el ends here
