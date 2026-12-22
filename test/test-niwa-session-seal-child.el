;;; test-niwa-session-seal-child.el --- Sealed child transcripts -*- lexical-binding: t -*-

;;; Commentary:

;; A retained child's transcript seals into parts of its conversation epoch,
;; and readers of the child see the uncut transcript.

;;; Code:

(require 'niwa-journal-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-journal-test-support"))
(require 'niwa-session-seal-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-seal-test-support"))
(require 'niwa-agent-control)
(require 'niwa-chat)
(require 'niwa-models)
(require 'niwa-recovery)
(require 'niwa-utilities)
(require 'niwa-agent-runtime)
(require 'niwa-session-seal)
(require 'niwa-claude-code-history)
(require 'niwa-compact-target)
(require 'niwa-session-fork)
(require 'niwa-session-rewind)

(defun test-niwa-session-seal-child--path (inv)
  "Return INV's live transcript name."
  (niwa-agent-invocation-transcript-relative-path inv))

(defun test-niwa-session-seal-child--name (inv epoch part &optional index)
  "Return INV's sealed PART name in EPOCH, or its INDEX name."
  (niwa-session-artifacts-part-name (cons (test-niwa-session-seal-child--path inv) epoch) part index))

(defun test-niwa-session-seal-child--turns (buffer from to)
  "Append multibyte child turns FROM below TO to BUFFER."
  (with-current-buffer buffer
    (goto-char (point-max))
    (cl-loop for i from from below to do
             (insert (format "Frage %d ü\n" i)
                     (propertize (format "Antwort %d — 日本\n" i) 'gptel 'response)))))

(defun test-niwa-session-seal-child--save (inv)
  "Save INV's transcript without sealing it."
  (let ((niwa-session-seal-threshold most-positive-fixnum))
    (niwa-agent-conversation-save inv)))

(defun test-niwa-session-seal-child--with-agent (function)
  "Call FUNCTION with SESSION, PARENT, CHILD and INV of a saved four-turn child."
  (niwa-test-journal-capture--with-portable-session
   (lambda (session parent)
     (with-current-buffer parent
       (insert "Root conversation\n")
       (niwa-session-artifacts-save session parent t))
     (let* ((child (generate-new-buffer " *agent-seal*"))
            (inv (niwa-agent-invocation--create
                  :agent (niwa-agent--create :name "default")
                  :agent-id "default--seal" :path "/root/seal"
                  :parent-session session :parent-data-buffer parent
                  :buffer child :parent-turn 1))
            (niwa-session-seal-threshold 10))
       (unwind-protect
           (progn
             (setf (niwa-agent-invocation-frozen-configuration inv)
                   (with-current-buffer parent
                     (niwa-agent-exec-freeze-configuration
                      "default" inv (list :backend gptel-backend :model gptel-model))))
             (with-current-buffer child
               (org-mode)
               (setq-local niwa--session session niwa--agent-invocation inv)
               (niwa-agent-conversation-configure inv child)
               (niwa-agent-runtime--setup-transcript inv child)
               (goto-char (point-max))
               ;; Inherited history precedes the child's own task.
               (insert "Inherited prompt\n" (propertize "Inherited answer\n" 'gptel 'response)
                       (niwa-agent-conversation-task-anchor inv) "Seal the prefix\n")
               (test-niwa-session-seal-child--turns child 0 4)
               (test-niwa-session-seal-child--save inv))
             (funcall function session parent child inv))
         (niwa-agent-conversation--cancel-save inv)
         ;; A view over the child kills it with the view.
         (when (buffer-live-p child)
           (with-current-buffer child
             (setq-local kill-buffer-hook nil)
             (set-buffer-modified-p nil))
           (kill-buffer child)))))))

(defun test-niwa-session-seal-child--projection ()
  "Return the current child's request projection."
  (niwa-session-seal--projection nil (niwa-working-context--begin)))

(defun test-niwa-session-seal-child--artifacts (session)
  "Return SESSION's published artifacts."
  (plist-get (niwa-session-publication session) :artifacts))

(niwa-deftest niwa-session-seal-child-turn (:quiet t)
  ,test
  (test)
  :doc "a settled child turn seals its prefix into its epoch's parts"
  (test-niwa-session-seal-child--with-agent
   (lambda (session _parent child inv)
     (with-current-buffer child
       (let ((uncut (test-niwa-session-seal-child--projection))
             (part (niwa-session-seal-settled-child inv))
             (artifacts (test-niwa-session-seal-child--artifacts session)))
         (should (equal part (test-niwa-session-seal-child--name inv 1 1)))
         (should (assoc (test-niwa-session-seal-child--name inv 1 1 t) artifacts))
         (should (equal (plist-get (plist-get (cdr (assoc (test-niwa-session-seal-child--path inv) artifacts))
                                              :range)
                                   :begin)
                        (plist-get niwa-selection-sealed :base)))
         (should (plist-get niwa-selection-sealed :task))
         (should-not (buffer-modified-p))
         (should-not (string-search "Agent Task" (buffer-string)))
         :doc "the sealed request equals the uncut one, and a repeated send reads no part"
         (should (niwa-session-seal--same-text-p uncut (test-niwa-session-seal-child--projection)))
         (let ((reads niwa-session-seal-reads))
           (test-niwa-session-seal-child--projection)
           (should (= reads niwa-session-seal-reads)))
         :doc "a later save keeps the tail's base"
         (test-niwa-session-seal-child--turns child 4 5)
         (test-niwa-session-seal-child--save inv)
         (should (string-prefix-p (substring-no-properties uncut)
                                  (substring-no-properties (test-niwa-session-seal-child--projection))))
         (should (equal (plist-get (plist-get (cdr (assoc (test-niwa-session-seal-child--path inv)
                                                          (test-niwa-session-seal-child--artifacts session)))
                                              :range)
                                   :begin)
                        (plist-get niwa-selection-sealed :base))))))))

(defun test-niwa-session-seal-child--request (inv)
  "Return INV's gptel request bytes, Claude Code seed and owned resolution."
  (save-excursion
    (goto-char (point-max))
    (let ((backend gptel-backend) (source (current-buffer))
          (prompt (niwa-history--prepare-buffer-advice #'gptel--create-prompt-buffer (point-max)))
          (resolved (niwa-working-context-resolve)))
      (list
       (unwind-protect
           (with-current-buffer prompt
             (niwa-shared-conversation-transform (gptel-make-fsm :info (list :buffer source)))
             (encode-coding-string
              (gptel--json-encode
               (list :messages (vconcat (niwa-history--parse-buffer-advice #'gptel--parse-buffer backend))))
              'utf-8))
         (kill-buffer prompt))
       (prin1-to-string (niwa-claude-code-history-content niwa--session inv (point-max)))
       (mapcar (lambda (source) (niwa-session-seal--proof source)) (plist-get resolved :sources))
       (plist-get resolved :covered)))))

(defun test-niwa-session-seal-child--same-request (control sealed)
  "Assert SEALED request bytes, seed and resolution equal uncut CONTROL.
A sealed resolution lists only its tail's sources."
  (should (equal (take 2 control) (take 2 sealed)))
  (should (equal (nth 3 control) (nth 3 sealed)))
  (should (equal (last (nth 2 control) (length (nth 2 sealed))) (nth 2 sealed))))

(defun test-niwa-session-seal-child--select (items)
  "Append a working-context receipt selecting the child's owned ITEMS."
  (niwa-working-context-insert-audit
   (plist-get (niwa-selection-edit (niwa-working-context-resolve nil (point-max)) items (point-max))
              :record)))

(niwa-deftest niwa-session-seal-child-request (:quiet t)
  ,test
  (test)
  :doc "a sealed gptel and Claude Code child sends the uncut request, its receipt in the tail or sealed"
  (dolist (after '(0 3))
    (test-niwa-session-seal-child--with-agent
     (lambda (session _parent child inv)
       (with-current-buffer child
         (test-niwa-session-seal-child--select (list 1 "Notiz — ü語" 3))
         (test-niwa-session-seal-child--turns child 4 (+ 4 after))
         (let ((control (test-niwa-session-seal-child--request inv))
               (niwa-compact-evidence-tail-turns 1))
           (should (niwa-session-seal-settled-child inv))
           (should (eq (zerop after)
                       (not (plist-get niwa-selection-sealed :receipt))))
           (test-niwa-session-seal-child--same-request control (test-niwa-session-seal-child--request inv))
           (let ((reads niwa-session-seal-reads))
             (should (equal (car control) (car (test-niwa-session-seal-child--request inv))))
             (should (= reads niwa-session-seal-reads)))
           :doc "a second part keeps the request"
           (test-niwa-session-seal-child--turns child 10 13)
           (test-niwa-session-seal-child--save inv)
           (let ((grown (test-niwa-session-seal-child--request inv)))
             (should (niwa-session-seal-settled-child inv))
             (should (= 2 (length (plist-get niwa-selection-sealed :parts))))
             (test-niwa-session-seal-child--same-request grown (test-niwa-session-seal-child--request inv)))
           (ignore session)))))))

(defun test-niwa-session-seal-child--frame-keys (frame)
  "Return FRAME's durable facts, its parts as their summaries."
  (list (plist-get frame :base) (plist-get frame :count) (plist-get frame :task)
        (plist-get frame :receipt)
        (mapcar #'niwa-session-seal--part-summary (plist-get frame :parts))))

(niwa-deftest niwa-session-seal-child-reopen (:quiet t)
  ,test
  (test)
  :doc "a reopened sealed child restores its frame and request, and its history reads the parts"
  (test-niwa-session-seal-child--with-agent
   (lambda (_session parent child inv)
     (with-current-buffer child
       (let ((history (niwa-agent-conversation-project-history child)))
         (should (niwa-session-seal-settled-child inv))
         (should (equal history (niwa-agent-conversation-project-history child)))
         (let* ((frame niwa-selection-sealed)
                (projection (test-niwa-session-seal-child--projection))
                (reopened (copy-sequence inv))
                (restored (niwa-agent-conversation-hydrate
                           reopened parent (test-niwa-session-seal-child--path inv) t)))
           (unwind-protect
               (with-current-buffer restored
                 (should (equal (test-niwa-session-seal-child--frame-keys frame)
                                (test-niwa-session-seal-child--frame-keys niwa-selection-sealed)))
                 (should (niwa-session-seal--same-text-p
                          projection (test-niwa-session-seal-child--projection)))
                 (should (equal history (niwa-agent-conversation-project-history restored))))
             (kill-buffer restored))))))))

(niwa-deftest niwa-session-seal-child-skip (:quiet t)
  ,test
  (test)
  :doc "a skipped child seal is reported once and a later settled turn still seals"
  (test-niwa-session-seal-child--with-agent
   (lambda (_session _parent child inv)
     (with-current-buffer child
       (let ((prepares 0) messages)
         (cl-letf (((symbol-function 'niwa-session-seal-prepare)
                    (lambda (&rest _) (cl-incf prepares) "forced mismatch"))
                   ((symbol-function 'niwa-diagnostic-message)
                    (lambda (_scope format &rest args) (push (apply #'format format args) messages))))
           (should-not (niwa-session-seal-settled-child inv))
           (should-not (niwa-session-seal-settled-child inv)))
         (should (equal (car niwa-session-seal--skipped) 2))
         (should (= 1 prepares))
         (should (= 1 (length messages)))
         (should (string-search "forced mismatch" (car messages)))
         (should-not niwa-selection-sealed)
         (test-niwa-session-seal-child--turns child 4 5)
         (test-niwa-session-seal-child--save inv)
         (should (niwa-session-seal-settled-child inv))
         (should niwa-selection-sealed)
         (should-not niwa-session-seal--skipped))))))

(niwa-deftest niwa-session-seal-child-compaction (:quiet t)
  ,test
  (test)
  :doc "compacting a sealed child archives its epoch after the parts and starts the next one unsealed"
  (test-niwa-session-seal-child--with-agent
   (lambda (session _parent child inv)
     (with-current-buffer child
       (let ((control (plist-get (niwa-compact-evidence-select
                                  (niwa-compact-target-agent-target inv) (point-max) t)
                                 :content)))
       (should (niwa-session-seal-settled-child inv))
       (let* ((path (test-niwa-session-seal-child--path inv))
              (archive (concat (string-remove-suffix ".chat.org" path) ".compact-0001.chat.org"))
              (parts (cl-loop for (name . _) in (test-niwa-session-seal-child--artifacts session)
                              when (string-search ".e0001p" name) collect name))
              (base (plist-get niwa-selection-sealed :base))
              (uncut (niwa-agent-conversation-project-history child))
              (target (niwa-compact-target-agent-target inv))
              (content (plist-get (niwa-compact-evidence-select target (point-max) t) :content)))
         (should (= 2 (length parts)))
         :doc "evidence reads the sealed history as the uncut transcript does"
         (should (string-search "Antwort 0" content))
         (should (equal control content))
         (niwa-compact-target-call target :apply "Zusammenfassung — ü" nil nil nil)
         (should-not niwa-selection-sealed)
         (should (niwa-compact-evidence-agent-task-heading inv))
         (should (niwa-agent-conversation-task-offset inv))
         (should-not (string-search "Antwort 0" (buffer-string)))
         :doc "the old epoch keeps its parts, and its archive reads uncut"
         (let ((artifacts (test-niwa-session-seal-child--artifacts session)))
           (dolist (name parts) (should (assoc name artifacts)))
           (should (equal base (plist-get (plist-get (cdr (assoc archive artifacts)) :range) :begin)))
           (should (eql 0 (plist-get (plist-get (cdr (assoc path artifacts)) :range) :begin))))
         (let ((old (niwa-session-artifacts-read-transcript-segment session (list :logical archive))))
           (unwind-protect
               (should (equal uncut (niwa-agent-conversation-project-history old)))
             (kill-buffer old)))
         :doc "the next epoch seals into its own parts"
         (test-niwa-session-seal-child--turns child 20 24)
         (test-niwa-session-seal-child--save inv)
         (let ((projection (test-niwa-session-seal-child--projection)))
           (should (equal (niwa-session-seal-settled-child inv)
                          (test-niwa-session-seal-child--name inv 2 1)))
           (should (niwa-session-seal--same-text-p projection (test-niwa-session-seal-child--projection))))))))))

(niwa-deftest niwa-session-seal-child-prune ()
  ,test
  (test)
  :doc "Rewind keeps a surviving child's archives and parts and drops a pruned child's"
  (let* ((staging (make-temp-file "niwa-seal-prune-" t))
         (kept '("agents/a.chat.org" "agents/a.compact-0001.chat.org"
                 "agents/a.e0001p0001.sealed.org" "agents/a.e0001p0001.index.eld"
                 "agents/a.e0002p0001.sealed.org" "agents/a.e0002p0001.index.eld"))
         (dropped '("agents/b.chat.org" "agents/b.e0001p0001.sealed.org"
                    "agents/b.e0001p0001.index.eld"))
         (candidate (niwa-session--create)))
    (unwind-protect
        (progn
          (dolist (name (append kept dropped))
            (make-directory (file-name-directory (file-name-concat staging name)) t)
            (write-region "" nil (file-name-concat staging name) nil 'silent))
          (setf (niwa-session-agent-transcripts candidate)
                (list (list "a" :path "agents/a.chat.org")))
          (niwa-session-rewind--prune-remote-rewind-staging candidate '(:segment 1) staging)
          (dolist (name kept) (should (file-exists-p (file-name-concat staging name))))
          (dolist (name dropped) (should-not (file-exists-p (file-name-concat staging name)))))
      (delete-directory staging t))))

(niwa-deftest niwa-session-seal-child-fork (:quiet t)
  ,test
  (test)
  :doc "a Fork copies a sealed child's parts, so the forked child reads uncut"
  (test-niwa-session-seal-child--with-agent
   (lambda (session parent child inv)
     (with-current-buffer parent
       (insert (niwa--format-hook-audit-record
                (list :type 'fork-point :fork-point-id "fork-1" :cum-turn 1)))
       (setf (niwa-session-turn-count session) 1)
       (niwa-session-artifacts-save session parent t))
     (with-current-buffer child
       (should (niwa-session-seal-settled-child inv))
       (let* ((path (test-niwa-session-seal-child--path inv))
              (history (niwa-agent-conversation-project-history child))
              (forked (cl-letf (((symbol-function 'niwa--run-session-start-hooks) #'ignore)
                                ((symbol-function 'niwa-model-apply-session-policy) #'ignore))
                        (niwa-session-fork-create
                         parent (niwa-session-rewind-resolve-fork-target session '(:fork-point-id "fork-1"))
                         'conversation)))
              (copy (buffer-local-value 'niwa--session forked)))
         (unwind-protect
             (let ((artifacts (test-niwa-session-seal-child--artifacts copy)))
               (should (assoc (test-niwa-session-seal-child--name inv 1 1) artifacts))
               (should (assoc (test-niwa-session-seal-child--name inv 1 1 t) artifacts))
               (should (equal (plist-get niwa-selection-sealed :base)
                              (plist-get (plist-get (cdr (assoc path artifacts)) :range) :begin)))
               (let ((read (niwa-session-artifacts-read-transcript-segment copy (list :logical path))))
                 (unwind-protect
                     (should (equal history (niwa-agent-conversation-project-history read)))
                   (kill-buffer read))))
           (test-niwa-session-persistence--release-and-kill forked copy)))))))

(defun test-niwa-session-seal-child--pending (session inv)
  "Seal INV with SESSION's publication left pending; return the uncut buffer text."
  (let* ((uncut (buffer-string))
         (publications (file-name-concat (niwa-session-save-path session) ".publications"))
         (directories (cons publications (cl-remove-if-not
                                          #'file-directory-p
                                          (directory-files-recursively publications ".*" t)))))
    (unwind-protect
        (progn
          (mapc (lambda (path) (set-file-modes path #o500)) directories)
          (niwa-test--with-captured-diagnostics nil
            (should-not (niwa-session-seal-settled-child inv))))
      (mapc (lambda (path) (set-file-modes path #o700)) directories))
    (should-not niwa-session-seal--skipped)
    (should (niwa-session-pending-publication session))
    (should niwa-selection-sealed)
    uncut))

(defun test-niwa-session-seal-child--published (session inv)
  "Return INV's published live transcript text in SESSION."
  (decode-coding-string (niwa-session-artifacts-read-artifact
                         session (test-niwa-session-seal-child--path inv) t)
                        'utf-8-unix))

(defun test-niwa-session-seal-child--register (session inv)
  "Register INV's conversation buffer in SESSION's agent registry."
  (setf (niwa-agent-description (niwa-agent-invocation-agent inv)) "Fixture agent")
  (setf (niwa-session-agent-registry session)
        (list (cons (niwa-agent-invocation-path inv)
                    (niwa-agent-record--create
                     :id (niwa-agent-invocation-agent-id inv) :path (niwa-agent-invocation-path inv)
                     :parent-path "/root" :role "default" :activity 'idle
                     :configuration (niwa-agent-invocation-frozen-configuration inv)
                     :conversation-location (test-niwa-session-seal-child--path inv)
                     :conversation-buffer (niwa-agent-invocation-buffer inv))))))

(niwa-deftest niwa-session-seal-child-pending (:quiet t)
  ,test
  (test)
  :doc "abandoning a pending child seal restores the uncut child, which the next save keeps"
  (test-niwa-session-seal-child--with-agent
   (lambda (session _parent child inv)
     (test-niwa-session-seal-child--register session inv)
     (with-current-buffer child
       (let ((uncut (test-niwa-session-seal-child--pending session inv)))
         (cl-letf (((symbol-function 'yes-or-no-p) #'always))
           (niwa-test--with-captured-diagnostics nil
             (should (niwa-session-publication-abandon session))))
         (should-not niwa-selection-sealed)
         (should (equal (substring-no-properties uncut) (buffer-substring-no-properties (point-min) (point-max))))
         (should (niwa-compact-evidence-agent-task-heading inv))
         (should (niwa-agent-conversation-task-offset inv))
         (test-niwa-session-seal-child--turns child 4 5)
         (test-niwa-session-seal-child--save inv)
         (let ((published (test-niwa-session-seal-child--published session inv))
               (body (buffer-substring-no-properties (niwa-session-artifacts-content-start child) (point-max))))
           (should (string-search "Inherited prompt" published))
           (should (string-suffix-p body published)))))))
  :doc "a pending child seal that recovery completes stays sealed"
  (test-niwa-session-seal-child--with-agent
   (lambda (session _parent child inv)
     (test-niwa-session-seal-child--register session inv)
     (with-current-buffer child
       (test-niwa-session-seal-child--pending session inv)
       (let ((frame niwa-selection-sealed))
         (niwa-test--with-captured-diagnostics nil
           (should (niwa-session-publication-retry session)))
         (should-not (niwa-session-pending-publication session))
         (should (equal frame niwa-selection-sealed))
         (should (assoc (test-niwa-session-seal-child--name inv 1 1)
                        (test-niwa-session-seal-child--artifacts session)))
         (should-not (string-search "Inherited prompt" (test-niwa-session-seal-child--published session inv))))))))

;; `niwa-view'
(require 'niwa-view)

(defun test-niwa-session-seal-child--render-all (length)
  "Show every page of the current child view's LENGTH characters; return its text."
  (goto-char (point-max))
  (niwa-view--full-rerender)
  (let* ((origin (plist-get niwa-view-render--pages :origin))
         (niwa-view-render--search-pages
          (mapcar (lambda (offset) (list (+ origin offset)))
                  (number-sequence 0 (1- length) 8))))
    (niwa-view--full-rerender)
    (should-not (text-property-not-all (point-min) (point-max) 'niwa-view-page-gap nil))
    (buffer-substring-no-properties (point-min) (point-max))))

(niwa-deftest niwa-session-seal-child-view (:quiet t)
  ,test
  (test)
  :doc "a sealed child's view pages its parts in exactly like the uncut transcript"
  (test-niwa-session-seal-child--with-agent
   (lambda (_session _parent child inv)
     (let ((view (generate-new-buffer " *child-view*"))
           (niwa-view-render-page-bytes 160))
       (unwind-protect
           (cl-letf (((symbol-function 'niwa-recovery-save) #'ignore))
             (test-niwa-session-seal-child--turns child 4 9)
             (test-niwa-session-seal-child--save inv)
             (niwa-view--setup view child '(:agent-transcript-p t))
             (with-current-buffer view
               (let* ((length (with-current-buffer child
                                (- (point-max) (niwa-session-artifacts-content-start child))))
                      (uncut (test-niwa-session-seal-child--render-all length))
                      reads)
                 (should (string-search "Frage 0 ü" uncut))
                 (with-current-buffer child
                   (should (niwa-session-seal-settled-child inv)))
                 :doc "the tail renders without reading a part"
                 (setq reads niwa-session-seal-reads)
                 (goto-char (point-max))
                 (niwa-view--full-rerender)
                 (should (= reads niwa-session-seal-reads))
                 (should-not (string-search "Frage 0 ü" (buffer-string)))
                 (should (equal uncut (test-niwa-session-seal-child--render-all length))))))
         (kill-buffer view))))))

(provide 'test-niwa-session-seal-child)

(provide 'test-niwa-session-seal-child)
;;; test-niwa-session-seal-child.el ends here
