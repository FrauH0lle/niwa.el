;;; test-niwa-schedule-resource.el --- schedule inspection -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the registered tools on inert schedules in a disposable workspace.

;;; Code:

(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-roster-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-roster-test-support"))
(require 'niwa-chat)
(require 'niwa-execution)
(require 'niwa-pipeline)
(require 'niwa-resource-capf)
(require 'niwa-tools)
(require 'niwa-schedule)

(defun niwa-schedule-resource-test--call (success name &rest args)
  "Run NAME with ARGS and assert expected SUCCESS."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome
     (niwa-tool-ensure name) (lambda (value) (setq outcome value)) args)
    (niwa-test--await 10 "schedule inspection did not settle" outcome)
    (ert-info ((format "%s %S: %S" name args outcome))
      (should (eq success (eq 'success (plist-get outcome :status))))
      (plist-get outcome :result))))

(defun niwa-schedule-resource-test--read (address &rest args)
  "Read ADDRESS with ARGS."
  (apply #'niwa-schedule-resource-test--call t "read" :file_path address args))

(niwa-deftest niwa-schedule-resource-wakes
  (:doc "The caller's background link lists only its wakes with schedule timing" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Owner" t workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let* ((dir (concat "sessions://" (niwa-session-session-id niwa--session) "/schedules/"))
             (wakes '((:id "w-1abcde" :status pending :note "Check β" :created-at 1700000000
                       :timing (:kind interval :seconds 1200) :due 1700001200 :expires-at 1700010000)
                      (:id "w-2abcde" :status expired :note "Old" :created-at 1700000000
                       :timing (:kind once :at 1700000060) :due 1700000060 :expired-at 1700000090))))
        (unwind-protect
            (progn
              (setf (niwa-session-schedules niwa--session) (copy-tree wakes))
              (let ((meta (niwa-schedule-resource-test--read "sessions://current"))
                    (listing (niwa-schedule-resource-test--read "sessions://current/schedules/")))
                (should (string-search dir meta))
                (should (= 2 (cl-count-if (lambda (line) (string-search dir line)) (split-string listing "\n"))))
                (dolist (wake wakes)
                  (let* ((link (concat dir (plist-get wake :id))) (item (niwa-schedule-resource-test--read link)))
                    (should (string-search link listing))
                    (dolist (field (append (list (plist-get wake :id) "\"target\":\"session\"" (plist-get wake :note)
                                                 (niwa-schedule-format-time (plist-get wake :due))
                                                 (symbol-name (plist-get wake :status)))
                                           (when-let* ((expires (plist-get wake :expires-at)))
                                             (list "every 20m 00s" (niwa-schedule-format-time expires)))))
                      (should (string-search field item))
                      (should (string-search field listing)))))
                (should (equal wakes (niwa-session-schedules niwa--session)))
                (should-not payloads)))
          (setf (niwa-session-schedules niwa--session) nil))))))

(defun niwa-schedule-resource-test--store (workspace file record)
  "Write synthetic RECORD to FILE in WORKSPACE's disposable schedule store."
  (let ((path (file-name-concat (niwa-workspace-state-dir workspace) "schedules" file)))
    (make-directory (file-name-directory path) t)
    (with-temp-file path (prin1 record (current-buffer)))
    path))

(defun niwa-schedule-resource-test--job (workspace &optional sid)
  "Install a fresh job or a Watchdog bound to SID in WORKSPACE."
  (let ((id (if sid "s-a00123" "s-b12345")))
    (niwa-schedule-resource-test--store
     workspace (concat id "/schedule.eld")
     (append (list :id id :status 'active :created-at 1700000000 :due 1700000900
                   :timing '(:kind interval :seconds 900) :name (if sid "Watchdog" "Sweep")
                   :prompt "Inspect β" :preset 'niwa-standard :overlap 'skip
                   :mode (if sid 'bound 'fresh)
                   :policy '(:model-provider "co-test:co-main" :reasoning-effort nil))
             (when sid (list :session-id sid :watchdog-scope 'unattended :keep-running-on-failure t
                             :hold-reason (format "Bound session %s or its store is unreadable" sid)))))))

(niwa-deftest niwa-schedule-resource-jobs
  (:doc "Bound Watchdog and fresh jobs stay workspace-owned, even when bound to the caller" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Owner" t workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let* ((sid (niwa-session-session-id niwa--session))
             (file (niwa-schedule-resource-test--job workspace sid))
             (before (with-temp-buffer (insert-file-contents file) (buffer-string)))
             (dir "workspace://schedules/"))
        (niwa-schedule-resource-test--job workspace)
        (let ((listing (niwa-schedule-resource-test--read dir)))
          (should (string-search dir (niwa-schedule-resource-test--read "workspace://")))
          (should (= 2 (cl-count-if (lambda (line) (string-search dir line)) (split-string listing "\n"))))
          (pcase-dolist (`(,id ,name ,mode) '(("s-a00123" "Watchdog" "bound") ("s-b12345" "Sweep" "fresh")))
            (let* ((link (concat dir id)) (item (niwa-schedule-resource-test--read link)))
              (should (string-search link listing))
              (dolist (field (list id "\"target\":\"workspace\"" name mode "Inspect β" "co-test:co-main" "niwa-standard"
                                   "active" (niwa-schedule-format-time 1700000900) "every 15m 00s"))
                (should (string-search field item)))
              (should (string-search (concat link "/runs/") item))
              (when (equal mode "bound")
                (should (string-search (concat "sessions://" sid) item)))))
          (should-not (string-search "Watchdog" (niwa-schedule-resource-test--read "sessions://current/schedules/")))
          (niwa-schedule-resource-test--call nil "read" :file_path "sessions://current/schedules/s-a00123")
          (should (equal before (with-temp-buffer (insert-file-contents file) (buffer-string))))
          (should-not (file-exists-p (file-name-concat (file-name-directory file) "runs")))
          (should-not payloads))))))

(defun niwa-schedule-resource-test--run (workspace sid &optional at)
  "Write a synthetic execution record targeting SID at AT in WORKSPACE."
  (niwa-schedule-resource-test--store
   workspace (format "s-b12345/runs/%d.eld" (or at 1700000900))
   (list :schedule-id "s-b12345" :scheduled-at (or at 1700000900) :fired-at 1700000901
         :status 'launched :session-id sid :outcome 'done :settled-at 1700000920
         :holder '(:host "private-host") :notified t)))

(niwa-deftest niwa-schedule-resource-runs
  (:doc "Run links open visible execution metadata, not missing or Inbox-hidden sessions" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Owner" t workspace))
           (peer (niwa--chat-buffer "Sweep result" t workspace))
           (sid (niwa-session-session-id (buffer-local-value 'niwa--session peer)))
           (target (concat "sessions://" sid))
           (dir "workspace://schedules/s-b12345/runs/")
           (link (concat dir "1700000900")))
      (niwa-schedule-resource-test--job workspace)
      (niwa-schedule-resource-test--job workspace sid)
      (niwa-schedule-resource-test--run workspace sid)
      (niwa-schedule-resource-test--run workspace "missing-secret" 1700000910)
      (with-current-buffer caller
        (niwa--ensure-chat-preset caller)
        (let ((listing (niwa-schedule-resource-test--read dir))
              (item (niwa-schedule-resource-test--read link)))
          (dolist (field (list link "launched" "done" "notified" target))
            (should (string-search field listing))
            (should (string-search field item)))
          (should (string-search "Sweep result" (niwa-schedule-resource-test--read target)))
          (should (string-search "unavailable" listing))
          (should-not (string-match-p "private-host\\|missing-secret" listing)))
        (niwa-coordination-set-external-origin niwa--session t)
        (dolist (addr (list dir link "workspace://schedules/" "workspace://schedules/s-a00123"))
          (let ((text (niwa-schedule-resource-test--read addr)))
            (should-not (string-search sid text))
            (should (string-search "unavailable" text))))
        (niwa-schedule-resource-test--call nil "read" :file_path target)
        (should-not (string-search sid (niwa-schedule-resource-test--call
                                        t "grep" :pattern "Watchdog" :path "workspace://schedules/" :output_mode "content")))
        (should-not payloads)))))

(niwa-deftest niwa-schedule-resource-search
  (:doc "Collection and exact searches cite the same bounded read lines and resolved IDs" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Owner" t workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let ((sid (niwa-session-session-id niwa--session)))
        (niwa-schedule-resource-test--job workspace)
        (niwa-schedule-resource-test--run workspace sid)
        (unwind-protect
            (progn
              (setf (niwa-session-schedules niwa--session)
                    '((:id "w-1abcde" :status pending :note "Private β" :due 1700001200)))
              (pcase-dolist (`(,dir ,id ,needle)
                             '(("workspace://schedules/" "s-b12345" "Inspect β")
                               ("workspace://schedules/s-b12345/runs/" "1700000900" "done")
                               ("sessions://current/schedules/" "w-1abcde" "Private β")))
                (let* ((address (concat dir id))
                       (link (string-replace "current" sid address)))
                  (dolist (path (list dir address))
                    (should (equal link (string-trim (niwa-schedule-resource-test--call
                                                     t "glob" :pattern (concat "*" (substring id -4)) :path path))))
                    (should-not (string-search link (niwa-schedule-resource-test--call
                                                     t "glob" :pattern needle :path path)))
                    (let ((hit (niwa-schedule-resource-test--call t "grep" :pattern needle :path path
                                                                 :output_mode "content" :head_limit 1)))
                      (should (string-search (concat link ":1:" link) hit))
                      (should (string-search needle hit))))
                  (let ((page (niwa-schedule-resource-test--read link :offset 1 :limit 1
                                                               :char_offset (length link))))
                    (should (string-search needle page))
                    (should-not (string-search "observed" page))))))
          (setf (niwa-session-schedules niwa--session) nil))))))

(defun niwa-schedule-resource-test--defer ()
  "Offer search and ordinary read, with schedule only through live eval."
  (setq-local niwa-preset-extra-tool-specs
              '((niwa-standard (:inspect tools) (:discoverable (:tool "schedule")) (:tool "glob") (:tool "grep"))))
  (niwa-preset-apply 'niwa-standard)
  (should-not (member "schedule" (mapcar #'gptel-tool-name gptel-tools))))

(niwa-deftest niwa-schedule-resource-deferred
  (:doc "A root with ordinary read and deferred schedule can inspect jobs on both engines" :quiet t)
  (niwa-roster-test--with-engines
    (niwa-schedule-resource-test--defer)
    (niwa-schedule-resource-test--job workspace)
    (pcase-let ((`(,names ,_ ,_ ,_ (,contract ,root ,listing ,job ,glob ,grep ,reply))
                 (niwa-roster-test--turn
                  "Inspect jobs."
                  '(("read" :file_path "tools://schedule") ("read" :file_path "workspace://")
                    ("read" :file_path "workspace://schedules/")
                    ("read" :file_path "workspace://schedules/s-b12345")
                    ("glob" :pattern "*" :path "workspace://schedules/")
                    ("grep" :pattern "Sweep" :path "workspace://schedules/" :output_mode "content")
                    ("eval" :expression "(niwa-call-tool \"schedule\" :action \"cancel\" :id \"s-b12345\")")))))
      (should (member "read" names))
      (should (member "eval" names))
      (should-not (member "schedule" names))
      (should (string-search "niwa-call-tool" contract))
      (should (string-search "schedule" contract))
      (should (string-search "workspace://" root))
      (should (string-search "workspace://schedules/" root))
      (dolist (result (list listing job glob grep))
        (should (string-search "workspace://schedules/s-b12345" result)))
      (should (string-search "Sweep" job))
      (should (string-search "s-b12345:1:" grep))
      (should (string-search "cancelled" reply)))))

(niwa-deftest niwa-schedule-resource-promotion
  (:doc "Plan promotes schedule without Eval only while its bridge grant survives" :quiet t)
  (niwa-roster-test--with-engines
    (niwa-schedule-resource-test--defer)
    (niwa-skills-test--write-skill
     (file-name-concat root ".niwa/skills") "closed"
     "name: closed\ndescription: No bridge\nbridge-tools: []" "Inspect $ARGUMENTS here")
    (niwa-skills-install session buffer)
    (niwa-schedule-resource-test--job workspace)
    (let ((calls '(("read" :file_path "workspace://schedules/s-b12345"))))
      (dolist (plan '(nil t))
        (when plan (niwa-plan-mode-enter session))
        (pcase-let ((`(,names ,input ,_ ,_ (,denied)) (niwa-roster-test--turn "$closed jobs" calls)))
          (should (string-search "Inspect jobs here" input))
          (should-not (member "schedule" names))
          (should (string-search "Only the owning root" denied))))
      (pcase-let ((`(,names ,_ ,_ ,_ (,job)) (niwa-roster-test--turn "Inspect jobs." calls)))
        (should-not (member "eval" names))
        (should (member "schedule" names))
        (should (string-search "Sweep" job))))))

(niwa-deftest niwa-schedule-resource-native
  (:doc "An empty skill bridge leaves an independently native schedule intact" :quiet t)
  (niwa-roster-test--with-engines
    (niwa-preset-apply 'niwa-standard)
    (niwa-preset-add-session-tool '(:tool "schedule"))
    (niwa-skills-test--write-skill
     (file-name-concat root ".niwa/skills") "closed"
     "name: closed\ndescription: No bridge\nbridge-tools: []" "Inspect $ARGUMENTS here")
    (niwa-skills-install session buffer)
    (niwa-schedule-resource-test--job workspace)
    (pcase-let ((`(,names ,input ,_ ,_ (,contract ,job))
                 (niwa-roster-test--turn
                  "$closed jobs"
                  '(("read" :file_path "tools://schedule") ("read" :file_path "workspace://schedules/s-b12345")))))
      (should (string-search "Inspect jobs here" input))
      (should (member "schedule" names))
      (should (string-search "Native: call schedule" contract))
      (should (string-search "Sweep" job)))))

(niwa-deftest niwa-schedule-resource-authority
  (:doc "Roster membership, child origins and Read-only skill grants do not confer schedule" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Owner" t workspace))
           (peer (niwa--chat-buffer "Peer" t workspace))
           (other (concat "sessions://" (niwa-session-session-id (buffer-local-value 'niwa--session peer))))
           (job "workspace://schedules/s-b12345")
           (run (concat job "/runs/1700000900")))
      (niwa-schedule-resource-test--job workspace)
      (with-current-buffer caller
        (niwa-schedule-resource-test--defer)
        (niwa-schedule-resource-test--run workspace (niwa-session-session-id niwa--session))
        (cl-labels ((deny (path)
                      (niwa-schedule-resource-test--call nil "read" :file_path path)
                      (dolist (tool '("glob" "grep"))
                        (niwa-schedule-resource-test--call nil tool :path path :pattern "*"))))
          (should-not (string-search "/schedules/" (niwa-schedule-resource-test--read other)))
          (deny (concat other "/schedules/"))
          (setq-local niwa--current-request
                      (niwa-request--create :origin "/root" :session niwa--session
                                            :context (list :buffer caller :tools gptel-tools)))
          (let ((niwa-tools--current-engine
                 (gptel-make-fsm :info (list :buffer caller :tools gptel-tools
                                             :niwa-request niwa--current-request)))
                (expr (format "(niwa-call-tool \"read\" :file_path %S)" run)))
            (should (string-search "done" (niwa-schedule-resource-test--call t "eval" :mode "live" :expression expr)))
            (setf (niwa-request-bridge-tools niwa--current-request) '("read" "glob" "grep"))
            (niwa-schedule-resource-test--call nil "eval" :mode "live" :expression expr))
          (dolist (origin '("/root" "/root/worker"))
            (setf (niwa-request-origin niwa--current-request) origin)
            (unless (equal origin "/root") (setf (niwa-request-bridge-tools niwa--current-request) :unrestricted))
            (dolist (root '("workspace://" "sessions://current"))
              (should-not (string-search "/schedules/" (niwa-schedule-resource-test--read root))))
            (mapc #'deny (list job run "workspace://schedules/" "sessions://current/schedules/")))
          (setq-local niwa--current-request nil))))))

(niwa-deftest niwa-schedule-resource-delivery
  (:doc "Pending searches retain their caller, but lose delivery on cancellation or revocation" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Owner" t workspace))
           (peer (niwa--chat-buffer "Execution" t workspace))
           (sid (niwa-session-session-id (buffer-local-value 'niwa--session peer)))
           (start (symbol-function 'niwa-execution-start-helper)))
      (niwa-schedule-resource-test--job workspace)
      (niwa-schedule-resource-test--run workspace sid)
      (with-current-buffer caller
        (niwa-schedule-resource-test--defer)
        (dolist (action '(deliver cancel restrict empty child replace hide))
          (setq-local niwa--current-request (niwa-request--create :session niwa--session :origin "/root"
                                                                 :bridge-tools :unrestricted))
          (let ((niwa-tools--current-engine
                 (gptel-make-fsm :info (list :buffer caller :tools gptel-tools :niwa-request niwa--current-request)))
                pending outcomes)
            (cl-letf (((symbol-function 'niwa-execution-start-helper)
                       (lambda (deliver &rest args)
                         (apply start (lambda (value) (setq pending (lambda () (funcall deliver value)))) args))))
              (let ((cancel (niwa-pipeline-run-tool-outcome
                             (niwa-tool-ensure "grep") (lambda (value) (push value outcomes))
                             '(:pattern "done" :path "workspace://schedules/s-b12345/runs/" :output_mode "content"))))
                (niwa-test--await 10 "Missing pending match" pending)
                (should-not outcomes)
                (pcase action
                  ('cancel (funcall cancel))
                  ('hide (niwa-coordination-set-external-origin niwa--session t))
                  ('restrict (setf (niwa-request-bridge-tools niwa--current-request) '("grep")))
                  ('empty (setf (plist-get (niwa-engine-info niwa-tools--current-engine) :tools) nil))
                  ('child (setf (niwa-request-origin niwa--current-request) "/root/worker"))
                  ('replace (setq-local niwa--current-request
                                        (niwa-request--create :session niwa--session :origin "/root"
                                                              :bridge-tools '("grep")))))
                (with-current-buffer peer (funcall pending) (funcall pending))
                (setq-local niwa--current-request nil)
                (should (= (length outcomes) 1))
                (let ((outcome (car outcomes)))
                  (if (eq action 'deliver)
                      (should (string-search sid (plist-get outcome :result)))
                    (should-not (string-search sid (plist-get outcome :result)))
                    (if (eq action 'cancel) (should (eq 'cancelled (plist-get outcome :reason)))
                      (should (eq 'error (plist-get outcome :status))))))))))))))

(niwa-deftest niwa-schedule-resource-links
  (:doc "Rendered job and grep links reopen in the originating caller's current audience" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Owner" t workspace))
           (peer (niwa--chat-buffer "Result title" t workspace))
           (sid (niwa-session-session-id (buffer-local-value 'niwa--session peer)))
           (target (concat "sessions://" sid))
           (job "workspace://schedules/s-b12345")
           (dir (concat job "/runs/")) (run (concat dir "1700000900")) buffers)
      (niwa-schedule-resource-test--job workspace)
      (niwa-schedule-resource-test--run workspace sid)
      (unwind-protect
          (save-window-excursion
            (switch-to-buffer caller)
            (niwa--ensure-chat-preset caller)
            (let ((inhibit-read-only t))
              (insert job "\n" (niwa-schedule-resource-test--call t "grep" :pattern "done" :path dir
                                                                 :output_mode "content"))
              (niwa-view--decorate-markdown-in-range (point-min) (point-max)))
            (cl-labels ((follow (address expected)
                          (goto-char (point-min))
                          (search-forward address)
                          (button-activate (button-at (1- (point))))
                          (let ((shown (window-buffer (next-window))))
                            (should-not (memq shown (list caller peer (current-buffer))))
                            (push shown buffers)
                            (with-current-buffer shown (should (string-search expected (buffer-string))))
                            shown)))
              (with-current-buffer (follow job "Inspect β")
                (with-current-buffer (follow dir run)
                  (with-current-buffer (follow run "done")
                    (follow target "Result title"))))
              (with-current-buffer peer
                (niwa--ensure-chat-preset peer)
                (should (niwa-session-artifacts-save niwa--session peer nil t))
                (let (kill-buffer-query-functions)
                  (kill-buffer niwa--view-buffer)
                  (kill-buffer peer)))
              (with-current-buffer (follow (concat run ":1:") "done")
                (follow target "closed here")
                (should-not (get-buffer (niwa-session-buffer-name "Result title" workspace)))
                (should-not payloads)
                (niwa-coordination-set-external-origin (buffer-local-value 'niwa--session caller) t)
                (should-error (follow target "Result title") :type 'user-error))
              (with-current-buffer (follow (concat run ":1:") "unavailable")
                (should-not (string-search sid (buffer-string))))
              (with-temp-buffer
                (setq-local niwa--session (buffer-local-value 'niwa--session caller)
                            niwa--agent-invocation (niwa-agent-invocation--create
                                                    :parent-session niwa--session :path "/root/work"))
                (let ((data (current-buffer)))
                  (with-temp-buffer
                    (setq-local niwa--session (buffer-local-value 'niwa--session data) niwa--data-buffer data)
                    (insert job)
                    (niwa-view--decorate-markdown-in-range (point-min) (point-max))
                    (should-error (follow job "Inspect β") :type 'user-error))))))
        (mapc #'kill-buffer buffers)))))

(defun niwa-schedule-resource-test--failure (address)
  "Return the public error for ADDRESS without backing paths."
  (let ((text (niwa-schedule-resource-test--call nil "read" :file_path address)))
    (should-not (string-match-p "\\.eld\\|/niwamock:\\|\\.niwa/\\|niwa-coordination-" text))
    text))

(niwa-deftest niwa-schedule-resource-absence
  (:doc "Distinguish proven absence from denied files and parents even with cached TRAMP misses" :quiet t)
  (niwa-coordination-test--with-workspace
    (niwa-test--with-local-shell-tramp '("schedule")
      (let* ((remote-file-name-inhibit-cache nil)
             (project (if ,remote (test-niwa-session-persistence--make-workspace
                                   (concat "/niwamock:schedule:" (niwa-workspace-root workspace))) workspace))
             (dir (if ,run "workspace://schedules/s-b12345/runs/" "workspace://schedules/"))
             (address (concat dir (if ,run "1700000900" "s-b12345")))
             (path (file-name-concat (niwa-workspace-state-dir project) "schedules/s-b12345"
                                     (if ,run "runs/1700000900.eld" "schedule.eld"))))
        (with-current-buffer (niwa--chat-buffer "Owner" t project)
          (niwa--ensure-chat-preset (current-buffer))
          (when ,run (niwa-schedule-resource-test--job workspace))
          (should (eq ,remote (and (file-remote-p path) t)))
          (should-not (string-search "incomplete" (niwa-schedule-resource-test--read dir)))
          (let* ((absence (niwa-schedule-resource-test--failure address))
                 (file (file-local-name path))
                 (parent (file-name-directory file)))
            (make-directory parent t)
            (should-not (file-exists-p path))
            (should (equal file (if ,run (niwa-schedule-resource-test--run workspace nil)
                                  (niwa-schedule-resource-test--job workspace))))
            (when ,remote (should-not (file-exists-p path)))
            (should (string-search (if ,run "done" "Sweep") (niwa-schedule-resource-test--read address)))
            (unless (zerop (user-uid))
              (dolist (denied (list file parent (file-name-directory (directory-file-name parent))
                                    (niwa-workspace-root workspace)))
                (let ((mode (file-modes denied)))
                  (unwind-protect
                      (progn
                        (set-file-modes denied 0)
                        (should-not (file-readable-p denied))
                        (let ((error-text (niwa-schedule-resource-test--failure address)))
                          (should-not (equal absence error-text))
                          (should (string-search "unavailable" error-text))
                          (should-not (string-search "not found" error-text)))
                        (if (or (equal denied file) (and (not ,run) (equal denied parent)))
                            (should (string-search "incomplete" (niwa-schedule-resource-test--read dir)))
                          (should (string-search "unavailable" (niwa-schedule-resource-test--failure dir)))))
                    (set-file-modes denied mode)))))
            (should (string-search "not found" absence)))))))
  (remote run)
  nil nil
  nil t
  t nil
  t t)

(niwa-deftest niwa-schedule-resource-damage
  (:doc "A mismatched or trailing record is unavailable, not missing or valid evidence" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Owner" t workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let* ((file (niwa-schedule-resource-test--job workspace))
             (record (niwa-schedule-resource-test--run workspace nil))
             (jobs "workspace://schedules/") (runs (concat jobs "s-b12345/runs/"))
             (job (concat jobs "s-111111")) (run (concat runs "10")))
        (dolist (pair `((,file . "s-111111/schedule.eld") (,record . "s-b12345/runs/10.eld")))
          (copy-file (car pair) (niwa-schedule-resource-test--store workspace (cdr pair) nil) t))
        (dolist (address (list job run))
          (should (string-search "unavailable" (niwa-schedule-resource-test--failure address))))
        (pcase-dolist (`(,path ,dir ,id) `((,record ,runs "1700000900") (,file ,jobs "s-b12345")))
          (write-region "\n(:unexpected t)" nil path t 'silent)
          (should (string-search "unavailable" (niwa-schedule-resource-test--failure (concat dir id))))
          (let ((text (niwa-schedule-resource-test--read dir)))
            (should (string-search "incomplete" text))
            (should-not (string-search (concat dir id) text))))))))

(niwa-deftest niwa-schedule-resource-store
  (:doc "Misfiled jobs and runs are not evidence, and a damaged sibling does not hide a valid run" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Owner" t workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (niwa-schedule-resource-test--job workspace)
      (niwa-schedule-resource-test--run workspace (niwa-session-session-id niwa--session))
      (niwa-schedule-resource-test--store workspace "s-111111/schedule.eld" '(bad))
      (make-directory (file-name-concat (niwa-workspace-state-dir workspace) "schedules/s-222222/schedule.eld") t)
      (should-not (string-search "schedule.eld" (niwa-schedule-resource-test--call
                                                 nil "read" :file_path "workspace://schedules/s-222222")))
      (niwa-schedule-resource-test--store workspace "s-b12345/runs/10.eld"
                                          '(:schedule-id "s-111111" :scheduled-at 10 :fired-at 12 :status wrong-job))
      (niwa-schedule-resource-test--store workspace "s-b12345/runs/12.eld"
                                          '(:schedule-id "s-b12345" :scheduled-at 13 :fired-at 14 :status wrong-time))
      (let* ((dir "workspace://schedules/s-b12345/runs/")
             (exact (niwa-schedule-resource-test--read (concat dir "1700000900"))))
        (dolist (id '("10" "12" "13" "01700000900"))
          (niwa-schedule-resource-test--call nil "read" :file_path (concat dir id)))
        (should (string-search "done" exact))
        (should-not (string-search "incomplete" exact))
        (dolist (path (list dir "workspace://schedules/"))
          (dolist (text (list (niwa-schedule-resource-test--read path)
                              (niwa-schedule-resource-test--call t "glob" :pattern "*" :path path)
                              (niwa-schedule-resource-test--call t "grep" :pattern "." :path path :output_mode "content")))
            (should-not (string-match-p "wrong-\\|/10\\b\\|/13\\b" text))
            (should (string-search "incomplete" text))
            (should (string-search "s-b12345" text))))))))

(niwa-deftest niwa-schedule-resource-pages
  (:doc "Bound long rows and resume read and grep on the same wake-up IDs" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Owner" t workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let ((dir "sessions://current/schedules/"))
        (unwind-protect
            (progn
              (setf (niwa-session-schedules niwa--session)
                    (list (list :id "w-111111" :status 'pending :due 1700000900
                                :note (concat "Begin" (make-string 2100 ?β) "End"))
                          '(:id "w-222222" :status pending :due 1700000910 :note "Next")))
              (let ((first (niwa-schedule-resource-test--read dir :limit 1)))
                (should (string-search "Begin" first))
                (should-not (string-search "End" first))
                (should (string-search "char_offset" first)))
              (should (string-search "End" (niwa-schedule-resource-test--read dir :offset 1 :limit 1 :char_offset 2000)))
              (should (string-search "Next" (niwa-schedule-resource-test--read dir :offset 2 :limit 1)))
              (let ((pages (mapcar (lambda (offset)
                                     (niwa-schedule-resource-test--call t "grep" :pattern "pending" :path dir
                                                                        :head_limit 1 :offset offset)) '(0 1))))
                (dolist (id '("w-111111" "w-222222"))
                  (should (= 1 (cl-count-if (lambda (page) (string-search id page)) pages))))))
          (setf (niwa-session-schedules niwa--session) nil))))))

(niwa-deftest niwa-schedule-resource-completion
  (:doc "Complete schedule directories only for the admitted owner" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Owner" t workspace)
      (niwa-schedule-resource-test--defer)
      (let ((owner (current-buffer))
            (dir (concat "sessions://" (niwa-session-session-id niwa--session) "/schedules/")))
        (cl-labels ((complete (token)
                      (with-temp-buffer
                        (setq-local niwa--data-buffer owner)
                        (insert token)
                        (when-let* ((result (niwa-resource-capf))) (all-completions "" (nth 2 result))))))
          (should (member "workspace://schedules/" (complete "workspace://")))
          (should (member dir (complete (substring dir 0 -3))))
          (setq-local niwa--current-request (niwa-request--create :session niwa--session :origin "/root"
                                                                 :bridge-tools '("read")))
          (should-not (member "workspace://schedules/" (complete "workspace://")))
          (should-not (member dir (complete (substring dir 0 -3))))
          (setq-local niwa--current-request nil))))))

(niwa-deftest niwa-schedule-resource-matrix
  (:doc "Inspection leaves due work and execution records intact and grants no patch rights" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Owner" t workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let* ((job "workspace://schedules/s-b12345") (dir (concat job "/runs/"))
             (run (concat dir "1700000900")) (wake "sessions://current/schedules/w-123abc")
             (files (list (niwa-schedule-resource-test--job workspace)
                          (niwa-schedule-resource-test--run workspace "absent")))
             (timer niwa-schedule--timer)
             (wakes '((:id "w-123abc" :status pending :note "Do not fire" :due 1700000900))))
        (cl-labels ((snapshot () (mapcar (lambda (path) (with-temp-buffer (insert-file-contents path) (buffer-string)))
                                         files)))
          (let ((before (snapshot)))
            (unwind-protect
                (progn
                  (setf (niwa-session-schedules niwa--session) (copy-tree wakes))
                  (dolist (bad (list (concat job "/") (concat run "/more") (concat job "/runs")
                                     (concat dir "%2E%2E") (concat dir "*") (concat wake "#sel")
                                     "sessions://current/schedules" "sessions://current/schedules/w-123abc/"))
                    (niwa-schedule-resource-test--call nil "read" :file_path bad))
                  (dolist (address (list job run wake))
                    (niwa-schedule-resource-test--read address)
                    (niwa-schedule-resource-test--call t "grep" :pattern "." :path address)
                    (niwa-schedule-resource-test--call nil "grep" :pattern "." :path address :glob "**/*.el"))
                  (should-not (niwa-session-save-path niwa--session))
                  (should (eq timer niwa-schedule--timer))
                  (should (equal wakes (niwa-session-schedules niwa--session))))
              (setf (niwa-session-schedules niwa--session) nil))
            (niwa-session-artifacts-assert-new-mutation-authority niwa--session)
            (dolist (address (list job run wake))
              (niwa-schedule-resource-test--call
               nil "apply-patch" :patch (concat "*** Begin Patch\n*** Delete File: " address "\n*** End Patch")))
            (should (equal before (snapshot)))
            (should-not payloads)))))))

(provide 'test-niwa-schedule-resource)
;;; test-niwa-schedule-resource.el ends here
