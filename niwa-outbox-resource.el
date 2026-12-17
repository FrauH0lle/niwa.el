;;; niwa-outbox-resource.el --- Read-only workspace Outbox -*- lexical-binding: t -*-

;;; Commentary:
;; Project saved outgoing items without acquiring the writer or replaying sends.

;;; Code:

(require 'seq)
(require 'niwa-coordination)
(require 'niwa-publication)
(require 'niwa-resource)
(require 'niwa-structs)
(require 'niwa-workspace-outbox)

(defun niwa-outbox-resource--link (id)
  "Return the workspace address for recorded ID."
  (concat "workspace://outbox/" (niwa-resource-encode-component id)))

(defun niwa-outbox-resource--visible (record sid chat)
  "Return RECORD for creator SID, or just a published receipt for CHAT."
  (cond
   ((equal sid (plist-get record :session-id)) record)
   ((and chat (eq 'sent (plist-get record :status)) (eq t (plist-get record :chat-receipt)))
    (list :id (plist-get record :id) :connection (plist-get record :connection)
          :routing-reply (plist-get record :routing-reply)
          :thread-id (plist-get record :thread-id) :status 'sent :receipt-only t))))

(defun niwa-outbox-resource--summary (record)
  "Describe RECORD without copying the draft."
  (format "%s  connection=%s  kind=%s  status=%s%s"
          (niwa-outbox-resource--link (plist-get record :id))
          (plist-get record :connection)
          (cond ((plist-get record :repository) "pull-request")
                ((plist-get record :routing-reply) "routing-reply")
                (t "reply"))
          (plist-get record :status)
          (cond ((plist-get record :receipt-only) " (receipt only)")
                ((eq (plist-get record :status) 'pending) " (awaiting review)")
                ((memq (plist-get record :status) '(sending publishing unknown)) " (unconfirmed; do not retry)")
                (t ""))))

(defun niwa-outbox-resource--publication (record)
  "Render RECORD's staged content without approval data or checkout paths."
  (let ((prior (plist-get record :update-of)))
    (concat (format "\nDestination: %s %s at %s -> %s at %s"
                    (plist-get record :repository) (plist-get record :branch) (plist-get record :head-sha)
                    (plist-get record :base-branch) (plist-get record :base-sha))
            (when (and prior (plist-get record :prior-visible))
              (concat "\nUpdate of: " (niwa-outbox-resource--link prior)))
            (when (eq (plist-get record :status) 'published)
              (concat "\nReceipt: " (niwa-publication-receipt-text record)))
            (if prior "\nUpdate notes (not posted): " "\nTitle: ") (plist-get record :title)
            "\n" (plist-get record :body)
            "\nTests (self-reported): " (plist-get record :tests)
            (if prior
                (if-let* ((head (plist-get record :expected-remote-head)))
                    (concat "\nIncremental diff from prior receipt head " head ":\n")
                  "\nUpdate diff (prior receipt head unavailable):\n")
              "\nDiff:\n")
            (plist-get record :diff))))

(defun niwa-outbox-resource--text (record observation)
  "Return the saved item or receipt for RECORD at OBSERVATION."
  (format "%s\n%s\nThread: %s%s" (niwa-outbox-resource--summary record) observation
          (if-let* ((connection (plist-get record :connection)) (thread (plist-get record :thread-id)))
              (niwa-resource-inbox-address connection "threads" thread)
            "unavailable")
          (cond ((plist-get record :repository) (niwa-outbox-resource--publication record))
                ((plist-get record :text) (concat "\n\n" (plist-get record :text)))
                (t ""))))

(defun niwa-outbox-resource--items (workspace sid id)
  "Select WORKSPACE records visible to SID for optional ID before rendering."
  (when (and workspace sid (not (string-empty-p sid)))
    (condition-case nil
        (let ((chat (equal sid (plist-get (niwa-coordination-snapshot workspace) :chat-id)))
              (publications (niwa-publication-list workspace t))
              (published (make-hash-table :test #'equal)))
          (dolist (item publications)
            (when (and (eq 'published (plist-get item :status)) (equal sid (plist-get item :session-id)))
              (puthash (plist-get item :id) t published)))
          (cl-loop for record in (append (niwa-workspace-outbox-sends workspace t) publications)
                   for visible = (and (or (not id) (equal id (plist-get record :id)))
                                      (niwa-outbox-resource--visible record sid chat))
                   when visible collect
                   (if-let* ((prior (plist-get visible :update-of)))
                       (cons :prior-visible (cons (gethash prior published) visible))
                     visible)))
      (error (signal 'niwa-resource-unavailable '("Saved Outbox unavailable"))))))

(defun niwa-outbox-resource-execute (operation session id)
  "Run OPERATION on SESSION's saved Outbox, optionally selecting ID."
  (let* ((sid (copy-sequence (niwa-session-session-id session)))
         (workspace (niwa-session-workspace session))
         (items (niwa-outbox-resource--items workspace sid id))
         (observation (format-time-string "Saved Outbox observed %FT%T%z")))
    (cond
     ((and id (not items))
      (signal 'niwa-resource-unavailable '("Item unavailable; Read workspace://outbox/")))
     ((eq operation 'glob)
      (cl-loop for record in items for key = (plist-get record :id)
               collect (list (niwa-outbox-resource--link key) key)))
     ((eq operation 'grep)
      (let ((receipts (seq-some (lambda (item) (plist-get item :receipt-only)) items))
            (maps (cl-loop for record in items for n from 1
                           collect (cons (format "outbox/%d" n)
                                         (niwa-resource-text-document
                                          (niwa-outbox-resource--link (plist-get record :id))
                                          (niwa-outbox-resource--text record observation))))))
        (list :resource-search-maps maps
              :resource-search-visible-p
              (lambda ()
                ;; A receipt for the same ID cannot authorize a creator's snapshot.
                (and (or (not receipts) (equal sid (plist-get (niwa-coordination-snapshot workspace) :chat-id)))
                     (eq workspace (niwa-session-workspace session))
                     (equal sid (niwa-session-session-id session))))
              :resource-search-documents
              (cl-loop for (name . doc) in maps collect (cons name (plist-get doc :text))))))
     (id (niwa-outbox-resource--text (car items) observation))
     (t (format "%s\n%s" observation
                (mapconcat #'niwa-outbox-resource--summary items "\n"))))))

(provide 'niwa-outbox-resource)
;;; niwa-outbox-resource.el ends here
