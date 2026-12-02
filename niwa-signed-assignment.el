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
Only the gateway verifies the signature; this validates the scope locally."
  (let* ((data (json-parse-string payload :object-type 'alist))
         (binding (alist-get 'binding data))
         (thread (alist-get 'thread data)))
    (unless (and (equal (alist-get 'kind data) "mandate")
                 (stringp thread)
                 (or (string-prefix-p "github:" thread)
                     (not (string-search ":" thread)))
                 (if (or (assq 'format data) (assq 'binding data))
                     (and (eq (alist-get 'format data) 2)
                          (proper-list-p binding) (= (length binding) 3)
                          (equal (mapcar (lambda (key) (alist-get key binding))
                                         '(name kind baseUrl))
                                 niwa-forge-github-binding))
                   (not (assq 'instance data))))
      (user-error "The signed mandate has an invalid GitHub instance binding"))
    niwa-forge-github-binding))

(defun niwa-signed-assignment-check (schedule)
  "Require live support and the exact active broker mandate for SCHEDULE."
  (niwa-signed-assignment--check-advertisement)
  (let* ((body (niwa-signed-assignment-control schedule "mandate-status"))
         (raw (gethash "payload" body)))
    (unless (and (stringp raw) (equal raw (plist-get (plist-get schedule :signed-mandate) :payload)))
      (user-error "The gateway's signed mandate does not match this assignment"))
    (unless (equal (car (niwa-signed-assignment-binding raw))
                   (plist-get (plist-get schedule :event) :source))
      (user-error "The signed mandate belongs to a different forge instance"))
    (when-let* ((reason (niwa-dispatcher-forge-binding-problem
                         "github" (niwa-workspace-schedule-event-binding schedule))))
      (user-error "%s" reason))))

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
  (let ((authors
         (seq-map
          (lambda (sender)
            (let* ((id (pcase sender
                         ("dependabot" niwa-dispatcher--github-dependabot-id)
                         ("owner" (cdr (assoc "github" (default-value 'niwa-workspace-schedule-owner-author-ids))))
                         (_ sender)))
                   (number (and (niwa-workspace-schedule--event-id-p id)
                                (string-to-number id))))
              (unless (and number (<= number 9007199254740991))
                (user-error "Set a valid GitHub account ID for sender %s or use per-action approval" sender))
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
         (root (niwa-workspace-schedule--root workspace)))
    (unless (and event (eq 'active (plist-get schedule :status))
                 (not (plist-get schedule :signed-mandate))
                 (equal schedule (niwa-workspace-schedule-get workspace id)))
      (user-error "Select a current active event assignment that has not been signed"))
    (unless (equal (plist-get event :source) (car niwa-forge-github-binding))
      (user-error "Apply/operate on GitLab arrives with ticket 10"))
    (when-let* ((reason (niwa-dispatcher-forge-binding-problem
                         "github" (niwa-workspace-schedule-event-binding schedule))))
      (user-error "%s" reason))
    (unless (and expiry (> expiry (niwa-schedule-now)))
      (user-error "Set a future expiry on this assignment before asking an owner device to sign"))
    (unless (and ceiling (seq-contains-p (plist-get event :repositories) repo)
                 (stringp thread)
                 (let ((case-fold-search nil))
                   (string-match-p
                    (concat "\\`github:" (regexp-quote repo)
                            (if (equal ceiling "apply") "/pull/" "/\\(?:pull\\|issues\\)/")
                            "[1-9][0-9]*\\'") thread)))
      (user-error "Select an exact GitHub thread in a repository covered by the assignment"))
    (niwa-signed-assignment--check-advertisement)
    (niwa-collaboration-host-mandate-call "mandate-support")
    (niwa-dispatcher-require-assignment-support root schedule)
    (let ((selector (list :mandateId (concat id "-" (secure-hash 'sha256 root))
                          :version (car (time-convert nil 1000000))))
          (opt-in (when standing (list :standing (niwa-signed-assignment--standing-scope event standing)))))
      (niwa-collaboration-host-offer-mandate
       (pcase-let ((`(,name ,kind ,url) niwa-forge-github-binding))
         (append (list :kind "mandate" :expiresAt expiry :format 2
                       :binding (list :name name :kind kind :baseUrl url))
                 selector scope opt-in))
       (apply-partially #'niwa-signed-assignment--install workspace schedule selector ceiling)))))

(provide 'niwa-signed-assignment)
;;; niwa-signed-assignment.el ends here
