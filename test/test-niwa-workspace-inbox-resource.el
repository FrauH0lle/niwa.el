;;; test-niwa-workspace-inbox-resource.el --- Stored Inbox discovery -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the registered tools against a disposable workspace store.

;;; Code:

(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-pipeline)
(require 'niwa-agent-control)
(require 'niwa-tools)
(require 'niwa-workspace-inbox)
(require 'niwa-connector)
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
  (:doc "Stored records agree with InboxLookup and Delegate across connection-scoped IDs" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (niwa-inbox-resource-test--seed workspace "route" "mr:2/β#%" nil "Alpine")
      (niwa-inbox-resource-test--seed workspace "other" "mr:2/β#%" nil "Wrong source")
      (let* ((key "mr:2/β#%")
             (link "workspace://inbox/route/threads/mr%3A2%2F%CE%B2%23%25")
             (event "workspace://inbox/route/events/note%3A1")
             (lookup (niwa-inbox-resource-test--call t "InboxLookup" :connection "route" :event_id "note:1"))
             (recent (niwa-inbox-resource-test--call t "Delegate" :action "threads"))
             (receipt (niwa-inbox-resource-test--call t "Read" :file_path event)))
        (dolist (field '("Alpine" "Casey" "committed" "comment" "mr" "https://example.test/1"))
          (should (string-search field lookup))
          (should (string-search field receipt)))
        (should (string-search link receipt))
        (let ((thread (niwa-inbox-resource-test--call t "Read" :file_path link)))
          (dolist (field (list key "route" "Alpine" "https://example.test/1" "\"bound\":false"))
            (should (string-search field recent))
            (should (string-search field thread)))
          (should (string-search event thread))
          (should-not (string-match-p "Wrong source\\|PRIVATE" (concat thread receipt))))))))

(niwa-deftest niwa-workspace-inbox-resource-duplicate-event
  (:doc "Never publish two receipts at one connection-scoped event address" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let* ((events "workspace://inbox/route/events/") (event (concat events "note%3A1")))
        (niwa-inbox-resource-test--seed workspace "route" "aaa" nil "First-title")
        (should (string-search "First-title" (niwa-inbox-resource-test--call t "Read" :file_path event)))
        (niwa-inbox-resource-test--seed workspace "route" "bbb" nil "Second-title")
        (dolist (call `(("Grep" :pattern "title" :output_mode "content" :path ,events)
                        ("Glob" :pattern "*" :path ,events) ("Read" :file_path ,event)))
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
        (should (string-search "github" (niwa-inbox-resource-test--call t "Read" :file_path link)))
        (pcase-dolist (`(,thread ,event) '(("12" "two") ("13" "one")))
          (niwa-workspace-inbox--write
           workspace `(:threads ((:connection "route" :thread-id ,thread :events ((:event-id ,event))) ,owned)))
          (dolist (path (list link "workspace://inbox/route/threads/12" "workspace://inbox/route/events/one"))
            (should (string-search "storage" (niwa-inbox-resource-test--call nil "Read" :file_path path)))))))))

(niwa-deftest niwa-workspace-inbox-resource-duplicate-connection
  (:doc "Reject duplicate connection names even if one entry would be filtered out" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (niwa-workspace-inbox--settings-write-all
       workspace '((:connection "route" :settings (:source ("github")))
                   (:connection "route" :settings (:source ("gitlab") :removed t))))
      (dolist (path '("workspace://connections/" "workspace://connections/route"))
        (should (string-search "storage" (niwa-inbox-resource-test--call nil "Read" :file_path path)))
        (niwa-inbox-resource-test--call nil "Glob" :pattern "*" :path path)
        (niwa-inbox-resource-test--call nil "Grep" :pattern "github" :path path)))))

(niwa-deftest niwa-workspace-inbox-resource-empty-glob
  (:doc "Distinguish empty catalogs from unknown links, including threadless-only connections" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa-coordination-chat workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (dolist (path '("workspace://inbox/" "workspace://connections/"))
        (should (string-search "No files found" (niwa-inbox-resource-test--call t "Glob" :pattern "*" :path path))))
      (niwa-workspace-inbox--tx workspace "route" '(event . "one") nil
                                (lambda (item) (plist-put item :events '((:event-id "one" :phase held)))))
      (should (string-search "No files found" (niwa-inbox-resource-test--call
                                               t "Glob" :pattern "*" :path "workspace://inbox/route/threads/")))
      (dolist (path '("workspace://inbox/unknown/" "workspace://connections/unknown"
                      "workspace://inbox/route/threads/one" "workspace://inbox/route/events/missing"))
        (should (string-search "Record unavailable" (niwa-inbox-resource-test--call nil "Glob" :pattern "*" :path path)))))))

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
            (let ((text (niwa-inbox-resource-test--call t "Read" :file_path (car pair))))
              (should (string-search (cdr pair) text))
              (unless (eq buffer chat) (should-not (string-match-p "hidden\\|Confidential" text)))))
          (let ((record (niwa-inbox-resource-test--call t "Read" :file_path thread)))
            (dolist (value (list sid sub "\"generation\":1" "Alpine")) (should (string-search value record))))
          (unless (eq buffer chat)
            (niwa-inbox-resource-test--call nil "Read" :file_path "workspace://inbox/hidden/threads/12"))))
      (with-current-buffer other
        (should-not (string-search route (niwa-inbox-resource-test--call t "Read" :file_path inbox)))
        (dolist (path (list route events threads event thread))
          (should-not (string-search "Alpine" (niwa-inbox-resource-test--call nil "Read" :file_path path)))))
      (with-current-buffer owner
        (let ((niwa--current-request (niwa-request--create :session niwa--session :origin "/root/worker"
                                                          :bridge-tools :unrestricted)))
          (niwa-inbox-resource-test--call nil "Read" :file_path thread))
        (let ((gptel-tools (list (niwa-tool-gptel-tool (niwa-tool-ensure "Read")))))
          (niwa-inbox-resource-test--call nil "Read" :file_path event)))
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
          (should (equal expected (string-trim (niwa-inbox-resource-test--call t "Glob" :path path :pattern pattern))))
          (let ((hit (niwa-inbox-resource-test--call t "Grep" :path path :pattern query :output_mode "content")))
            (should (string-match (concat (regexp-quote path) ":\\([0-9]+\\):") hit))
            (let* ((line (string-to-number (match-string 1 hit)))
                   (read (niwa-inbox-resource-test--call t "Read" :file_path path :offset line :limit 1)))
              (should (string-search query read))))
          (niwa-inbox-resource-test--call nil "ApplyPatch" :patch
                                          (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" path)))
        (dolist (tool '("Glob" "Grep"))
          (should-not (string-search "hidden" (niwa-inbox-resource-test--call
                                               t tool :path inbox :pattern (if (equal tool "Glob") "*" "hidden"))))
          (dolist (path '("workspace://inbox/hidden/" "workspace://inbox/hidden/events/note%3A1"))
            (niwa-inbox-resource-test--call nil tool :path path :pattern "12")))
        (niwa-inbox-resource-test--call nil "Grep" :path route :pattern "x" :glob "*.md")
        (dolist (path '("threads/../" "events/*" "events/a/body" "events/name/" "other/" "events/a?b"))
          (niwa-inbox-resource-test--call nil "Read" :file_path (concat route path)))))))

(niwa-deftest niwa-workspace-inbox-resource-revocation
  (:doc "Revoke a subscription while Grep is pending; cancellation settles only once" :quiet t)
  (niwa-coordination-test--with-workspace
    (with-current-buffer (niwa--chat-buffer "Observer" t workspace)
      (niwa--ensure-chat-preset (current-buffer))
      (let* ((sub (niwa-session-session-id niwa--session))
             (args '(:path "workspace://inbox/route/events/" :pattern "Alpine" :output_mode "content"))
             (results nil)
             (run (lambda () (niwa-pipeline-run-tool-outcome
                              (niwa-tool-ensure "Grep") (lambda (value) (push value results)) args))))
        (niwa-inbox-resource-test--seed workspace "route" "12"
                                       (list :session "task" :subscriptions (list (cons sub 2))) "Alpine")
        (should (string-search "Alpine" (apply #'niwa-inbox-resource-test--call t "Grep" args)))
        (let ((cancel (funcall run)))
          (should-not results)
          (funcall cancel)
          (funcall cancel)
          (niwa-test--await 5 "Grep not cancelled" results)
          (should (eq 'cancelled (plist-get (car results) :reason))))
        (funcall run)
        (should (length= results 1))
        (niwa-workspace-inbox--tx workspace "route" "12" 1
                                  (lambda (thread) (plist-put thread :owner '(:session "task"))))
        (niwa-test--await 5 "Grep did not settle" (cdr results))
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
                (should (string-search root (niwa-inbox-resource-test--call t "Read" :file_path "workspace://")))
                (dolist (path (list root link))
                  (let ((text (niwa-inbox-resource-test--call t "Read" :file_path path)))
                    (dolist (word (list link "team/repo" "github" "configured" "fetch" "workspace://inbox/route/"))
                      (should (string-search word text)))
                    (should-not (string-match-p "PRIVATE\\|pending\\|gone\\|can_post\\|publish\\|review" text))
                    (should (eq (and (string-search hidden text) t) (and (eq path root) (eq buffer chat)))))
                  (should (equal link (string-trim (niwa-inbox-resource-test--call t "Glob" :pattern "ro*" :path path))))
                  (should (equal link (string-trim (niwa-inbox-resource-test--call t "Grep" :pattern "team/repo" :path path))))
                  (niwa-inbox-resource-test--call nil "ApplyPatch" :patch
                                                  (format "*** Begin Patch\n*** Delete File: %s\n*** End Patch" path)))))
            (with-current-buffer chat
              (let ((text (niwa-inbox-resource-test--call t "Read" :file_path hidden)))
                (should (string-search "group/work" text))
                (should (string-search "stopped" text))
                (should-not (string-match-p "PRIVATE\\|workspace://inbox/hidden/" text))))
            (with-current-buffer other
              (niwa-inbox-resource-test--call nil "Read" :file_path hidden)
              (dolist (name '("Glob" "Grep"))
                (niwa-inbox-resource-test--call nil name :path hidden :pattern "group")
                (should-not (string-search hidden (niwa-inbox-resource-test--call t name :path root :pattern "hidden"))))))
        (delete-process pipe)))))

(niwa-deftest niwa-workspace-inbox-resource-links
  (:doc "Complete visible IDs and follow a Grep citation through to the related receipt" :quiet t)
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
                (should (member "workspace://connections/" (complete "workspace://")))
                (should (equal '("workspace://inbox/route/") (complete "workspace://inbox/")))
                (should (equal (list event) (complete (concat events "no"))))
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
            (let ((text (niwa-inbox-resource-test--call t "Read" :file_path offer)))
              (dolist (word '("\"event_ref\":\"single\"" "\"thread_id\":null" "offered" "router-pending"))
                (should (string-search word text)))
              (should-not (string-match-p "PRIVATE\\|threads/" text)))
            (should (equal thread (string-trim (niwa-inbox-resource-test--call t "Glob" :pattern "*" :path threads))))
            (should (string-search offer (niwa-inbox-resource-test--call t "Grep" :pattern "offered" :path events))))
          (with-current-buffer observer
            (niwa-inbox-resource-test--call nil "Read" :file_path offer)
            (let ((text (niwa-inbox-resource-test--call t "Read" :file_path thread))
                  (lookup (niwa-inbox-resource-test--call t "InboxLookup" :connection "route" :thread_id "12")))
              (dolist (word (list "Note 51" "\"more\":true" sid))
                (should (string-search word lookup))
                (should (string-search word text)))
              (should (string-search "observed" text))
              (should (string-search (concat events "2  ") text))
              (should-not (string-search (concat events "1  ") text)))
            (let ((page (niwa-inbox-resource-test--call t "Read" :file_path events :offset 51 :limit 1)))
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
             (expression (format "(niwa-call-tool \"Read\" :file_path %S)" address)))
        (niwa-inbox-resource-test--seed workspace "route" "12" nil "Alpine")
        (should (string-search "Alpine" (niwa-inbox-resource-test--call t "Eval" :mode "live" :expression expression)))
        (let ((niwa--current-request (niwa-request--create :session niwa--session :origin "/root"
                                                          :bridge-tools '("Read" "Glob" "Grep"))))
          (dolist (path (list address "workspace://inbox/" "workspace://connections/"))
            (niwa-inbox-resource-test--call nil "Read" :file_path path)
            (niwa-inbox-resource-test--call nil "Glob" :path path :pattern "*")
            (niwa-inbox-resource-test--call nil "Grep" :path path :pattern "Alpine")))
        (with-temp-file (niwa-workspace-inbox--file workspace) (insert "(:receipts PRIVATE)"))
        (let ((error (niwa-inbox-resource-test--call nil "Read" :file_path address)))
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
          (should (string-search "No visible" (niwa-inbox-resource-test--call t "Read" :file_path address)))
          (let ((id (niwa-session-session-id niwa--session)))
            (with-temp-file inbox
              (prin1 `(:threads ((:connection "route" :thread-id "12" :owner (:session ,id)))) (current-buffer))))
          (dolist (file (list inbox state))
            (should (string-search "route/" (niwa-inbox-resource-test--call t "Read" :file_path address)))
            (let ((mode (file-modes file)))
              (unwind-protect
                  (progn
                    (set-file-modes file (if (equal file state) #o600 0))
                    (should-not (file-readable-p inbox))
                    (let ((result (niwa-inbox-resource-test--call nil "Read" :file_path address)))
                      (should (string-search "storage" result))
                      (should-not (string-search native result))))
                (set-file-modes file mode))))
          (should-not (file-exists-p marker))
          (niwa-inbox-resource-test--call t "Read" :file_path address)
          (should (string-search "route/" (niwa-inbox-resource-test--call t "Glob" :pattern "*" :path address)))
          (delete-file inbox)
          (should (string-search "No files found" (niwa-inbox-resource-test--call t "Glob" :pattern "*" :path address)))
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
          (should (string-search "route/" (niwa-inbox-resource-test--call t "Read" :file_path "workspace://inbox/")))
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
            (let ((result (niwa-inbox-resource-test--call nil "Read" :file_path "workspace://connections/")))
              (should (string-search "storage" result))
              (should-not (string-search "PRIVATE" result)))
            (should-not (file-exists-p (niwa-coordination--initialization-marker workspace))))
          (delete-file file))))))

(provide 'test-niwa-workspace-inbox-resource)
;;; test-niwa-workspace-inbox-resource.el ends here
