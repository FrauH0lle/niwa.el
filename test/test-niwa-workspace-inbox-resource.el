;;; test-niwa-workspace-inbox-resource.el --- Stored Inbox discovery -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the registered tools against a disposable workspace store.

;;; Code:

(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-recording-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-recording-test-support"))
(require 'niwa-roster-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-roster-test-support"))
(require 'niwa-pipeline)
(require 'niwa-presets)
(require 'niwa-agent-control)
(require 'niwa-tools)
(require 'niwa-tool-fs-read)
(require 'niwa-workspace-inbox)
(require 'niwa-connector)
(require 'niwa-coordination)
(require 'niwa-resource-capf)
(require 'niwa-view-markdown)

(defun niwa-inbox-resource-test--call (success name &rest args)
  "Run NAME with ARGS and check expected SUCCESS."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome
     (niwa-tool-ensure name) (lambda (value) (setq outcome value)) args)
    (niwa-test--await 5 "Inbox discovery did not settle" outcome)
    (ert-info ((format "%s %S: %S" name args outcome))
      (should (eq success (eq 'success (plist-get outcome :status))))
      (plist-get outcome :result))))

(defun niwa-inbox-resource-test--seed (workspace connection key owner title)
  "Store a receipt in WORKSPACE for CONNECTION and KEY with OWNER and TITLE."
  (niwa-workspace-inbox--tx
   workspace connection key nil
   (lambda (thread)
     (setf (plist-get thread :owner) owner)
     (plist-put thread :events
                (list (list :event-id "note:1" :epoch 1 :phase 'claimed
                            :title title :author_login "Casey" :url "https://example.test/1"
                            :kind "comment" :surface "mr" :proof "PRIVATE"))))))

(niwa-deftest niwa-workspace-inbox-resource-exact
  (:doc "Discover the correct stored event and thread across connection-scoped IDs" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (niwa-inbox-resource-test--seed workspace "route" "mr:2/β#%" nil "Alpine")
      (niwa-inbox-resource-test--seed workspace "other" "mr:2/β#%" nil "Wrong source")
      (niwa-workspace-inbox--tx
       workspace "route" "issue:3" nil
       (lambda (thread)
         (plist-put thread :events '((:event-id "unbound" :epoch 1 :phase dropped :outcome no-match)))))
      (should (string-search "no-match" (niwa-inbox-resource-test--call
                                         t "read" :file_path "workspace://inbox/route/events/unbound")))
      (let* ((key "mr:2/β#%")
             (link "workspace://inbox/route/threads/mr%3A2%2F%CE%B2%23%25")
             (event "workspace://inbox/route/events/note%3A1")
             (recent (niwa-inbox-resource-test--call t "read" :file_path "workspace://inbox/route/threads/"))
             (receipt (niwa-inbox-resource-test--call t "read" :file_path event)))
        (dolist (field (list link "Alpine" "https://example.test/1" "unbound"))
          (should (string-search field recent)))
        (dolist (field '("Alpine" "Casey" "committed" "comment" "mr" "https://example.test/1"))
          (should (string-search field receipt)))
        (should (string-search link receipt))
        (let ((thread (niwa-inbox-resource-test--call t "read" :file_path link)))
          (dolist (field (list key "route" "Alpine" "https://example.test/1" "\"bound\":false"))
            (should (string-search field thread)))
          (should (string-search event thread))
          (should-not (string-match-p "Wrong source\\|PRIVATE" (concat recent thread receipt))))))))

(defun niwa-inbox-resource-test--connector (workspace connection views &optional values)
  "Start an offline CONNECTION declaring VIEWS in WORKSPACE with VALUES."
  (niwa-recording-test--start
   workspace connection
   (json-parse-string
    (json-serialize (append (list :capabilities (list :can_fetch t :can_review t :inbox_views views)) values)))))

(niwa-deftest niwa-workspace-inbox-resource-views
  (:doc "Advertise applicable live links from two contracts without fetching" :quiet t)
  (niwa-coordination-test--with-workspace
    (niwa-recording-test--with-processes
      (with-current-buffer (niwa-coordination-chat workspace)
        (niwa--ensure-chat-preset (current-buffer))
        (niwa-preset-add-session-tool '(:tool "inbox"))
        (let ((route (niwa-inbox-resource-test--connector
                      workspace "route" [(:name "message" :target "event_id" :kinds ["comment"] :surfaces ["mr"])
                                         (:name "diff" :target "thread_id" :thread_prefix "mr:")]))
              (other (niwa-inbox-resource-test--connector
                      workspace "other" [(:name "text" :target "event_id" :kinds ["opened"])
                                         (:name "review" :target "thread_id" :thread_prefix "pr:")])))
          (niwa-workspace-inbox-commit-settings workspace "route" '(:source ("recording")))
          (dolist (connection '("route" "other"))
            (niwa-inbox-resource-test--seed workspace connection "mr:2" nil "Alpine"))
          (pcase-dolist (`(,path ,view ,target ,wrong)
                         '(("events/note%3A1" "message" "event_id" "text")
                           ("threads/mr%3A2" "diff" "thread_id" "review")))
            (let* ((parent (concat "workspace://inbox/route/" path))
                   (link (concat parent "/" view))
                   (text (niwa-inbox-resource-test--call t "read" :file_path parent))
                   (hidden (niwa-inbox-resource-test--call t "read" :file_path (concat "workspace://inbox/other/" path))))
              (should (string-search (concat link "  " target) text))
              (if (equal target "thread_id")
                  (should (string-match-p (concat (regexp-quote link) "  thread_id: current review (Read on demand)\n"
                                                  "inbox actions: bind(task_session)$") text))
                (should-not (string-search "inbox actions:" text)))
              (should-not (string-search (concat path "/") hidden))
              (should-not (string-search (concat path "/" wrong) text))
              (should (equal parent (string-trim (niwa-inbox-resource-test--call t "glob" :pattern "*" :path parent))))
              (let ((hit (niwa-inbox-resource-test--call t "grep" :pattern link :path parent :output_mode "content")))
                (should (string-match (concat (regexp-quote parent) ":\\([0-9]+\\):") hit))
                (should (string-search link (niwa-inbox-resource-test--call
                                             t "read" :file_path parent :offset (string-to-number (match-string 1 hit))
                                             :limit 1))))))
          (dolist (instance (list route other))
            (niwa-recording-test--stop instance)
            (should (equal '("configure") (mapcar (lambda (item) (plist-get item :type))
                                                  (niwa-recording-test--input instance)))))
          (should-not (string-search "/message" (niwa-inbox-resource-test--call
                                                t "read" :file_path "workspace://inbox/route/events/note%3A1"))))))))

(niwa-deftest niwa-workspace-inbox-resource-fetch
  (:doc "Fetch only advertised targets, including Eval and bounded review continuations" :quiet t)
  (niwa-coordination-test--with-workspace
    (niwa-recording-test--with-processes
      (with-current-buffer (niwa-coordination-chat workspace)
        (niwa--ensure-chat-preset (current-buffer))
        (let* ((body "Current event content")
               (patch (concat "+" (make-string 3000 ?x) "TAIL"))
               (diff (concat "repo head abc123; incomplete diff\n" patch))
               (answers (make-hash-table :test #'equal))
               (views [(:name "message" :target "event_id") (:name "diff" :target "thread_id" :thread_prefix "mr:")])
               instance)
          (puthash "note:1" body answers)
          (puthash "mr:2/β" diff answers)
          (setq instance (niwa-inbox-resource-test--connector workspace "route" views (list :answers answers)))
          (niwa-inbox-resource-test--seed workspace "route" "mr:2/β" nil "Alpine")
          (pcase-dolist (`(,path ,view ,expected)
                         `(("events/note%3A1" "message" ,body) ("threads/mr%3A2%2F%CE%B2" "diff" ,diff)))
            (let* ((parent (concat "workspace://inbox/route/" path))
                   (record (niwa-inbox-resource-test--call t "read" :file_path parent))
                   (link (progn (should (string-match (concat (regexp-quote parent) "/" view) record))
                                (match-string 0 record)))
                   (read (niwa-inbox-resource-test--call t "read" :file_path link)))
              (should (equal (concat "2\t" (car (split-string expected "\n"))) (nth 1 (split-string read "\n"))))
              (should (string-search "On demand" read))
              (should-not (string-search "inbox actions:" read))
              (if (equal view "message")
                  (should (string-search body (niwa-inbox-resource-test--call
                                               t "eval" :mode "live" :expression
                                               (format "(niwa-call-tool \"read\" :file_path %S)" link))))
                (should-not (string-search "TAIL" read))
                (should (string-search "char_offset=2000" read))
                (should (string-search (concat "3\t" (substring patch 0 2000)) read))
                (should (equal (concat "3\t" (substring patch 2000))
                               (string-trim-right (niwa-inbox-resource-test--call
                                                   t "read" :file_path link :offset 3 :limit 1 :char_offset 2000)))))
              (should (equal record (niwa-inbox-resource-test--call t "read" :file_path parent)))))
          (niwa-recording-test--stop instance)
          (should (equal '(("note:1" nil) ("note:1" nil) (nil "mr:2/β") (nil "mr:2/β"))
                         (cl-loop for row in (niwa-recording-test--input instance)
                                  when (equal "fetch" (plist-get row :type))
                                  collect (list (plist-get row :event_id) (plist-get row :thread_id))))))))))

(niwa-deftest niwa-workspace-inbox-resource-view-completion
  (:doc "Complete only applicable view names; clicking a link never starts a fetch" :quiet t)
  (niwa-coordination-test--with-workspace
    (niwa-recording-test--with-processes
      (let* ((caller (niwa-coordination-chat workspace))
             (instance (niwa-inbox-resource-test--connector
                        workspace "route" [(:name "message" :target "event_id")]))
             (event "workspace://inbox/route/events/note%3A1")
             (link (concat event "/message")))
        (niwa--ensure-chat-preset caller)
        (niwa-inbox-resource-test--seed workspace "route" "mr:2" nil "Alpine")
        (save-window-excursion
          (with-temp-buffer
            (switch-to-buffer (current-buffer))
            (setq-local niwa--session (buffer-local-value 'niwa--session caller))
            (insert event "/me")
            (should (equal (list link) (all-completions "" (nth 2 (niwa-resource-capf)))))
            (erase-buffer)
            (insert link)
            (niwa-view--decorate-markdown-in-range (point-min) (point-max))
            (button-activate (button-at (1- (point-max))))
            (let ((shown (window-buffer (next-window))))
              (should (buffer-local-value 'niwa-view--catalog-origin shown))
              (unwind-protect (should (string-search "Use read" (with-current-buffer shown (buffer-string))))
                (kill-buffer shown)))))
        (niwa-recording-test--stop instance)
        (should (length= (niwa-recording-test--input instance) 1))))))

(niwa-deftest niwa-workspace-inbox-resource-view-targets
  (:doc "A subscriber receives only the pending view's exact event or thread response" :quiet t)
  (niwa-coordination-test--with-workspace
    (niwa-recording-test--with-processes
      (with-current-buffer (niwa--chat-buffer "Observer" t workspace)
        (niwa--ensure-chat-preset (current-buffer))
        (let* ((sub (niwa-session-session-id niwa--session))
               (owner (list :session "task" :subscriptions (list (cons sub 2))))
               (instance (niwa-inbox-resource-test--connector
                          workspace "route" [(:name "message" :target "event_id") (:name "diff" :target "thread_id")]
                          '(:hold t :answers (:note:1 "Current event" :mr:2 "Current review"))))
               (process (niwa-connector--instance-process instance))
               (package (niwa-connector--instance-package instance)))
          (niwa-inbox-resource-test--seed workspace "route" "mr:2" owner nil)
          (should (string-search "comment · Casey" (niwa-inbox-resource-test--call
                                                   t "read" :file_path "workspace://inbox/route/threads/mr%3A2")))
          (pcase-dolist (`(,suffix ,key ,flag ,expected)
                         '(("events/note%3A1/message" :event_id "can_fetch" "Current event")
                           ("threads/mr%3A2/diff" :thread_id "can_review" "Current review")))
            (let ((path (concat "workspace://inbox/route/" suffix)) outcome wire)
              (cl-letf (((gethash flag (niwa-connector--instance-configuration instance)) :false))
                (should (string-search "View unavailable" (niwa-inbox-resource-test--call nil "read" :file_path path))))
              (cl-letf (((niwa-connector-package-provides package) '("outbox")))
                (should (string-search "View unavailable" (niwa-inbox-resource-test--call nil "read" :file_path path))))
              (niwa-pipeline-run-tool-outcome
               (niwa-tool-ensure "read") (lambda (value) (setq outcome value)) (list :file_path path))
              (niwa-recording-test--wait
               (lambda () (setq wire (cl-find-if (lambda (row) (plist-get row key))
                                                 (niwa-recording-test--input instance)))))
              (dolist (target (list (list key "wrong") '(:thread_id "mr:2" :event_id "note:1")
                                    (if (eq key :thread_id) '(:event_id "mr:2") '(:thread_id "note:1"))))
                (niwa-connector--dispatch
                 instance process (json-serialize (append (list :type "fetch_result" :request_id (plist-get wire :request_id)
                                                              :body "Wrong response") target)))
                (should-not outcome))
              (niwa-connector--emit process '(:type "fixture_release"))
              (niwa-test--await 5 "Missing view" outcome)
              (should (eq 'success (plist-get outcome :status)))
              (should (string-search expected (plist-get outcome :result)))))
          (should (equal '("configure" "fetch" "fixture_release" "fetch" "fixture_release")
                         (mapcar (lambda (item) (plist-get item :type)) (niwa-recording-test--input instance))))
          (should-not (plist-get (niwa-workspace-inbox-find-receipt workspace "route" "note:1") :body))
          (should (zerop (hash-table-count (process-get process 'niwa-fetches)))))))))

(niwa-deftest niwa-workspace-inbox-resource-view-revocation
  (:doc "Cancel a real pending fetch; recheck subscription and applicability before late replies" :quiet t)
  (niwa-coordination-test--with-workspace
    (niwa-recording-test--with-processes
      (with-current-buffer (niwa--chat-buffer "Observer" t workspace)
        (niwa--ensure-chat-preset (current-buffer))
        (let* ((sub (niwa-session-session-id niwa--session))
               (owner (list :session "task" :subscriptions (list (cons sub 2))))
               (event "workspace://inbox/route/events/note%3A1/message")
               (thread "workspace://inbox/route/threads/12/review")
               (answers (make-hash-table :test #'equal))
               (results nil))
          (puthash "note:1" "SECRET event" answers)
          (puthash "12" "SECRET review" answers)
          (niwa-inbox-resource-test--seed workspace "route" "12" owner "Alpine")
          (let ((instance (niwa-inbox-resource-test--connector
                           workspace "route" [(:name "message" :target "event_id" :kinds ["comment"])
                                              (:name "review" :target "thread_id")]
                           (list :answers answers :hold t))))
            (cl-labels ((start (path count)
                          (let ((cancel (niwa-pipeline-run-tool-outcome
                                         (niwa-tool-ensure "read") (lambda (value) (push value results))
                                         (list :file_path path))))
                            (niwa-recording-test--wait
                             (lambda () (= count (cl-count "fetch" (niwa-recording-test--input instance)
                                                           :key (lambda (row) (plist-get row :type)) :test #'equal))))
                            (should (length= results (1- count)))
                            cancel))
                        (release (count)
                          (niwa-connector--emit (niwa-connector--instance-process instance) '(:type "fixture_release"))
                          (niwa-test--await 5 "Read not settled" (length= results count))))
              (funcall (start thread 1))
              (release 1)
              (should (eq 'cancelled (plist-get (car results) :reason)))
              (start event 2)
              (niwa-workspace-inbox--tx workspace "route" "12" 1
                                        (lambda (row)
                                          (setf (plist-get (car (plist-get row :events)) :kind) "closed") row))
              (release 2)
              (should (eq 'error (plist-get (car results) :status)))
              (start thread 3)
              (niwa-workspace-inbox--tx workspace "route" "12" 2
                                        (lambda (row) (plist-put row :owner '(:session "task"))))
              (release 3)
              (should (eq 'error (plist-get (car results) :status)))
              (should-not (string-search "SECRET" (prin1-to-string results)))
              (dolist (path (list event thread "workspace://inbox/route/threads/missing/review"))
                (should (string-search "Record unavailable" (niwa-inbox-resource-test--call nil "read" :file_path path))))
              (should (length= results 3)))))))))

(niwa-deftest niwa-workspace-inbox-resource-view-errors
  (:doc "Fail closed for unsupported operations and direct guesses; report safe per-connector recovery" :quiet t)
  (niwa-coordination-test--with-workspace
    (niwa-recording-test--with-processes
      (with-current-buffer (niwa-coordination-chat workspace)
        (niwa--ensure-chat-preset (current-buffer))
        (let ((instance (niwa-inbox-resource-test--connector
                         workspace "other" [(:name "text" :target "event_id" :surfaces ["mr"])
                                            (:name "review" :target "thread_id" :thread_prefix "pr:")])))
          (niwa-inbox-resource-test--seed workspace "other" "pr:4" nil "Alpine")
          (pcase-dolist (`(,path ,view ,wrong)
                         '(("events/note%3A1" "text" "review") ("threads/pr%3A4" "review" "text")))
            (let* ((parent (concat "workspace://inbox/other/" path)) (link (concat parent "/" view)))
              (should (string-search link (niwa-inbox-resource-test--call t "read" :file_path parent)))
              (dolist (tool '("glob" "grep"))
                (niwa-inbox-resource-test--call nil tool :path link :pattern "text"))
              (niwa-inbox-resource-test--call nil "apply-patch" :patch
                                              (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" link))
              (niwa-inbox-resource-test--call nil "read" :file_path link :pages "1")
              (dolist (suffix '("/" "/more" "?extra" "#fragment"))
                (niwa-inbox-resource-test--call nil "read" :file_path (concat link suffix)))
              (let ((error (niwa-inbox-resource-test--call nil "read" :file_path (concat parent "/" wrong))))
                (should (string-search (concat "read " parent) error)))
              (let ((niwa--current-request (niwa-request--create :session niwa--session :origin "/root"
                                                                :bridge-tools '("read"))))
                (niwa-inbox-resource-test--call nil "read" :file_path link))
              (let ((failure (niwa-inbox-resource-test--call nil "read" :file_path link)))
                (should (string-search "Connector other" failure))
                (should (string-search (concat "read " parent) failure))
                (should-not (string-search "PRIVATE" failure)))))
          (niwa-recording-test--stop instance)
          (should (equal '("configure" "fetch" "fetch") (mapcar (lambda (item) (plist-get item :type))
                                                              (niwa-recording-test--input instance)))))))))

(niwa-deftest niwa-workspace-inbox-resource-view-contract
  (:doc "A fetch flag alone, ambiguous declarations or malformed conditions never grant a view" :quiet t)
  (niwa-coordination-test--with-workspace
    (niwa-recording-test--with-processes
      (with-current-buffer (niwa-coordination-chat workspace)
        (niwa--ensure-chat-preset (current-buffer))
        (niwa-inbox-resource-test--seed workspace "route" "mr:2" nil "Alpine")
        (let ((parent "workspace://inbox/route/events/note%3A1")
              (thread "workspace://inbox/route/threads/mr%3A2"))
          (dolist (views '([(:name "body" :target "event_id") (:name "text" :target "event_id")]
                           [(:name "body" :target "event_id" :kinds "comment")]
                           [(:name "body" :target "event_id" :surfaces ["pr"])]
                           [(:name "body" :target "event_id" :unknown t)]
                           [(:name "bad/name" :target "event_id")] nil))
            (let* ((capabilities (append '(:can_fetch t :can_review t) (when views (list :inbox_views views))))
                   (instance (niwa-recording-test--start
                              workspace "route" (json-parse-string (json-serialize (list :capabilities capabilities))))))
              (pcase-dolist (`(,path ,view) `((,parent "body") (,thread "review")))
                (let ((record (niwa-inbox-resource-test--call t "read" :file_path path)))
                  (should (string-search "Alpine" record))
                  (should-not (string-search (concat path "/") record)))
                (should (string-search "View unavailable" (niwa-inbox-resource-test--call
                                                           nil "read" :file_path (concat path "/" view)))))
              (niwa-recording-test--stop instance)
              ;; Restarts of route append to the same wire log.
              (dolist (row (should (niwa-recording-test--input instance)))
                (should (equal "configure" (plist-get row :type)))))))))))

(defun niwa-inbox-resource-test--stopped-connector (workspace name &optional actions)
  "Set up a stopped connector NAME with optional ACTIONS in WORKSPACE."
  (let ((dir (file-name-concat niwa-user-dir "connectors" name)))
    (make-directory dir t)
    (with-temp-file (file-name-concat dir "settings.json") (insert "{}"))
    (with-temp-file (file-name-concat dir "niwa-connector.json")
      (insert (format "{\"protocol\":1,\"name\":\"%s\",\"version\":\"1\",\"command\":[\"never-run\"]," name)
              "\"provides\":[\"inbox\"],\"settings\":\"settings.json\""
              (if actions (concat ",\"inbox_actions\":" actions) "") "}"))
    (niwa-workspace-inbox-commit-settings workspace name `(:source (,name)))))

(niwa-deftest niwa-tool-inbox-routing (:quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (task (cdr (niwa-coordination-launch-task workspace "Existing" nil)))
           (observer (niwa--chat-buffer "Ordinary" t workspace))
           (id (niwa-session-session-id (buffer-local-value 'niwa--session observer)))
           (target '(:thread "workspace://inbox/route/threads/mr%3A2%2F%252F")))
      (niwa-inbox-resource-test--stopped-connector workspace "route")
      (niwa-inbox-resource-test--seed workspace "route" "mr:2/%2F" nil "Alpine")
      (cl-labels ((act (action &rest fields)
                    (apply #'niwa-inbox-resource-test--call t "inbox" :action action (append target fields)))
                  (binding () (niwa-workspace-inbox-thread-binding workspace "route" "mr:2/%2F")))
        (with-current-buffer chat
          (should (equal (json-parse-string (act "bind" :task_session task) :object-type 'plist)
                         (append (list :task_session task) target))))
        (should (equal task (plist-get (binding) :session)))
        (with-current-buffer observer
          (niwa--ensure-chat-preset observer)
          (should (equal (json-parse-string (act "subscribe") :object-type 'plist)
                         (append (list :subscribed t :responsible_session (concat "session:" task)) target)))
          (should (equal (list id) (plist-get (binding) :observers)))
          (should (string-search "\"subscribed\":false" (act "unsubscribe")))
          (should-not (plist-get (binding) :observers)))
        (should (= 1 (plist-get (binding) :epoch)))
        (with-current-buffer (niwa-coordination--live-buffer task)
          (should (equal (concat "Thread handed back: " (cadr target))
                         (act "hand_back" :generation 1 :text "Needs another owner"))))
        (should-not (binding))
        (should (seq-some (lambda (item) (string-search "Needs another owner" (plist-get item :payload)))
                          (niwa-agent-control-context-mailbox (buffer-local-value 'niwa--session chat))))
        (should-not (niwa-workspace-outbox-sends workspace))))))

(niwa-deftest niwa-tool-inbox-reassignment (:quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (first (cdr (niwa-coordination-launch-task workspace "First" nil)))
           (next (cdr (niwa-coordination-launch-task workspace "Next" nil))))
      (niwa-inbox-resource-test--stopped-connector workspace "route")
      (niwa-inbox-resource-test--seed workspace "route" "issue" nil "Alpine")
      (cl-labels ((bind (task)
                    (with-current-buffer chat
                      (niwa-inbox-resource-test--call t "inbox" :action "bind" :thread "workspace://inbox/route/threads/issue" :task_session task)))
                  (refused (generation reason)
                    (with-current-buffer (niwa-coordination--live-buffer first)
                      (niwa-inbox-resource-test--call nil "inbox" :action "hand_back" :thread "workspace://inbox/route/threads/issue" :generation generation :text reason))))
        (bind first)
        (with-current-buffer (niwa-coordination--live-buffer first)
          (niwa--ensure-chat-preset (current-buffer))
          (should (string-search "hand_back(generation" (niwa-inbox-resource-test--call
                                                         t "read" :file_path "workspace://inbox/route/threads/issue"))))
        (niwa-workspace-inbox-release workspace "route" "issue")
        (bind next)
        (refused 2 "No longer mine")
        (should (equal next (niwa-workspace-inbox-route workspace "route" "issue")))
        (niwa-workspace-inbox-release workspace "route" "issue")
        (bind first)
        (let ((before (niwa-workspace-inbox-thread-record workspace "route" "issue")))
          (refused 3 "   ")
          (refused 3 (make-string 241 ?x))
          (should (string-search "changed" (refused 1 "Old decision")))
          (should (equal before (niwa-workspace-inbox-thread-record workspace "route" "issue")))
          (should-not (niwa-agent-control-context-mailbox (buffer-local-value 'niwa--session chat)))
          (should-not (niwa-workspace-outbox-sends workspace)))))))

(niwa-deftest niwa-tool-inbox-contracts (:quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let* ((task (cdr (niwa-coordination-launch-task workspace "Existing" nil)))
             (worker (niwa-coordination--live-buffer task))
             (short "{\"bind\":true,\"hand_back\":8}")
             (long "{\"bind\":true,\"hand_back\":80,\"subscribe\":\"self\",\"unsubscribe\":true}"))
        (niwa-inbox-resource-test--stopped-connector workspace "brief" short)
        (niwa-inbox-resource-test--stopped-connector workspace "full" long)
        (niwa-inbox-resource-test--stopped-connector workspace "broken" "{\"bind\":true,\"post\":true}")
        (niwa-workspace-inbox-commit-settings workspace "absent" '(:source ("absent")))
        (dolist (name '("brief" "full" "broken" "absent"))
          (niwa-inbox-resource-test--seed workspace name "12" nil "Alpine"))
        (cl-labels ((act (ok connection action &rest fields)
                      (apply #'niwa-inbox-resource-test--call ok "inbox" :thread (format "workspace://inbox/%s/threads/12" connection) :action action fields)))
          (dolist (name '("broken" "absent"))
            (act nil name "bind" :task_session task)
            (should-not (niwa-workspace-inbox-thread-binding workspace name "12")))
          (dolist (name '("brief" "full")) (act t name "bind" :task_session task))
          (act nil "brief" "subscribe")
          (act t "full" "subscribe")
          (act t "full" "unsubscribe")
          (with-current-buffer worker
            (let ((before (niwa-workspace-inbox-thread-record workspace "brief" "12")))
              (act nil "brief" "hand_back" :generation 1 :text "Long reason")
              (should (equal before (niwa-workspace-inbox-thread-record workspace "brief" "12"))))
            (act t "full" "hand_back" :generation 1 :text "Long reason")
            (act t "brief" "hand_back" :generation 1 :text "Short"))
          (should-not (niwa-workspace-outbox-sends workspace)))))))

(defun niwa-inbox-resource-test--observer (workspace session)
  "Subscribe SESSION to a fixture thread in WORKSPACE."
  (niwa-inbox-resource-test--stopped-connector workspace "full")
  (niwa-inbox-resource-test--seed
   workspace "full" "12" (list :session "task" :subscriptions (list (cons (niwa-session-session-id session) 2)))
   "Alpine"))

(niwa-deftest niwa-workspace-inbox-resource-deferred
  (:doc "An observer can discover and use deferred Inbox on both engines" :quiet t)
  (niwa-roster-test--with-engines
    (setq-local niwa-preset-extra-tool-specs
                '((niwa-standard (:inspect tools) (:inspect inbox) (:discoverable (:tool "inbox")))))
    (niwa-preset-apply 'niwa-standard)
    (niwa-inbox-resource-test--observer workspace session)
    (pcase-let ((`(,names ,_ ,_ ,_ (,contract ,thread ,reply))
                 (niwa-roster-test--turn
                  "Inspect and unsubscribe."
                  '(("read" :file_path "tools://inbox") ("read" :file_path "workspace://inbox/full/threads/12")
                    ("eval" :mode "live" :expression
                     "(niwa-call-tool \"inbox\" :action \"unsubscribe\" :thread \"workspace://inbox/full/threads/12\")")))))
      (should (member "read" names))
      (should (member "eval" names))
      (should-not (member "inbox" names))
      (should (string-search "niwa-call-tool" contract))
      (should (string-search "inbox" contract))
      (should (string-search "Stored Inbox" thread))
      (should (string-search "Alpine" thread))
      (should (string-search "subscribed" reply))
      (should (string-search "false" reply))
      (should (string-search "inbox actions: unsubscribe via live eval" thread))
      (should-not (string-match-p "post\\|retry\\|approv" thread)))))

(niwa-deftest niwa-workspace-inbox-resource-restrict
  (:doc "Narrowing a skill bridge withdraws actions, not independent inspection or native grants" :quiet t)
  (niwa-roster-test--with-engines
    (niwa-define-tool
     :name "Narrow" :description "Activate a second skill restriction."
     :args ((label string :required "Label")) :read-only-p t
     :handler (lambda (_args)
                (niwa-skills-activate-context 'internal :bridge-tools '("read"))
                (list :result "Read only")))
    (setq-local niwa-preset-extra-tool-specs
                '((niwa-standard (:inspect inbox) (:tool "Narrow") (:discoverable (:tool "inbox")))))
    (niwa-preset-apply 'niwa-standard)
    (niwa-inbox-resource-test--observer workspace session)
    (niwa-skills-test--write-skill
     (file-name-concat root ".niwa/skills") "observe"
     "name: observe\ndescription: Check receipts\nbridge-tools: [inbox, read]" "Check subscriptions")
    (niwa-skills-install session buffer)
    (let ((read '("read" :file_path "workspace://inbox/full/threads/12"))
          (action '("inbox" :action "unsubscribe" :thread "workspace://inbox/full/threads/12")))
      (pcase-let ((`(,names ,input ,_ ,_ (,before ,narrow ,after ,denied))
                   (niwa-roster-test--turn
                    "$observe" `(,read ("Narrow" :label "restrict") ,read
                                 ("eval" :expression ,(prin1-to-string (cons 'niwa-call-tool action)))))))
        (should (string-search "Check subscriptions" input))
        (should-not (member "inbox" names))
        (should (string-search "unsubscribe via live eval" before))
        (should-not (string-search "tools://" before))
        (should (string-search "Read only" narrow))
        (should (string-search "Alpine" after))
        (should-not (string-search "inbox actions:" after))
        (should (string-search "inbox is not available" denied)))
      (niwa-preset-add-session-tool '(:tool "inbox"))
      (pcase-let ((`(,names ,_ ,_ ,_ (,_ ,thread ,reply))
                   (niwa-roster-test--turn "Use native Inbox." `(("Narrow" :label "restrict") ,read ,action))))
        (should (member "inbox" names))
        (should (string-search "inbox actions: unsubscribe" thread))
        (should-not (string-match-p "post\\|retry\\|approv" thread))
        (should-not (string-search "via live eval" thread))
        (should-not (string-search "tools://" thread))
        (should (string-search "\"subscribed\":false" reply))))))

(niwa-deftest niwa-workspace-inbox-resource-inspect
  (:doc "Inspection alone, Plan and limited read never suggest actions" :quiet t)
  (niwa-roster-test--with-engines
    (niwa-define-preset inspect-inbox :parents (niwa-standard)
                        :tools ((:tool "read") (:tool "eval") (:inspect inbox)))
    (setq-local niwa-preset-extra-tool-specs '((niwa-minimal (:inspect inbox) (:tool "inbox") (:tool "schedule"))))
    (niwa-inbox-resource-test--observer workspace session)
    (let ((read '("read" :file_path "workspace://inbox/full/threads/12")))
      (niwa-preset-apply 'niwa-minimal)
      (pcase-let ((`(,names ,_ ,_ ,_ (,summary ,denied))
                   (niwa-roster-test--turn "Check receipt." `(,read ("read" :file_path "workspace://schedules/")))))
        (should (member "inbox" names))
        (should (member "schedule" names))
        (should (string-search "Alpine" summary))
        (should-not (string-match-p "Stored Inbox\\|inbox actions:" summary))
        (should (string-search "Outside this inspection" denied)))
      (niwa-preset-apply 'inspect-inbox)
      (dolist (plan '(nil t))
        (when plan (niwa-preset-add-session-tool '(:tool "inbox")) (niwa-plan-mode-enter session))
        (pcase-let ((`(,names ,_ ,_ ,_ (,thread)) (niwa-roster-test--turn "Check thread." (list read))))
          (should-not (member "inbox" names))
          (should (string-search "Stored Inbox" thread))
          (should-not (string-search "inbox actions:" thread)))))))

(niwa-deftest niwa-workspace-inbox-resource-pages
  (:doc "Only complete ordinary thread reads add unnumbered advice without displacing evidence" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (niwa-preset-add-session-tool '(:tool "inbox"))
      (niwa-inbox-resource-test--stopped-connector workspace "full")
      (niwa-inbox-resource-test--seed workspace "full" "12" nil "Alpine")
      (let ((dir "workspace://inbox/full/threads/") (hint "inbox actions:"))
        (cl-labels ((read-item (&rest args)
                      (apply #'niwa-inbox-resource-test--call t "read" :file_path (concat dir "12") args)))
          (let ((record (read-item :limit 20)))
            (should-not (string-search hint record))
            (should (equal (read-item) (concat record "\ninbox actions: bind(task_session)")))
            (let ((niwa-tool-fs-read--max-output-chars (length record)))
              (should (equal record (read-item)))))
          (dolist (text (list (read-item :offset 2) (read-item :limit 1) (read-item :offset 2 :char_offset 1)
                              (niwa-inbox-resource-test--call t "read" :file_path dir)
                              (niwa-inbox-resource-test--call t "read" :file_path "workspace://inbox/full/events/note%3A1")))
            (should-not (string-search hint text)))
          (should (string-search "No matches" (niwa-inbox-resource-test--call
                                               t "grep" :pattern hint :path (concat dir "12"))))
          (niwa-workspace-inbox--tx
           workspace "full" "12" 1
           (lambda (thread)
             (setf (plist-get (car (plist-get thread :events)) :title) (make-string 2100 ?x))
             thread))
          (let ((partial (read-item)))
            (should (string-search "char_offset=2000" partial))
            (should-not (string-search hint partial))))))))

(niwa-deftest niwa-tool-inbox-choices (:quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (task (cdr (niwa-coordination-launch-task workspace "Existing" nil)))
           (worker (niwa-coordination--live-buffer task))
           (observer (niwa--chat-buffer "Ordinary" t workspace))
           (path "workspace://inbox/brief/threads/12")
           (marker (niwa-coordination--initialization-marker workspace)))
      (dolist (buffer (list chat worker observer))
        (niwa--ensure-chat-preset buffer)
        (with-current-buffer buffer (niwa-preset-add-session-tool '(:tool "inbox"))))
      (niwa-inbox-resource-test--stopped-connector workspace "brief" "{\"bind\":true,\"hand_back\":8}")
      (niwa-inbox-resource-test--stopped-connector workspace "full")
      (cl-labels ((choices (name expected)
                    (let ((text (niwa-inbox-resource-test--call
                                 t "read" :file_path (format "workspace://inbox/%s/threads/12" name))))
                      (should (string-search "Alpine" text))
                      (should (equal expected (and (string-match "inbox actions: \\(.*\\)" text)
                                                   (match-string 1 text)))))))
        (with-current-buffer chat
          (dolist (name '("brief" "full"))
            (niwa-inbox-resource-test--seed workspace name "12" nil "Alpine")
            (choices name "bind(task_session)")
            (niwa-inbox-resource-test--call t "inbox" :action "bind" :thread (format "workspace://inbox/%s/threads/12" name) :task_session task))
          (choices "brief" nil)
          (choices "full" "subscribe"))
        (with-current-buffer observer
          (niwa-inbox-resource-test--call t "inbox" :action "subscribe" :thread "workspace://inbox/full/threads/12")
          (let ((before (niwa-workspace-inbox--read workspace)))
            (choices "full" "unsubscribe")
            (niwa-inbox-resource-test--call nil "inbox" :action "hand_back" :thread "workspace://inbox/full/threads/12" :generation 1 :text "Stop")
            (let ((reason "This session is neither the workspace chat nor one of its tasks"))
              (should (string-search (concat "Inbox routing unavailable: " reason)
                                     (niwa-inbox-resource-test--call nil "inbox" :action "bind" :thread "workspace://inbox/full/threads/12" :task_session task)))
              (should (string-search (concat "Delegate is unavailable: " reason)
                                     (niwa-inbox-resource-test--call nil "delegate" :action "report" :summary "Done")))
              (should (string-search (concat "Delegate is unavailable: " reason)
                                     (niwa-inbox-resource-test--call nil "delegate" :action "start" :assignment "New task")))
              (should-not (niwa-coordination-requests workspace)))
            (should (equal before (niwa-workspace-inbox--read workspace)))))
        (with-current-buffer worker
          (delete-file marker)
          (choices "brief" "hand_back(generation, text up to 8 chars)")
          (choices "full" "hand_back(generation, text up to 240 chars)")
          (let ((hit (niwa-inbox-resource-test--call t "grep" :path path :pattern "note%3A1" :output_mode "content")))
            (should (string-match (concat (regexp-quote path) ":\\([0-9]+\\):") hit))
            (should (equal "3" (match-string 1 hit)))
            (should (string-search "note%3A1" (niwa-inbox-resource-test--call
                                              t "read" :file_path path :offset (string-to-number (match-string 1 hit))
                                              :limit 1))))
          (let ((gptel-tools (cl-remove "inbox" gptel-tools :key #'gptel-tool-name :test #'equal)))
            (cl-letf (((niwa-session-tool-catalog niwa--session)
                       (assoc-delete-all '("niwa" "inbox") (copy-sequence (niwa-session-tool-catalog niwa--session)))))
              (choices "brief" nil)))
          (should-not (file-exists-p marker))
          (should-not (niwa-workspace-outbox-sends workspace)))))))

(niwa-deftest niwa-tool-inbox-malformed (:quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let* ((task (cdr (niwa-coordination-launch-task workspace "Existing" nil)))
             (call (list :action "bind" :task_session task :thread "workspace://inbox/route/threads/12")))
        (niwa-inbox-resource-test--stopped-connector workspace "route")
        (niwa-inbox-resource-test--seed workspace "route" "12" nil "Alpine")
        (niwa-workspace-inbox--tx workspace "route" '(event . "12") nil
                                  (lambda (item) (plist-put item :events '((:event-id "12" :phase held)))))
        (let ((before (niwa-workspace-inbox--read workspace)))
          (apply #'niwa-inbox-resource-test--call nil "delegate" call)
          (dolist (extra '((:connection "route") (:thread_id "12") (:text "not a reply") (:event_ref "12") (:generation 3) (:action "post")))
            (apply #'niwa-inbox-resource-test--call nil "inbox" (append call extra)))
          (dolist (address '("workspace://inbox/route/events/12" "workspace://inbox/route/threads/12/review"
                             "workspace://connections/route" "workspace://requests/12" "workspace://inbox/route/"
                             "workspace://inbox/route/threads/12%xx" "workspace://inbox/other/threads/12"))
            (niwa-inbox-resource-test--call nil "inbox" :action "bind" :thread address :task_session task)
            (niwa-inbox-resource-test--call nil "delegate" :action "start" :assignment "Check" :thread address))
          (dolist (extra '((:connection "route") (:event_ref "12") (:thread_id "12")))
            (apply #'niwa-inbox-resource-test--call nil "delegate" :action "start" :assignment "Check"
                   :thread "workspace://inbox/route/threads/12" extra))
          (dolist (action '("bind" "post" "subscribe" "unsubscribe" "hand_back"))
            (niwa-inbox-resource-test--call nil "inbox" :action action :connection "route" :event_ref "12")
            (niwa-inbox-resource-test--call nil "inbox" :action action :connection "route"
                                            :thread_id '(event . "12") :task_session task))
          (let ((niwa--current-request (niwa-request--create :session niwa--session :origin "/root/worker")))
            (apply #'niwa-inbox-resource-test--call nil "inbox" call))
          (setf (niwa-session-plan-mode niwa--session) t)
          (apply #'niwa-inbox-resource-test--call nil "inbox" call)
          (should (equal before (niwa-workspace-inbox--read workspace)))
          (should-not (niwa-workspace-outbox-sends workspace)))))))

(niwa-deftest niwa-workspace-inbox-resource-duplicate-event
  (:doc "Never publish two receipts at one connection-scoped event address" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let* ((events "workspace://inbox/route/events/") (event (concat events "note%3A1")))
        (niwa-inbox-resource-test--seed workspace "route" "aaa" nil "First-title")
        (should (string-search "First-title" (niwa-inbox-resource-test--call t "read" :file_path event)))
        (niwa-inbox-resource-test--seed workspace "route" "bbb" nil "Second-title")
        (dolist (call `(("grep" :pattern "title" :output_mode "content" :path ,events)
                        ("glob" :pattern "*" :path ,events) ("read" :file_path ,event)))
          (let ((result (apply #'niwa-inbox-resource-test--call nil call)))
            (should (string-search "storage" result))
            (should-not (string-search "title" result))))))))

(niwa-deftest niwa-workspace-inbox-resource-ambiguous-owner
  (:doc "A duplicate hidden by ownership cannot grant receipt or connection access" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Responsible" t workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let* ((id (niwa-session-session-id niwa--session))
             (entry '(:connection "route" :settings (:source ("github"))))
             (link "workspace://connections/route")
             (owned `(:connection "route" :thread-id "12" :owner (:session ,id)
                       :events ((:event-id "one" :phase claimed :title "Alpine")))))
        (niwa-workspace-inbox--settings-write-all workspace (list entry))
        (niwa-workspace-inbox--write workspace (list :threads (list owned)))
        (should (string-search "github" (niwa-inbox-resource-test--call t "read" :file_path link)))
        (pcase-dolist (`(,thread ,event) '(("12" "two") ("13" "one")))
          (niwa-workspace-inbox--write
           workspace `(:threads ((:connection "route" :thread-id ,thread :events ((:event-id ,event))) ,owned)))
          (dolist (path (list link "workspace://inbox/route/threads/12" "workspace://inbox/route/events/one"))
            (should (string-search "storage" (niwa-inbox-resource-test--call nil "read" :file_path path)))))))))

(niwa-deftest niwa-workspace-inbox-resource-duplicate-connection
  (:doc "Reject duplicate connection names even if one entry would be filtered out" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (niwa-workspace-inbox--settings-write-all
       workspace '((:connection "route" :settings (:source ("github")))
                   (:connection "route" :settings (:source ("gitlab") :removed t))))
      (dolist (path '("workspace://connections/" "workspace://connections/route"))
        (should (string-search "storage" (niwa-inbox-resource-test--call nil "read" :file_path path)))
        (niwa-inbox-resource-test--call nil "glob" :pattern "*" :path path)
        (niwa-inbox-resource-test--call nil "grep" :pattern "github" :path path)))))

(niwa-deftest niwa-workspace-inbox-resource-empty-glob
  (:doc "Distinguish empty catalogs from unknown links, including threadless-only connections" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (dolist (path '("workspace://inbox/" "workspace://connections/"))
        (should (string-search "No files found" (niwa-inbox-resource-test--call t "glob" :pattern "*" :path path))))
      (niwa-workspace-inbox--tx workspace "route" '(event . "one") nil
                                (lambda (item) (plist-put item :events '((:event-id "one" :phase held)))))
      (should (string-search "No files found" (niwa-inbox-resource-test--call
                                               t "glob" :pattern "*" :path "workspace://inbox/route/threads/")))
      (dolist (path '("workspace://inbox/unknown/" "workspace://connections/unknown"
                      "workspace://inbox/route/threads/one" "workspace://inbox/route/events/missing"))
        (should (string-search "Record unavailable" (niwa-inbox-resource-test--call nil "glob" :pattern "*" :path path)))))))

(niwa-deftest niwa-workspace-inbox-resource-audience
  (:doc "Follow stored links as chat, owner and observer, not unrelated roots or children" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (owner (niwa--chat-buffer "Responsible" t workspace))
           (observer (niwa--chat-buffer "Subscribed" t workspace))
           (other (niwa--chat-buffer "Unrelated" t workspace))
           (sid (niwa-session-session-id (buffer-local-value 'niwa--session owner)))
           (sub (niwa-session-session-id (buffer-local-value 'niwa--session observer)))
           (marker (niwa-coordination--initialization-marker workspace))
           (inbox "workspace://inbox/")
           (route (concat inbox "route/"))
           (events (concat route "events/")) (threads (concat route "threads/"))
           (event (concat events "note%3A1")) (thread (concat threads "12")))
      (dolist (buffer (list chat owner observer other)) (niwa--ensure-chat-preset buffer))
      (niwa-inbox-resource-test--seed workspace "route" "12"
                                     (list :session sid :subscriptions (list (cons sub 2))) "Alpine")
      (niwa-inbox-resource-test--seed workspace "hidden" "12" nil "Confidential")
      (delete-file marker)
      (dolist (buffer (list chat owner observer))
        (with-current-buffer buffer
          (dolist (pair `(("workspace://" . ,inbox) (,inbox . ,route) (,route . ,events) (,route . ,threads)
                          (,events . ,event) (,threads . ,thread) (,thread . ,event) (,event . ,thread)))
            (let ((text (niwa-inbox-resource-test--call t "read" :file_path (car pair))))
              (should (string-search (cdr pair) text))
              (unless (eq buffer chat) (should-not (string-match-p "hidden\\|Confidential" text)))))
          (let ((record (niwa-inbox-resource-test--call t "read" :file_path thread)))
            (dolist (value (list sid sub "\"generation\":1" "Alpine")) (should (string-search value record))))
          (unless (eq buffer chat)
            (niwa-inbox-resource-test--call nil "read" :file_path "workspace://inbox/hidden/threads/12"))))
      (with-current-buffer other
        (should-not (string-search route (niwa-inbox-resource-test--call t "read" :file_path inbox)))
        (dolist (path (list route events threads event thread))
          (should-not (string-search "Alpine" (niwa-inbox-resource-test--call nil "read" :file_path path)))))
      (with-current-buffer owner
        (let ((niwa--current-request (niwa-request--create :session niwa--session :origin "/root/worker"
                                                          :bridge-tools :unrestricted)))
          (niwa-inbox-resource-test--call nil "read" :file_path thread))
        ;; Without eval, native tools inspection would promote deferred Inbox.
        (niwa-preset-add-session-tool '(:inspect tools))
        (let ((gptel-tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "read"))))
              (grants (niwa-session-tool-inspections niwa--session)))
          (should (member '(:inspect tools) grants))
          (cl-letf (((niwa-session-tool-inspections niwa--session) (remove '(:inspect tools) grants)))
            (should (member '(:discoverable (:inspect inbox)) (niwa-session-tool-inspections niwa--session)))
            (niwa-inbox-resource-test--call nil "read" :file_path event)))
        (let ((niwa-preset--registry nil) (gptel--known-presets nil))
          (niwa-define-preset niwa-inbox-read-only :description "Read without Inbox"
            :tools ((:tool "read")) :system "Read the fixture.")
          (niwa-preset-apply 'niwa-inbox-read-only)
          (should (equal '("read") (mapcar #'gptel-tool-name gptel-tools)))
          (should-not (niwa-session-tool-inspections niwa--session))
          (niwa-inbox-resource-test--call nil "read" :file_path event)))
      (should-not (file-exists-p marker))
      (should-not payloads))))

(niwa-deftest niwa-workspace-inbox-resource-search
  (:doc "Match logical names and cite only the subscriber's stored lines" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Observer" t workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let* ((sub (niwa-session-session-id niwa--session))
             (inbox "workspace://inbox/") (route (concat inbox "route/"))
             (threads (concat route "threads/")) (events (concat route "events/"))
             (thread (concat threads "mr%3A2%2F%CE%B2")) (event (concat events "note%3A1")))
        (niwa-inbox-resource-test--seed workspace "route" "mr:2/β"
                                       (list :session "task" :subscriptions (list (cons sub 2))) "Alpine")
        (niwa-inbox-resource-test--seed workspace "hidden" "12" nil "Confidential")
        (pcase-dolist (`(,path ,pattern ,expected ,query)
                       `((,inbox "r*" ,route "route") (,route "ev*" ,events "events")
                         (,threads "mr:*/β" ,thread "Alpine") (,events "note:*" ,event "Alpine")
                         (,event "note:*" ,event "Casey") (,thread "mr:*" ,thread "Alpine")))
          (should (equal expected (string-trim (niwa-inbox-resource-test--call t "glob" :path path :pattern pattern))))
          (let ((hit (niwa-inbox-resource-test--call t "grep" :path path :pattern query :output_mode "content")))
            (should (string-match (concat (regexp-quote path) ":\\([0-9]+\\):") hit))
            (let* ((line (string-to-number (match-string 1 hit)))
                   (read (niwa-inbox-resource-test--call t "read" :file_path path :offset line :limit 1)))
              (should (string-search query read))))
          (niwa-inbox-resource-test--call nil "apply-patch" :patch
                                          (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" path)))
        (dolist (tool '("glob" "grep"))
          (should-not (string-search "hidden" (niwa-inbox-resource-test--call
                                               t tool :path inbox :pattern (if (equal tool "glob") "*" "hidden"))))
          (dolist (path '("workspace://inbox/hidden/" "workspace://inbox/hidden/events/note%3A1"))
            (niwa-inbox-resource-test--call nil tool :path path :pattern "12")))
        (niwa-inbox-resource-test--call nil "grep" :path route :pattern "x" :glob "*.md")
        (dolist (path '("threads/../" "events/*" "events/a/body" "events/name/" "other/" "events/a?b"))
          (niwa-inbox-resource-test--call nil "read" :file_path (concat route path)))))))

(niwa-deftest niwa-workspace-inbox-resource-revocation
  (:doc "Revoke a subscription while grep is pending; cancellation settles only once" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Observer" t workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let* ((sub (niwa-session-session-id niwa--session))
             (args '(:path "workspace://inbox/route/events/" :pattern "Alpine" :output_mode "content"))
             (results nil)
             (run (lambda () (niwa-pipeline-run-tool-outcome
                              (niwa-tool-ensure "grep") (lambda (value) (push value results)) args))))
        (niwa-inbox-resource-test--seed workspace "route" "12"
                                       (list :session "task" :subscriptions (list (cons sub 2))) "Alpine")
        (should (string-search "Alpine" (apply #'niwa-inbox-resource-test--call t "grep" args)))
        (let ((cancel (funcall run)))
          (should-not results)
          (funcall cancel)
          (funcall cancel)
          (niwa-test--await 5 "grep not cancelled" results)
          (should (eq 'cancelled (plist-get (car results) :reason))))
        (funcall run)
        (should (length= results 1))
        (niwa-workspace-inbox--tx workspace "route" "12" 1
                                  (lambda (thread) (plist-put thread :owner '(:session "task"))))
        (niwa-test--await 5 "grep did not settle" (cdr results))
        (should (length= results 2))
        (should (eq 'error (plist-get (car results) :status)))
        (should-not (string-search "Alpine" (prin1-to-string results)))))))

(niwa-deftest niwa-workspace-inbox-resource-connections
  (:doc "Discover only accepted, caller-visible sources and known capabilities without probing" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (other (niwa--chat-buffer "Responsible" t workspace))
           (sid (niwa-session-session-id (buffer-local-value 'niwa--session other)))
           (niwa-connector--instances (make-hash-table :test #'equal))
           (root "workspace://connections/") (link (concat root "route"))
           (hidden (concat root "hidden"))
           (pipe (make-pipe-process :name "inbox-test" :noquery t)))
      (unwind-protect
          (progn
            (dolist (buffer (list chat other)) (niwa--ensure-chat-preset buffer))
            (niwa-inbox-resource-test--seed workspace "route" "12" (list :session sid) "Alpine")
            (niwa-workspace-inbox--settings-write-all
             workspace '((:connection "route" :settings
                          (:source ("github" ("repository" . "team/repo") ("token" . "PRIVATE"))
                           :provider-values "PRIVATE" :outbox (:reply_guidance "PRIVATE")))
                         (:connection "hidden" :settings
                          (:source ("gitlab" ("host" . "https://PRIVATE@forge.test") ("project" . "group/work"))))
                         (:connection "pending" :pending (:source ("PRIVATE")))
                         (:connection "gone" :settings (:source ("PRIVATE") :removed t))))
            (puthash (niwa-connector--key workspace "route")
                     (make-niwa-connector--instance
                      :package (make-niwa-connector-package :name "github" :provides '("inbox" "outbox"))
                      :process pipe :phase 'configured
                      :configuration (json-parse-string
                                      "{\"ok\":true,\"can_read\":true,\"can_fetch\":true,\"can_post\":false,\"account\":\"PRIVATE\"}"))
                     niwa-connector--instances)
            (dolist (buffer (list chat other))
              (with-current-buffer buffer
                (should (string-search root (niwa-inbox-resource-test--call t "read" :file_path "workspace://")))
                (dolist (path (list root link))
                  (let ((text (niwa-inbox-resource-test--call t "read" :file_path path)))
                    (dolist (word (list link "team/repo" "github" "configured" "fetch" "workspace://inbox/route/"))
                      (should (string-search word text)))
                    (should-not (string-match-p "PRIVATE\\|pending\\|gone\\|can_post\\|publish\\|review" text))
                    (should (eq (and (string-search hidden text) t) (and (eq path root) (eq buffer chat)))))
                  (should (equal link (string-trim (niwa-inbox-resource-test--call t "glob" :pattern "ro*" :path path))))
                  (should (equal link (string-trim (niwa-inbox-resource-test--call t "grep" :pattern "team/repo" :path path))))
                  (niwa-inbox-resource-test--call nil "apply-patch" :patch
                                                  (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" path)))))
            (with-current-buffer chat
              (let ((text (niwa-inbox-resource-test--call t "read" :file_path hidden)))
                (should (string-search "group/work" text))
                (should (string-search "stopped" text))
                (should-not (string-match-p "PRIVATE\\|workspace://inbox/hidden/" text))))
            (with-current-buffer other
              (niwa-inbox-resource-test--call nil "read" :file_path hidden)
              (dolist (name '("glob" "grep"))
                (niwa-inbox-resource-test--call nil name :path hidden :pattern "group")
                (should-not (string-search hidden (niwa-inbox-resource-test--call t name :path root :pattern "hidden"))))))
        (delete-process pipe)))))

(niwa-deftest niwa-workspace-inbox-resource-links
  (:doc "Complete visible IDs and follow a grep citation through to the related receipt" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((caller (niwa--chat-buffer "Observer" t workspace))
           (session (buffer-local-value 'niwa--session caller))
           (sid (niwa-session-session-id session))
           (events "workspace://inbox/route/events/")
           (event (concat events "note%3A1"))
           (thread "workspace://inbox/route/threads/mr%3A2%2F3")
           buffers)
      (niwa--ensure-chat-preset caller)
      (niwa-inbox-resource-test--seed workspace "route" "mr:2/3" (list :session sid) "Alpine")
      (niwa-inbox-resource-test--seed workspace "hidden" "12" nil "Confidential")
      (unwind-protect
          (save-window-excursion
            (with-temp-buffer
              (switch-to-buffer (current-buffer))
              (setq-local niwa--session session)
              (cl-labels ((complete (token)
                            (erase-buffer)
                            (insert token)
                            (when-let* ((result (niwa-resource-capf)))
                              (all-completions "" (nth 2 result))))
                          (follow (address)
                            (goto-char (point-min))
                            (search-forward address)
                            (button-activate (button-at (1- (point))))
                            (let ((shown (window-buffer (next-window))))
                              (should (buffer-local-value 'niwa-view--catalog-origin shown))
                              (push shown buffers)
                              shown)))
                (cl-letf (((symbol-function 'niwa-coordination-snapshot-file)
                           (lambda (&rest _) (ert-fail "Composer read a workspace store"))))
                  (should (member "workspace://connections/" (complete "workspace://")))
                  (should (equal '("workspace://inbox/route/") (complete "workspace://inbox/")))
                  (should (equal (list event) (complete (concat events "no")))))
                (erase-buffer)
                (insert event ":2:Alpine\n")
                (niwa-view--decorate-markdown-in-range (point-min) (point-max))
                (with-current-buffer (follow event)
                  (should (= (line-number-at-pos) 2))
                  (with-current-buffer (follow thread)
                    (should (string-search event (buffer-string))))))))
        (mapc #'kill-buffer buffers)))))

(niwa-deftest niwa-workspace-inbox-resource-routing
  (:doc "Inspect threadless offers and observed routes without consuming them or granting rights" :quiet t)
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (observer (niwa--chat-buffer "Observer" t workspace))
           (sid (niwa-session-session-id (buffer-local-value 'niwa--session observer)))
           (events "workspace://inbox/route/events/")
           (threads "workspace://inbox/route/threads/")
           (offer (concat events "single"))
           (thread (concat threads "12"))
           (effects nil) (effect (lambda (&rest args) (push args effects))))
      (dolist (buffer (list chat observer)) (niwa--ensure-chat-preset buffer))
      (niwa-workspace-inbox--tx
       workspace "route" '(event . "single") nil
       (lambda (item)
         (append item '(:router (:state offered)
                        :events ((:event-id "single" :role router :phase held :title "Triage" :body "PRIVATE"))))))
      (niwa-workspace-inbox--tx
       workspace "route" "12" nil
       (lambda (item)
         (append item (list :router (list :state 'observed :subscriptions (list (cons sid 2)))
                            :events (cl-loop for i from 1 to 51
                                             collect (list :event-id (number-to-string i) :phase 'claimed
                                                           :title (format "Note %d" i)))))))
      (let ((before (niwa-workspace-inbox--read workspace))
            (coordination (niwa-coordination-snapshot workspace)))
        (cl-letf (((symbol-function 'niwa-connector-start) effect)
                  ((symbol-function 'niwa-connector-fetch) effect)
                  ((symbol-function 'niwa-workspace-inbox-reconcile) effect)
                  ((symbol-function 'niwa-agent-control-enqueue-session-mail) effect))
          (with-current-buffer chat
            (let ((text (niwa-inbox-resource-test--call t "read" :file_path offer)))
              (dolist (word '("\"event_ref\":\"single\"" "\"thread_id\":null" "offered" "router-pending"))
                (should (string-search word text)))
              (should-not (string-match-p "PRIVATE\\|threads/" text)))
            (should (equal thread (string-trim (niwa-inbox-resource-test--call t "glob" :pattern "*" :path threads))))
            (should (string-search offer (niwa-inbox-resource-test--call t "grep" :pattern "offered" :path events))))
          (with-current-buffer observer
            (niwa-inbox-resource-test--call nil "read" :file_path offer)
            (let ((text (niwa-inbox-resource-test--call t "read" :file_path thread)))
              (dolist (word (list "Note 51" "\"more\":true" sid))
                (should (string-search word text)))
              (should (string-search "observed" text))
              (should (string-search (concat events "2  ") text))
              (should-not (string-search (concat events "1  ") text)))
            (let ((page (niwa-inbox-resource-test--call t "read" :file_path events :offset 51 :limit 1)))
              (should (string-search (concat events "1") page))
              (should-not (string-match-p "Triage\\|PRIVATE" page)))))
        (should (equal before (niwa-workspace-inbox--read workspace)))
        (should (equal coordination (niwa-coordination-snapshot workspace)))
        (should-not effects)
        (should-not payloads)))))

(niwa-deftest niwa-workspace-inbox-resource-authority
  (:doc "Eval and direct lookups respect root tool restrictions and fail closed on store errors" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let* ((address "workspace://inbox/route/events/note%3A1")
             (expression (format "(niwa-call-tool \"read\" :file_path %S)" address)))
        (niwa-inbox-resource-test--seed workspace "route" "12" nil "Alpine")
        (should (string-search "Alpine" (niwa-inbox-resource-test--call t "eval" :mode "live" :expression expression)))
        (let ((niwa--current-request (niwa-request--create :session niwa--session :origin "/root"
                                                          :bridge-tools '("read" "glob" "grep"))))
          (dolist (path (list address "workspace://inbox/" "workspace://connections/"))
            (niwa-inbox-resource-test--call nil "read" :file_path path)
            (niwa-inbox-resource-test--call nil "glob" :path path :pattern "*")
            (niwa-inbox-resource-test--call nil "grep" :path path :pattern "Alpine")))
        (with-temp-file (niwa-workspace-inbox--file workspace) (insert "(:receipts PRIVATE)"))
        (let ((error (niwa-inbox-resource-test--call nil "read" :file_path address)))
          (should (string-search "storage" error))
          (should-not (string-match-p "PRIVATE\\|inbox.eld\\|Alpine" error)))))))

(niwa-deftest niwa-workspace-inbox-resource-remote-store
  (:doc "Distinguish missing stores from stale or unreadable TRAMP state without a marker" :quiet t)
  (niwa-coordination-test--with-workspace
    (niwa-test--with-local-shell-tramp '("receipts")
      (let* ((native (file-name-concat root "target"))
             (project (test-niwa-session-persistence--make-workspace (concat "/niwamock:receipts:" native)))
             (state (file-name-concat native ".niwa/state"))
             (marker (file-name-concat native ".niwa/coordination-initialized"))
             (inbox (file-name-concat state "inbox.eld"))
             (address "workspace://inbox/"))
        (make-directory state t)
        (with-current-buffer (niwa--chat-buffer "Remote receipts" t project)
          (niwa--ensure-chat-preset (current-buffer))
          (should-not (file-exists-p marker))
          (should (string-search "No visible" (niwa-inbox-resource-test--call t "read" :file_path address)))
          (let ((id (niwa-session-session-id niwa--session)))
            (with-temp-file inbox
              (prin1 `(:threads ((:connection "route" :thread-id "12" :owner (:session ,id)))) (current-buffer))))
          (dolist (file (list inbox state))
            (should (string-search "route/" (niwa-inbox-resource-test--call t "read" :file_path address)))
            (let ((mode (file-modes file)))
              (unwind-protect
                  (progn
                    (set-file-modes file (if (equal file state) #o600 0))
                    (should-not (file-readable-p inbox))
                    (let ((result (niwa-inbox-resource-test--call nil "read" :file_path address)))
                      (should (string-search "storage" result))
                      (should-not (string-search native result))))
                (set-file-modes file mode))))
          (should-not (file-exists-p marker))
          (niwa-inbox-resource-test--call t "read" :file_path address)
          (should (string-search "route/" (niwa-inbox-resource-test--call t "glob" :pattern "*" :path address)))
          (delete-file inbox)
          (should (string-search "No files found" (niwa-inbox-resource-test--call t "glob" :pattern "*" :path address)))
          (should-not (file-exists-p marker)))))))

(niwa-deftest niwa-workspace-inbox-resource-before-chat
  (:doc "Recognize first task or external origin registration without creating a marker" :quiet t)
  (dolist (key '(:tasks :external-tasks))
    (niwa-coordination-test--with-workspace
      (with-current-buffer (niwa--chat-buffer "Caller" t workspace)
        (niwa--ensure-chat-preset (current-buffer))
        (let ((id (niwa-session-session-id niwa--session))
              (marker (niwa-coordination--initialization-marker workspace)))
          (if (eq key :tasks) (niwa-coordination-register-task workspace id)
            (niwa-coordination-set-external-origin niwa--session t))
          (should (equal (niwa-coordination--read workspace) (list key (list id))))
          (niwa-inbox-resource-test--seed workspace "route" "12" (list :session id) "Alpine")
          (delete-file marker)
          (should (string-search "route/" (niwa-inbox-resource-test--call t "read" :file_path "workspace://inbox/")))
          (should-not (file-exists-p marker)))))))

(niwa-deftest niwa-workspace-inbox-resource-invalid-store
  (:doc "Fail closed on malformed stores or extra forms, without revealing partial records" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Caller" t workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let ((inbox (niwa-workspace-inbox--file workspace))
            (settings (niwa-workspace-inbox--settings-file workspace))
            (coordination (niwa-coordination--file workspace)))
        (make-directory (file-name-directory inbox) t)
        (should-not (file-exists-p (niwa-coordination--initialization-marker workspace)))
        (pcase-dolist (`(,file ,text) `((,inbox "(:threads nil) PRIVATE") (,inbox "(:threads)")
                                       (,settings "nil PRIVATE") (,settings "(PRIVATE)")
                                       (,coordination "(:requests nil) PRIVATE") (,coordination "(:chat-id 42)")
                                       (,coordination "(:chat-id \"a\" :chat-id \"b\")")
                                       (,coordination "(:requests nil :requests nil)")))
          (with-temp-file file (insert text))
          (ert-info ((format "store %s" text))
            (let ((result (niwa-inbox-resource-test--call nil "read" :file_path "workspace://connections/")))
              (should (string-search "storage" result))
              (should-not (string-search "PRIVATE" result)))
            (should-not (file-exists-p (niwa-coordination--initialization-marker workspace))))
          (delete-file file))))))

(provide 'test-niwa-workspace-inbox-resource)
;;; test-niwa-workspace-inbox-resource.el ends here
