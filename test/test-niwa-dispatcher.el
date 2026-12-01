;;; test-niwa-dispatcher.el --- Inbox intake tests -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the gateway's maildir contract through the dispatcher store.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'cl-lib)
(require 'niwa-dispatcher)
(require 'niwa-workspace-schedule)

(defconst niwa-dispatcher-test--fixture
  (expand-file-name "../gateway/testdata/contract/entry-v1.json"
                    (file-name-directory (or load-file-name buffer-file-name))))
(defconst niwa-dispatcher-test--heartbeat
  (expand-file-name "../gateway/testdata/contract/gateway-v1.json"
                    (file-name-directory (or load-file-name buffer-file-name))))
(defconst niwa-dispatcher-test--id
  "6d0463b3d4b20aa677ba593fc849bd08cf9a75da54529ee89a963f97b4d98aac")
(defconst niwa-dispatcher-test--thread "github:FrauH0lle/niwa.el/pull/31")

(defun niwa-dispatcher-test--path (directory &optional id)
  "Return the fixture path in maildir DIRECTORY, with optional override ID."
  (file-name-concat niwa-dispatcher-inbox-directory directory
                    (concat (or id niwa-dispatcher-test--id) ".json")))

(defun niwa-dispatcher-test--publish (id kind at)
  "Publish a fixture-derived entry with ID, KIND and timestamp AT."
  (with-temp-buffer
    (insert-file-contents niwa-dispatcher-test--fixture)
    (search-forward niwa-dispatcher-test--id)
    (replace-match id t t)
    (search-forward "2026-12-01T12:00:00Z")
    (replace-match at t t)
    (search-forward "pr_opened")
    (replace-match kind t t)
    (write-region nil nil (niwa-dispatcher-test--path "new" id))))

(defun niwa-dispatcher-test--assignment (root id kinds senders &rest fields)
  "Store an approved assignment at ROOT with ID, KINDS, SENDERS and FIELDS."
  (make-directory (file-name-concat root ".git") t)
  (niwa-workspace-schedule-create
   (niwa-workspace-schedule-workspace root)
   (append fields
           (list :id id :name id :prompt "Report findings" :created-at 1
                 :status 'active :preset 'niwa-implement :overlap 'skip
                 :policy '(:model-provider "test:model" :reasoning-effort nil
                           :permission-mode full-auto)
                 :event (list :source "github" :repositories ["FrauH0lle/niwa.el"]
                              :kinds kinds :senders senders :ceiling "report"
                              :handle "@agent")))))

(defun niwa-dispatcher-test--event (id kinds &rest fields)
  "Publish the shared entry fixture with ID, KINDS and string-keyed FIELDS."
  (with-temp-buffer
    (insert-file-contents niwa-dispatcher-test--fixture)
    (goto-char (point-min))
    (let ((entry (json-parse-buffer)))
      (puthash "id" id entry)
      (puthash "kinds" kinds entry)
      (cl-loop for (key value) on fields by #'cddr do (puthash key value entry))
      (write-region (json-serialize entry) nil (niwa-dispatcher-test--path "new" id)))))

(defun niwa-dispatcher-test--ids (entries)
  "Return the IDs of stored ENTRIES."
  (mapcar (lambda (entry) (gethash "id" entry)) entries))

(niwa-deftest niwa-dispatcher-scan
    (:vars ((niwa-schedule-clock (lambda () 1796126400))
            (niwa-dispatcher-inbox-directory)
            (niwa-workspace-schedule-owner-author-ids))
     :quiet t
     :before-each
     (progn
       (setq niwa-dispatcher-inbox-directory (expand-file-name "inbox"))
       (make-directory (file-name-concat niwa-dispatcher-inbox-directory "new") t)))
  ,test
  (test)
  :doc "stores the gateway fixture before removing the inbox copy"
  (let ((file (niwa-dispatcher-test--path "new")))
    (copy-file niwa-dispatcher-test--fixture file)
    (niwa-dispatcher-scan)
    (let* ((record (niwa-dispatcher-read-record niwa-dispatcher-test--thread))
           (entry (car (plist-get record :unassigned))))
      (should (eq (plist-get record :state) 'open))
      (should (equal (plist-get record :last-entry-at) "2026-12-01T12:00:00Z"))
      (should (equal (gethash "id" entry) niwa-dispatcher-test--id))
      (should (equal (gethash "body" (gethash "snapshot" entry)) "Update dependencies.")))
    (should-not (file-exists-p file))
    (should-not (file-exists-p (niwa-dispatcher-test--path "cur"))))
  :doc "recovers claims before and after save and drops replays from new"
  (let ((new (niwa-dispatcher-test--path "new"))
        (claim (niwa-dispatcher-test--path "cur"))
        (path (file-name-concat
               default-directory "dispatcher"
               (concat (secure-hash 'sha256 niwa-dispatcher-test--thread) ".eld"))))
    (make-directory (file-name-directory path) t)
    (write-region "corrupt record" nil path)
    (copy-file niwa-dispatcher-test--fixture new)
    (niwa-dispatcher-scan)
    (should (file-exists-p claim))
    (should-not (file-exists-p new))
    (delete-file path)
    (niwa-dispatcher-scan)
    (should (file-exists-p path))
    (should-not (file-exists-p claim))
    (copy-file niwa-dispatcher-test--fixture claim)
    (copy-file niwa-dispatcher-test--fixture new)
    (niwa-dispatcher-scan)
    (should-not (file-exists-p new))
    (should-not (file-exists-p claim))
    (should (= 1 (length (plist-get (niwa-dispatcher-read-record
                                    niwa-dispatcher-test--thread)
                                   :unassigned)))))
  :doc "quarantines unsupported, malformed, and trailing data without blocking valid input"
  (let ((unsupported (niwa-dispatcher-test--path "new"))
        (malformed (niwa-dispatcher-test--path "new" "malformed")))
    (with-temp-buffer
      (insert-file-contents niwa-dispatcher-test--fixture)
      (search-forward "\"schema\": 1")
      (replace-match "\"schema\": 2" t t)
      (write-region nil nil unsupported))
    (write-region "{" nil malformed)
    (niwa-dispatcher-scan)
    (should (file-exists-p (niwa-dispatcher-test--path "rejected")))
    (should (file-exists-p (niwa-dispatcher-test--path "rejected" "malformed")))
    (should-not (niwa-dispatcher-read-record niwa-dispatcher-test--thread))
    (with-temp-buffer
      (insert-file-contents niwa-dispatcher-test--fixture)
      (goto-char (point-max))
      (insert " {}")
      (write-region nil nil unsupported))
    (niwa-dispatcher-scan)
    (should-not (niwa-dispatcher-read-record niwa-dispatcher-test--thread))
    (should-not (file-exists-p (niwa-dispatcher-test--path "cur")))
    (copy-file niwa-dispatcher-test--fixture unsupported)
    (niwa-dispatcher-scan)
    (should (niwa-dispatcher-read-record niwa-dispatcher-test--thread)))
  :doc "ends a closed idle record, retaining IDs but not the entry bodies"
  (let ((closed-at "2026-12-01T12:00:00.1Z"))
    (copy-file niwa-dispatcher-test--fixture (niwa-dispatcher-test--path "new"))
    (niwa-dispatcher-test--publish "close" "pr_closed" closed-at)
    (niwa-dispatcher-scan)
    (let ((closed (niwa-dispatcher-read-record niwa-dispatcher-test--thread)))
      (should (eq (plist-get closed :state) 'closed))
      (should (plist-get closed :ended-at))
      (should-not (plist-get closed :unassigned)))
    (copy-file niwa-dispatcher-test--fixture (niwa-dispatcher-test--path "new"))
    (niwa-dispatcher-test--publish "close" "pr_closed" closed-at)
    (niwa-dispatcher-scan)
    (let ((record (niwa-dispatcher-read-record niwa-dispatcher-test--thread)))
      (should (eq (plist-get record :state) 'closed))
      (should (equal (plist-get record :last-entry-at) closed-at))
      (should-not (plist-get record :unassigned))
      (should (equal (assoc "close" (plist-get record :consumed)) (cons "close" closed-at)))
      (should (assoc niwa-dispatcher-test--id (plist-get record :consumed)))))
  :doc "a newer reopening reactivates a tombstone; a delayed closure cannot undo it"
  (let ((thread niwa-dispatcher-test--thread))
    (niwa-dispatcher-test--publish "close" "pr_closed" "2026-12-01T11:00:00Z")
    (niwa-dispatcher-scan)
    (niwa-dispatcher-test--publish "reopen" "pr_opened" "2026-12-01T12:00:00Z")
    (niwa-dispatcher-scan)
    (niwa-dispatcher-test--publish "delay" "pr_closed" "2026-12-01T11:30:00Z")
    (niwa-dispatcher-scan)
    (let ((record (niwa-dispatcher-read-record thread)))
      (should (eq (plist-get record :state) 'open))
      (should-not (plist-get record :ended-at))
      (should (equal (niwa-dispatcher-test--ids (plist-get record :unassigned)) '("reopen")))))
  :doc "ages out an idle comment thread at 30 days, but not while a run exists"
  (let* ((thread niwa-dispatcher-test--thread)
         (now (time-convert (date-to-time "2026-12-31T11:59:59Z") 'integer))
         (niwa-schedule-clock (lambda () now)))
    (niwa-dispatcher-test--publish "comment" "comment" "2026-12-01T12:00:00Z")
    (niwa-dispatcher-scan)
    (should-not (plist-get (niwa-dispatcher-read-record thread) :ended-at))
    (niwa-dispatcher-update-record thread (lambda (record) (plist-put record :run '(:state starting))))
    (cl-incf now)
    (niwa-dispatcher-scan)
    (should-not (plist-get (niwa-dispatcher-read-record thread) :ended-at))
    (niwa-dispatcher-update-record thread (lambda (record) (plist-put record :run nil)))
    (niwa-dispatcher-scan)
    (should (= (plist-get (niwa-dispatcher-read-record thread) :ended-at) now)))
  :doc "overlapping kinds match a paused assignment, and a replay does not queue twice"
  (let ((root (expand-file-name "project")))
    (niwa-dispatcher-test--assignment root "s-111111" ["check_failed"] ["dependabot"]
                                      :status 'paused)
    (niwa-dispatcher-test--event "both" ["pr_updated" "check_failed"])
    (niwa-dispatcher-test--event "update" ["pr_updated"])
    (niwa-dispatcher-scan)
    (niwa-dispatcher-test--event "both" ["pr_updated" "check_failed"])
    (niwa-dispatcher-scan)
    (let* ((record (niwa-dispatcher-read-record niwa-dispatcher-test--thread))
           (section (cdr (assoc (cons root "s-111111") (plist-get record :assignments)))))
      (should (equal (niwa-dispatcher-test--ids (plist-get section :waiting)) '("both")))
      (should (equal (niwa-dispatcher-test--ids (plist-get record :unassigned)) '("update")))
      (should-not (plist-get section :context))))
  :doc "only fresh mention facts trigger, and ordinary discussion stays private to its assignment"
  (let* ((root (expand-file-name "project"))
         (author (json-parse-string "{\"id\":42,\"edited\":false}"))
         (edited (json-parse-string "{\"id\":42,\"edited\":true}"))
         (quoted (json-parse-string "{\"body\":\"> @agent\"}")))
    (niwa-dispatcher-test--assignment root "s-111111" ["comment"] ["42"])
    (niwa-dispatcher-test--assignment root "s-222222" ["comment"] ["99"])
    (niwa-dispatcher-test--event "mention" ["comment"] "author" author "mentions" ["@agent"])
    (niwa-dispatcher-test--event "quote" ["comment"] "author" author "snapshot" quoted)
    (niwa-dispatcher-test--event "other" ["comment"] "author" author "mentions" ["@else"])
    (niwa-dispatcher-test--event "edited" ["comment"] "author" edited "mentions" ["@agent"])
    (niwa-dispatcher-test--event "unknown" ["comment"] "author" :null "mentions" ["@agent"])
    (niwa-dispatcher-scan)
    (niwa-dispatcher-test--event "quote" ["comment"] "author" author "snapshot" quoted)
    (niwa-dispatcher-scan)
    (let* ((record (niwa-dispatcher-read-record niwa-dispatcher-test--thread))
           (sections (plist-get record :assignments))
           (section (cdr (assoc (cons root "s-111111") sections))))
      (should (equal (niwa-dispatcher-test--ids (plist-get section :waiting)) '("mention")))
      (should (equal (niwa-dispatcher-test--ids (plist-get section :context)) '("other" "quote")))
      (should (equal (niwa-dispatcher-test--ids (plist-get record :unassigned))
                     '("edited" "other" "quote" "unknown")))
      (should-not (assoc (cons root "s-222222") sections))))
  :doc "uses the configured owner ID, not login, and requires exact source and repository"
  (let* ((root (expand-file-name "project"))
         (owner (json-parse-string "{\"id\":42,\"login\":\"renamed\"}"))
         (other (json-parse-string "{\"id\":99,\"login\":\"owner\"}"))
         (niwa-workspace-schedule-owner-author-ids '(("github" . "42"))))
    (niwa-dispatcher-test--assignment root "s-111111" ["pr_updated"] ["owner"])
    (niwa-dispatcher-test--event "renamed" ["pr_updated"] "author" owner)
    (niwa-dispatcher-test--event "imposter" ["pr_updated"] "author" other)
    (niwa-dispatcher-test--event "wrong-repo" ["pr_updated"] "author" owner "repo" "frauh0lle/niwa.el")
    (niwa-dispatcher-test--event "wrong-source" ["pr_updated"] "author" owner "source" "GitHub")
    (niwa-dispatcher-scan)
    (let* ((record (niwa-dispatcher-read-record niwa-dispatcher-test--thread))
           (section (cdr (assoc (cons root "s-111111") (plist-get record :assignments)))))
      (should (equal (niwa-dispatcher-test--ids (plist-get section :waiting)) '("renamed")))
      (should (equal (niwa-dispatcher-test--ids (plist-get record :unassigned))
                     '("imposter" "wrong-repo" "wrong-source")))))
  :doc "does not queue a double match across workspaces, even if their schedule IDs coincide"
  (let ((left (expand-file-name "left")) (right (expand-file-name "right")))
    (niwa-dispatcher-test--assignment left "s-111111" ["pr_updated" "check_failed"] ["dependabot"])
    (niwa-dispatcher-test--assignment right "s-111111" ["pr_updated"] ["49699333"])
    (niwa-dispatcher-test--assignment right "s-222222" ["check_failed"] ["49699333"]
                                      :status 'expired)
    (niwa-dispatcher-test--event "conflict" ["pr_updated"])
    (niwa-dispatcher-test--event "failure" ["check_failed"])
    (niwa-dispatcher-test--event "close" ["pr_closed" "pr_updated"])
    (niwa-dispatcher-scan)
    (let* ((record (niwa-dispatcher-read-record niwa-dispatcher-test--thread))
           (sections (plist-get record :assignments)))
      (should (equal (mapcar #'car sections) (list (cons left "s-111111"))))
      (should (equal (niwa-dispatcher-test--ids (plist-get (cdar sections) :waiting)) '("failure")))
      (should (equal (niwa-dispatcher-test--ids (plist-get record :unassigned)) '("conflict")))
      (should (eq (plist-get record :state) 'closed))))
  :doc "re-matches removed or expired waiting work without moving paused waiting work"
  (let* ((root (expand-file-name "project"))
         (thread niwa-dispatcher-test--thread)
         (now 1796126400)
         (niwa-schedule-clock (lambda () now)))
    (niwa-dispatcher-test--assignment root "s-111111" ["pr_updated"] ["dependabot"])
    (niwa-dispatcher-test--assignment root "s-222222" ["check_failed"] ["dependabot"]
                                      :expires-at (1+ now))
    (niwa-dispatcher-test--assignment root "s-333333" ["pr_opened"] ["dependabot"]
                                      :status 'paused)
    (niwa-dispatcher-test--event "move" ["pr_updated"])
    (niwa-dispatcher-test--event "expire" ["check_failed"])
    (niwa-dispatcher-test--event "stay" ["pr_opened"])
    (niwa-dispatcher-scan)
    (niwa-workspace-schedule-delete (niwa-workspace-schedule-workspace root) "s-111111")
    (niwa-dispatcher-test--assignment root "s-444444" ["pr_updated"] ["dependabot"])
    (cl-incf now)
    (niwa-dispatcher-scan)
    (niwa-dispatcher-scan)
    (let* ((record (niwa-dispatcher-read-record thread))
           (sections (plist-get record :assignments)))
      (should (= (length sections) 2))
      (should (equal (niwa-dispatcher-test--ids (plist-get record :unassigned)) '("expire")))
      (should (equal (niwa-dispatcher-test--ids
                      (plist-get (cdr (assoc (cons root "s-444444") sections)) :waiting))
                     '("move")))
      (should (equal (niwa-dispatcher-test--ids
                      (plist-get (cdr (assoc (cons root "s-333333") sections)) :waiting))
                     '("stay")))))
  :doc "caps consumed IDs only after a drained inbox and a usable heartbeat"
  (let* ((thread niwa-dispatcher-test--thread)
         (heartbeat (file-name-concat niwa-dispatcher-inbox-directory "gateway.json"))
         (rejected (niwa-dispatcher-test--path "rejected" "invalid"))
         (older (cl-loop for i below 501 collect
                         (cons (format "old-%d" i) "2026-12-01T11:59:59.999999999Z")))
         (boundary '(("equal" . "2026-12-01T12:00:00.000000000Z")
                      ("newer" . "2026-12-01T12:00:00.000000001Z"))))
    (niwa-dispatcher-update-record
     thread (lambda (_) (list :version 1 :thread thread :state 'open
                              :consumed (append older boundary))))
    (make-directory heartbeat)
    (niwa-dispatcher-scan)
    (should (= (length (plist-get (niwa-dispatcher-read-record thread) :consumed)) 503))
    (delete-directory heartbeat)
    (copy-file niwa-dispatcher-test--heartbeat heartbeat)
    (make-directory (file-name-directory rejected))
    (write-region "{" nil rejected)
    (let* ((message-file (niwa-dispatcher-test--path "new"))
           (rename (symbol-function 'rename-file)))
      (copy-file niwa-dispatcher-test--fixture message-file)
      (cl-letf (((symbol-function 'rename-file)
                 (lambda (path target &optional overwrite)
                   (if (equal path message-file) (signal 'file-error '("Claim unavailable"))
                     (funcall rename path target overwrite)))))
        (niwa-dispatcher-scan))
      (should (file-exists-p message-file))
      (should (= (length (plist-get (niwa-dispatcher-read-record thread) :consumed)) 503)))
    (delete-file heartbeat)
    (let ((rename (symbol-function 'rename-file)))
      (cl-letf (((symbol-function 'rename-file)
                 (lambda (path target &optional overwrite)
                   (funcall rename path target overwrite)
                   (when (equal path (niwa-dispatcher-test--path "new"))
                     (copy-file niwa-dispatcher-test--heartbeat heartbeat)))))
        (niwa-dispatcher-scan)))
    (should (file-exists-p heartbeat))
    (should (= (length (plist-get (niwa-dispatcher-read-record thread) :consumed)) 503))
    (niwa-dispatcher-scan)
    (let ((consumed (plist-get (niwa-dispatcher-read-record thread) :consumed)))
      (should (= (length consumed) 500))
      (dolist (receipt boundary) (should (member receipt consumed)))))
  :doc "keeps an ended record for seven days, then deletes only acknowledged IDs"
  (let* ((thread niwa-dispatcher-test--thread)
         (now 1796126400)
         (niwa-schedule-clock (lambda () now))
         (heartbeat (file-name-concat niwa-dispatcher-inbox-directory "gateway.json")))
    (copy-file niwa-dispatcher-test--heartbeat heartbeat)
    (niwa-dispatcher-test--publish "close" "pr_closed" "2026-12-01T11:00:00Z")
    (niwa-dispatcher-scan)
    (cl-incf now (1- (* 7 86400)))
    (niwa-dispatcher-test--publish "close" "pr_closed" "2026-12-01T11:00:00Z")
    (niwa-dispatcher-scan)
    (should (= (plist-get (niwa-dispatcher-read-record thread) :ended-at) 1796126400))
    (cl-incf now)
    (delete-file heartbeat)
    (niwa-dispatcher-scan)
    (should (assoc "close" (plist-get (niwa-dispatcher-read-record thread) :consumed)))
    (copy-file niwa-dispatcher-test--heartbeat heartbeat)
    (niwa-dispatcher-scan)
    (should-not (niwa-dispatcher-read-record thread))))

(niwa-deftest niwa-dispatcher-start
    (:doc "starts without schedules, recovers startup claims, and stops when disabled"
     :vars ((niwa-dispatcher-inbox-directory))
     :after-each (niwa-dispatcher-stop))
  ,test
  (test)
  (let* ((inbox (expand-file-name "inbox"))
         (claim (file-name-concat inbox "cur" (concat niwa-dispatcher-test--id ".json")))
         (heartbeat (file-name-concat inbox "gateway.json"))
         (pollers (lambda ()
                    (seq-filter (lambda (timer)
                                  (eq (timer--function timer) #'niwa-dispatcher-scan))
                                timer-list))))
    (make-directory (file-name-directory claim) t)
    (copy-file niwa-dispatcher-test--fixture claim)
    (copy-file niwa-dispatcher-test--heartbeat heartbeat)
    (niwa-dispatcher-start)
    (should-not (funcall pollers))
    (should (file-exists-p claim))
    (setopt niwa-dispatcher-inbox-directory inbox)
    (should-not (file-exists-p claim))
    (should (niwa-dispatcher-read-record niwa-dispatcher-test--thread))
    (with-temp-buffer
      (insert-file-contents heartbeat)
      (should (search-forward "\"committed_through\": \"2026-12-01T12:00:00Z\"" nil t)))
    (should (equal (mapcar #'timer--repeat-delay (funcall pollers)) '(30)))
    (niwa-dispatcher-start)
    (should (= 1 (length (funcall pollers))))
    (setopt niwa-dispatcher-inbox-directory nil)
    (should-not (funcall pollers))))

(niwa-deftest niwa-dispatcher-update-record
    (:doc "retries a stale compare-and-write without losing the other writer's update"
     :vars ((niwa-dispatcher-inbox-directory)))
  ,test
  (test)
  (let* ((thread niwa-dispatcher-test--thread)
         (initial (list :version 1 :thread thread :state 'open))
         (raced nil))
    (setq niwa-dispatcher-inbox-directory (expand-file-name "inbox"))
    (niwa-dispatcher-update-record thread (lambda (_) initial))
    (niwa-dispatcher-update-record
     thread
     (lambda (record)
       ;; Commit a competing snapshot between the first read and its compare.
       (unless raced
         (setq raced t)
         (niwa-dispatcher-update-record thread (lambda (current) (plist-put current :first t))))
       (plist-put record :second t)))
    (should-error (niwa-dispatcher-update-record thread #'ignore))
    (let ((saved (niwa-dispatcher-read-record thread)))
      (should (plist-get saved :first))
      (should (plist-get saved :second)))))

(provide 'test-niwa-dispatcher)
;;; test-niwa-dispatcher.el ends here
