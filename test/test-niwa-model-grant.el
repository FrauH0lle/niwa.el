;;; test-niwa-model-grant.el --- Model broker grant contract -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the shared Go/Elisp files at the adapter launch boundary.

;;; Code:

(require 'json)
(require 'niwa-acp)
(require 'niwa-claude-code)
(require 'niwa-model-grant)
(require 'niwa-structs)
(require 'helpers
         (file-name-concat
          (file-name-directory (or load-file-name buffer-file-name)) "helpers"))

(defvar niwa-dispatcher-inbox-directory)

(defconst niwa-model-grant-test--fixtures
  (expand-file-name "../gateway/testdata/contract"
                    (file-name-directory (or load-file-name buffer-file-name))))

(defun niwa-model-grant-test--json (path)
  "Read the JSON object at PATH."
  (with-temp-buffer
    (insert-file-contents path)
    (json-parse-buffer)))

(defmacro niwa-model-grant-test--with-broker (&rest body)
  "Run BODY with a temporary local broker layout."
  (declare (indent 0) (debug t))
  `(let* ((area (make-temp-file "niwa-model-grant-" t))
          (niwa-dispatcher-inbox-directory (file-name-concat area "inbox"))
          (grants (file-name-concat area "grants"))
          (statuses (file-name-concat area "grants-status"))
          (socket (file-name-concat area "model.sock"))
          (niwa-model-grant-limit 200)
          (root (niwa-session--create :session-id "2026-12-01T09-00-fedcba987654")))
     (unwind-protect
         (progn
           (make-directory grants)
           (make-directory statuses)
           (make-directory niwa-dispatcher-inbox-directory)
           (with-temp-file (file-name-concat niwa-dispatcher-inbox-directory "gateway.json")
             (insert (json-serialize
                      `((poll_interval . "30s")
                        (broker . ((socket . ,socket) (isolation . "container")
                                   (routes . ((model . ((up . t) (key_configured . t)))))))))))
           ,@body)
       (delete-directory area t))))

