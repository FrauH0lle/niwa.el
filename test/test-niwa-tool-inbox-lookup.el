;;; test-niwa-tool-inbox-lookup.el --- Scoped Inbox lookup tests -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise both registered tool boundaries without a forge or model request.

;;; Code:

(require 'niwa-connector)
(require 'niwa-mcp-tools)
(require 'niwa-tool-inbox-lookup)
(require 'niwa-workspace-inbox)
(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))

(defun niwa-inbox-lookup-test--call (engine buffer args callback)
  "Call InboxLookup via ENGINE in BUFFER using ARGS and CALLBACK."
  (with-current-buffer buffer
    (let* ((tool (niwa-tool-ensure "InboxLookup"))
           (info (list :buffer buffer))
           (fsm (and (eq engine 'gptel) (gptel-make-fsm :info info)))
           (request (niwa-request--create :session niwa--session :fsm fsm :origin "/root" :id "lookup-test")))
      (setq-local niwa--current-request request)
      (if fsm
          (funcall (gptel-tool-function (niwa-tool-gptel-tool tool)) callback
                   (plist-get args :connection) (plist-get args :event_id)
                   (plist-get args :thread_id) (plist-get args :include_body)
                   (plist-get args :include_review))
        (setf (niwa-engine-info request) info)
        (niwa-mcp-tools-call request buffer tool args "lookup-fixture"
                             (lambda (_mcp outcome) (funcall callback (plist-get outcome :result))))))))

(defun niwa-inbox-lookup-test--run (engine)
  "Verify scoped lookup and the connector fetch path via ENGINE."
  (niwa-coordination-test--with-workspace
    (let* ((chat (niwa-coordination-chat workspace))
           (task-id (cdr (niwa-coordination-launch-task workspace "Task" nil)))
           (task (niwa-session-root-buffer (niwa-workspace-inbox--resolve-session workspace task-id)))
           (observer (niwa--chat-buffer "Observer" t workspace (niwa-workspace-root workspace)))
           (observer-id (niwa-session-session-id (buffer-local-value 'niwa--session observer)))
           (other (niwa--chat-buffer "Other" t workspace (niwa-workspace-root workspace)))
           (niwa-connector--instances (make-hash-table :test #'equal))
           (configuration (make-hash-table :test #'equal))
           (package (make-niwa-connector-package :provides '("inbox" "outbox")))
           (pipe (make-pipe-process :name "inbox-lookup-fixture" :noquery t))
           (instance (make-niwa-connector--instance :workspace workspace :connection "route"
                                                    :package package
                                                    :process pipe :phase 'configured :configuration configuration))
           (event '(:connection "route" :event_id "note:1"))
           (fetch (append event '(:include_body t)))
           (review '(:connection "route" :thread_id "mr:2" :include_review t))
           (scope-error niwa-tool-inbox-lookup--unavailable) emitted answer)
      (unwind-protect
          (cl-labels ((call (buffer args)
                        (setq answer nil)
                        (niwa-inbox-lookup-test--call engine buffer args (lambda (text) (setq answer text))))
                      (answer ()
                        (niwa-test--await 5 "InboxLookup did not answer" answer)
                        answer)
                      (parsed () (json-parse-string (answer) :object-type 'plist))
                      (subscribers (ids)
                        (let ((thread (niwa-workspace-inbox-thread-record workspace "route" "mr:2")))
                          (niwa-workspace-inbox--tx
                           workspace "route" "mr:2" (plist-get thread :rev)
                           (lambda (record)
                             (plist-put record :owner
                                        (plist-put (plist-get record :owner) :subscriptions
                                                   (mapcar (lambda (id) (cons id (1+ (plist-get record :rev)))) ids)))))))
                      (respond (id body &optional review-p)
                        (niwa-connector--dispatch instance pipe
                                                  (json-serialize (list :type "fetch_result" (if review-p :thread_id :event_id) id
                                                                        :request_id (plist-get (car emitted) :request_id)
                                                                        :body body)))))
            (niwa-workspace-inbox--tx
             workspace "route" "mr:2" nil
             (lambda (record)
               (setf (plist-get record :owner) (list :session task-id :kind 'owner))
               (plist-put record :events
                          (list (list :event-id "note:1" :epoch 1 :phase 'claimed :recipient task-id
                                      :author_login "Casey" :kind "comment" :surface "mr")))))
            (niwa-workspace-inbox--tx
             workspace "route" "issue:3" nil
             (lambda (record)
               (plist-put record :events
                          '((:event-id "unbound" :epoch 1 :phase dropped :outcome no-match :title "Other")))))
            (subscribers (list observer-id))
            (with-current-buffer observer
              (niwa-preset--setup-catalog 'niwa-implement)
              (let (listing)
                (niwa-tools--tool-search (lambda (value) (setq listing value)) "InboxLookup"
                                         niwa--session nil :unrestricted)
                (should (string-search "(niwa-call-tool \"InboxLookup\"" listing)))
              (should-not (member "InboxLookup" (mapcar #'gptel-tool-name gptel-tools))))
            (puthash "can_read" t configuration)
            (puthash (niwa-connector--key workspace "route") instance niwa-connector--instances)
            (cl-letf (((symbol-function 'niwa-connector--emit)
                       (lambda (process message) (should (eq process pipe)) (push message emitted))))
              (call chat '(:connection "route" :event_id "unbound"))
              (should (equal "no-match" (plist-get (parsed) :status)))
              (call task event)
              (let ((result (parsed)))
                (should (equal "committed" (plist-get result :status)))
                (should (equal "Casey" (plist-get (plist-get result :facts) :author_login)))
                (should-not (plist-member result :body)))
              (call observer '(:connection "route" :thread_id "mr:2"))
              (let ((result (parsed)))
                (should (equal task-id (plist-get (plist-get result :binding) :session_id)))
                (should (equal (vector observer-id) (plist-get result :subscribers)))
                (should (equal [(:event_id "note:1" :summary "comment · Casey")] (plist-get result :events))))
              (call other fetch)
              (should (string-search scope-error (answer)))
              (call observer fetch)
              (should (equal "unsupported" (plist-get (parsed) :body_status)))
              (should-not emitted)
              (puthash "can_fetch" t configuration)
              (setf (niwa-connector-package-provides package) '("outbox"))
              (call observer fetch)
              (should (equal "unavailable" (plist-get (parsed) :body_status)))
              (should-not emitted)
              (setf (niwa-connector-package-provides package) '("inbox" "outbox"))
              (call observer fetch)
              (niwa-test--await 5 "No fetch sent" emitted)
              (should (equal "note:1" (plist-get (car emitted) :event_id)))
              (respond "wrong event" "Wrong body")
              (should-not answer)
              (respond "note:1" "Current provider body")
              (should (equal "Current provider body" (plist-get (parsed) :body)))
              (should-not (plist-get (niwa-workspace-inbox-find-receipt workspace "route" "note:1") :body))
              (call observer fetch)
              (niwa-test--await 5 "No second fetch sent" (= 2 (length emitted)))
              (subscribers nil)
              (respond "note:1" "Must not be returned")
              (should (string-search scope-error (answer)))
              (should-not (string-search "Must not be returned" answer))
              (call task fetch)
              (niwa-test--await 5 "No third fetch sent" (= 3 (length emitted)))
              (respond "note:1" nil)
              (let ((result (parsed)))
                (should (equal "unavailable" (plist-get result :body_status)))
                (should-not (plist-member result :body)))
              (call task review)
              (should (equal "unsupported" (plist-get (parsed) :review_status)))
              (puthash "can_review" t configuration)
              (call other review)
              (should (string-search scope-error (answer)))
              (call task review)
              (niwa-test--await 5 "No review fetch sent" (= 4 (length emitted)))
              (should (equal "mr:2" (plist-get (car emitted) :thread_id)))
              (should-not (plist-member (car emitted) :event_id))
              (respond "mr:2" "Event, not thread")
              (respond "mr:3" "Other MR" t)
              (niwa-connector--dispatch instance pipe
                                        (json-serialize (list :type "fetch_result" :event_id "note:1" :thread_id "mr:2"
                                                              :request_id (plist-get (car emitted) :request_id)
                                                              :body "Ambiguous response")))
              (should-not answer)
              (let ((diff (concat "team/repo at abc123\n+" (make-string 5000 ?x) "\n+new")))
                (respond "mr:2" diff t)
                (let ((result (parsed)))
                  (should (equal "fetched" (plist-get result :review_status)))
                  (should (equal diff (plist-get result :review)))))
              (subscribers (list observer-id))
              (call observer review)
              (niwa-test--await 5 "No subscriber review fetch" (= 5 (length emitted)))
              (subscribers nil)
              (respond "mr:2" "Private diff" t)
              (should (string-search scope-error (answer)))
              (should-not (string-search "Private diff" answer))
              (should (= 0 (hash-table-count (process-get pipe 'niwa-fetches))))))
        (when-let* ((pending (process-get pipe 'niwa-fetches)))
          (maphash (lambda (id _) (niwa-connector--finish-fetch pipe id nil)) pending))
        (delete-process pipe)))))

(niwa-deftest niwa-tool-inbox-lookup/scope-and-fetch (:quiet t)
  ,test
  (test)
  :doc "gptel lookup scopes results and rechecks subscription after fetch"
  (niwa-inbox-lookup-test--run 'gptel)
  :doc "ACP lookup scopes results and rechecks subscription after fetch"
  (niwa-inbox-lookup-test--run 'acp))

(provide 'test-niwa-tool-inbox-lookup)
;;; test-niwa-tool-inbox-lookup.el ends here
