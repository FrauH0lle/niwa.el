;;; test-niwa-dispatcher.el --- Inbox intake tests -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the gateway's maildir contract through the dispatcher store.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-dispatcher)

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

(niwa-deftest niwa-dispatcher-scan
    (:vars ((niwa-dispatcher-inbox-directory))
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
  :doc "records closure once without enqueuing it or rewinding the latest entry time"
  (let ((closed-at "2026-12-01T12:00:00.1Z"))
    (niwa-dispatcher-test--publish "close" "pr_closed" closed-at)
    (niwa-dispatcher-scan)
    (let ((closed (niwa-dispatcher-read-record niwa-dispatcher-test--thread)))
      (should (eq (plist-get closed :state) 'closed))
      (should-not (plist-get closed :unassigned)))
    (copy-file niwa-dispatcher-test--fixture (niwa-dispatcher-test--path "new"))
    (niwa-dispatcher-test--publish "close" "pr_closed" closed-at)
    (niwa-dispatcher-scan)
    (let ((record (niwa-dispatcher-read-record niwa-dispatcher-test--thread)))
      (should (eq (plist-get record :state) 'closed))
      (should (equal (plist-get record :last-entry-at) closed-at))
      (should (= (length (plist-get record :unassigned)) 1))
      (should (equal (plist-get record :consumed) (list (cons "close" closed-at)))))))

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
