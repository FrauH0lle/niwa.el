;;; test-niwa-github-onboarding.el --- Owner GitHub connect -*- lexical-binding: t; -*-

;;; Commentary:

;; The binding record holds no credential, selection accepts only choices the
;; helper verified, an existing checkout is never replaced, and only an owner
;; link whose token matches reaches the helper.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'niwa-collaboration)
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-invitation)
(require 'niwa-connector-settings)
(require 'niwa-github-onboarding)

(defmacro niwa-github-test--with-workspace (replies &rest body)
  "Run BODY with a temporary workspace.
Helper calls consume REPLIES in order and are recorded in `requests'."
  (declare (indent 1) (debug t))
  `(let* ((root (file-name-as-directory (make-temp-file "niwa-gh-" t)))
          (workspace (niwa-workspace--create :type 'project :root root :id "gh-test"))
          (niwa-github-onboarding--flows (make-hash-table :test #'equal))
          (niwa-github-onboarding--timers (make-hash-table :test #'equal))
          (niwa-github-onboarding--renewals (make-hash-table :test #'equal))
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

(defconst niwa-github-test--verified
  '(:ok t :status "ok" :user (:id 11 :login "tester")
    :choices [(:installation_id 42 :account "acme" :repository_id 400 :full_name "acme/widget" :private t)]))

(defconst niwa-github-test--bound
  '(:ok t :installation_id 42 :gaps [] :repository (:id 400 :full_name "acme/widget" :private t)
    :bot (:login "garden[bot]" :id 91)))

(ert-deftest niwa-github-onboarding-binds-only-verified-choice-without-credentials ()
  (niwa-github-test--with-workspace
      (list '(:ok t :device_code "dev123" :user_code "ABCD-1234" :verification_uri "https://github.com/login/device"
              :expires_in 900 :interval 0 :install_url "https://github.com/apps/garden/installations/new")
            niwa-github-test--verified niwa-github-test--bound)
    (act '(:action "begin"))
    (should (equal (plist-get result :userCode) "ABCD-1234"))
    (should-not (string-match-p "dev123" (prin1-to-string result)))
    (act '(:action "poll"))
    (should (equal (plist-get (plist-get result :verified) :user) '(:id 11 :login "tester")))
    (should-not (niwa-github-onboarding-binding workspace))
    ;; A pair the helper did not verify is refused before any helper call.
    (act '(:action "select" :installation 42 :repository 999))
    (should (eq (plist-get result :ok) :json-false))
    (should (= 1 (length replies)))
    (act '(:action "select" :installation 42 :repository 400))
    (should (equal (plist-get (plist-get result :binding) :repository) "acme/widget"))
    (let ((binding (niwa-github-onboarding-binding workspace))
          (file (niwa-github-onboarding--file workspace)))
      (should (equal (plist-get binding :user-id) 11))
      (should (equal (plist-get binding :bot-login) "garden[bot]"))
      (should (= #o600 (file-modes file)))
      (should-not (string-match-p "token\\|secret\\|key" (with-temp-buffer (insert-file-contents file) (buffer-string)))))
    (act '(:action "select" :installation 42 :repository 400))
    (should (string-match-p "already connected" (plist-get result :error)))))

(defun niwa-github-test--git (directory &rest args)
  "Run git ARGS in DIRECTORY and return its trimmed output."
  (with-temp-buffer
    (let ((default-directory (file-name-as-directory directory)))
      (unless (zerop (apply #'process-file "git" nil t nil "-c" "user.name=t" "-c" "user.email=t@example.com" args))
        (error "Git %S failed: %s" args (buffer-string)))
      (string-trim (buffer-string)))))

(defun niwa-github-test--bundle (app files)
  "Return (BUNDLE HEAD) for a repository of FILES, bundled into directory APP.
FILES is an alist of relative names and text, as the helper would leave it."
  (let ((origin (make-temp-file "niwa-gh-origin-" t)))
    (niwa-github-test--git origin "init" "-q" "-b" "main")
    (pcase-dolist (`(,name . ,text) files)
      (make-directory (file-name-directory (expand-file-name name origin)) t)
      (with-temp-file (expand-file-name name origin) (insert text)))
    (niwa-github-test--git origin "add" "-A")
    (niwa-github-test--git origin "commit" "-q" "-m" "one")
    (let ((bundle (expand-file-name "clone-1.bundle" app)))
      (niwa-github-test--git origin "bundle" "create" "-q" bundle "--all")
      (prog1 (list bundle (niwa-github-test--git origin "rev-parse" "HEAD"))
        (delete-directory origin t)))))

(defmacro niwa-github-test--with-bundle (files &rest body)
  "Run BODY with `bundle', `head' and a helper that answers a clone with them.
FILES is the repository content; the workspace root holds only `.niwa'."
  (declare (indent 1) (debug t))
  `(let ((app (make-temp-file "niwa-gh-handoff-" t)))
     (unwind-protect
         (niwa-github-test--with-workspace nil
           (let* ((made (niwa-github-test--bundle app ,files))
                  (bundle (car made)) (head (cadr made)))
             (make-directory (file-name-concat root ".niwa") t)
             (with-temp-file (file-name-concat root ".niwa" "mine") (insert "keep"))
             (setq replies (list (list :ok t :bundle bundle :head head :branch "main")))
             (niwa-github-test--bind workspace)
             (cl-flet ((wait () (with-timeout (10 (ert-fail "Checkout did not finish"))
                                  (while (null result) (accept-process-output nil 0.05)))))
               ,@body)))
       (delete-directory app t))))

(ert-deftest niwa-github-onboarding-clone-checks-out-the-bundle-and-never-replaces-it ()
  (niwa-github-test--with-bundle '(("VERSION" . "1\n") ("src/a.py" . "x\n"))
    (act '(:action "clone"))
    (wait)
    (let ((request (car requests)))
      (should (equal (plist-get request :op) "clone"))
      (should-not (plist-member request :destination))
      (should (equal (plist-get request :binding) '(:installation_id 42 :repository_id 400 :full_name "acme/widget"))))
    (should (equal (plist-get (plist-get result :binding) :checkout)
                   (list :path (directory-file-name root) :status "ready" :head head)))
    (should (equal (niwa-github-test--git root "rev-parse" "HEAD") head))
    (should (equal (niwa-github-test--git root "config" "remote.origin.url") "https://github.com/acme/widget.git"))
    (should (equal (niwa-github-test--git root "status" "--porcelain") ""))
    (should (equal "keep" (with-temp-buffer (insert-file-contents (file-name-concat root ".niwa" "mine")) (buffer-string))))
    (should-not (file-exists-p bundle))
    ;; A retry is refused before the helper is asked again.
    (setq requests nil result nil)
    (act '(:action "clone"))
    (should (string-match-p "already" (plist-get result :error)))
    (should-not requests)))

(ert-deftest niwa-github-onboarding-clone-refuses-what-it-would-replace ()
  (dolist (case '((files ("VERSION" . "1\n")) (wrong-head ("VERSION" . "1\n")) (niwa-state (".niwa/x" . "tracked\n"))))
    (niwa-github-test--with-bundle (cdr case)
      (pcase (car case)
        ('files (with-temp-file (file-name-concat root "notes.txt") (insert "mine")))
        ('wrong-head (plist-put (car replies) :head (make-string 40 ?0))))
      (act '(:action "clone"))
      (wait)
      (should (eq (plist-get result :ok) :json-false))
      (should-not (plist-get (niwa-github-onboarding-binding workspace) :checkout))
      (should-not (file-exists-p (file-name-concat root ".git")))
      (should-not (file-exists-p bundle))
      (should (equal "keep" (with-temp-buffer (insert-file-contents (file-name-concat root ".niwa" "mine")) (buffer-string))))
      (should (equal (sort (directory-files root nil directory-files-no-dot-files-regexp) #'string<)
                     (if (eq (car case) 'files) '(".niwa" "notes.txt") '(".niwa")))))))

(ert-deftest niwa-github-onboarding-gaps-and-unknown-actions-bind-nothing ()
  (niwa-github-test--with-workspace
      (list '(:ok t :installation_id 42 :gaps ["contents"]))
    (puthash (niwa-workspace-state-dir workspace)
             (list :user '(:id 11 :login "tester") :expires (+ (float-time) 600)
                   :choices (plist-get niwa-github-test--verified :choices))
             niwa-github-onboarding--flows)
    (act '(:action "select" :installation 42 :repository 400))
    (should (equal (plist-get result :status) "gaps"))
    (should-not (niwa-github-onboarding-binding workspace))
    (act '(:action "explode"))
    (should (eq (plist-get result :ok) :json-false))))

(ert-deftest niwa-github-onboarding-disconnect-keeps-checkout ()
  (niwa-github-test--with-workspace nil
    (niwa-github-onboarding--write
     workspace (list :version 1 :github_user '(:id 11 :login "t") :installation_id 42
                     :repository '(:id 400 :full_name "acme/widget")
                     :checkout (list :path (file-name-concat root "widget") :status "ready")))
    (make-directory (file-name-concat root "widget"))
    (act '(:action "disconnect"))
    (should-not (niwa-github-onboarding-binding workspace))
    (should (file-directory-p (file-name-concat root "widget")))
    (should (plist-get result :remains))))

(defun niwa-github-test--bind (workspace)
  "Store a verified binding for WORKSPACE."
  (niwa-github-onboarding--write
   workspace (list :version 1 :github_user '(:id 11 :login "tester") :installation_id 42
                   :repository '(:id 400 :full_name "acme/widget") :bot '(:login "garden[bot]" :id 91))))

(ert-deftest niwa-github-onboarding-watch-waits-for-renewal-and-failure-is-visible ()
  (niwa-github-test--with-workspace
      (list '(:ok :json-false :error "GitHub request failed: HTTP 403") '(:ok t) '(:ok t))
    (let (created)
      (cl-letf (((symbol-function 'niwa-connections--browser-connectors) (lambda () [(:name "github" :schema "s")]))
                ((symbol-function 'niwa-connections--browser-action)
                 (lambda (_w frame reply) (push frame created) (funcall reply '(:ok t)))))
        (niwa-github-test--bind workspace)
        (act '(:action "watch"))
        (should (eq (plist-get result :ok) :json-false))
        (should-not created)
        (should (zerop (hash-table-count niwa-github-onboarding--timers)))
        (let ((renewal (plist-get (niwa-github-onboarding--status workspace) :renewal)))
          (should (eq (plist-get renewal :ok) :json-false))
          (should (string-match-p "403" (plist-get renewal :error))))
        (act '(:action "watch" :accept "digest"))
        (let ((frame (car created)))
          (should (equal (plist-get frame :accept) "digest"))
          (should (equal (gethash "allow_users" (plist-get frame :values)) [11]))
          (should (equal (gethash "repository" (plist-get frame :values)) "acme/widget"))
          ;; Onboarded replies need approval; the watcher is never given write access.
          (should (equal (gethash "reply_permission" (gethash "outbox" (plist-get frame :values))) "reviewed")))
        (should (= 1 (hash-table-count niwa-github-onboarding--timers)))
        (should (eq (plist-get (plist-get (niwa-github-onboarding--status workspace) :renewal) :ok) t))
        ;; Disconnect stops renewal and forgets its outcome.
        (act '(:action "disconnect"))
        (should (zerop (hash-table-count niwa-github-onboarding--timers)))
        (should-not (plist-get (niwa-github-onboarding--status workspace) :renewal))))))

(ert-deftest niwa-github-onboarding-disconnect-pauses-the-watcher-before-forgetting ()
  (niwa-github-test--with-workspace nil
    (let (paused)
      (cl-letf (((symbol-function 'niwa-connections--names) (lambda (_w) '("github")))
                ((symbol-function 'niwa-connections--instance) #'ignore)
                ((symbol-function 'niwa-connections--set-enabled)
                 (lambda (_w connection enabled &rest _)
                   (push (list connection enabled (and (niwa-github-onboarding-binding workspace) t)) paused))))
        (niwa-github-test--bind workspace)
        (act '(:action "disconnect"))
        ;; The watcher stopped while the binding still existed, then the binding went.
        (should (equal paused '(("github" nil t))))
        (should-not (niwa-github-onboarding-binding workspace))
        (should (plist-get result :remains))))))

(ert-deftest niwa-github-onboarding-disconnect-reports-a-failed-pause-and-keeps-the-binding ()
  (niwa-github-test--with-workspace nil
    (cl-letf (((symbol-function 'niwa-connections--names) (lambda (_w) '("github")))
              ((symbol-function 'niwa-connections--snapshot) (lambda (&rest _) (cons "rev" (make-hash-table))))
              ((symbol-function 'niwa-connections--set-enabled)
               (lambda (&rest _) (signal 'niwa-connections-stale nil))))
      (niwa-github-test--bind workspace)
      (niwa-github-onboarding--arm workspace)
      (act '(:action "disconnect"))
      (should (eq (plist-get result :ok) :json-false))
      (should (string-match-p "Could not pause" (plist-get result :error)))
      (should-not (plist-get result :remains))
      ;; Nothing was forgotten: the owner can retry, and renewal keeps running.
      (should (niwa-github-onboarding-binding workspace))
      (should (= 1 (hash-table-count niwa-github-onboarding--timers))))))

(ert-deftest niwa-github-onboarding-watch-after-reauthorisation-resumes-the-paused-connection ()
  (niwa-github-test--with-workspace (list '(:ok t) '(:ok t))
    (let (frames enabled (saved '(:ok t)))
      (cl-letf (((symbol-function 'niwa-connections--browser-connectors) (lambda () [(:name "github" :schema "s")]))
                ((symbol-function 'niwa-connections--names) (lambda (_w) '("github")))
                ((symbol-function 'niwa-connections--snapshot) (lambda (&rest _) (cons "rev1" (make-hash-table))))
                ((symbol-function 'niwa-connections--set-enabled)
                 (lambda (_w connection flag &rest _) (push (list connection flag) enabled)))
                ((symbol-function 'niwa-connections--browser-action)
                 (lambda (_w frame reply) (push frame frames) (funcall reply saved))))
        (niwa-github-test--bind workspace)
        ;; A review the owner has not accepted leaves the connection paused.
        (setq saved '(:ok :json-false :accept (:digest "d")))
        (act '(:action "watch"))
        (should-not enabled)
        (setq saved '(:ok t))
        (act '(:action "watch" :accept "d"))
        (let ((frame (car frames)))
          (should (equal (plist-get frame :action) "save"))
          (should (equal (plist-get frame :rev) "rev1"))
          (should-not (plist-get frame :connector))
          (should (equal (gethash "allow_users" (plist-get frame :values)) [11])))
        (should (equal enabled '(("github" t))))
        (should (= 1 (hash-table-count niwa-github-onboarding--timers)))))))

(defmacro niwa-github-test--held (&rest body)
  "Run BODY with helper calls held; `release' answers the oldest one."
  (declare (indent 0) (debug t))
  `(let (held)
     (cl-letf (((symbol-function 'niwa-github-onboarding--run)
                (lambda (request callback) (setq held (append held (list (cons request callback)))))))
       (cl-flet ((release (reply) (funcall (cdr (pop held)) reply)))
         ,@body))))

(ert-deftest niwa-github-onboarding-late-clone-after-disconnect-checks-out-nothing ()
  (niwa-github-test--with-bundle '(("VERSION" . "1\n"))
    (let ((answer (list :ok t :bundle bundle :head head :branch "main")))
      (niwa-github-test--held
        (act '(:action "clone"))
        (act '(:action "disconnect"))
        (release answer)
        (should (eq (plist-get result :ok) :json-false))
        (should-not (niwa-github-onboarding-binding workspace))
        (should-not (file-exists-p (file-name-concat root ".git")))
        (should-not (file-exists-p (file-name-concat root "VERSION")))
        (should-not (file-exists-p bundle))
        ;; A binding made since is not given the old clone either.
        (niwa-github-test--bind workspace)
        (act '(:action "clone"))
        (niwa-github-onboarding--write workspace (plist-put (niwa-github-onboarding--read workspace) :bind_id "new"))
        (release (list :ok t :bundle (expand-file-name "clone-9.bundle" app) :head head :branch "main"))
        (should (eq (plist-get result :ok) :json-false))
        (should-not (plist-get (niwa-github-onboarding-binding workspace) :checkout))))))

(ert-deftest niwa-github-onboarding-late-renewal-after-disconnect-restarts-nothing ()
  (niwa-github-test--with-workspace nil
    (let (created enabled)
      (cl-letf (((symbol-function 'niwa-connections--browser-connectors) (lambda () [(:name "github" :schema "s")]))
                ((symbol-function 'niwa-connections--names) (lambda (_w) '("github")))
                ((symbol-function 'niwa-connections--instance) #'ignore)
                ((symbol-function 'niwa-connections--snapshot) (lambda (&rest _) (cons "rev" (make-hash-table))))
                ((symbol-function 'niwa-connections--set-enabled)
                 (lambda (_w _c flag &rest _) (push flag enabled)))
                ((symbol-function 'niwa-connections--browser-action)
                 (lambda (_w frame reply) (push frame created) (funcall reply '(:ok t)))))
        (niwa-github-test--held
          (niwa-github-test--bind workspace)
          (act '(:action "watch"))
          (act '(:action "disconnect"))
          (setq enabled nil)
          (release '(:ok t))
          (should (eq (plist-get result :ok) :json-false))
          (should-not created)
          (should-not enabled)
          (should (zerop (hash-table-count niwa-github-onboarding--timers)))
          ;; A timer renewal that lands after the disconnect records nothing either.
          (niwa-github-test--bind workspace)
          (niwa-github-onboarding-renew workspace)
          (act '(:action "disconnect"))
          (release '(:ok t))
          (should-not (gethash (niwa-workspace-state-dir workspace) niwa-github-onboarding--renewals)))))))

(ert-deftest niwa-github-onboarding-rebind-adopts-only-a-matching-checkout ()
  (dolist (origin '("https://github.com/acme/widget.git" "https://github.com/acme/other.git" nil))
    (niwa-github-test--with-workspace (list niwa-github-test--bound)
      (when origin
        (niwa-github-test--git root "init" "-q" "-b" "main")
        (with-temp-file (file-name-concat root "a.txt") (insert "mine"))
        (niwa-github-test--git root "add" "-A")
        (niwa-github-test--git root "commit" "-q" "-m" "one")
        (niwa-github-test--git root "remote" "add" "origin" origin))
      (puthash (niwa-workspace-state-dir workspace)
               (list :user '(:id 11 :login "tester") :expires (+ (float-time) 600)
                     :choices (plist-get niwa-github-test--verified :choices))
               niwa-github-onboarding--flows)
      (act '(:action "select" :installation 42 :repository 400))
      (let ((checkout (plist-get (plist-get result :binding) :checkout)))
        (if (equal origin "https://github.com/acme/widget.git")
            ;; The browser goes straight on to watching: no clone, nothing replaced.
            (should (equal checkout (list :path (directory-file-name root) :status "ready"
                                          :head (niwa-github-test--git root "rev-parse" "HEAD"))))
          ;; Otherwise the owner is still asked to clone, which refuses to replace files.
          (should-not checkout))))))

(ert-deftest niwa-github-onboarding-resume-renews-only-a-bound-watched-workspace ()
  (niwa-github-test--with-workspace (list '(:ok t) '(:ok t))
    (let ((names nil))
      (cl-letf (((symbol-function 'niwa-connections--names) (lambda (_w) names))
                ((symbol-function 'niwa-connections--snapshot) (lambda (&rest _) (cons "rev" (make-hash-table)))))
        (niwa-github-onboarding-resume workspace)
        (should-not requests)
        (niwa-github-test--bind workspace)
        (niwa-github-onboarding-resume workspace)
        (should-not requests) ; bound but not watching
        (setq names '("github"))
        (niwa-github-onboarding-resume workspace)
        (should (equal (plist-get (car requests) :op) "renew"))
        (should (equal (plist-get (car requests) :directory) "/run/niwa-github"))
        (should (= 1 (hash-table-count niwa-github-onboarding--timers)))
        (niwa-github-onboarding-resume workspace)
        ;; Never a second timer.
        (should (= 1 (hash-table-count niwa-github-onboarding--timers)))))))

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

(ert-deftest niwa-github-onboarding-lobby-frame-requires-host-authority-and-owner-token ()
  (let (sent acted)
    (cl-letf (((symbol-function 'niwa-collaboration--guest)
               (let ((guests (list 'owner (list :owner t :peer 'owner) 'scoped (list :owner t :peer 'scoped))))
                 (lambda (_l peer) (plist-get guests peer))))
              ((symbol-function 'niwa-collaboration-host-authority-p) (lambda (_l guest) (eq (plist-get guest :peer) 'owner)))
              ((symbol-function 'niwa-collaboration--peer-credentials) (lambda (_l _p) '(nil "tok")))
              ((symbol-function 'niwa-collaboration--owner-token-proved-p)
               (lambda (_l _p frame) (equal (plist-get frame :ownerToken) "tok")))
              ((symbol-function 'niwa-collaboration--request-id-p) #'stringp)
              ((symbol-function 'niwa-collaboration--send-guarded) (lambda (_l _p frame) (push frame sent)))
              ((symbol-function 'niwa-github-onboarding-act)
               (lambda (_w frame reply) (push frame acted) (funcall reply '(:ok t)))))
      (let ((lobby '(:workspace w))
            (frame '(:t "github-onboarding" :action "status" :reqId "r1" :ownerToken "tok")))
        (niwa-github-onboarding-lobby-frame lobby 'guest frame)
        ;; An owner without host authority (a workspace-scoped link) is refused.
        (niwa-github-onboarding-lobby-frame lobby 'scoped frame)
        (niwa-github-onboarding-lobby-frame lobby 'owner (plist-put (copy-sequence frame) :ownerToken "bad"))
        (should-not acted)
        (niwa-github-onboarding-lobby-frame lobby 'owner frame)
        (should (= 1 (length acted)))
        (should (equal (plist-get (car sent) :t) "github-onboarding"))))))

(provide 'test-niwa-github-onboarding)
;;; test-niwa-github-onboarding.el ends here
