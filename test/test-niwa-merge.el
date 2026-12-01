;;; test-niwa-merge.el --- Signed merge request checks -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise owner and run admission with durable files, and the complete host
;; path against the merge broker fixture when its environment is supplied.

;;; Code:

(require 'helpers
         (file-name-concat (file-name-directory (or buffer-file-name load-file-name byte-compile-current-file))
                           "helpers"))
(require 'niwa-collaboration)
(require 'niwa-collaboration-host)
(require 'niwa-collaboration-transport)
(require 'niwa-dispatcher)
(require 'niwa-forge-action)
(require 'niwa-merge)
(require 'niwa-workspace-schedule)

(defconst niwa-test-merge--thread "github:owner/project/pull/42")
(defconst niwa-test-merge--head "0123456789abcdef0123456789abcdef01234567")

(niwa-deftest niwa-merge-refuses-uncovered-owner-and-run
  (:doc "neither owner nor run can request an uncovered merge"
   :before-each (make-directory ".git"))
  (let ((workspace (niwa-workspace-schedule-workspace default-directory)))
    (with-temp-buffer
      (setq-local niwa--session (niwa-session--create :workspace workspace))
      (should-error (niwa-merge-request niwa-test-merge--thread niwa-test-merge--head "octocat")
                    :type 'user-error)
      (should-error (funcall (niwa-tool-handler (niwa-tool-ensure "Merge"))
                             (list :head niwa-test-merge--head :author "octocat"))
                    :type 'user-error))))

(defun niwa-test-merge--fixture (path &optional body)
  "Call the loopback test fixture's PATH with optional BODY."
  (with-temp-buffer
    (when body (insert body))
    (should (zerop (apply #'call-process-region (point-min) (point-max) "curl" t t nil
                          (append '("-q" "--silent" "--fail" "--max-time" "5" "--noproxy" "*")
                                  (when body '("--data-binary" "@-"))
                                  (list (concat (getenv "NIWA_E09_SIGNER_URL") path))))))
    (goto-char (point-min))
    (json-parse-buffer :object-type 'plist)))

(defun niwa-test-merge--await (predicate)
  "Wait for PREDICATE while Emacs processes broker replies."
  (let ((deadline (+ 12 (float-time))))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (should (funcall predicate))))

(niwa-deftest niwa-merge-real-broker
  (:doc "the owner frame and host grant drive only the broker's exact merge")
  (let* ((process-environment (copy-sequence process-environment))
         (root (expand-file-name "project/"))
         (inbox (or (getenv "NIWA_E09_INBOX") (ert-skip "Run TestForgeMergeHostERT to start the real broker")))
         (niwa-test--write-roots (cons (file-name-directory inbox) niwa-test--write-roots))
         (niwa-dispatcher-inbox-directory inbox)
         (raw (getenv "NIWA_E09_MANDATE"))
         (mandate (json-parse-string raw :object-type 'plist))
         (schedule (list :id "s-a6c012" :status 'active :expires-at (plist-get mandate :expiresAt)
                         :event '(:ceiling "apply") :signed-mandate (list :thread niwa-test-merge--thread :payload raw)))
         (peer "phone")
         (guests (make-hash-table :test #'equal))
         (niwa-collaboration-host--room (list :guests guests :forge-approvals (make-hash-table :test #'equal)))
         frames)
    (make-directory (file-name-concat root ".git") t)
    (setenv "XDG_STATE_HOME" (expand-file-name "state"))
    (puthash peer '(:owner t) guests)
    (with-temp-file (file-name-concat inbox "gateway.json")
      (insert (json-serialize (list :poll_interval "10s" :broker (list :forge_socket (getenv "NIWA_E09_FORGE_SOCKET"))))))
    (cl-letf (((symbol-function 'niwa-workspace-schedule-list) (lambda (&rest _) (list schedule)))
              ((symbol-function 'niwa-workspace-schedule-get) (lambda (&rest _) schedule))
              ((symbol-function 'niwa-collaboration--relay-origins)
               (lambda () (cons nil (plist-get mandate :viewerOrigin))))
              ((symbol-function 'niwa-collaboration--transport-send)
               (lambda (_transport _peer frame) (push frame frames))))
      (cl-loop for (scenario text writes) in '(("move" "head moved" 0)
                                              ("review" "Waiting for review" 1)
                                              ("unknown" "Forge outcome unknown" 1)
                                              ("happy" "Merged" 1)
                                              ("retarget" "Incident hold: PR base is release" 1))
               for index from 1 do
               (niwa-test-merge--fixture "/state" scenario)
               (let ((session-id (format "session-%d" index)))
                 (with-temp-buffer
                   (setq-local niwa--session (niwa-session--create :session-id session-id
                                                                  :workspace (niwa-workspace-schedule-workspace root)))
                   (if (= index 1)
                       (let ((data (current-buffer)))
                         (with-temp-buffer
                           (setq-local niwa--data-buffer data)
                           (niwa-merge-request niwa-test-merge--thread niwa-test-merge--head "octocat")))
                     (setq-local niwa-workspace-schedule--run-active t
                                 niwa-workspace-schedule-run
                                 (list :signed-merge t :session-id session-id :schedule-id "s-a6c012"
                                       :thread niwa-test-merge--thread))
                     (funcall (niwa-tool-handler (niwa-tool-ensure "Merge"))
                              (list :head niwa-test-merge--head :author "octocat"))))
                 (let* ((find-cause (lambda ()
                                      (cl-loop for item in (niwa-notice-store-list root)
                                               thereis (when-let* ((cause (cl-find session-id (plist-get item :causes)
                                                                                 :test #'equal
                                                                                 :key (lambda (x) (plist-get (plist-get x :action) :session-id)))))
                                                         (cons item cause)))))
                        (act (lambda (action)
                               (pcase-let ((`(,item . ,cause) (funcall find-cause)))
                                 (niwa-notice-act action root (plist-get item :id) (plist-get cause :key) #'ignore #'ignore)))))
                   (should (plist-get (cdr (funcall find-cause)) :push))
                   (funcall act 'open)
                   (funcall act 'forge-approve)
                   (niwa-test-merge--await (lambda () (equal "owner-approval" (plist-get (car frames) :t))))
                   (should (= (plist-get (niwa-test-merge--fixture "/state") :writes) 0))
                   (let* ((payload (plist-get (pop frames) :payload))
                          (proof (niwa-test-merge--fixture "/sign" payload))
                          (frame (list :t "owner-device" :reqId index :request
                                       (append (list :action "submit-sign" :payload payload) proof))))
                     (niwa-collaboration-host--dispatch niwa-collaboration-host--room peer frame)
                     (niwa-test-merge--await (lambda () (eql index (plist-get (car frames) :reqId))))
                     (ert-info ((format "%s; device response %S" scenario (car frames)))
                       (should (string-search text (plist-get (cdr (funcall find-cause)) :text))))
                     (niwa-collaboration-host--dispatch niwa-collaboration-host--room peer frame)
                     (should (eq :json-false (plist-get (car frames) :ok))))
                   (should (= (plist-get (niwa-test-merge--fixture "/state") :writes) writes))
                   (when (equal scenario "happy")
                     (should-not (plist-get (cdr (funcall find-cause)) :push)))
                   (when (equal scenario "unknown")
                     (dolist (action '(forge-reconcile forge-close))
                       (funcall act action)
                       (niwa-test-merge--await
                        (lambda () (not (seq-some (lambda (process)
                                                     (and (string-prefix-p "niwa-forge-action" (process-name process))
                                                          (process-live-p process)))
                                                   (process-list))))))
                     (should (equal "Closed without retry" (plist-get (cdr (funcall find-cause)) :text)))
                     (should (= (plist-get (niwa-test-merge--fixture "/state") :writes) writes)))))))))

;;; test-niwa-merge.el ends here