(niwa-deftest niwa-model-grant-require-ready
  (:doc "Read the Go broker heartbeat and refuse an absent heartbeat on ACP launch")
  (niwa-model-grant-test--with-broker
    (let ((path (file-name-concat niwa-dispatcher-inbox-directory "gateway.json")))
      (copy-file (file-name-concat niwa-model-grant-test--fixtures "heartbeat-broker-v1.json") path t)
      (should (equal (niwa-model-grant-require-ready)
                     '("/srv/niwa/shared/model/anthropic.sock" "container")))
      (delete-file path)
      (setf (niwa-session-source-text-p root) t)
      (let ((niwa-claude-code-directory area))
        (cl-letf (((symbol-function 'niwa-claude-code--runtime-commands)
                   (lambda (_) (list :cli "/bin/true" :adapter "/bin/true")))
                  ((symbol-function 'niwa-model-grant-launch)
                   (lambda (&rest _) (ert-fail "A refusal must not open a grant"))))
          (let ((err (should-error (niwa-claude-code-launch "Test" [] "sonnet" nil nil nil root)
                                   :type 'user-error)))
            (should (string-search "Gateway heartbeat missing, invalid or stale; start or restart the gateway"
                                   (error-message-string err)))))))))

(niwa-deftest niwa-model-grant-launch ()
  ,test
  (test)
  :doc "The child gets a full model and a hash-named grant spending the root allowance"
  (niwa-model-grant-test--with-broker
    (let ((process-environment (copy-sequence process-environment)) release)
      (unwind-protect
          (progn
            (setenv "ANTHROPIC_DEFAULT_SONNET_MODEL" "claude-pinned")
            (let* ((launch (niwa-model-grant-launch
                            root "sonnet" :session-id "2026-12-01T10-00-0123456789ab"))
                   (heartbeat (file-name-concat niwa-dispatcher-inbox-directory "gateway.json")))
              (set-file-times heartbeat (encode-time '(0 0 10 1 12 2026 nil nil t)))
              (cl-letf (((symbol-function 'current-time)
                       (lambda () (encode-time '(0 0 10 1 12 2026 nil nil t)))))
              (let* ((scope (funcall (plist-get launch :process-scope) #'ignore))
                     (header "ANTHROPIC_CUSTOM_HEADERS=X-Niwa-Run: ")
                     (nonce (string-remove-prefix header (caar scope)))
                     (path (file-name-concat grants (concat (secure-hash 'sha256 nonce) ".json"))))
                (setq release (cdr scope))
                (should (equal (plist-get launch :broker-socket) socket))
                (should (equal (plist-get launch :model) "claude-pinned"))
                (should (= (length (base64-decode-string nonce)) 32))
                (let ((actual (niwa-model-grant-test--json path))
                      (golden (niwa-model-grant-test--json
                               (file-name-concat niwa-model-grant-test--fixtures "model-grant-v1.json"))))
                  (should (= (hash-table-count actual) (hash-table-count golden)))
                  (maphash (lambda (key value) (should (equal (gethash key actual) value))) golden))
                (with-temp-buffer
                  (insert-file-contents-literally path)
                  (goto-char (point-min))
                  (should-not (search-forward nonce nil t)))
                (funcall release)
                (should-not (file-exists-p path))))))
        (when release (funcall release)))))
  :doc "Publish before spawn, rotate while live, renew expiry, and revoke at close"
  (niwa-model-grant-test--with-broker
    (let* ((launch (append
                    (list :command (executable-find "python3")
                          :args (list "-c"
                                      (concat "import glob, hashlib, os, sys\n"
                                              "nonce = os.environ['ANTHROPIC_CUSTOM_HEADERS'].split(': ',1)[1]\n"
                                              "path = os.path.join(sys.argv[1], hashlib.sha256(nonce.encode()).hexdigest()+'.json')\n"
                                              "assert glob.glob(sys.argv[1]+'/*.json') == [path]\n"
                                              "os.execl(sys.executable, sys.executable, sys.argv[2])\n")
                                      grants niwa-test--acp-peer)
                          :cwd area)
                    (niwa-model-grant-launch root "claude-pinned" :run-key ["assignment" "thread"])))
           (schedule (symbol-function 'run-at-time))
           refresh first second third failure ready)
      (cl-labels ((open ()
                    (setq ready nil failure nil)
                    (niwa-acp-open launch (lambda (connection) (setq ready connection))
                                   (lambda (message _) (setq failure message))))
                  (await ()
                    (niwa-test--await 5 "Adapter did not start" (or ready failure))
                    (should-not failure)))
        (unwind-protect
            (cl-letf (((symbol-function 'run-at-time)
                       (lambda (time repeat function &rest args)
                         (when (equal (list time repeat) '(3600 3600)) (setq refresh function))
                         (apply schedule time repeat function args))))
              (setq first (open))
              (await)
              (let* ((path (car (directory-files grants t "\\.json\\'")))
                     (record (niwa-model-grant-test--json path))
                     (expiry (gethash "expires_at" record))
                     (old-refresh refresh)
                     (now (time-add (current-time) 3600)))
                (should (equal (gethash "run_key" record) ["assignment" "thread"]))
                (cl-letf (((symbol-function 'current-time) (lambda () now)))
                  (funcall refresh))
                (should (string< expiry (gethash "expires_at" (niwa-model-grant-test--json path))))
                (setq second (open))
                (await)
                (should-not (file-exists-p path))
                (funcall old-refresh)
                (niwa-acp-close first)
                (should (= (length (directory-files grants t "\\.json\\'")) 1))
                (niwa-acp-close second)
                (should-not (directory-files grants t "\\.json\\'"))
                (setq third (open))
                (await)
                (delete-process (niwa-acp--process third))
                (niwa-test--await 5 "Adapter exit did not revoke the grant"
                  (not (directory-files grants t "\\.json\\'")))))
          (when first (niwa-acp-close first))
          (when second (niwa-acp-close second))
          (when third (niwa-acp-close third)))))))

(niwa-deftest niwa-model-grant-replaces-orphan
  (:doc "Revoke a predecessor across host process loss without revoking a sibling")
  (niwa-model-grant-test--with-broker
    (cl-labels ((scope (slot)
                  (funcall (plist-get (niwa-model-grant-launch root "claude-pinned" :slot slot)
                                      :process-scope)
                           #'ignore))
                (path (scope)
                  (let ((nonce (string-remove-prefix "ANTHROPIC_CUSTOM_HEADERS=X-Niwa-Run: " (caar scope))))
                    (file-name-concat grants (concat (secure-hash 'sha256 nonce) ".json")))))
      (let* ((niwa-model-grant--live (make-hash-table :test #'equal))
             (old (scope nil))
             (sibling (scope 'helper)))
        (unwind-protect
            (let* ((niwa-model-grant--live (make-hash-table :test #'equal))
                   (next (scope nil)))
              (unwind-protect
                  (progn
                    (should (file-exists-p (path next)))
                    (should-not (file-exists-p (path old)))
                    (should (file-exists-p (path sibling))))
                (funcall (cdr next))))
          (funcall (cdr old))
          (funcall (cdr sibling)))))))

(niwa-deftest niwa-model-grant-status
  (:doc "Read the Go accounting fixture and all broker states; never report invalid records as absent")
  (niwa-model-grant-test--with-broker
    (let* ((allowance (niwa-session-session-id root))
           (path (file-name-concat statuses (concat allowance ".json")))
           (fixture (file-name-concat niwa-model-grant-test--fixtures "model-status-v1.json")))
      (should-not (niwa-model-grant-status allowance))
      (rename-file statuses (concat statuses "-unavailable"))
      (should (equal (niwa-model-grant-status allowance) '(:state unavailable)))
      (rename-file (concat statuses "-unavailable") statuses)
      (copy-file fixture path)
      (should (equal (niwa-model-grant-status allowance)
                     '(:state limit-reached :limit 30 :spent 30.1 :in-flight nil
                       :last-request-at "2026-12-01T10:00:00Z"
                       :input 10 :output 6 :cache-creation 8 :cache-read 41 :requests 1)))
      (let ((data (niwa-model-grant-test--json path)))
        (dolist (entry '(("active" . active) ("usage_unknown" . usage-unknown)
                         ("host_cap_reached" . host-cap-reached) ("other" . unavailable)))
          (puthash "state" (car entry) data)
          (with-temp-file path (insert (json-serialize data)))
          (should (eq (plist-get (niwa-model-grant-status allowance) :state) (cdr entry)))))
      (should-error (niwa-model-grant-status "../escape")))))

;;; test-niwa-model-grant.el ends here
