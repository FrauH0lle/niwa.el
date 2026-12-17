;;; test-niwa-resource-executions.el --- Session execution inspection -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise yielded ownership and retained evidence through registered tools.

;;; Code:

(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-execution-test-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-execution-test-helpers"))
(require 'niwa-session-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-test-support"))
(require 'niwa-session-artifacts)
(require 'niwa-session-persistence)
(require 'niwa-session-output)
(require 'niwa-execution)
(require 'niwa-agent-control)
(require 'niwa-chat)
(require 'niwa-collaboration)
(require 'niwa-collaboration-agent)
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-transport)
(require 'niwa-pipeline)
(require 'niwa-tools)
(require 'niwa-artifact-store)
(require 'niwa-shared-editing)
(require 'niwa-artifact-lease)
(require 'niwa-view-audit)
(require 'niwa-view-markdown)
(require 'niwa-view-render)
(require 'niwa-session-rewind)
(require 'niwa-history-test-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-history-test-helpers"))
(require 'niwa-migrate-session
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           ".." "scripts" "migrate-sessions.el"))

(defun test-niwa-output--call (success name &rest args)
  "Run NAME with ARGS and assert expected SUCCESS."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome
     (niwa-tool-ensure name) (lambda (value) (setq outcome value)) args)
    (niwa-test--await 8 (format "Pending: %s %S" name args) outcome)
    (ert-info ((format "%s %S: %S" name args outcome))
      (should (eq success (eq 'success (plist-get outcome :status))))
      (plist-get outcome :result))))

(niwa-deftest niwa-resource-executions-receipt
  (:quiet t :doc "Only the receipt handle controls a job; reading its status preserves output")
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Owner" t workspace)
      (let* ((receipt (test-niwa-output--call
                       t "bash" :description "Wait for gate" :yield_time_ms 250
                       :command (format "while ! test -e %s; do sleep .05; done; printf finished"
                                        (shell-quote-argument (file-name-concat root "gate")))))
             (id (progn (should (string-match "execution_id=\"\\([^\"]+\\)\"" receipt))
                        (match-string 1 receipt)))
             (link (concat "sessions://current/executions/" id)))
        (unwind-protect
            (progn
              (should (string-search id (test-niwa-output--call t "read" :file_path link)))
              (test-niwa-output--call nil "execution-stop" :execution_id link)
              (with-temp-file (file-name-concat root "gate"))
              (let ((result (test-niwa-output--call t "execution-io" :execution_id id :chars "")))
                (should (string-prefix-p "finished" result))
                (should (string-search "exit_code=\"0\"" result))))
          (test-niwa-execution--stop-all niwa--session "/root" (list id)))))))

(niwa-deftest niwa-resource-executions-live
  (:quiet t :doc "Own live inspection identifies the job and leaves unread bytes for polling")
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Owner" t workspace)
      (let* ((session niwa--session)
             (base (concat "sessions://" (niwa-session-session-id session) "/executions/"))
             (gate (file-name-concat root "gate"))
             (observation (test-niwa-execution--start-managed
                           session root '("sh" "-c" "while ! test -e gate; do sleep .05; done; printf pending; exec sleep 60")
                           :owner "/root" :tool-args '(:command "private command")))
             (id (plist-get (plist-get observation :facts) :execution-id))
             (link (concat base id)))
        (unwind-protect
            (progn
              (with-temp-file gate)
              (niwa-test--await 5 "Missing unread output"
                (= 7 (plist-get (car (niwa-execution-list session "/root")) :output-bytes)))
              (should (string-search base (test-niwa-output--call t "read" :file_path "sessions://current")))
              (should (string-search link (test-niwa-output--call t "read" :file_path "sessions://current/executions/")))
              (should (string-search "private command" (test-niwa-output--call t "read" :file_path link)))
              (should (string-search link (test-niwa-output--call t "glob" :pattern id :path base)))
              (should (string-search link (test-niwa-output--call t "grep" :pattern "running" :path base :output_mode "content")))
              (dolist (name '("glob" "grep")) (test-niwa-output--call nil name :pattern "*" :path link))
              (with-current-buffer (niwa--chat-buffer "Observer" t workspace)
                (let ((status (test-niwa-output--call t "read" :file_path link)) result)
                  (should (string-search id status))
                  (should-not (string-match-p "private command\\|pending\\|output[/_]" status))
                  (should-not (string-search id (test-niwa-output--call
                                                 t "read" :file_path "sessions://current/executions/")))
                  (test-niwa-output--call nil "execution-io" :execution_id id :chars "" :yield_time_ms 1)
                  (test-niwa-output--call nil "execution-stop" :execution_id id)
                  (niwa-pipeline-run-tool-outcome
                   (niwa-tool-ensure "grep") (lambda (value) (setq result value))
                   (list :pattern "running" :path base :output_mode "content"))
                  (should-not result)
                  (niwa-coordination-set-external-origin niwa--session t)
                  (niwa-test--await 5 "Missing withheld result" result)
                  (should (eq 'error (plist-get result :status)))
                  (should-not (string-search id (plist-get result :result)))
                  (test-niwa-output--call nil "read" :file_path link)
                  (test-niwa-output--call nil "glob" :pattern "*" :path base)))
              (should (equal "pending" (plist-get (test-niwa-execution--observe session id :owner "/root" :wait-ms 0) :output))))
          (test-niwa-execution--stop-all session "/root" (list id)))))))

(niwa-deftest niwa-resource-executions-status-only
  (:quiet t :doc "Only the owning origin sees the observer's command in its current listing")
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Observer" t workspace)
      (let* ((session niwa--session)
             (origin "/root/observer")
             (observation (test-niwa-execution--start-managed session root '("sleep" "60") :owner origin))
             (id (plist-get (plist-get observation :facts) :execution-id))
             (base "sessions://current/executions/"))
        (unwind-protect
            (progn
              (should-not (string-search id (test-niwa-output--call t "read" :file_path base)))
              (test-niwa-output--call nil "read" :file_path (concat base id))
              (let ((niwa--current-request (niwa-request--create :origin "/root/sibling" :session session)))
                (should-not (string-search id (test-niwa-output--call t "read" :file_path base)))
                (test-niwa-output--call nil "read" :file_path (concat base id)))
              ;; The restricted provider and its denials run in `niwa-role-cutover-observer'.
              (let ((niwa--current-request (niwa-request--create :origin origin :session session)))
                (should (string-search id (test-niwa-output--call t "read" :file_path base)))
                (should (string-search id (test-niwa-output--call t "read" :file_path (concat base id))))))
          (test-niwa-execution--stop-all session origin (list id)))))))

(niwa-deftest niwa-resource-executions-output
  (:quiet t :doc "Retained results resolve in their owner, not another visible root")
  (niwa-coordination-test--with-workspace
    (let ((peer (niwa--chat-buffer "Peer" t workspace)))
      (with-current-buffer (niwa--chat-buffer "Owner" t workspace)
        (let* ((session niwa--session)
               (base (concat "sessions://" (niwa-session-session-id session) "/executions/output/"))
               (link (concat base "result.txt"))
               (directory (file-name-concat root "tool-results"))
               (file (file-name-concat directory "result.txt")))
          (setf (niwa-session-save-path session) root)
          (make-directory (file-name-concat directory ".niwa-pending-executions") t)
          (with-temp-file file (insert "first\nneedle\nlast\n"))
          (dolist (name '(".niwa-pending-executions/new.log" ".niwa-spool-temp"))
            (with-temp-file (file-name-concat directory name) (insert "private needle"))
            (test-niwa-output--call nil "read" :file_path (concat base name)))
          (should (equal link (niwa-resource-artifact-address file session)))
          (make-symbolic-link ".niwa-pending-executions/new.log" (file-name-concat directory "alias"))
          (test-niwa-output--call nil "read" :file_path (concat base "alias"))
          (should-error (niwa-resource-visit-path (concat base "alias") (list :session session))
                        :type 'niwa-resource-error)
          (test-niwa-output--call nil "apply-patch" :patch
                                  (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" link))
          (should (file-exists-p file))
          (should (string-search base (test-niwa-output--call t "read" :file_path "sessions://current/executions/")))
          (dolist (text (list (test-niwa-output--call t "read" :file_path "sessions://current/executions/output/")
                              (test-niwa-output--call t "glob" :pattern "**/*" :path base)
                              (test-niwa-output--call t "grep" :pattern "needle" :path base :output_mode "content")))
            (should (string-search link text))
            (should-not (string-match-p "private\\|niwa-spool\\|pending-executions" text)))
          (let ((page (test-niwa-output--call t "read" :file_path link :offset 2 :limit 1)))
            (should (string-search "needle" page))
            (should-not (string-search "last" page)))
          (with-current-buffer peer
            (dolist (target (list base link))
              (test-niwa-output--call nil "read" :file_path target)
              (test-niwa-output--call nil "glob" :pattern "*" :path target)
              (test-niwa-output--call nil "grep" :pattern "needle" :path target))))))))

(defun test-niwa-output--running-search (root base action)
  "Hold a real helper over restored BASE until ACTION, using ROOT for a marker."
  (let* ((session niwa--session) (owner "/root/reader")
         (output (niwa-resource-output-p base))
         (marker (file-name-concat root (concat (if output "output-" "virtual-") (symbol-name action))))
         (start (symbol-function 'niwa-execution-start-one-shot))
         cancel input scratch finish outcomes)
    (unwind-protect
        (cl-letf (((symbol-function 'niwa-execution-start-one-shot)
                   (lambda (deliver &rest options)
                     (setq input (car (last (plist-get options :command)))
                           scratch (plist-get options :workdir))
                     (setf (plist-get options :command)
                           (list "sh" "-c" ": > \"$1\"; exec sleep 30" "helper" marker))
                     (apply start (lambda (value) (setq finish (lambda () (funcall deliver value))))
                            options))))
          (let ((niwa--current-request (niwa-request--create :origin owner :session session)))
            (setq cancel (niwa-pipeline-run-tool-outcome
                          (niwa-tool-ensure "grep") (lambda (value) (push value outcomes))
                          (list :pattern "needle" :path base))))
          (with-temp-buffer
            (niwa-test--await 8 "Output helper did not start" (file-exists-p marker)))
          (should-not (file-remote-p scratch))
          (should (file-directory-p scratch))
          (should (file-exists-p (file-name-concat input (if output "executions/retained.log" "session/executions"))))
          (if (eq action 'teardown)
              (progn
                (should (= 1 (niwa-execution-stop-owner session owner)))
                (should-not outcomes))
            (funcall cancel)
            (niwa-test--await 5 "Output helper did not stop" finish)
            (should (file-directory-p input))
            (funcall finish)
            (setq finish nil)
            (should (equal '(cancelled) (mapcar (lambda (r) (plist-get r :reason)) outcomes))))
          (niwa-test--await 5 "Leaked output view" (not (file-exists-p input)))
          (should-not (file-exists-p scratch)))
      (when cancel (funcall cancel))
      (when finish (funcall finish)))))

(defun test-niwa-output--pending-proof (base file)
  "Replace migrated gzip FILE beneath BASE while a registered read is pending."
  (let* ((handle "executions/old.log")
         (link (concat base handle))
         (archive (concat file ".gz"))
         (remote-file-name-inhibit-cache t)
         (replacement (concat file ".replacement"))
         outcome)
    (with-temp-file file (insert "first\nstale raw\n"))
    (should (zerop (call-process "python3" nil nil nil "-c"
                                 (concat "import gzip,sys; gzip.open(sys.argv[1],'wb').write(b'first\\npublished needle\\n');"
                                         "gzip.open(sys.argv[2],'wb').write(b'first\\nwrong needle\\n')")
                                 archive replacement)))
    (setf (niwa-session-output-bindings niwa--session)
          (list (list :session-id (niwa-session-session-id niwa--session) :handle handle :compressed t
                      :sha256 (secure-hash 'sha256 (niwa-session-artifacts-read-file-raw archive)))))
    (unwind-protect
        (progn
          (let ((read-raw (symbol-function 'niwa-session-artifacts-read-file-raw))
                (bindings (niwa-session-output-bindings niwa--session))
                (raw (list :session-id (niwa-session-session-id niwa--session) :handle "executions/retained.log"
                           :sha256 (secure-hash 'sha256 "first\npublished needle\n")))
                archive-reads)
            (cl-letf (((symbol-function 'niwa-session-artifacts-read-file-raw)
                       (lambda (path)
                         (when (string-suffix-p ".gz" path) (push path archive-reads))
                         (funcall read-raw path))))
              (should (string-search "published needle" (test-niwa-output--call t "read" :file_path link :offset 2 :limit 1)))
              (setf (niwa-session-output-bindings niwa--session) (list raw))
              (should (string-search "old.log" (test-niwa-output--call t "grep" :pattern "needle" :path base)))
              (setf (plist-get raw :sha256) (secure-hash 'sha256 "other"))
              (test-niwa-output--call nil "grep" :pattern "needle" :path base)
              (setf (niwa-session-output-bindings niwa--session) bindings)
              (should-not archive-reads)))
          (niwa-pipeline-run-tool-outcome
           (niwa-tool-ensure "read") (lambda (value) (setq outcome value)) (list :file_path link :offset 2 :limit 1))
          (should-not outcome)
          (rename-file replacement archive t)
          (niwa-test--await 5 "Missing delayed read" outcome)
          (should-not (string-search "wrong needle" (plist-get outcome :result)))
          (should (eq 'error (plist-get outcome :status)))
          (test-niwa-output--call nil "read" :file_path link)
          (test-niwa-output--call nil "grep" :pattern "needle" :path (concat base "executions/")))
      (setf (niwa-session-output-bindings niwa--session) nil)
      (delete-file archive)
      (delete-file file))))

(niwa-deftest niwa-resource-executions-reopen
  (:quiet t :doc "Restore portable output from its publication, never a conflicting fixed copy")
  (let* ((root (file-name-as-directory (make-temp-file "niwa-reopen-output-" t)))
         (host "output-reopen")
         (base "sessions://main-remote-restore/executions/output/")
         (name "tool-results/executions/retained.log")
         (link (concat base "executions/retained.log"))
         (niwa-session-durability--disclosed-targets (make-hash-table :test #'equal))
         restored)
    (unwind-protect
        (niwa-test--with-local-shell-tramp (list host)
          (cl-destructuring-bind (workspace owner directory _segment)
              (test-niwa-session-persistence--make-remote-restore-fixture host root "Saved chat\n")
            (let ((fixed (file-name-concat directory name))
                  (sidecar (niwa-session-artifacts-sidecar-path directory)))
              (puthash (niwa-execution-target-identity (niwa-session-execution-target owner))
                       t niwa-session-durability--disclosed-targets)
              (should (niwa-session-durability-lease-acquire directory "publisher" owner))
              (unwind-protect
                  (niwa-session-publication-publish
                   owner (list (list :path fixed :content "first\npublished needle\n")
                               (list :path sidecar :content (niwa-session-artifacts-read-file-raw sidecar)
                                     :commit-marker t)))
                (niwa-session-durability-lease-release directory owner))
              (make-directory (file-name-directory fixed) t)
              (with-temp-file fixed (insert "stale needle\n"))
              (unwind-protect
                  (with-current-buffer (setq restored (niwa-session-persistence-restore directory nil nil workspace))
                    (should-not (eq owner niwa--session))
                    (let ((published (plist-get (cdr (assoc name (plist-get (niwa-session-publication niwa--session)
                                                                            :artifacts))) :published)))
                      (should (file-regular-p published))
                      (let ((visit (niwa-resource-visit-path link (list :session niwa--session))))
                        (should (string-search "published needle" (niwa-session-artifacts-read-file-raw visit))))
                      (save-window-excursion
                        (delete-other-windows)
                        (switch-to-buffer restored)
                        (niwa-view--display-catalog base)
                        (let ((listing (window-buffer (next-window))) shown)
                          (unwind-protect
                              (progn
                                (select-window (next-window))
                                (goto-char (point-min))
                                (search-forward link)
                                (button-activate (button-at (1- (point))))
                                (setq shown (window-buffer (selected-window)))
                                (with-current-buffer shown
                                  (should buffer-read-only)
                                  (should-not buffer-offer-save)
                                  ;; Visit the logical name, never immutable storage.
                                  (should (equal buffer-file-name fixed))
                                  (should (equal "first\npublished needle\n" (buffer-string)))))
                            (when (and shown (not (eq shown restored))) (kill-buffer shown))
                            (unless (eq listing restored) (kill-buffer listing)))))
                      (dolist (target (list base "sessions://current/executions/"))
                        (test-niwa-output--running-search root target 'teardown)
                        (test-niwa-output--running-search root target 'cancel))
                      (let (late)
                        (let ((cancel (niwa-pipeline-run-tool-outcome
                                       (niwa-tool-ensure "grep") (lambda (value) (push value late))
                                       (list :pattern "needle" :path base))))
                          (should (functionp cancel))
                          (funcall cancel)
                          (funcall cancel)
                          (should (equal '(cancelled) (mapcar (lambda (r) (plist-get r :reason)) late)))))
                      (should (string-search "published needle" (test-niwa-output--call t "read" :file_path link :offset 2 :limit 1)))
                      (dolist (target (list base link))
                        (let ((text (test-niwa-output--call t "grep" :pattern "needle" :path target :output_mode "content")))
                          (should (string-search "published needle" text))
                          (should-not (string-search "stale" text))))
                      (test-niwa-output--pending-proof base (file-local-name (file-name-concat directory "tool-results/executions/old.log")))
                      (dolist (state '(corrupt missing))
                        (if (eq state 'corrupt) (with-temp-file published (insert "wrong needle"))
                          (delete-file published))
                        (test-niwa-output--call nil "read" :file_path link)
                        (test-niwa-output--call nil "grep" :pattern "needle" :path base))))
                (when (buffer-live-p restored)
                  (test-niwa-session-persistence--release-and-kill
                   restored (buffer-local-value 'niwa--session restored)))))))
      (niwa-workspace-clear-registry)
      (delete-directory root t))))

(niwa-deftest niwa-resource-artifact-card-migration
  (:quiet t :doc "Only actionable old patch cards block CLI publication, not prose or tool arguments")
  (dolist (card '(historical t project container indirect failed nil))
    (let* ((root (make-temp-file "niwa-card-migration-" t))
           (workspace (test-niwa-session-persistence--make-workspace root))
           (niwa-session-codec-format-version "v0.9.0")
           (source (test-niwa-history-search--source workspace "cards" ""))
           (owner (car source)) (buffer (cdr source))
           (directory (niwa-session-save-path owner))
           (path "shared://landing/files/site.css")
           (name (pcase card ('historical "ToolCall") ((or 'project 'container 'indirect) "eval")
                        (_ "ApplyPatch")))
           (data (list :kind 'patch :applied 1 :files
                       (list (list :kind 'update :path (if card path "style.css") :size 20)))))
      (unwind-protect
          (progn
            (with-current-buffer buffer
              (goto-char (point-max))
              (when (eq card 'failed) (setq data (plist-put data :status 'error)))
              (unless (equal name "ApplyPatch")
                (setq data (list :kind (if (eq card 'historical) 'ptc 'eval) :outcome 'completed
                                 :direct-tool (unless (eq card 'indirect) "ApplyPatch")
                                 :calls (list (list :tool "ApplyPatch" :status 'success :render-data data)))))
              (insert path "\n\n" (propertize "Updating." 'gptel 'response)
                      (format "\n\n#+begin_tool (%s)\n" name)
                      (propertize (concat (format "(:name %S :args (:patch %S))\n\nApplied." name path)
                                          (niwa-tool-render-data-format data "call"))
                                  'gptel '(tool . "call")) "\n#+end_tool\n\n")
              (niwa-session-artifacts-save owner buffer t)
              (when (memq card '(project container))
                (niwa-session-artifacts-rotate-segment owner buffer "Summarized")))
            (test-niwa-session-persistence--release-and-kill buffer owner)
            (let* ((other (test-niwa-history-search--source workspace "another" "Safe"))
                   (peer (niwa-session-save-path (car other)))
                   (target (pcase card ('project root) ('container (file-name-concat root ".niwa" "sessions"))
                                  (_ directory))))
              (test-niwa-session-persistence--release-and-kill (cdr other) (car other))
              (let ((before (niwa-migrate-session--snapshot directory))
                    (unchanged (niwa-migrate-session--snapshot peer)))
              (with-temp-buffer
                (let ((status (call-process
                               (expand-file-name invocation-name invocation-directory) nil t nil
                               "--batch" "-Q" "--eval"
                               (prin1-to-string `(setq load-path ',load-path debug-on-error nil))
                               "-l" (file-name-concat (file-name-directory (locate-library "niwa"))
                                                      "scripts" "migrate-sessions.el")
                               "-f" "niwa-migrate-session-main" "--" target)))
                  (if (memq card '(historical t project container))
                      (progn
                        (should-not (zerop status))
                        (should (string-search "artifact card" (buffer-string)))
                        (should-not (string-search path (buffer-string)))
                        (should (equal before (niwa-migrate-session--snapshot directory)))
                        (should (equal unchanged (niwa-migrate-session--snapshot peer))))
                    (should (zerop status))
                    (should (string-search "MIGRATED" (buffer-string)))))))))
        (when (buffer-live-p buffer) (test-niwa-session-persistence--release-and-kill buffer owner))
        (delete-directory root t)
        (niwa-workspace-clear-registry)))))

(niwa-deftest niwa-resource-contribution-migration
  (:quiet t :doc "A migrated conversation rediscovers the same contribution without rebinding legacy prose")
  (let* ((root (make-temp-file "niwa-contribution-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (niwa-shared-editing--runtimes (make-hash-table :test #'equal))
         (niwa-artifact-lease--held (make-hash-table :test #'equal))
         (current niwa-session-codec-format-version)
         (niwa-session-codec-format-version "v0.9.0")
         (source (test-niwa-history-search--source workspace "author" ""))
         (owner (car source)) (buffer (cdr source))
         (directory (niwa-session-save-path owner))
         path legacy before)
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (let* ((created (test-niwa-output--call t "artifact-create" :kind "document" :title "Draft"))
                   (id (plist-get (niwa-shared-editing--parse created) :id)))
              (test-niwa-output--call t "artifact-edit" :artifact (concat "artifact://" id) :action "patch"
                                      :changes [(:id "retained-block" :after (:type "paragraph"))])
              (setq path (concat "artifact://" id "/history")
                    legacy (concat "shared://" id "/history")
                    before (test-niwa-output--call t "read" :file_path path))
              (should (string-match-p "revision 2.*Agent: /root.*[0-9]T.*Z.*retained-block" before))
              (insert "Authored reference: " legacy "\n")
              (niwa-session-artifacts-save owner buffer t)))
          (test-niwa-session-persistence--release-and-kill buffer owner)
          (niwa-shared-editing-stop)
          (niwa-artifact-lease-release-all)
          (let ((niwa-session-codec-format-version current))
            (dolist (status '(migrated current))
              (should (eq status (plist-get (cdar (niwa-migrate-sessions directory)) :status))))
            (with-current-buffer (setq buffer (niwa-session-persistence-restore directory nil nil workspace))
              (setq owner niwa--session)
              (should (string-search legacy (buffer-string)))
              (test-niwa-output--call nil "read" :file_path legacy)
              (let ((link (string-trim (test-niwa-output--call t "grep" :path path :pattern "retained-block"))))
                (should (equal path link))
                (should (equal before (test-niwa-output--call t "read" :file_path link)))))))
      (niwa-shared-editing-stop)
      (niwa-artifact-lease-release-all)
      (when (buffer-live-p buffer) (test-niwa-session-persistence--release-and-kill buffer owner))
      (delete-directory root t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-resource-executions-migration
  (:quiet t :doc "Reopen proven tool evidence, not prose, a fork, a replacement log or a deliverable")
  (let* ((root (make-temp-file "niwa-output-migration-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (legacy "artifact://executions/build.log")
         (logical "segment-0001.chat.org")
         (row (list :execution-id "exec-old" :state 'completed :output-path legacy
                    :execution-output "failed\n" :output-bytes 7))
         (retired (list :execution-id "retired" :state 'completed
                        :output-path "artifact://executions/retired.log"
                        :execution-output "retired\n" :output-bytes 8))
         (ambiguous (list :execution-id "duplicate" :state 'completed
                          :output-path "artifact://executions/duplicate.log"
                          :execution-output "failed\n" :output-bytes 7))
         (nested (list :kind 'eval :calls (list (list :tool "Bash" :id "call/1" :render-data row)
                                               (list :tool "Bash" :id "call/2" :render-data retired)
                                               (list :tool "Bash" :id "call/3" :render-data ambiguous)
                                               (list :tool "Bash" :id "call/4" :render-data
                                                     (plist-put (copy-sequence ambiguous) :execution-id "different")))))
         (prose (concat "See " legacy " or artifact://executions/files/build.log"))
         (message (list :type 'EXECUTION :sender "/root" :recipient "/root" :timestamp 1
                        :id "pending" :payload prose :meta (list :execution-id "exec-old" :output-path legacy)))
         (current niwa-session-codec-format-version)
         (niwa-session-codec-format-version "v0.9.0")
         (source (test-niwa-history-search--source workspace "output" ""))
         (owner (car source)) (buffer (cdr source))
         (directory (niwa-session-save-path owner))
         (file (file-name-concat directory "tool-results/executions/build.log"))
         (link (concat (niwa-resource-output-prefix owner) "executions/build.log")))
    (unwind-protect
        (progn
          (make-directory (file-name-directory file) t)
          (with-temp-file file (insert "failed\n"))
          (copy-file file (file-name-concat (file-name-directory file) "duplicate.log"))
          (should (zerop (call-process "python3" nil nil nil "-c"
                                       "import gzip,sys; gzip.open(sys.argv[1], 'wb').write(b'retired\\n')"
                                       (file-name-concat (file-name-directory file) "retired.log.gz"))))
          (niwa-artifact-store-create-meta workspace "executions" "build.log")
          (with-temp-file (niwa-artifact-store-file-path workspace "executions" "build.log")
            (insert "passed\n"))
          (with-current-buffer buffer
            (goto-char (point-max))
            (insert prose "\n\n" (propertize "Checking." 'gptel 'response)
                    "\n\n#+begin_tool (Eval)\n"
                    (propertize (concat "(:name \"Eval\" :args nil)\n\n" prose
                                        (niwa-tool-render-data-format nested "call"))
                                'gptel '(tool . "call"))
                    "\n#+end_tool\n\n")
            (setf (niwa-session-turn-count owner) 1
                  (niwa-session-messages owner)
                  (list message (plist-put (copy-tree message) :id "second")))
            (setf (plist-get (plist-get (cadr (niwa-session-messages owner)) :meta) :execution-id) "wrong")
            (niwa-session-artifacts-save owner buffer t))
          (test-niwa-session-persistence--release-and-kill buffer owner)
          (let* ((niwa-session-codec-format-version current)
                 (before (niwa-session-artifacts-read-artifact owner logical)))
            (should (eq 'migrated (plist-get (cdar (niwa-migrate-sessions directory)) :status)))
            (with-current-buffer (setq buffer (niwa-session-persistence-restore directory nil nil workspace))
              (setq owner niwa--session)
              (should (equal before (niwa-session-artifacts-read-artifact owner logical)))
              (should (string-search prose (buffer-string)))
              (let* ((turn (concat "sessions://current/history/turns/"
                                   (plist-get (cadar (niwa-session-prompt-index owner)) :exchange-id)))
                     (text (test-niwa-output--call t "read" :file_path turn)))
                (should (string-search prose text))
                (should (string-search link text))
                (should (string-search "executions/retired.log" text))
                (should-not (string-search "duplicate.log" text))
                (should (string-search "Full output unavailable" text))
                (save-window-excursion
                  (let ((name (format "*%s*" turn)))
                    (unwind-protect
                        (progn
                          (niwa-view--display-catalog turn)
                          (should (get-buffer-window name))
                          (niwa-test--await 8 "Missing reopened turn"
                            (with-current-buffer name (string-search prose (buffer-string))))
                          (with-current-buffer name
                            (search-forward prose)
                            (should-not (text-property-not-all (match-beginning 0) (point) 'button nil))
                            (search-forward link)
                            (button-activate (button-at (match-beginning 0))))
                          (with-current-buffer (window-buffer (selected-window))
                            (should (equal file (buffer-file-name)))
                            (should (equal "failed\n" (buffer-string)))))
                      (when-let* ((shown (get-buffer name))) (kill-buffer shown))
                      (when-let* ((log (get-file-buffer file))) (kill-buffer log))))))
              (let ((mail (niwa-session-messages owner)))
                (should (equal '("pending" "second") (mapcar (lambda (m) (plist-get m :id)) mail)))
                (should (equal prose (plist-get (car mail) :payload)))
                (should (equal link (plist-get (plist-get (car mail) :meta) :output-path)))
                (should-not (plist-get (plist-get (cadr mail) :meta) :output-path)))
              (cl-labels ((path (session id facts)
                            (plist-get (niwa-session-output-project session logical id facts) :output-path)))
                (let* ((restored (niwa-tool-render-data-for-tool buffer "call"))
                       (projected (niwa-session-output-project owner logical "call" restored))
                       (child (plist-get (car (plist-get projected :calls)) :render-data)))
                  (should (equal link (plist-get child :output-path)))
                  (should (equal legacy (plist-get row :output-path)))
                  (let* ((output (test-niwa-output--call t "read" :file_path (plist-get child :output-path)))
                         (catalog (test-niwa-output--call t "read" :file_path "artifact://"))
                         (id (cadr (split-string catalog)))
                         (overview (test-niwa-output--call t "read" :file_path id))
                         (files (concat id "/files"))
                         (listing (test-niwa-output--call t "read" :file_path files))
                         (page (cadr (split-string listing)))
                         (content (test-niwa-output--call t "read" :file_path page)))
                    (should (equal "artifact://executions" id))
                    (should (string-search files overview))
                    (should (equal "artifact://executions/files/build.log" page))
                    (should (string-search "failed" output))
                    (should-not (string-search "passed" output))
                    (should (string-search "passed" content))
                    (should-not (string-search "failed" content))
                    (let (views)
                      (cl-letf (((symbol-function 'display-buffer) (lambda (buf &rest _) (push buf views))))
                        (unwind-protect
                            (progn
                              (niwa-view--visit-resource "artifact://")
                              (dolist (target (list files page))
                                (with-current-buffer (car views)
                                  (search-forward target)
                                  (button-activate (button-at (match-beginning 0)))))
                              (with-current-buffer (car views)
                                (should (string-search "passed" (buffer-string)))
                                (should-not (string-search "failed" (buffer-string)))))
                          (mapc #'kill-buffer views))))
                    (test-niwa-output--call nil "read" :file_path legacy)))
                (should (equal link (path owner "call/1" row)))
                (should-not (path owner "call/3" ambiguous))
                (let ((address (path owner "call/2" retired)))
                  (should (equal (concat (niwa-resource-output-prefix owner) "executions/retired.log") address))
                  (should (string-search "retired" (test-niwa-output--call t "read" :file_path address)))
                  (with-temp-file (file-name-concat (file-name-directory file) "retired.log") (insert "changed\n"))
                  (should-not (path owner "call/2" retired)))
                (goto-char (point-min))
                (let* ((start (text-property-any (point-min) (point-max) 'gptel 'response))
                       (from (progn (goto-char start) (search-forward "#+begin_tool (Eval)\n") (point)))
                       (call (niwa-view--tool-call-parse buffer from (progn (search-forward "#+end_tool") (line-beginning-position))))
                       (child (car (plist-get (plist-get call :render-data) :calls))))
                  (ert-info ((format "Parsed: %S; property: %S" call (get-text-property from 'gptel)))
                    (should (equal link (plist-get (plist-get child :render-data) :output-path)))))
                (let ((record (niwa-view-audit-execution-record owner buffer "exec-old")))
                  (should (equal link (plist-get (plist-get record :facts) :output-path))))
                (let ((rewound (niwa-session-rewind--rewind-candidate owner '(:segment 1 :cum-turn 1))))
                  (should-not (path rewound "call/1" row)))
                (should-not (path owner "other" row))
                (should-not (path owner "call/1" (plist-put (copy-sequence row) :execution-id "new")))
                (let ((fork (copy-sequence owner)))
                  (setf (niwa-session-session-id fork) "fork")
                  (should-not (path fork "call/1" row)))
                (with-temp-file file (insert "passed\n"))
                (should-not (path owner "call/1" row))
                (let* ((turn (concat "sessions://current/history/turns/"
                                     (plist-get (cadar (niwa-session-prompt-index owner)) :exchange-id)))
                       (text (test-niwa-output--call t "read" :file_path turn)))
                  (should (string-search prose text))
                  (should-not (string-search link text))
                  (should-not (string-search "executions/retired.log" text))
                  (should (string-search "Full output unavailable" text)))
                ;; A queued or already rendered link must fail at use, too.
                (test-niwa-output--call nil "read" :file_path link)
                (should-not (niwa-resource-visit-path link (list :session owner)))
                (delete-file file)
                (should-not (path owner "call/1" row))))))
      (when (buffer-live-p buffer) (test-niwa-session-persistence--release-and-kill buffer owner))
      (delete-directory root t)
      (niwa-workspace-clear-registry))))

(defun test-niwa-output--guest-result (buffer id &optional owner)
  "Fetch ID for OWNER as a view-only guest of BUFFER."
  (let* ((guests (make-hash-table :test #'eql))
         (room (list :session (buffer-local-value 'niwa--session buffer)
                     :data-buffer buffer :transport 'transport :guests guests))
         sent)
    (puthash 1 (list :ready t :writable nil) guests)
    (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
               (lambda (_transport _peer frame) (setq sent frame) t)))
      (niwa-collaboration--handle-execution-result-get
       room 1 (list :reqId 1 :owner (or owner "/root") :executionId id)))
    (should (equal "child" (plist-get sent :source)))
    (list (plist-get sent :output) (plist-get sent :truncated))))

(niwa-deftest niwa-resource-executions-guest-reopen
  (:quiet t :doc "Show result reopens a manifest-proven log beyond the saved preview")
  (let* ((root (make-temp-file "niwa-guest-reopen-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (current niwa-session-codec-format-version)
         (niwa-session-codec-format-version "v0.9.0")
         (source (test-niwa-history-search--source workspace "output" ""))
         (owner (car source)) (buffer (cdr source))
         (directory (niwa-session-save-path owner))
         (file (file-name-concat directory "tool-results/executions/build.log"))
         (agent "agents/worker.chat.org") child
         (facts '(:execution-id "build" :state completed :output-bytes 7
                  :output-path "artifact://executions/build.log"
                  :execution-output "fail" :output-preview-truncated-p t)))
    (unwind-protect
        (progn
          (should (niwa-session-artifacts-publish-text owner file "failed\n" 'utf-8-unix))
          (with-current-buffer buffer
            (insert "Check.\n\n" (propertize "Checking." 'gptel 'response)
                    "\n\n#+begin_tool (bash)\n"
                    (propertize (concat "(:name \"bash\" :args nil)\n\ninitial"
                                        (niwa-tool-render-data-format facts "call"))
                                'gptel '(tool . "call"))
                    "\n#+end_tool\n\n"
                    (niwa--format-hook-audit-record
                     '(:type execution-breadcrumb :owner "/root" :execution-id "build"
                       :tool-use-id "call" :facts (:execution-id "build" :outcome failure))))
            (cl-loop for (type id body) in '((execution-archive "archive" "fail A\n")
                                             (execution-completion "completion" "fail B\n")
                                             (execution-breadcrumb "child" "fail C\n")
                                             (execution-completion "unpublished" nil)) do
                     (let ((data (copy-sequence facts))
                           (path (file-name-concat (file-name-directory file) (concat id ".log"))))
                       (setf (plist-get data :execution-id) id
                             (plist-get data :output-path) (concat "artifact://executions/" id ".log"))
                       (if body (should (niwa-session-artifacts-publish-text owner path body 'utf-8-unix))
                         (with-temp-file path (insert "fail D\n")))
                       (if (eq type 'execution-breadcrumb)
                           (with-temp-buffer
                             (org-mode)
                             (insert ":PROPERTIES:\n:GPTEL_BOUNDS: nil\n:END:\n\n"
                                     (niwa--format-hook-audit-record
                                      (list :type type :owner "/root/worker" :execution-id id
                                            :tool-use-id id :facts data)))
                             (niwa-session-artifacts-stabilize-gptel-bounds)
                             (should (niwa-session-artifacts-publish-text
                                      owner (file-name-concat directory agent) (buffer-string) 'utf-8-unix)))
                         (insert (niwa--format-hook-audit-record
                                  (list :type 'execution-breadcrumb :owner "/root" :execution-id id
                                        :tool-use-id id :facts (list :execution-id id :outcome 'failure)))
                                 (niwa--format-hook-audit-record
                                  (list :type type :owner "/root" :tool-use-id id :render-data data))))))
            (niwa-session-artifacts-save owner buffer t))
          (test-niwa-session-persistence--release-and-kill buffer owner)
          (let ((niwa-session-codec-format-version current))
            (should (eq 'migrated (plist-get (cdar (niwa-migrate-sessions directory)) :status)))
            (setq buffer (niwa-session-persistence-restore directory nil nil workspace)
                  owner (buffer-local-value 'niwa--session buffer))
            (should (equal '("failed\n" nil) (test-niwa-output--guest-result buffer "build")))
            (niwa-session-artifacts-rotate-segment owner buffer "Summarized")
            (should (equal '("failed\n" nil) (test-niwa-output--guest-result buffer "build")))
            (should (equal '("fail A\n" nil) (test-niwa-output--guest-result buffer "archive")))
            (should (equal '("fail B\n" nil) (test-niwa-output--guest-result buffer "completion")))
            (setq child (niwa-session-artifacts-read-transcript-segment owner (list :logical agent)))
            (with-current-buffer child (setq-local niwa--session owner))
            (setf (niwa-session-agent-registry owner)
                  (list (cons "/root/worker" (niwa-agent-record--create
                                              :path "/root/worker" :conversation-buffer child))))
            (should (equal '("fail C\n" nil)
                           (test-niwa-output--guest-result buffer "child" "/root/worker")))
            (should (equal '("fail" t) (test-niwa-output--guest-result buffer "unpublished")))
            (with-temp-file file (insert "passed\n"))
            (should (equal '("fail" t) (test-niwa-output--guest-result buffer "build")))
            (delete-file file)
            (should (equal '("fail" t) (test-niwa-output--guest-result buffer "build")))))
      (when (buffer-live-p child) (kill-buffer child))
      (when (buffer-live-p buffer) (test-niwa-session-persistence--release-and-kill buffer owner))
      (delete-directory root t)
      (niwa-workspace-clear-registry))))

(provide 'test-niwa-resource-executions)
;;; test-niwa-resource-executions.el ends here
