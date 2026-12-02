;;; niwa-signed-assignment.el --- Device-signed event ceilings -*- lexical-binding: t -*-

;;; Commentary:

;; Standing Jobs can narrow an existing event assignment to a device-signed
;; repository and thread.  The gateway is the authority on the signed version.

;;; Code:

(require 'json)
(require 'niwa-collaboration-host)
(require 'niwa-dispatcher)
(require 'niwa-dispatcher-support)
(require 'niwa-forge)
(require 'niwa-model-grant)
(require 'niwa-propose-broker)
(require 'niwa-workspace-schedule)
(require 'seq)

(declare-function niwa-workspace-schedule-set-paused "niwa-workspace-schedule-runs" (workspace id paused))
(autoload 'niwa-workspace-schedule-set-paused "niwa-workspace-schedule-runs")

(defun niwa-signed-assignment--check-advertisement ()
  "Require the execution gateway's isolated, advertised forge route."
  (let* ((broker (gethash "broker" (niwa-model-grant-require-fresh-heartbeat)))
         (routes (and (hash-table-p broker) (gethash "routes" broker)))
         (forge (and (hash-table-p routes) (gethash "forge" routes))))
    (unless (and (hash-table-p broker)
                 (member (gethash "isolation" broker) '("container" "separate_user")))
      (user-error "Signed ceilings require a deployment-verified container or separate-user gateway"))
    (unless (and (hash-table-p forge) (eq t (gethash "up" forge))
                 (let ((socket (gethash "forge_socket" broker)))
                   (and (stringp socket) (file-name-absolute-p socket) (not (file-remote-p socket)))))
      (user-error "The execution gateway does not advertise an available forge route"))))

(defun niwa-signed-assignment-control (schedule action)
  "Send mandate ACTION for the signed version of SCHEDULE."
  (let ((selector (plist-get (plist-get schedule :signed-mandate) :selector)))
    (unless selector (user-error "This assignment has no device-signed mandate"))
    (niwa-collaboration-host-mandate-call action selector)))

(defun niwa-signed-assignment-binding (payload)
  "Read the instance binding from signed PAYLOAD without changing its bytes.
Only the gateway verifies the signature; this validates the scope locally.
Legacy unbound mandates are GitHub's; a GitLab binding must name its
thread's instance."
  (let* ((data (json-parse-string payload :object-type 'alist))
         (binding (alist-get 'binding data))
         (thread (alist-get 'thread data))
         (values (and (proper-list-p binding) (mapcar (lambda (key) (alist-get key binding)) '(name kind baseUrl))))
         (gitlab (and (equal (nth 1 values) "gitlab") (stringp (car values)) (stringp (nth 2 values))
                      (equal (car values) (niwa-forge-thread-instance thread)))))
    (unless (and (equal (alist-get 'kind data) "mandate")
                 (stringp thread)
                 (if (or (assq 'format data) (assq 'binding data))
                     (and (eq (alist-get 'format data) 2)
                          (proper-list-p binding) (= (length binding) 3)
                          (or gitlab
                              (and (equal values niwa-forge-github-binding)
                                   (or (string-prefix-p "github:" thread) (not (string-search ":" thread))))))
                   (and (not (assq 'instance data))
                        (or (string-prefix-p "github:" thread) (not (string-search ":" thread))))))
      (user-error "The signed mandate has an invalid forge instance binding"))
    (if gitlab values niwa-forge-github-binding)))

(defun niwa-signed-assignment-apply-check (binding repository)
  "Check the gateway's GitLab merge and operate token for REPOSITORY on BINDING.
Report its expiry to the credential notice, and refuse with the gateway's fix.
The full target checks run when the device signs or the gateway resumes
the card."
  (let ((data (niwa-propose-broker-apply-check (car binding) repository)))
    (unless data
      (user-error "The isolated gateway holds no GitLab merge and operate token for %s on %s"
                  repository (car binding)))
    (let ((id (gethash "token_id" data)))
      (niwa-dispatcher-report-forge-expiry
       binding "apply" (and (natnump id) (number-to-string id)) (gethash "token_expires_at" data)
       (and (eq t (gethash "credential_rejected" data)) "credential rejected")))
    (unless (eq t (gethash "ok" data))
      (user-error "%s" (let ((fix (gethash "fix" data)))
                         (if (stringp fix) fix "The gateway did not verify the GitLab merge and operate token"))))))

(defun niwa-signed-assignment-check (schedule)
  "Require live support and the exact active broker mandate for SCHEDULE."
  (niwa-signed-assignment--check-advertisement)
  (let* ((body (niwa-signed-assignment-control schedule "mandate-status"))
         (raw (gethash "payload" body))
         (source (plist-get (plist-get schedule :event) :source)))
    (unless (and (stringp raw) (equal raw (plist-get (plist-get schedule :signed-mandate) :payload)))
      (user-error "The gateway's signed mandate does not match this assignment"))
    (unless (equal (car (niwa-signed-assignment-binding raw)) source)
      (user-error "The signed mandate belongs to a different forge instance"))
    (when-let* ((reason (niwa-dispatcher-forge-binding-problem
                         source (niwa-workspace-schedule-event-binding schedule))))
      (user-error "%s" reason))
    (let ((binding (niwa-signed-assignment-binding raw)))
      (when (equal (cadr binding) "gitlab")
        (niwa-signed-assignment-apply-check
         binding (gethash "repository" (json-parse-string raw)))))))

(defun niwa-signed-assignment--install (workspace schedule selector ceiling raw)
  "Attach RAW signed SELECTOR and CEILING to unchanged SCHEDULE in WORKSPACE."
  (let* ((candidate (copy-tree schedule))
         (payload (json-parse-string raw :object-type 'plist))
         (thread (plist-get payload :thread)))
    (unless (equal (car (niwa-signed-assignment-binding raw))
                   (plist-get (plist-get schedule :event) :source))
      (user-error "The signed mandate belongs to a different forge instance"))
    (setf (plist-get candidate :status) 'paused
          (plist-get candidate :signed-mandate) (list :selector selector :payload raw :thread thread)
          (plist-get (plist-get candidate :event) :repositories) (vector (plist-get payload :repository))
          (plist-get (plist-get candidate :event) :ceiling) ceiling)
    (condition-case err
        (niwa-workspace-schedule-update
         workspace (plist-get schedule :id)
         (lambda (current)
           (unless (equal schedule current)
             (user-error "The assignment changed while the card was open; offer it again"))
           candidate))
      (error
       (ignore-errors (niwa-signed-assignment-control candidate "mandate-revoke"))
       (signal (car err) (cdr err))))
    (niwa-workspace-schedule-set-paused workspace (plist-get schedule :id) nil)))

(defun niwa-signed-assignment--standing-scope (event standing)
  "Derive the signed standing scope for EVENT and opt-in STANDING."
  (let* ((source (plist-get event :source))
         (authors
         (seq-map
          (lambda (sender)
            (let* ((id (pcase sender
                         ("dependabot" niwa-dispatcher--github-dependabot-id)
                         ("owner" (cdr (assoc source (default-value 'niwa-workspace-schedule-owner-author-ids))))
                         (_ sender)))
                   (number (and (niwa-workspace-schedule--event-id-p id)
                                (string-to-number id))))
              (unless (and number (<= number 9007199254740991)
                           (not (and (equal sender "dependabot") (not (equal source "github")))))
                (user-error "Set a valid %s account ID for sender %s or use per-action approval" source sender))
              number))
          (plist-get event :senders))))
    (append (list :kinds (vconcat (seq-uniq (plist-get event :kinds)))
                  :authors (vconcat (seq-uniq authors)))
            (unless (eq standing t) (list :dailyCap standing)))))

(defun niwa-signed-assignment-offer (workspace schedule scope &optional standing)
  "Offer SCOPE for the owner device to sign on WORKSPACE's existing SCHEDULE.
SCOPE is the typed forge payload without the gateway or assignment identity.
STANDING is nil to ask per action, t for no daily cap, or a positive daily cap."
  (let* ((event (plist-get schedule :event))
         (id (plist-get schedule :id))
         (repo (plist-get scope :repository))
         (thread (plist-get scope :thread))
         (expiry (plist-get schedule :expires-at))
         (ceiling (pcase (plist-get scope :operation) ("merge" "apply") ("dispatch" "operate")))
         (root (niwa-workspace-schedule--root workspace))
         (source (plist-get event :source))
         (binding (niwa-workspace-schedule-event-binding schedule))
         (gitlab (equal (cadr binding) "gitlab")))
    (unless (and event (eq 'active (plist-get schedule :status))
                 (not (plist-get schedule :signed-mandate))
                 (equal schedule (niwa-workspace-schedule-get workspace id)))
      (user-error "Select a current active event assignment that has not been signed"))
    (when-let* ((reason (niwa-dispatcher-forge-binding-problem source binding)))
      (user-error "%s" reason))
    (unless (and expiry (> expiry (niwa-schedule-now)))
      (user-error "Set a future expiry on this assignment before asking an owner device to sign"))
    (unless (and ceiling (seq-contains-p (plist-get event :repositories) repo)
                 (stringp thread)
                 (let ((case-fold-search nil))
                   (string-match-p
                    (concat "\\`" (regexp-quote (concat (if gitlab source "github") ":" repo))
                            (pcase (list gitlab ceiling)
                              ('(nil "apply") "/pull/")
                              ('(nil "operate") "/\\(?:pull\\|issues\\)/")
                              ('(t "apply") "/merge_requests/")
                              (_ "/\\(?:merge_requests\\|issues\\)/"))
                            "[1-9][0-9]*\\'") thread)))
      (user-error "Select an exact thread in a repository covered by the assignment"))
    (niwa-signed-assignment--check-advertisement)
    (niwa-collaboration-host-mandate-call "mandate-support")
    (niwa-dispatcher-require-assignment-support root schedule)
    (when gitlab
      (niwa-signed-assignment-apply-check binding repo))
    (let ((selector (list :mandateId (concat id "-" (secure-hash 'sha256 root))
                          :version (car (time-convert nil 1000000))))
          (opt-in (when standing (list :standing (niwa-signed-assignment--standing-scope event standing)))))
      (niwa-collaboration-host-offer-mandate
       (pcase-let ((`(,name ,kind ,url) binding))
         (append (list :kind "mandate" :expiresAt expiry :format 2
                       :binding (list :name name :kind kind :baseUrl url))
                 selector scope opt-in))
       (apply-partially #'niwa-signed-assignment--install workspace schedule selector ceiling)))))

(provide 'niwa-signed-assignment)
;;; niwa-signed-assignment.el ends here
