;;; niwa-dispatch.el --- Owner-signed workflow dispatch -*- lexical-binding: t -*-

;;; Commentary:

;; Request a workflow run under an exact signed standing assignment.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'niwa-model-grant)
(require 'niwa-session-artifacts)
(require 'niwa-signed-assignment)
(require 'niwa-tool-registry)
(require 'niwa-turn)

(declare-function niwa-forge-action-request "niwa-forge-action" (kind workspace session-id payload &optional standing run))
(autoload 'niwa-forge-action-request "niwa-forge-action")

(defun niwa-dispatch-install-run-tool (schedule prompt)
  "Add Dispatch to the current signed SCHEDULE run, and extend PROMPT."
  (let* ((signed (plist-get schedule :signed-mandate))
         (mandate (json-parse-string (plist-get signed :payload)))
         (tool (niwa-tool-gptel-tool (niwa-tool-ensure "Dispatch"))))
    (setq-local gptel-tools (cons tool (remq tool gptel-tools)))
    (concat prompt "\n\nSigned Dispatch scope for " (gethash "thread" mandate) ": "
            (json-serialize (gethash "workflows" mandate)))))

(defun niwa-dispatch--assignment (thread)
  "Return the current signed operate assignment for THREAD, or refuse."
  (let* ((session niwa--session)
         (run (niwa-workspace-schedule-active-run))
         (workspace (and session (niwa-session-workspace session)))
         (request niwa--current-request))
    (unless (and workspace (equal (niwa-current-origin) "/root")
                 (not (niwa-session-audit-session session))
                 (not (niwa-session-plan-mode session))
                 (or (not request)
                     (not (or (niwa-request-ephemeral-p request)
                              (niwa-request-cancelled-p request)
                              (niwa-request-plan-read-only request))))
                 (if run
                     (and (equal thread (plist-get run :thread))
                          (equal (niwa-session-session-id session) (plist-get run :session-id))
                          (equal (niwa-workspace-root workspace) (car (plist-get run :assignment))))
                   (not (or niwa-workspace-schedule-run (niwa-session-source-text-p session)))))
      (user-error "Dispatch requires an owner session or the active run on its exact assigned thread"))
    (let ((matches
           (cl-remove-if-not
            (lambda (job)
              (and (eq (plist-get job :status) 'active)
                   (> (or (plist-get job :expires-at) 0) (niwa-schedule-now))
                   (equal "operate" (plist-get (plist-get job :event) :ceiling))
                   (equal thread (plist-get (plist-get job :signed-mandate) :thread))
                   (or (not run) (equal (cdr (plist-get run :assignment)) (plist-get job :id)))))
            (niwa-workspace-schedule-list workspace t))))
      (unless (and (stringp thread) (= 1 (length matches)))
        (user-error "Dispatch requires one active signed assignment for this exact thread"))
      (car matches))))

(defun niwa-dispatch--inputs (inputs)
  "Normalize typed INPUTS to a JSON object, including an empty object."
  (if (hash-table-p inputs) inputs
    (let ((object (make-hash-table :test #'equal)))
      (unless (vectorp inputs) (user-error "Dispatch inputs must be an array"))
      (seq-doseq (entry inputs)
        (let ((name (plist-get entry :name)) (value (plist-get entry :value)))
          (unless (and (stringp name) value (not (gethash name object)))
            (user-error "Each dispatch input needs a distinct name and a value"))
          (puthash name (if (eq value :json-false) :false value) object)))
      object)))

(defun niwa-dispatch--within-p (inputs scope)
  "Return non-nil if INPUTS select exactly the values allowed by SCOPE."
  (let ((allowed (gethash "inputs" scope)))
    (and (= (hash-table-count inputs) (hash-table-count allowed))
         (cl-loop for key being the hash-keys in allowed using (hash-values choices)
                  for actual = (gethash key inputs)
                  always (and actual (if (vectorp choices) (seq-contains-p choices actual)
                                       (equal choices actual)))))))

(defun niwa-dispatch-request (thread workflow ref ref-kind inputs)
  "Request WORKFLOW at REF of REF-KIND on THREAD with scalar INPUTS.
On GitLab WORKFLOW is nil or empty: the pipeline runs the project's CI
configuration."
  (let* ((assignment (niwa-dispatch--assignment thread))
         (mandate (json-parse-string (plist-get (plist-get assignment :signed-mandate) :payload)))
         (standing (gethash "standing" mandate))
         (binding (let ((value (gethash "binding" mandate)))
                    (and (hash-table-p value) (equal (gethash "kind" value) "gitlab") value)))
         (workflow (and (not (equal workflow "")) workflow))
         (inputs (niwa-dispatch--inputs inputs))
         (scope (cl-find-if (lambda (item)
                              (and (equal workflow (gethash "workflow" item))
                                   (equal ref (gethash "ref" item))
                                   (equal ref-kind (gethash "refKind" item))))
                            (gethash "workflows" mandate))))
    (unless (and scope (niwa-dispatch--within-p inputs scope))
      (user-error "Choose a workflow, ref and input values listed in the signed assignment"))
    (niwa-session-artifacts-assert-mutation-authority niwa--session (current-buffer))
    (niwa-signed-assignment-check assignment)
    (if (niwa-forge-action-request
         'dispatch (niwa-workspace-root (niwa-session-workspace niwa--session))
         (niwa-session-session-id niwa--session)
         (append (plist-get (plist-get assignment :signed-mandate) :selector)
                 (when binding (list :format 2 :binding binding))
                 (list :kind "approval" :operation "dispatch" :repository (gethash "repository" mandate)
                       :thread thread)
                 (when workflow (list :workflow workflow))
                 (list :ref ref :refKind ref-kind
                       :refMode (gethash "refMode" scope) :inputs inputs
                       :expiresAt (gethash "expiresAt" mandate)))
         (when (hash-table-p standing) (list :kinds (gethash "kinds" standing) :authors (gethash "authors" standing)))
         (and (niwa-session-source-text-unattended-p niwa--session) (niwa-workspace-schedule-active-run)))
        "Workflow dispatch requested under standing authorization; see owner notices for the result."
      "Workflow dispatch requested; waiting for a one-call owner device signature.")))

(defun niwa-dispatch--handle (args)
  "Offer a signed dispatch request with tool ARGS."
  (list :result (niwa-dispatch-request (plist-get args :thread) (plist-get args :workflow)
                                      (plist-get args :ref) (plist-get args :ref-kind)
                                      (plist-get args :inputs))))

(defun niwa-dispatch-receipts (job)
  "Return the broker's workflow receipts on JOB's exact signed thread."
  (when-let* ((signed (plist-get job :signed-mandate))
              (inbox (niwa-model-grant--inbox))
              (mandate (json-parse-string (plist-get signed :payload)))
              ((equal (gethash "operation" mandate) "dispatch"))
              (directory (file-name-concat (file-name-directory inbox) "forge-receipts"))
              ((file-directory-p directory)))
    (cl-loop for path in (directory-files directory t "\\`[0-9a-f]\\{64\\}\\.json\\'")
             for receipt = (niwa-model-grant--read path 65536)
             when (and receipt
                       (eql (gethash "schema" receipt) 1)
                       (equal (gethash "kind" receipt) "dispatch")
                       (equal (gethash "repository" receipt) (gethash "repository" mandate))
                       (equal (gethash "thread" receipt) (gethash "thread" mandate)))
             collect receipt)))

(defun niwa-dispatch-receipt-text (receipt)
  "Describe RECEIPT without treating workflow creation as success."
  (let ((run (gethash "run_id" receipt))
        (candidates (gethash "candidate_runs" receipt))
        (noun (if (gethash "instance" receipt) "Pipeline" "Workflow run")))
    (pcase (gethash "outcome" receipt)
      ("done" (if run (format "%s created (run %s)" noun run) (format "%s created" noun)))
      ("not_done" (format "%s not created" noun))
      ("closed" "Outcome unknown; closed without retry")
      ("outcome_unknown" (if (seq-empty-p candidates) "Outcome unknown"
                           (format "Outcome unknown (candidate runs: %s)"
                                   (mapconcat #'number-to-string candidates ", "))))
      (_ "Workflow receipt has an unrecognized outcome"))))

(defun niwa-dispatch-register ()
  "Register the typed Dispatch request for gptel and native engines."
  (niwa-define-tool
    :name "Dispatch"
    :description "Request one workflow dispatch (GitHub) or pipeline (GitLab) on an exact thread with an active signed operate assignment. Choose only the workflow, ref and input values allowed by that assignment. Uses standing authorization if available; otherwise asks the owner to sign."
    :args ((thread string :required "Exact assigned thread, e.g. github:owner/repo/pull/42 or lab:group/project/merge_requests/42.")
           (workflow string "GitHub workflow filename, e.g. ci.yml; omit on GitLab.")
           (ref string :required "Exact authorized branch or tag name.")
           (ref-kind string :required "Ref type." :enum ["branch" "tag"])
           (inputs array :required "All authorized inputs, each with a name and a scalar value; [] if no inputs."
                   :items (:type object :required ["name" "value"] :additionalProperties :json-false
                           :properties (:name (:type string)
                                        :value (:anyOf [(:type string) (:type boolean) (:type integer)])))))
    :handler #'niwa-dispatch--handle
    :read-only-p t
    :groups (edit)))

(provide 'niwa-dispatch)
;;; niwa-dispatch.el ends here
