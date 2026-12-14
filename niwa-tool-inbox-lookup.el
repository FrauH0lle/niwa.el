;;; niwa-tool-inbox-lookup.el --- Look up scoped Inbox receipts -*- lexical-binding: t -*-

;;; Commentary:

;; Report receipt facts, fetching a body or review only on request.

;;; Code:

(require 'subr-x)
(require 'niwa-structs)
(require 'niwa-tool-registry)
(require 'niwa-utilities)

(declare-function niwa-connector-fetch "niwa-connector" (workspace connection target callback))
(autoload 'niwa-connector-fetch "niwa-connector")
(declare-function niwa-workspace-inbox-lookup "niwa-workspace-inbox" (session connection target))
(autoload 'niwa-workspace-inbox-lookup "niwa-workspace-inbox")

(defconst niwa-tool-inbox-lookup--unavailable "Inbox event or thread is unavailable to this session.")

(defun niwa-tool-inbox-lookup--key-p (value)
  "Return non-nil if VALUE can be a receipt or route key."
  (and (stringp value) (not (string-empty-p value))))

(defun niwa-tool-inbox-lookup--handle (callback args)
  "Read the Inbox receipt or thread requested by ARGS and answer CALLBACK."
  (unless (equal (niwa-current-origin) "/root")
    (user-error "%s" niwa-tool-inbox-lookup--unavailable))
  (let* ((session (bound-and-true-p niwa--session))
         (connection (plist-get args :connection))
         (event (plist-get args :event_id))
         (thread (plist-get args :thread_id))
         (fetch (eq t (plist-get args :include_body)))
         (review (eq t (plist-get args :include_review))))
    (unless (and (niwa-tool-inbox-lookup--key-p connection)
                 (if event (and (not thread) (not review) (niwa-tool-inbox-lookup--key-p event))
                   (and (not fetch) (niwa-tool-inbox-lookup--key-p thread))))
      (user-error "Specify a connection and either event_id with optional include_body or thread_id with optional include_review"))
    (let* ((target (if event (list :event_id event) (list :thread_id thread)))
           (snapshot (and session (niwa-session-workspace session)
                          (niwa-workspace-inbox-lookup session connection target))))
      (unless snapshot (user-error "%s" niwa-tool-inbox-lookup--unavailable))
      (if (not (or fetch review))
          (funcall callback (list :result (json-serialize snapshot :null-object nil)))
        (list :cancel
              (niwa-connector-fetch
               (niwa-session-workspace session) connection target
               (lambda (status body)
                 ;; Binding and subscriber membership can change while the provider reads.
                 (if-let* ((current (ignore-errors (niwa-workspace-inbox-lookup session connection target))))
                     (funcall callback
                              (list :result (json-serialize
                                             (append current (list (if review :review_status :body_status)
                                                                   (symbol-name status))
                                                     (when (eq status 'fetched)
                                                       (list (if review :review :body) body)))
                                             :null-object nil)))
                   (funcall callback (list :result niwa-tool-inbox-lookup--unavailable :status 'error))))))))))

(defun niwa-tool-inbox-lookup--register ()
  "Register the read-only InboxLookup specialist."
  (niwa-define-tool
   :name "InboxLookup"
   :description "Read an Inbox connector event or thread by ID, including receipts, binding and subscribers."
   :prompt-file "prompts/tools/inboxlookup.md"
   :handler #'niwa-tool-inbox-lookup--handle
   :async-p t
   :read-only-p t
   :args ((connection string :required "Inbox connection name.")
          (event_id string :optional "Receipt's event ID; omit thread_id.")
          (thread_id string :optional "Thread ID; omit event_id.")
          (include_body boolean :optional "For an event, fetch its current provider body on demand.")
          (include_review boolean :optional "For a PR/MR thread, fetch the verified current revision and bounded diff."))
   :groups (util)))

(provide 'niwa-tool-inbox-lookup)
;;; niwa-tool-inbox-lookup.el ends here
