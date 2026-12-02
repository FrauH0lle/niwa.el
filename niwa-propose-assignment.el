;;; niwa-propose-assignment.el --- Hold assignment proposals for owner review -*- lexical-binding: t -*-

;;; Commentary:
;; The dispatcher record owns pending proposals and their notice outbox.
;; Only the owner review card may start a publication journal.

;;; Code:

(require 'niwa-dispatcher)
(require 'niwa-notice-store)
(require 'niwa-propose-publisher)
(require 'niwa-session-control-fs)
(require 'niwa-workspace-schedule)

;; `niwa-chat'
(autoload 'niwa-chat-create-fresh "niwa-chat")
;; `niwa-collaboration-lobby'
(autoload 'niwa-collaboration-lobby-session-buffer "niwa-collaboration-lobby")
;; `niwa-tool-propose'
(autoload 'niwa-propose-request-review "niwa-tool-propose")

(defun niwa-propose-assignment--section (record assignment)
  "Return RECORD's section for ASSIGNMENT."
  (cdr (assoc assignment (plist-get record :assignments))))

(defun niwa-propose-assignment--covered-p (assignment entries assignments)
  "Check that ASSIGNMENT still covers its trigger among ENTRIES in ASSIGNMENTS."
  (and (equal "propose" (plist-get (cdr (assoc assignment assignments)) :ceiling))
       (seq-some (lambda (entry)
                   (equal (list assignment)
                          (plist-get (niwa-dispatcher-match-entry entry assignments) :matches)))
                 entries)))

(defun niwa-propose-assignment--publication-blocked-p (held)
  "Return non-nil if HELD has a publication stop that is not retryable."
  (when-let* ((stop (plist-get held :publication-stop))) (not (cdr stop))))

(defun niwa-propose-assignment--authorized-p (record assignment held assignments)
  "Check HELD against RECORD's thread state and current ASSIGNMENTS for ASSIGNMENT."
  (and (plist-get held :review)
       (not (niwa-propose-assignment--publication-blocked-p held))
       (or (not (eq (plist-get record :state) 'closed))
           (and (plist-get held :closure)
                (equal (plist-get held :closure) (plist-get record :state-at))))
       (niwa-propose-assignment--covered-p assignment (plist-get held :entries) assignments)))

(defun niwa-propose-assignment-authorize (proposal &optional version)
  "Admit an approved PROPOSAL only while its record and mandate still match.
VERSION, when present, is the notice key captured by the owner card."
  (condition-case nil
      (pcase-let* ((`(assignment ,root ,id ,thread) (plist-get proposal :key))
                   (assignment (cons root id))
                   (record (niwa-dispatcher-read-record thread))
                   (held (plist-get (niwa-propose-assignment--section record assignment) :proposal)))
        (and (equal (plist-get proposal :digest) (plist-get (plist-get held :review) :digest))
             (or (null version) (equal version (plist-get held :version)))
             (niwa-propose-assignment--authorized-p
              record assignment held (niwa-workspace-schedule-event-assignments))))
    (error nil)))

(defun niwa-propose-assignment-flush (thread)
  "Deliver THREAD's committed proposal notice changes, retrying by cause key."
  (when (plist-get (niwa-dispatcher-read-record thread) :proposal-outbox)
    (niwa-session-control-fs-call-with-locks
     (list (niwa-dispatcher-directory))
     (lambda (lock)
       (let* ((record (niwa-dispatcher-read-record thread))
              (outbox (plist-get record :proposal-outbox)))
         (pcase-dolist (`(,root ,key ,replace ,kind ,text ,action) outbox)
           (if kind
               (niwa-notice-store-add root kind text key :thread thread :action action
                                      :push (not replace) :replace replace)
             (niwa-notice-store-remove-cause root replace)))
         (when outbox
           (niwa-dispatcher--commit-record
            thread (lambda (current) (plist-put current :proposal-outbox nil)) nil lock)))))))

(defun niwa-propose-assignment--flush-safely (thread)
  "Deliver THREAD's notices or leave them for the next dispatcher scan."
  (condition-case err
      (niwa-propose-assignment-flush thread)
    (error (niwa-diagnostic-message 'global "Proposal notice cleanup will retry (%s)" (car err)))))

(defun niwa-propose-assignment--change (thread assignment old held text &optional url check keep-intent)
  "CAS ASSIGNMENT's proposal on THREAD from OLD to HELD and queue TEXT.
With URL, replace the cause with a change request link.  CHECK is an extra
predicate of the current record and section, evaluated before the CAS.
KEEP-INTENT permits updating only the notice of a matching pending write."
  (let* ((root (car assignment))
         (replace (plist-get old :version))
         (key (make-temp-name (concat "proposal:" (secure-hash 'sha256 (prin1-to-string (list assignment thread))) ":")))
         (session-id (plist-get (plist-get (or held old) :input) :run-id))
         changed)
    (when held (setq held (plist-put (copy-sequence held) :version key)))
    (niwa-dispatcher-update-record
     thread
     (lambda (record)
       (let* ((section (niwa-propose-assignment--section record assignment))
              (pending (plist-get (plist-get section :publication) :pending)))
         (setq changed nil)
         (when (and section
                    (equal replace (plist-get (plist-get section :proposal) :version))
                    (or (not pending)
                        (and keep-intent (eq (plist-get old :review) (plist-get held :review))
                             (equal (plist-get (plist-get pending :proposal) :digest)
                                    (plist-get (plist-get held :review) :digest))))
                    (or (not check) (funcall check record section)))
           (setq changed t)
           (setf (alist-get assignment (plist-get record :assignments) nil nil #'equal)
                 (plist-put section :proposal held))
           (when (or text replace)
             (let ((action (append (list :session-id session-id)
                                   (cond (url (list :change-request-url url))
                                         ((niwa-propose-assignment--publication-blocked-p held)
                                          (list :discard (not pending) :proposal-assignment assignment))
                                         ((plist-get held :review)
                                          (list :publish t :discard t :proposal-assignment assignment))
                                         (held (list :start t :discard t :proposal-assignment assignment))))))
               (setf (plist-get record :proposal-outbox)
                     (append (plist-get record :proposal-outbox)
                             (list (list root key replace (and text (if held 'proposal 'notify)) text action)))))))
         record)))
    (unless changed (user-error "This proposal is no longer current, or a publication needs reconciliation"))
    (niwa-propose-assignment--flush-safely thread)
    held))

(defun niwa-propose-assignment-hold (run session args)
  "Prepare a pending proposal for trusted RUN and SESSION using model text ARGS."
  (let* ((assignment (plist-get run :assignment))
         (thread (plist-get run :thread))
         (session-id (niwa-session-session-id session))
         (source (plist-get run :proposal-source))
         (checkout (plist-get source :checkout))
         (repository (plist-get source :repository))
         (record (niwa-dispatcher-read-record thread))
         (current (plist-get record :run))
         (section (niwa-propose-assignment--section record assignment))
         (entries (seq-filter (lambda (entry) (member (gethash "id" entry) (plist-get current :entries)))
                              (append (plist-get section :waiting) (plist-get section :context))))
         (assignments (niwa-workspace-schedule-event-assignments)))
    (unless (and (equal session-id (plist-get run :session-id))
                 (equal session-id (plist-get current :session-id))
                 (equal assignment (plist-get current :assignment))
                 (plist-get source :start) checkout
                 (equal thread (plist-get source :thread))
                 (equal (directory-file-name checkout)
                        (directory-file-name (niwa-session-working-directory session)))
                 (not (eq (plist-get record :state) 'closed))
                 (niwa-propose-assignment--covered-p assignment entries assignments))
      (user-error "Propose requires a current propose-ceiling assignment covering this repository and thread"))
    (let* ((input (list :key (list 'assignment (car assignment) (cdr assignment) thread)
                        :repository repository :binding (plist-get source :binding)
                        :checkout checkout :start (plist-get source :start)
                        :title (plist-get args :title) :body (plist-get args :body) :run-id session-id
                        :entries-after (cl-loop for entry in entries
                                                minimize (float-time (date-to-time (gethash "published_at" entry))))))
           (result (niwa-propose-build input))
           (review (and (eq 'ready (plist-get result :status)) result))
           (conflict (eq 'needs-new-run (plist-get result :reason))))
      (if (or review conflict)
          (progn
            (unless (niwa-propose-assignment--covered-p assignment entries (niwa-workspace-schedule-event-assignments))
              (user-error "The proposal assignment changed during preparation"))
            (niwa-propose-assignment--change
             thread assignment (plist-get section :proposal)
             (list :review review :input input :entries entries)
             (if review "Proposal pending owner review." (plist-get result :message)) nil
             (lambda (saved _section)
               (and (equal session-id (plist-get (plist-get saved :run) :session-id))
                    (not (eq (plist-get saved :state) 'closed)))))
            (if review '(:status pending :message "Proposal pending owner review.") result))
        result))))

(defun niwa-propose-assignment-published (key result)
  "Finish KEY's current held proposal if RESULT proves its exact publication."
  (when (and (eq 'assignment (car key)) (eq 'published (plist-get result :status)))
    (pcase-let* ((`(,_ ,root ,id ,thread) key)
                 (assignment (cons root id))
                 (section (niwa-propose-assignment--section (niwa-dispatcher-read-record thread) assignment))
                 (held (plist-get section :proposal))
                 (digest (plist-get (plist-get held :review) :digest)))
      (when (and digest (equal digest (plist-get result :digest)))
        (niwa-propose-assignment--change
         thread assignment held nil "Change request published." (plist-get result :url))))))

(defun niwa-propose-assignment--publication-stop (thread assignment held message &optional retryable)
  "Set HELD's stop MESSAGE and whether it is RETRYABLE for ASSIGNMENT on THREAD."
  (let ((stop (and message (cons message retryable))))
    (if (equal stop (plist-get held :publication-stop))
        held
      (niwa-propose-assignment--change
       thread assignment held (plist-put (copy-sequence held) :publication-stop stop)
       (or message "Proposal pending owner review.") nil nil t))))

(defun niwa-propose-assignment--reconcile (thread assignment held)
  "Reconcile HELD for ASSIGNMENT on THREAD without starting a forge write."
  (let* ((review (plist-get held :review))
         (key (plist-get review :key))
         (result (niwa-propose-retry-review key))
         (same (equal (plist-get review :digest) (plist-get result :digest))))
    (pcase (plist-get result :status)
      ('published (if same (progn (niwa-propose-assignment-published key result) nil) held))
      ('ready (if-let* ((stop (and same (plist-get held :publication-stop))))
                  (niwa-propose-assignment--publication-stop thread assignment held (car stop) t)
                held))
      ('stopped (niwa-propose-assignment--publication-stop thread assignment held (plist-get result :message)))
      (_ held))))

(defun niwa-propose-assignment--notice-held (notice cause)
  "Return NOTICE and CAUSE's exact (THREAD ASSIGNMENT HELD) or refuse."
  (let* ((thread (plist-get notice :thread))
         (assignment (plist-get (plist-get cause :action) :proposal-assignment))
         (held (and assignment (stringp thread)
                    (plist-get (niwa-propose-assignment--section (niwa-dispatcher-read-record thread) assignment)
                               :proposal))))
    (unless (and held (equal (file-name-as-directory (car assignment)) (plist-get notice :workspace))
                 (equal (plist-get cause :key) (plist-get held :version)))
      (user-error "This proposal has been replaced or resolved"))
    (list thread assignment held)))

(defun niwa-propose-assignment--discard-intent (held)
  "Discard HELD's journal intent only if the publisher proves that is safe."
  (when-let* ((review (plist-get held :review)))
    (let ((result (niwa-propose-discard-publication (plist-get review :key) (plist-get review :digest))))
      (unless (eq 'discarded (plist-get result :status))
        (user-error "%s" (plist-get result :message))))))

(defun niwa-propose-assignment--discard (thread assignment held text)
  "Clear HELD for ASSIGNMENT on THREAD, recording TEXT if non-nil."
  (niwa-propose-assignment--discard-intent held)
  (niwa-propose-assignment--change thread assignment held nil text))

(defun niwa-propose-assignment-discard (notice cause)
  "Discard only the proposal identified by owner NOTICE and CAUSE."
  (pcase-let ((`(,thread ,assignment ,held) (niwa-propose-assignment--notice-held notice cause)))
    (niwa-propose-assignment--discard thread assignment held nil)))

(defun niwa-propose-assignment-restart (notice cause)
  "Return the held conflict represented by NOTICE's CAUSE."
  (pcase-let ((`(,_ ,assignment ,held) (niwa-propose-assignment--notice-held notice cause)))
    (unless (and (not (plist-get held :review))
                 (niwa-propose-assignment--covered-p assignment (plist-get held :entries)
                                                      (niwa-workspace-schedule-event-assignments)))
      (user-error "This proposal no longer needs a new run"))
    held))

(defun niwa-propose-assignment--refresh (record assignment held)
  "Refresh HELD against the forge, using RECORD's closure token for ASSIGNMENT."
  (let* ((thread (plist-get record :thread))
         (closed (eq 'closed (plist-get record :state)))
         (closure (and closed (plist-get record :state-at)))
         (review (plist-get held :review))
         (result (niwa-propose-refresh review (plist-get held :input) closed)))
    (pcase (plist-get result :status)
      ('ready
       (if (and (equal (plist-get review :digest) (plist-get result :digest))
                (equal closure (plist-get held :closure)))
           (niwa-propose-assignment--publication-stop thread assignment held nil)
         (niwa-propose-assignment--change
          thread assignment held (plist-put (plist-put (plist-put (copy-sequence held) :review result)
                                                     :publication-stop nil) :closure closure)
          (if closed "Source change request merged; proposal re-applied for fresh owner review."
            "Proposal inputs moved; fresh owner review required.") nil
          (lambda (current _section) (equal (plist-get record :state-at) (plist-get current :state-at))))))
      (_
       (pcase (plist-get result :reason)
         ('source-closed
          (niwa-propose-assignment--discard thread assignment held "Proposal ended: the source change request closed without merging."))
         ('empty
          (niwa-propose-assignment--discard thread assignment held "Proposal already included at the current start point."))
         ('needs-new-run
          (niwa-propose-assignment--change
           thread assignment held (plist-put (plist-put (plist-put (copy-sequence held) :review nil)
                                                      :publication-stop nil) :closure closure)
           (plist-get result :message)))
         (_ (user-error "%s" (plist-get result :message))))
       nil))))

(defun niwa-propose-assignment-review (notice cause)
  "Open the current held proposal's owner card for NOTICE and CAUSE."
  (pcase-let* ((`(,thread ,assignment ,held) (niwa-propose-assignment--notice-held notice cause))
               (record (niwa-dispatcher-read-record thread))
               (section (niwa-propose-assignment--section record assignment))
               (review (plist-get held :review))
               (workspace (niwa-workspace-schedule-workspace (car assignment))))
    (unless (and review (niwa-propose-assignment--covered-p assignment (plist-get held :entries)
                                                           (niwa-workspace-schedule-event-assignments)))
      (user-error "The proposal no longer has a current assignment"))
    (setq held (if (plist-get (plist-get section :publication) :pending)
                   (niwa-propose-assignment--reconcile thread assignment held)
                 (niwa-propose-assignment--refresh record assignment held))
          review (plist-get held :review))
    (unless (and review (not (niwa-propose-assignment--publication-blocked-p held)))
      (user-error "No proposal is available to review; refresh the notice list"))
    (let* ((version (plist-get held :version))
           (key (plist-get review :key))
           (buffer (condition-case nil
                       (niwa-collaboration-lobby-session-buffer workspace (plist-get (plist-get held :input) :run-id))
                     (user-error
                      (niwa-chat-create-fresh "Proposal review" workspace (car assignment)
                                              '(:source-text-p t :source-text-unattended-p t))))))
      (unless (niwa-propose-assignment-authorize review version)
        (user-error "The proposal changed while opening review"))
      (with-current-buffer buffer
        (let ((niwa--current-request nil))
          (niwa-propose-request-review
           review (lambda (proposal) (niwa-propose-assignment-authorize proposal version))
           (lambda (result)
             (if (eq (plist-get result :status) 'published)
                 (niwa-propose-assignment-published key result)
               (unless (eq (plist-get result :reason) 'not-approved)
                 (ignore-error user-error
                   (niwa-propose-assignment--publication-stop
                    thread assignment held
                    (string-join (delq nil (list (plist-get result :message) (plist-get result :fix))) " ")))
                 (niwa-diagnostic-message (car assignment) "%s" (plist-get result :message)))))
           nil version)))
      buffer)))

(defun niwa-propose-assignment-maintain (record assignments)
  "End or refresh held proposals in RECORD given current ASSIGNMENTS."
  (let ((thread (plist-get record :thread)))
    (dolist (pair (plist-get record :assignments))
      (when-let* ((held (plist-get (cdr pair) :proposal)) ((plist-get held :version)))
        (let* ((assignment (car pair))
               (review (plist-get held :review))
               (journal (plist-get (cdr pair) :publication))
               (key (plist-get review :key))
               (ends (not (niwa-propose-assignment--covered-p assignment (plist-get held :entries) assignments))))
          (condition-case err
              (progn
                (when (and key (or (plist-get journal :pending)
                                   (equal (plist-get review :digest)
                                          (plist-get (plist-get (plist-get journal :last) :proposal) :digest))))
                  (setq held (niwa-propose-assignment--reconcile thread assignment held)))
                (cond ((not held))
                      (ends (niwa-propose-assignment--discard
                             thread assignment held "Proposal ended: the assignment no longer covers this work."))
                      ((and (eq 'closed (plist-get record :state))
                            (not (equal (plist-get record :state-at) (plist-get held :closure))))
                       (if review
                           (progn
                             (when (plist-get journal :pending)
                               (niwa-propose-assignment--discard-intent held))
                             (niwa-propose-assignment--refresh record assignment held))
                         (when (eq 'source-closed
                                   (plist-get (niwa-propose-source-closure (plist-get held :input)) :reason))
                           (niwa-propose-assignment--discard
                            thread assignment held "Proposal ended: the source change request closed without merging."))))
                      ((and (plist-get held :publication-stop) (not (plist-get journal :pending)))
                       (niwa-propose-assignment--refresh record assignment held))))
            ;; A failed forge read is not proof of closure or a failed write.
            (user-error nil)
            (error (niwa-diagnostic-message (car assignment) "Proposal reconciliation will retry (%s)" (car err)))))))
    (niwa-propose-assignment--flush-safely thread)))

(provide 'niwa-propose-assignment)
;;; niwa-propose-assignment.el ends here
