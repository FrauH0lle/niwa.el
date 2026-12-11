;;; niwa-recording-test-support.el --- Process connector fixtures -*- lexical-binding: t -*-

;;; Commentary:

;; Shared ERT helpers for the offline recording connector.

;;; Code:

(require 'niwa-connector)

(defconst niwa-recording-test--root
  (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                    "fixtures" "recording-connector")
  "Directory of the recording connector fixture.")

(defun niwa-recording-test--wait (predicate)
  "Process asynchronous output until PREDICATE succeeds or the test fails."
  (let ((deadline (+ (float-time) 5)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (should (funcall predicate))))

(defun niwa-recording-test--start (workspace connection &optional values)
  "Start the recording process for WORKSPACE and CONNECTION with VALUES."
  (let ((instance (niwa-connector-start
                   workspace connection (niwa-connector-read-package niwa-recording-test--root)
                   (or values (make-hash-table :test #'equal)))))
    (niwa-recording-test--wait (lambda () (niwa-connector--instance-configuration instance)))
    instance))

(defun niwa-recording-test--input (instance &optional file)
  "Return JSON records read from INSTANCE's input log or FILE."
  (let ((path (file-name-concat (niwa-connector--instance-state-dir instance)
                                (or file "input.jsonl"))))
    (when (file-exists-p path)
      (with-temp-buffer
        (insert-file-contents path)
        (cl-loop while (search-forward "\n" nil t)
                 initially (goto-char (point-min))
                 for end = (1- (point))
                 for start = (line-beginning-position 0)
                 collect (json-parse-string (buffer-substring start end) :object-type 'plist))))))

(defun niwa-recording-test--received (instance)
  "Return event IDs acked by INSTANCE in wire order, including retries."
  (cl-loop for entry in (niwa-recording-test--input instance)
           when (equal "ack" (plist-get entry :type)) collect (plist-get entry :event_id)))

(defun niwa-recording-test--posts (instance)
  "Return the posts INSTANCE's receiver accepted."
  (niwa-recording-test--input instance "posts.jsonl"))

(defun niwa-recording-test--offer (instance event &optional no-wait)
  "Offer EVENT through INSTANCE; wait for its wire ack unless NO-WAIT."
  (let* ((id (plist-get event :event-id)) (thread (plist-get event :thread-id))
         (already (unless no-wait
                    (cl-count id (niwa-recording-test--received instance) :test #'equal))))
    (niwa-connector--emit
     (niwa-connector--instance-process instance)
     (list :type "fixture_event"
           :event (append (list :event_id id :facts (or (plist-get event :facts)
                                                       (make-hash-table :test #'equal)))
                          (and thread (list :thread_id thread)))))
    (unless no-wait
      (niwa-recording-test--wait (lambda () (> (cl-count id (niwa-recording-test--received instance)
                                                         :test #'equal) already))))))

(defun niwa-recording-test--stop (instance)
  "Stop INSTANCE and wait until it has been removed."
  (let ((workspace (niwa-connector--instance-workspace instance))
        (connection (niwa-connector--instance-connection instance)))
    (niwa-connector-stop workspace connection)
    (niwa-recording-test--wait
     (lambda () (not (gethash (niwa-connector--key workspace connection) niwa-connector--instances))))))

(defun niwa-recording-test--settings (connection &optional reply-permission start-rules follow-up-when)
  "Build settings with REPLY-PERMISSION, START-RULES and FOLLOW-UP-WHEN for CONNECTION."
  (list :connection connection
        :outbox (list :reply_permission (or reply-permission 'allow))
        :inbox (append (list :start_rules start-rules)
                       (and follow-up-when (list :follow_up_when follow-up-when)))))

(defmacro niwa-recording-test--with-processes (&rest body)
  "Run BODY with isolated connector processes and wait for their cleanup."
  (declare (indent 0) (debug t))
  `(let ((niwa-connector--instances (make-hash-table :test #'equal))
         (niwa-workspace-outbox--adapter-registry (make-hash-table :test #'equal)))
     (unwind-protect (progn ,@body)
       (dolist (instance (hash-table-values niwa-connector--instances))
         (niwa-recording-test--stop instance)))))

(provide 'niwa-recording-test-support)
;;; niwa-recording-test-support.el ends here
