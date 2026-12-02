;;; niwa-tool-propose.el --- Owner-authorized publication -*- lexical-binding: t -*-

;;; Commentary:
;; Publish committed session work, with owner review for source-text runs.

;;; Code:

(require 'niwa-engine)
(require 'niwa-forge)
(require 'niwa-permission-queue)
(require 'niwa-structs)
(require 'niwa-tool-registry)
(require 'niwa-turn)

;; `niwa-propose-checks'
(autoload 'niwa-propose-workspace-repository "niwa-propose-checks")
;; `niwa-propose-assignment'
(autoload 'niwa-propose-assignment-hold "niwa-propose-assignment")
;; `niwa-propose-checkout'
(autoload 'niwa-propose-checkout-session-source "niwa-propose-checkout")
;; `niwa-propose-publisher'
(autoload 'niwa-propose-build "niwa-propose-publisher")
(autoload 'niwa-propose-discard-publication "niwa-propose-publisher")
(autoload 'niwa-propose-publish "niwa-propose-publisher")
(autoload 'niwa-propose-checkout-tip "niwa-propose-publisher")
(autoload 'niwa-propose-publication-unresolved-p "niwa-propose-publisher")
(autoload 'niwa-propose-retry-review "niwa-propose-publisher")
(autoload 'niwa-propose-unpin "niwa-propose-publisher")
;; `niwa-propose-review'
(autoload 'niwa-propose-review "niwa-propose-review")
;; `niwa-session-artifacts'
(autoload 'niwa-session-artifacts-assert-mutation-authority "niwa-session-artifacts")
;; `niwa-workspace-schedule'
(autoload 'niwa-workspace-schedule-active-run "niwa-workspace-schedule")

(defvar-local niwa-propose-session-source nil
  "Trusted launch context for a suggestion's private checkout.
Host launch code sets a plist with :repository and :start, and :source-pr
for a pull request.  Optional :thread is its canonical forge thread key.
Model arguments never set these fields.")

(defvar-local niwa-tool-propose--busy nil
  "Set to `preparing' or `publishing', not while waiting for review.")

(defvar-local niwa-tool-propose--reviewed nil
  "The current proposal in the root session's owner card.")

(defun niwa-tool-propose--release (proposal buffer)
  "Release PROPOSAL's pin unless BUFFER's replacement uses the same commit."
  (let ((current (when (buffer-live-p buffer)
                   (with-current-buffer buffer
                     (when (eq niwa-tool-propose--reviewed proposal)
                       (setq niwa-tool-propose--reviewed nil)
                       (when (eq niwa-tool-propose--busy 'publishing)
                         (setq niwa-tool-propose--busy nil)))
                     niwa-tool-propose--reviewed))))
    (unless (equal (plist-get current :commit) (plist-get proposal :commit))
      (niwa-propose-unpin proposal))))

(defun niwa-propose-request-review (proposal authorize callback &optional checkout version recovery)
  "Queue owner-only review of ready PROPOSAL in the current root session.
Use AUTHORIZE as the host predicate for each write.  Call CALLBACK with a
publisher result or a stopped result for denial, feedback or cancellation.
Optional CHECKOUT discloses excluded changes for a session proposal.
VERSION is the held assignment proposal's notice key.  RECOVERY offers to
retry or discard an already journaled owner proposal."
  (let* ((buffer (current-buffer))
         (session niwa--session)
         (request niwa--current-request)
         (digest (plist-get proposal :digest))
         (review (niwa-propose-review proposal checkout))
         (blocked (plist-get review :blocked)))
    (when checkout
      (when (eq niwa-tool-propose--busy 'publishing)
        (niwa-tool-propose--release proposal buffer)
        (user-error "The earlier proposal is publishing; call Propose again after it settles"))
      (setq niwa-tool-propose--reviewed proposal))
    (niwa-permission-request
     (list :kind 'proposal :tool-name "Propose" :origin "/root"
           :owner-only t :approval-blocked blocked
           :replace-key (and checkout (plist-get proposal :key))
           :card-body-kind "diff" :card-text
           (concat (when recovery "Earlier proposal: approve to retry it, or deny to discard its saved intent.\n\n")
                   (plist-get review :body))
           :data-buffer (current-buffer) :workspace (niwa-session-workspace session)
           :request request :request-id (and request (niwa-request-id request))
           :callback
           (lambda (outcome)
             (cond
              ((and (eq outcome 'allow-once) (not blocked))
                   (when (and checkout (buffer-live-p buffer))
                     (with-current-buffer buffer (setq niwa-tool-propose--busy 'publishing)))
                   ;; Neither an interactive key nor a guest frame waits on GitHub.
                   (run-at-time
                    0 nil (lambda ()
                            (funcall callback
                                     (unwind-protect
                                         (if version (niwa-propose-publish proposal digest authorize version)
                                           (niwa-propose-publish proposal digest authorize))
                                       (when checkout (niwa-tool-propose--release proposal buffer)))))))
              ((and recovery (eq outcome 'deny-once))
               (when checkout (niwa-tool-propose--release proposal buffer))
               (run-at-time
                0 nil (lambda ()
                        (let ((result (niwa-propose-discard-publication (plist-get proposal :key) digest)))
                          (funcall callback
                                   (if (eq (plist-get result :status) 'discarded)
                                       (list :status 'pending :message "Earlier proposal discarded. Call Propose again to build a new one.")
                                     result))))))
              (t
               (when checkout (niwa-tool-propose--release proposal buffer))
               (funcall callback
                        (list :status 'stopped :reason 'not-approved
                              :message
                              (cond ((eq outcome 'superseded) "A newer proposal replaced this review.")
                                    (blocked blocked)
                                    ((eq outcome 'aborted) "Proposal review cancelled.")
                                    ((eq (car-safe outcome) 'feedback)
                                     (format "Owner declined: %s" (cdr outcome)))
                                    (t "Owner declined publication."))))))))
     session)))

(defun niwa-tool-propose--input (session args)
  "Build trusted publisher input for SESSION and model-supplied text ARGS."
  (when (or (niwa-session-source-text-unattended-p session)
            (niwa-workspace-schedule-active-run))
    (user-error "This scheduled run cannot publish from an owner session"))
  (let* ((workspace (niwa-session-workspace session))
         (root (and workspace (niwa-workspace-root workspace)))
         (checkout (niwa-session-working-directory session))
         (source (or niwa-propose-session-source (niwa-propose-checkout-session-source session)))
         (title (plist-get args :title))
         (body (plist-get args :body)))
    (unless (and root checkout (not (file-remote-p root)) (not (file-remote-p checkout)))
      (user-error "Propose needs a local workspace and session checkout"))
    (let* ((target (niwa-propose-workspace-repository root))
           (repository (cdr target))
           (binding (niwa-forge-instance-binding (car target))))
      (unless target
        (user-error "Set this workspace's forge upstream in niwa-propose-workspace-repositories"))
      (when (and (niwa-session-source-text-p session) (not source))
        (user-error "This source session has no recorded proposal checkout; start a new session from the suggestion"))
      (when source
        (unless (and (equal binding (or (plist-get source :binding) niwa-forge-github-binding))
                     (stringp (plist-get source :repository))
                     (string-equal-ignore-case repository (plist-get source :repository)))
          (user-error "The source thread repository differs from the configured proposal upstream"))
        (unless (and (plist-get source :start) (not (file-equal-p root checkout)))
          (user-error "The source session needs its private checkout and recorded start")))
      (unless (and (stringp title) (stringp body))
        (user-error "Propose needs a title and body"))
      (list :key (list 'session root (niwa-session-session-id session))
            :repository (copy-sequence repository) :binding binding :checkout (copy-sequence checkout)
            :allow-owner (and (not (niwa-session-source-text-p session)) (not source))
            :title (copy-sequence title) :body (copy-sequence body)
            :start (and source (copy-sequence (plist-get source :start)))
            :source-change-request (plist-get source :source-pr)
            :thread (when-let* ((thread (plist-get source :thread))) (copy-sequence thread))))))

(defun niwa-tool-propose--result (result)
  "Return the model and transcript outcome for publisher RESULT."
  (pcase (plist-get result :status)
    ('published (list :result (plist-get result :url)
                      :render-data (when-let* ((fork (plist-get result :fork))) (list :fork fork))))
    ('pending (list :result (plist-get result :message)))
    (_ (list :status 'error :result
             (string-join (delq nil (list (concat "Error: " (plist-get result :message))
                                          (plist-get result :fix)
                                          (when-let* ((fork (plist-get result :fork)))
                                            (format (if (plist-get result :fork-uncertain)
                                                        "Fork creation may have taken effect: %s."
                                                      "Created fork: %s.")
                                                    fork))))
                          " ")))))

(defun niwa-tool-propose--render (name _args result render-data)
  "Render NAME's pending RESULT or its published link and fork from RENDER-DATA."
  (if (niwa-forge-change-request-url-p niwa-forge-default-kind result t)
      (list :header (concat name ": " (if (niwa-forge-gitlab-change-request-url-p result)
                                          "Merge request published"
                                        (niwa-forge-published-heading niwa-forge-default-kind))
                            (when-let* ((fork (plist-get render-data :fork))) (concat " — fork: " fork)))
            :body (concat "<" result ">") :body-mode 'markdown-mode)
    (list :header (concat name ": " result))))

(defun niwa-tool-propose--publish-direct (proposal authorize finish buffer)
  "Publish PROPOSAL after checking AUTHORIZE and report to FINISH from BUFFER."
  (setq niwa-tool-propose--busy 'publishing)
  (run-at-time
   0 nil (lambda ()
           (funcall finish
                    (unwind-protect
                        (niwa-propose-publish proposal (plist-get proposal :digest) authorize)
                      (niwa-tool-propose--release proposal buffer)
                      (when (buffer-live-p buffer)
                        (with-current-buffer buffer (setq niwa-tool-propose--busy nil))))))))

(defun niwa-tool-propose--handle (callback args)
  "Review and publish the root checkout, then answer CALLBACK using ARGS."
  (unless (and niwa--session (equal (niwa-current-origin) "/root"))
    (user-error "Propose is available only in the root session"))
  (when (niwa-plan-read-only-p niwa--session)
    (user-error "Propose is not available in a read-only Plan turn"))
  (let ((buffer (current-buffer))
        (session niwa--session)
        (request niwa--current-request))
    (when niwa-tool-propose--busy
      (user-error "Wait for the current preparation or publication to finish"))
    (setq niwa-tool-propose--busy 'preparing)
    (unwind-protect
        (progn
          (niwa-session-artifacts-assert-mutation-authority session buffer)
          (if-let* ((run (niwa-workspace-schedule-active-run)) ((plist-get run :thread)))
              (let ((result (niwa-propose-assignment-hold run session args)))
                (when (or (eq 'pending (plist-get result :status))
                          (eq 'needs-new-run (plist-get result :reason)))
                  (niwa-turn-end-at-boundary (niwa-engine-owner request) 'assignment-proposal-held))
                (funcall callback (niwa-tool-propose--result result)))
            (when (and request (or (niwa-request-non-owner-input-p request)
                                   (niwa-request-one-shot-mutations-p request)))
              (user-error "Ask the owner to run Propose"))
            (let* ((input (niwa-tool-propose--input session args))
                 (checkout (plist-get input :checkout))
                 (key (plist-get input :key))
                 (recovery (niwa-propose-publication-unresolved-p key))
                 (epoch (niwa-session-ownership-epoch session))
                 (finish (lambda (result) (funcall callback (niwa-tool-propose--result result))))
                 (authorize
                  (lambda (proposal)
                    (and (buffer-live-p buffer)
                         (with-current-buffer buffer
                           (and (eq niwa--session session)
                                (= epoch (niwa-session-ownership-epoch session))
                                (not (niwa-session-publication-stopping-p session))
                                (or (not request) (not (niwa-request-cancelled-p request)))
                                (condition-case nil
                                    (and (equal input (niwa-tool-propose--input session args))
                                         (equal (plist-get proposal :checkout-tip)
                                                (niwa-propose-checkout-tip
                                                 checkout (and (plist-get proposal :restricted) key))))
                                  (error nil)))))))
                 (proposal (if recovery (niwa-propose-retry-review key) (niwa-propose-build input))))
            (if (eq 'ready (plist-get proposal :status))
                (cond
                 ((and recovery (not (plist-get input :allow-owner)))
                  (niwa-propose-request-review proposal authorize finish checkout nil recovery))
                 ((not (funcall authorize proposal))
                  (niwa-tool-propose--release proposal buffer)
                  (funcall finish '(:status stopped :message "Proposal inputs changed; call Propose again.")))
                 ((and recovery
                       (not (and (plist-get proposal :allow-owner)
                                 (equal (plist-get proposal :title) (string-trim (plist-get input :title)))
                                 (equal (plist-get proposal :body)
                                        (format "Niwa proposal\n\n- Session: `%s`\n\n%s"
                                                (nth 2 key) (plist-get input :body))))))
                  (funcall finish '(:status stopped :message "Retry with the earlier proposal title and body.")))
                 ((plist-get input :allow-owner)
                  (niwa-tool-propose--publish-direct proposal authorize finish buffer))
                 (t (niwa-propose-request-review proposal authorize finish checkout)))
              (funcall finish proposal)))))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (when (eq niwa-tool-propose--busy 'preparing)
            (setq niwa-tool-propose--busy nil)))))))

(defun niwa-tool-propose-register ()
  "Register Propose for gptel and native engines."
  (niwa-define-tool
    :name "Propose"
    :description "Publish the session's committed changes as a change request when asked by the owner. Work from source text awaits owner review. Does not stage, commit, or merge."
    :args ((title string "Change request title.") (body string "Change request body."))
    :handler #'niwa-tool-propose--handle
    :async-p t
    ;; Assignment and source-text preparation publishes only after owner review.
    :read-only-p t
    :groups (edit)
    :renderer '((success . niwa-tool-propose--render))))

(provide 'niwa-tool-propose)
;;; niwa-tool-propose.el ends here
