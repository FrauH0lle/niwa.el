;;; test-niwa-schedules-list.el --- Standing jobs cockpit tests -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the workspace table and its actions from the user's keys.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-menu)
(require 'niwa-schedule)
(require 'niwa-session-catalog)
(require 'niwa-schedules-list)
(require 'niwa-session-persistence)
(require 'niwa-view)
(require 'niwa-view-composer)
(require 'niwa-workspace-schedule)
(require 'niwa-workspace-schedule-runs)

(niwa-deftest niwa-schedules-list-open ()
  ,test
  (test)
  :doc "opening the jobs cockpit shows the workspace schedule without disturbing a draft"
  (save-window-excursion
    (niwa-view-test--with-buffers
      (let* ((ws (niwa-workspace--create :type 'project :root default-directory
                                            :id "jobs" :name "jobs"))
             (session (niwa-session-create "planning" ws))
             (job '(:id "s-a" :name "Check build" :status active
                    :timing (:kind interval :seconds 600) :due 1800000000))
             (draft "unfinished draft"))
        (with-current-buffer data-buf (setq niwa--session session))
        (switch-to-buffer view-buf)
        (setq niwa--session session)
        (niwa-view-test--insert-composer-draft draft (- (length draft) 5))
        (let ((origin (selected-window)) (windows (window-list)) (scans 0)
              (list-saved (symbol-function 'niwa-session-persistence-list-sessions))
              (offset (niwa-view-test--composer-point-offset)) (reads 0))
          (cl-letf (((symbol-function 'niwa-workspace-schedule-list)
                     (lambda (workspace) (should (eq workspace ws)) (cl-incf reads) (list job)))
                    ((symbol-function 'niwa-session-persistence-list-sessions)
                     (lambda (&rest args) (cl-incf scans) (apply list-saved args))))
            (niwa-menu-open 'schedules)
            (should (= scans 1))
            (should (string-search "Check build" (buffer-string)))
            (should (string-search "active" (buffer-string)))
            (should (string-search (format-time-string "%Y-%m-%d %H:%M" 1800000000)
                                   (buffer-string)))
            (should (string-search "10m" (buffer-string)))
            (should (equal "s-a" (tabulated-list-get-id)))
            (setq job (plist-put (copy-sequence job) :status 'paused))
            (run-hook-with-args 'niwa-workspace-schedule-changed-functions
                                (niwa-workspace--create :root "/other/"))
            (should (= reads 1))
            (with-current-buffer data-buf
              (run-hook-with-args 'niwa-workspace-schedule-changed-functions (copy-sequence ws)))
            (should (string-search "paused" (buffer-string)))
            (should (equal "s-a" (tabulated-list-get-id)))
            (should (= scans 1))
            (let ((jobs (current-buffer)))
              (switch-to-buffer view-buf)
              (should-not (get-buffer-window jobs t))
              (setq job (plist-put (copy-sequence job) :status 'active))
              (run-hook-with-args 'niwa-workspace-schedule-changed-functions ws)
              (should (= scans 1))
              (should (eq (current-buffer) view-buf))
              (switch-to-buffer jobs)
              (should (string-search "active" (buffer-string))))
            (call-interactively (key-binding (kbd "g")))
            (should (= scans 2))
            (call-interactively (key-binding (kbd "q")))
            (run-hook-with-args 'niwa-workspace-schedule-changed-functions ws)
            (should (= reads 4)))
          (should (eq (selected-window) origin))
          (should (equal (window-list) windows))
          (should (eq (current-buffer) view-buf))
          (should (= offset (niwa-view-test--composer-point-offset)))
          (should (equal draft (niwa-view-composer-draft-text)))))))

  :doc "stored one-time, paused and expired jobs show the right timing and expiry"
  (save-window-excursion
    (let* ((root (make-temp-file "niwa-jobs-cockpit-" t))
           (niwa-user-dir (file-name-as-directory (file-name-concat root "user")))
           (ws (niwa-workspace--create :type 'project :id "timing" :name "Timing" :root root))
           (niwa-schedule-clock (lambda () 1800020000))
           (niwa-schedule--snapshots (make-hash-table :test #'equal))
           (niwa-schedule--timer nil) (niwa-schedule--workspaces nil)
           (niwa-schedule--closed nil) (niwa-schedule--buffers nil)
           (jobs '((:id "s-a00000" :name "Check the pilot" :status finished
                    :timing (:kind once :at 1800000000))
                   (:id "s-a00001" :name "Check CI" :status paused :due 1800010000
                    :timing (:kind cron :expression "0 8 * * 1-5") :expires-at 1800050000)
                   (:id "s-a00002" :name "Morning job" :status expired
                    :timing (:kind cron :expression "0 8 * * *"))
                   (:id "s-a00003" :name "Recurring check" :status active :due 1800015000
                    :mode bound :session-id "build-session" :hold-reason "Bound session is unreadable"
                    :timing (:kind interval :seconds 600)))))
      (unwind-protect
          (progn
            (make-directory (file-name-concat (niwa-session-artifacts-sessions-dir ws) "build-session") t)
            (dolist (job jobs)
              (niwa-workspace-schedule-create
               ws (append job '(:prompt "Check the build" :created-at 1799990000
                                :preset niwa-implement :overlap skip
                                :policy (:model-provider "test:model" :reasoning-effort nil
                                         :permission-mode full-auto)))))
            (niwa-schedules-list-open (niwa-cockpit-workspace-context ws (current-buffer)))
            (dolist (row (list (list "Check the pilot" (format-time-string "%Y-%m-%d %H:%M" 1800000000) "Once")
                               (list "Check CI" (format-time-string "%Y-%m-%d %H:%M" 1800050000)
                                     "Weekdays at 08:00 (host time)")
                               '("Morning job" "Daily at 08:00 (host time)")
                               '("Recurring check" "held" "Bound: build-session")))
              (goto-char (point-min))
              (search-forward (car row))
              (let ((line (thing-at-point 'line t)))
                (dolist (text (cdr row))
                  (let ((at (string-search text line)))
                    (should at)
                    (should-not (string-search text line (+ at (length text))))))))
            (should-not (string-search (format-time-string "%Y-%m-%d %H:%M" 1800010000)
                                       (buffer-string)))
            (call-interactively (key-binding (kbd "q"))))
        (when (timerp niwa-schedule--timer) (cancel-timer niwa-schedule--timer))
        (delete-directory root t)))))

(niwa-deftest niwa-schedules-list-pause ()
  ,test
  (test)
  :doc "pause, resume and delete act on the selected id; a declined deletion keeps the job"
  (save-window-excursion
    (let* ((ws (niwa-workspace--create :id "keys" :name "Keys" :root default-directory))
           (jobs (mapcar (lambda (id) (list :id id :name "Build" :status 'active
                                           :timing '(:kind cron :expression "0 9 * * *")))
                         '("s-other" "s-chosen")))
           (context (niwa-cockpit-workspace-context ws (current-buffer)))
           (confirm nil))
      (cl-letf (((symbol-function 'niwa-workspace-schedule-list)
                 (lambda (workspace) (should (eq workspace ws)) jobs))
                ((symbol-function 'niwa-workspace-schedule-set-paused)
                 (lambda (workspace id paused)
                   (should (eq workspace ws)) (should (equal id "s-chosen"))
                   (plist-put (cadr jobs) :status (if paused 'paused 'active))
                   (run-hook-with-args 'niwa-workspace-schedule-changed-functions workspace)))
                ((symbol-function 'niwa-workspace-schedule-delete)
                 (lambda (workspace id)
                   (should (eq workspace ws)) (should (equal id "s-chosen"))
                   (setq jobs (list (car jobs)))
                   (run-hook-with-args 'niwa-workspace-schedule-changed-functions workspace)))
                ((symbol-function 'yes-or-no-p)
                 (lambda (prompt) (should (string-search "s-chosen" prompt)) confirm)))
        (niwa-schedules-list-open context)
        (forward-line 1)
        (dolist (pair '(("p" . "paused") ("r" . "active")))
          (call-interactively (key-binding (kbd (car pair))))
          (should (equal "s-chosen" (tabulated-list-get-id)))
          (should (string-search (cdr pair) (thing-at-point 'line t))))
        (call-interactively (key-binding (kbd "d")))
        (should (= 2 (length jobs)))
        (setq confirm t)
        (call-interactively (key-binding (kbd "d")))
        (should (equal "s-other" (tabulated-list-get-id)))
        (should (= 1 (length jobs)))
        (call-interactively (key-binding (kbd "q")))))))

(niwa-deftest niwa-schedules-list--details ()
  ,test
  (test)
  :doc "history distinguishes quiet and notified runs and opens only an existing session"
  (save-window-excursion
    (let* ((ws (niwa-workspace--create :id "history" :name "History" :root default-directory))
           (job '(:id "s-build" :name "Build" :status paused :pause-reason "Three failed runs"
                  :timing (:kind once :at 1799990000) :due 1799993600 :expires-at 1800050000))
           (runs '((:fired-at 1800000000 :outcome done :notified nil :session-id "quiet-run")
                   (:fired-at 1800009000 :outcome failed :error "Credentials expired"
                    :notified t :session-id "failed-run")))
           (view (generate-new-buffer " *saved run view*"))
           (data (generate-new-buffer " *saved run*")))
      (unwind-protect
          (cl-letf (((symbol-function 'niwa-workspace-schedule-list) (lambda (_) (list job)))
                    ((symbol-function 'niwa-workspace-schedule-runs)
                     (lambda (workspace id) (should (eq ws workspace))
                       (should (equal id "s-build")) runs))
                    ((symbol-function 'niwa-session-persistence-resume-id)
                     (lambda (workspace id) (should (eq ws workspace))
                       (and (equal id "failed-run") data))))
            (with-current-buffer data
              (setq-local niwa--view-buffer view
                          niwa--session (niwa-session-create "run" ws))
              (setf (niwa-session-preset-name niwa--session) 'niwa-implement))
            (niwa-schedules-list-open (niwa-cockpit-workspace-context ws (current-buffer)))
            (call-interactively (key-binding (kbd "RET")))
            (goto-char (point-min))
            (search-forward "Three failed runs")
            (search-forward "Timing")
            (should (looking-at-p " +Once$"))
            (search-forward "Run time")
            (should (looking-at-p (concat " +" (format-time-string "%Y-%m-%d %H:%M" 1799990000) "$")))
            (search-forward "Expires")
            (should (looking-at-p (concat " +" (format-time-string "%Y-%m-%d %H:%M" 1800050000) "$")))
            (search-forward (format-time-string "%Y-%m-%d %H:%M" 1800009000))
            (should (string-match-p "failed.*notified.*failed-run" (thing-at-point 'line t)))
            (should (string-search "Credentials expired" (thing-at-point 'line t)))
            (search-forward "failed-run")
            (let ((link (button-at (1- (point)))) (report (current-buffer))
                  (details-window (selected-window))
                  (gptel-display-buffer-action '(display-buffer-use-some-window
                                                 (inhibit-same-window . t) (body-function . select-window))))
              (button-activate link)
              (should (eq view (window-buffer (selected-window))))
              (should (eq report (window-buffer details-window)))
              (with-current-buffer report
                (goto-char (point-min))
                (search-forward "quiet-run")
                (should (string-match-p "done.*quiet" (thing-at-point 'line t)))
                (should-error (button-activate (button-at (1- (point)))) :type 'user-error))))
        (kill-buffer data) (kill-buffer view)))))

(provide 'test-niwa-schedules-list)
;;; test-niwa-schedules-list.el ends here
