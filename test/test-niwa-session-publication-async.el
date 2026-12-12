;;; test-niwa-session-publication-async.el --- Async delivery adversaries -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise the producer and persisted consumer, not just publication phase
;; flags.  Fault injection intercepts callbacks around real filesystem work.
;; Each fixture owns its staging files, timers, processes, and conversation.

;;; Code:

(require 'niwa-agent-control)
(require 'niwa-session-artifacts)
(require 'niwa-session-checkpoint)
(require 'niwa-session-collection)
(require 'niwa-session-control-fs)
(require 'niwa-session-durability)
(require 'niwa-execution-target)
(require 'niwa-session-publication)
(require 'niwa-transport)
(require 'niwa-utilities)
(require 'niwa-session-publication-test-helpers
         (file-name-concat (file-name-directory
                            (or load-file-name buffer-file-name))
                           "niwa-session-publication-test-helpers"))

(defun test-niwa-publication-async--failure (phase)
  "Fail PHASE once, assert rollback, then retry the same producer identity."
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let* ((symbol (pcase phase
                      ('admission 'niwa-session-durability-admit-async)
                      ('reservation 'niwa-session-durability-reserve-publication-lease-async)
                      ('generation 'niwa-session-publication--prepare-generation)
                      ('head 'niwa-session-durability-commit-publication-head-async)))
            (original (symbol-function symbol))
            (head (plist-get (niwa-session-publication session) :head))
            (injections 0) acknowledgements)
       (cl-letf (((symbol-function symbol)
                  (lambda (&rest arguments)
                    (cl-incf injections)
                    (if (eq phase 'generation)
                        (error "Injected immutable generation failure")
                      (if (eq phase 'head)
                          (funcall (car (last arguments)) nil '(error "Injected head refusal"))
                        ;; Admission/reservation really ran.  Refuse their result
                        ;; at the continuation boundary, including fixed writes.
                        (let ((ack (car (last arguments))))
                          (apply original
                                 (append (butlast arguments)
                                         (list (lambda (_success _err)
                                                 (funcall ack nil '(error "Injected phase failure"))))))))))))
         (test-niwa-publication-async--send
          session "retry-id" (lambda (ok err) (push (list ok err) acknowledgements)))
         (test-niwa-publication-async--wait (lambda () acknowledgements)))
       (should (= injections 1))
       (should (= (length acknowledgements) 1))
       (should-not (caar acknowledgements))
       (should (cadar acknowledgements))
       (should-not (test-niwa-publication-async--mail session))
       (should-not (test-niwa-publication-async--restored-mail session))
       (should (equal head (plist-get (niwa-session-publication session) :head)))
       (test-niwa-publication-async--send
        session "retry-id" (lambda (ok err) (push (list ok err) acknowledgements)))
       (test-niwa-publication-async--wait (lambda () (= 2 (length acknowledgements))))
       (should (caar acknowledgements))
       (should-not (cadar acknowledgements))
       (should (equal (list (secure-hash 'sha256 "/root:retry-id"))
                      (test-niwa-publication-async--ids
                       (test-niwa-publication-async--restored-mail session))))))))

;; Timers fired while a publisher waits inside its rider binding inherit it.
(defun test-niwa-publication-async--foreign-riders (refuse-reservation)
  "Publish while waiting inside a foreign commit-rider binding.
With REFUSE-RESERVATION the committed reservation is refused, so the rollback
phase commits the lease back to `active' without riders of its own."
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let* ((foreign (list :before nil
                           :after (list (list :op 'path-exists-p
                                              :path (niwa-session-save-path session)
                                              :optional t))
                           :consumed nil :before-results nil :after-results nil))
            (submit (symbol-function 'niwa-session-publication-submit))
            (advance (symbol-function 'niwa-session-publication--advance))
            (reserve (symbol-function
                      'niwa-session-durability-reserve-publication-lease-async))
            job phases acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-publication-submit)
                  (lambda (&rest arguments)
                    (prog1 (apply submit arguments)
                      (setq job (niwa-session-publication-job session)))))
                 ;; Observe that each phase really starts inside the binding.
                 ((symbol-function 'niwa-session-publication--advance)
                  (lambda (current)
                    (when (eq foreign niwa-session-durability--commit-riders)
                      (push (niwa-session-publication--job-phase current) phases))
                    (funcall advance current)))
                 ((symbol-function
                   'niwa-session-durability-reserve-publication-lease-async)
                  (lambda (owner callback)
                    (funcall reserve owner
                             (if refuse-reservation
                                 (lambda (_success _error)
                                   (funcall callback nil '(error "Injected refusal")))
                               callback)))))
         (let ((niwa-session-durability--commit-riders foreign))
           (test-niwa-publication-async--send
            session "foreign-rider" (lambda (ok err) (push (list ok err) acknowledgements)))
           (test-niwa-publication-async--wait (lambda () acknowledgements))))
       (should job)
       (should (memq (if refuse-reservation 'rollback 'generation) phases))
       (should-not (plist-get foreign :consumed))
       (should-not (plist-get foreign :after-results))
       ;; The job's own reserve riders ran inside the same binding.
       (should (plist-get (niwa-session-publication--job-riders job) :consumed))
       (should (plist-get (niwa-session-publication--job-riders job) :after-results))
       (if refuse-reservation
           (progn
             (should (equal '((nil (error "Injected refusal"))) acknowledgements))
             (should (eq 'active (plist-get (niwa-session-lease session) :status)))
             (should-not (test-niwa-publication-async--restored-mail session)))
         ;; The head commit's generation riders published the mail.
         (should (equal '((t nil)) acknowledgements))
         (should (equal (list (secure-hash 'sha256 "/root:foreign-rider"))
                        (test-niwa-publication-async--ids
                         (test-niwa-publication-async--restored-mail session)))))))))

(defun test-niwa-publication-async--transcript-artifacts
    (session buffer logical content &optional checkpoint)
  "Return the artifacts of one transcript checkpoint of SESSION from BUFFER.
A non-fixed transcript LOGICAL holding CONTENT, an ancillary fixed file below
a missing directory chain, and the sidecar commit marker carrying CHECKPOINT."
  (let ((save-path (niwa-session-save-path session)))
    (list (list :path (file-name-concat save-path logical) :content content)
          (list :path (file-name-concat save-path "notes/deep/extra.txt")
                :content "extra")
          (niwa-session-artifacts--sidecar-artifact session buffer checkpoint))))

(niwa-deftest niwa-session-publication--fixed-write-error ()
  ,test
  (test)
  :doc "optional conflicts are benign and a skipped write names its blocking proof"
  (should
   (equal '(file-error "Portable session publication reserve failed: operation=verify-latest status=mismatch code=72")
          (niwa-session-publication--fixed-write-error
           '((:op make-directory :optional t) (:op verify-latest) (:op write))
           '((:op make-directory :status conflict :code 73)
             (:op verify-latest :status mismatch :code 72 :diagnostic "private payload")
             (:op write :status skipped))))))

(niwa-deftest niwa-session-publication--job-result ()
  ,test
  (test)
  :doc "an unexplained refusal names its actual phase without inventing a cause"
  (dolist (case '((admission freeze rollback) (reserve generation rollback) (head adopt reconcile)))
    (let* ((session (niwa-session--create))
           (job (niwa-session-publication--job-create :session session :phase (car case))))
      (setf (niwa-session-publication-job session) job)
      (cl-letf (((symbol-function 'niwa-session-publication--advance-soon) #'ignore))
        (niwa-session-publication--job-result job (nth 1 case) nil nil))
      (should (eq (nth 2 case) (niwa-session-publication--job-phase job)))
      (should (equal (format "Portable session publication %s failed (cause unavailable)" (car case))
                     (error-message-string (niwa-session-publication--job-error job)))))))

(niwa-deftest niwa-agent-control-enqueue-execution-result/async (:quiet t)
  ,test
  (test)
  :doc "overlapping completions return before commit and acknowledge FIFO exactly once"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let ((head (plist-get (niwa-session-publication session) :head))
           acknowledgements)
       (dolist (id '("first" "second"))
         (should (eq 'pending
                     (test-niwa-publication-async--send
                      session id (lambda (ok err) (push (list id ok err) acknowledgements))))))
       ;; No event-loop opportunity has occurred.  Launch is not commitment.
       (should-not acknowledgements)
       (should (equal head (plist-get (niwa-session-publication session) :head)))
       (should (niwa-session-publication-busy-p session))
       (test-niwa-publication-async--wait (lambda () (= 2 (length acknowledgements))))
       (should (equal '(("first" t nil) ("second" t nil)) (reverse acknowledgements)))
       (let ((ids (mapcar (lambda (id) (secure-hash 'sha256 (concat "/root:" id)))
                          '("first" "second"))))
         (should (equal ids (test-niwa-publication-async--ids
                             (test-niwa-publication-async--mail session))))
         (should (equal ids (test-niwa-publication-async--ids
                             (test-niwa-publication-async--restored-mail session)))))
       (accept-process-output nil 0.05)
       (should (= 2 (length acknowledgements))))))

  :doc "admission failure rolls back and retry has one stable durable identity"
  (test-niwa-publication-async--failure 'admission)
  :doc "reservation failure rolls back the tentative mailbox despite fixed sidecar writes"
  (test-niwa-publication-async--failure 'reservation)
  :doc "generation failure leaves no ghost mail and permits same-ID retry"
  (test-niwa-publication-async--failure 'generation)
  :doc "head refusal reconciles old authority before rollback and same-ID retry"
  (test-niwa-publication-async--failure 'head)

  :doc "a committed head with a lost process result reconciles and retry cannot duplicate mail"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let ((commit (symbol-function 'niwa-session-durability-commit-publication-head-async))
           (lost 0) acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-durability-commit-publication-head-async)
                  (lambda (owner head callback)
                    (funcall commit owner head
                             (lambda (ok err)
                               (should ok) (should-not err)
                               (cl-incf lost)
                               (funcall callback nil '(file-error "Program died after head commit")))))))
         (test-niwa-publication-async--send
          session "lost-result" (lambda (ok err) (push (list ok err) acknowledgements)))
         (test-niwa-publication-async--wait (lambda () acknowledgements)))
       (should (= lost 1))
       (should (equal '((t nil)) acknowledgements))
       (should (= 1 (length (test-niwa-publication-async--restored-mail session))))
       (test-niwa-publication-async--send
        session "lost-result" (lambda (ok err) (push (list ok err) acknowledgements)))
       (test-niwa-publication-async--wait (lambda () (= 2 (length acknowledgements))))
       (should (equal '((t nil) (t nil)) acknowledgements))
       (should (equal (list (secure-hash 'sha256 "/root:lost-result"))
                      (test-niwa-publication-async--ids
                       (test-niwa-publication-async--restored-mail session)))))))

  :doc "retry of consumed but uncheckpointed mail does not redeliver its stable identity"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let (acknowledgements)
       (test-niwa-publication-async--send
        session "consumed" (lambda (ok err) (push (list ok err) acknowledgements)))
       (test-niwa-publication-async--wait (lambda () acknowledgements))
       (niwa-session-checkpoint-consume
        session "/root" (test-niwa-publication-async--mail session))
       (niwa-agent-control--set-mailbox-queue session "/root" nil)
       (test-niwa-publication-async--send
        session "consumed" (lambda (ok err) (push (list ok err) acknowledgements)))
       (test-niwa-publication-async--wait (lambda () (= 2 (length acknowledgements))))
       (should (equal '((t nil) (t nil)) acknowledgements))
       (should-not (test-niwa-publication-async--mail session))
       ;; Until the transcript checkpoints consumption, restore must retain it.
       (should (= 1 (length (test-niwa-publication-async--restored-mail session))))
       (niwa-session-artifacts-save session buffer nil t)
       (should-not (test-niwa-publication-async--restored-mail session))))))

(niwa-deftest niwa-session-publication-submit/async (:quiet t)
  ,test
  (test)
  :doc "quit while staging removes partial files and fails the checkpoint once"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((write (symbol-function 'write-region))
           (writes 0) directories acknowledgements)
       (cl-letf (((symbol-function 'write-region)
                  (lambda (start end filename &rest arguments)
                    (when (and (stringp filename)
                               (string-match-p "niwa-publication-" filename))
                      (push (file-name-directory filename) directories)
                      (when (= (cl-incf writes) 2) (signal 'quit nil)))
                    (apply write start end filename arguments))))
         (niwa-session-publication-submit
          session
          (lambda ()
            (test-niwa-publication-async--transcript-artifacts
             session buffer "segment-9.chat.org" "Partial staging"))
          (lambda (ok err) (push (list ok err) acknowledgements)) nil t)
         (test-niwa-publication-async--wait (lambda () acknowledgements)))
       (should (= writes 2))
       (should (equal '((nil (quit))) acknowledgements))
       (should-not (niwa-session-publication-busy-p session))
       (should-not (niwa-session-pending-publication session))
       (dolist (directory directories) (should-not (file-exists-p directory))))))

  :doc "quit in an acknowledged producer callback cannot strand its successor"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let (acknowledgements diagnostics)
       (niwa-test--with-captured-diagnostics diagnostics
         (test-niwa-publication-async--send
          session "callback-quit"
          (lambda (ok err)
            (push (list ok err) acknowledgements)
            (signal 'quit nil)))
         (test-niwa-publication-async--send
          session "after-callback-quit"
          (lambda (ok err) (push (list ok err) acknowledgements)))
         (test-niwa-publication-async--wait
          (lambda () (= 2 (length acknowledgements)))))
       (should (equal '((t nil) (t nil)) acknowledgements))
       (should (string-match-p "Publication acknowledgement failed: Quit" diagnostics))
       (should-not (niwa-session-publication-busy-p session))
       (should (= 2 (length (test-niwa-publication-async--restored-mail session)))))))

  :doc "disabled transport still drains accepted overlapping publications exactly once"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let ((niwa-transport--enabled-p nil) acknowledgements)
       (dolist (id '("disabled-one" "disabled-two"))
         (test-niwa-publication-async--send
          session id (lambda (ok err) (push (list id ok err) acknowledgements))))
       (should-not acknowledgements)
       (test-niwa-publication-async--wait (lambda () (= 2 (length acknowledgements))))
       (accept-process-output nil 0.02)
       (should (equal '(("disabled-one" t nil) ("disabled-two" t nil))
                      (reverse acknowledgements)))
       (test-niwa-publication-async--wait
        (lambda () (not (niwa-session-publication-busy-p session))))
       (should (= 2 (length (test-niwa-publication-async--restored-mail session)))))))

  :doc "global transport cancellation cannot strand a job or its queued successor"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let ((niwa-transport--enabled-p t) acknowledgements)
       (dolist (id '("cancelled-one" "cancelled-two"))
         (test-niwa-publication-async--send
          session id (lambda (ok err) (push (list id ok err) acknowledgements))))
       ;; Cancel both the job-advance and queued-preparation opportunities.
       (should (>= (hash-table-count niwa-transport--pending) 2))
       (niwa-transport-cancel-pending)
       (should-not acknowledgements)
       (test-niwa-publication-async--wait (lambda () (= 2 (length acknowledgements))))
       (accept-process-output nil 0.02)
       (should (equal '(("cancelled-one" t nil) ("cancelled-two" t nil))
                      (reverse acknowledgements)))
       (test-niwa-publication-async--wait
        (lambda () (not (niwa-session-publication-busy-p session))))
       (should (= 2 (length (test-niwa-publication-async--restored-mail session)))))))

  :doc "an ACK can stage a new artifact without its predecessor cleanup losing the batch"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((logical "agents/ack-staged.chat.org") acknowledgements inherited-cells)
       (test-niwa-publication-async--send
        session "nested-stage"
        (lambda (ok err)
          (push (list ok err) acknowledgements)
          (setq inherited-cells
                (list niwa-session-durability--transaction-clock
                      niwa-session-recovery--mutation-cache
                      niwa-session-durability--commit-riders
                      niwa-session-durability--final-commit
                      niwa-session-durability-async-process-function))
          (niwa-session-publication-publish
           session (list (list :path (file-name-concat (niwa-session-save-path session) logical)
                               :content "ACK staged transcript")))))
       (test-niwa-publication-async--wait (lambda () acknowledgements))
       (should (equal '((t nil)) acknowledgements))
       (should (equal '(nil nil nil nil nil) inherited-cells))
       (should (niwa-session-publication-uncommitted-artifact session logical))
       (niwa-session-artifacts-save session buffer nil t)
       (should-not (niwa-session-publication-uncommitted-artifact session logical))
       (should (equal "ACK staged transcript"
                      (niwa-session-artifacts-read-artifact session logical t)))
       (should (= 1 (length (test-niwa-publication-async--restored-mail session)))))))

  :doc "a phase advanced inside another publisher's rider binding runs only its own riders"
  (test-niwa-publication-async--foreign-riders nil)
  :doc "a rollback commit advanced inside another publisher's rider binding leaves them alone"
  (test-niwa-publication-async--foreign-riders t)

  :doc "cleanup failure after authoritative adoption cannot change a success acknowledgement"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let ((delete (symbol-function 'niwa-session-publication--delete-batches))
           (failed 0) acknowledgements diagnostics)
       (niwa-test--with-captured-diagnostics diagnostics
         (cl-letf (((symbol-function 'niwa-session-publication--delete-batches)
                    (lambda (batches)
                      (funcall delete batches)
                      (cl-incf failed)
                      (error "Injected cleanup failure"))))
           (test-niwa-publication-async--send
            session "cleanup" (lambda (ok err) (push (list ok err) acknowledgements)))
           (test-niwa-publication-async--wait (lambda () acknowledgements))))
       (should (= failed 1))
       (should (string-match-p "Injected cleanup failure" diagnostics))
       (should (equal '((t nil)) acknowledgements))
       (should (= 1 (length (test-niwa-publication-async--restored-mail session)))))))

  :doc "collection scheduling failure after adoption warns but still succeeds exactly once"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let ((failed 0) acknowledgements diagnostics)
       (niwa-test--with-captured-diagnostics diagnostics
         (cl-letf (((symbol-function 'niwa-session-collection-schedule)
                    (lambda (_session)
                      (cl-incf failed)
                      (error "Injected collection scheduling failure"))))
           (test-niwa-publication-async--send
            session "collection" (lambda (ok err) (push (list ok err) acknowledgements)))
           (test-niwa-publication-async--wait (lambda () acknowledgements))))
       (should (= failed 1))
       (should (string-match-p "Injected collection scheduling failure" diagnostics))
       (should (equal '((t nil)) acknowledgements))
       (should-not (niwa-session-publication-busy-p session))
       (should (= 1 (length (test-niwa-publication-async--restored-mail session)))))))

  :doc "disk restore on either side of head adoption excludes then includes tentative mail"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let ((reserve (symbol-function 'niwa-session-durability-reserve-publication-lease-async))
           continuation acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-durability-reserve-publication-lease-async)
                  (lambda (owner callback)
                    (funcall reserve owner
                             (lambda (ok err)
                               (setq continuation (lambda () (funcall callback ok err))))))))
         (test-niwa-publication-async--send
          session "restore" (lambda (ok err) (push (list ok err) acknowledgements)))
         (test-niwa-publication-async--wait (lambda () continuation))
         (should-not acknowledgements)
         (should (plist-get (car (test-niwa-publication-async--mail session)) :uncommitted))
         (should-not (test-niwa-publication-async--restored-mail session))
         (funcall continuation)
         (test-niwa-publication-async--wait (lambda () acknowledgements)))
       (should (equal '((t nil)) acknowledgements))
       (should-not (plist-get (car (test-niwa-publication-async--mail session)) :uncommitted))
       (should (equal (list (secure-hash 'sha256 "/root:restore"))
                      (test-niwa-publication-async--ids
                       (test-niwa-publication-async--restored-mail session)))))))

  :doc "a multi-artifact checkpoint publishes transcripts and ancillary fixed files asynchronously"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((head (plist-get (niwa-session-publication session) :head))
           (save-path (niwa-session-save-path session))
           acknowledgements)
       (niwa-session-publication-submit
        session
        (lambda ()
          (test-niwa-publication-async--transcript-artifacts
           session buffer "segment-9.chat.org" "async transcript"))
        (lambda (ok err) (push (list ok err) acknowledgements)))
       (should-not acknowledgements)
       (test-niwa-publication-async--wait (lambda () acknowledgements))
       (should (equal '((t nil)) acknowledgements))
       (should-not (equal head (plist-get (niwa-session-publication session) :head)))
       (should (equal "extra"
                      (with-temp-buffer
                        (insert-file-contents
                         (file-name-concat save-path "notes/deep/extra.txt"))
                        (buffer-string))))
       (should (equal "async transcript"
                      (niwa-session-artifacts-read-artifact
                       session "segment-9.chat.org" t)))
       (test-niwa-publication-async--wait
        (lambda () (not (niwa-session-publication-busy-p session))))
       (should-not (niwa-session-pending-publication session)))))

  :doc "a real fixed write failure reports its cause while rolling back a healthy reservation"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let* ((head (plist-get (niwa-session-publication session) :head))
            (directory (niwa-session-save-path session))
            (reserve (symbol-function 'niwa-session-durability-reserve-publication-lease-async))
            reservation acknowledgements)
       (make-directory (file-name-concat directory "notes/deep/extra.txt") t)
       (cl-letf (((symbol-function 'niwa-session-durability-reserve-publication-lease-async)
                  (lambda (owner callback)
                    (funcall reserve owner
                             (lambda (ok error)
                               (setq reservation (list ok error))
                               (funcall callback ok error))))))
         (niwa-session-publication-submit
          session
          (lambda ()
            (test-niwa-publication-async--transcript-artifacts
             session buffer "segment-9.chat.org" "refused transcript"))
          (lambda (ok error) (push (list ok error) acknowledgements)))
         (test-niwa-publication-async--wait (lambda () acknowledgements)))
       (should (equal '(t nil) reservation))
       (should (= 1 (length acknowledgements)))
       (should-not (caar acknowledgements))
       (should (equal "Portable session publication reserve failed: operation=write status=failed code=67"
                      (error-message-string (cadar acknowledgements))))
       (should (equal head (plist-get (niwa-session-publication-read directory) :head)))
       (should (eq 'active (plist-get (niwa-session-lease session) :status)))
       (should (niwa-session-durability-lease-owned-p session))
       (should-not (niwa-session-publication-busy-p session)))))

  :doc "a nil preparation is a clean no-op success"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let ((head (plist-get (niwa-session-publication session) :head))
           acknowledgements)
       (niwa-session-publication-submit
        session #'ignore (lambda (ok err) (push (list ok err) acknowledgements)))
       (test-niwa-publication-async--wait (lambda () acknowledgements))
       (should (equal '((t nil)) acknowledgements))
       (should (equal head (plist-get (niwa-session-publication session) :head)))
       (test-niwa-publication-async--wait
        (lambda () (not (niwa-session-publication-busy-p session))))
       (should-not (niwa-session-publication-active-p session)))))

  :doc "a replacing marker is refused before any target write"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((head (plist-get (niwa-session-publication session) :head))
           acknowledgements)
       (niwa-session-publication-submit
        session
        (lambda ()
          (mapcar (lambda (artifact)
                    (if (plist-get artifact :commit-marker)
                        (plist-put (copy-sequence artifact) :replace t)
                      artifact))
                  (test-niwa-publication-async--transcript-artifacts
                   session buffer "segment-9.chat.org" "refused")))
        (lambda (ok err) (push (list ok err) acknowledgements)))
       (test-niwa-publication-async--wait (lambda () acknowledgements))
       (should-not (caar acknowledgements))
       (should (cadar acknowledgements))
       (should (equal head (plist-get (niwa-session-publication session) :head)))
       (should-not (niwa-session-pending-publication session))
       (should-not (file-exists-p
                    (file-name-concat (niwa-session-save-path session)
                                      "notes/deep/extra.txt"))))))

  :doc "a checkpoint candidate is installed only after its head commits"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((install (symbol-function 'niwa-session-checkpoint-install))
           (head (plist-get (niwa-session-publication session) :head))
           installed acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-checkpoint-install)
                  (lambda (owner candidate)
                    (push (plist-get (niwa-session-publication owner) :head) installed)
                    (funcall install owner candidate))))
         (niwa-session-publication-submit
          session
          (lambda ()
            (test-niwa-publication-async--transcript-artifacts
             session buffer "segment-9.chat.org" "checkpointed"
             (niwa-session-checkpoint-capture session "/root")))
          (lambda (ok err) (push (list ok err) acknowledgements)))
         (test-niwa-publication-async--wait (lambda () acknowledgements)))
       (should (equal '((t nil)) acknowledgements))
       (should (= 1 (length installed)))
       (should-not (equal head (car installed)))
       (should (equal (plist-get (niwa-session-publication session) :head)
                      (car installed))))))

  :doc "a candidate invalidated before the head fails without installing or writing"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((head (plist-get (niwa-session-publication session) :head))
           (installs 0)
           acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-checkpoint-install)
                  (lambda (&rest _) (cl-incf installs))))
         (niwa-session-publication-submit
          session
          (lambda ()
            (let ((candidate (niwa-session-checkpoint-capture session "/root")))
              ;; Adopting another history invalidates every earlier candidate.
              (niwa-session-checkpoint-seed
               session (niwa-session-artifacts--live-sidecar session buffer))
              (test-niwa-publication-async--transcript-artifacts
               session buffer "segment-9.chat.org" "stale" candidate)))
          (lambda (ok err) (push (list ok err) acknowledgements)))
         (test-niwa-publication-async--wait (lambda () acknowledgements)))
       (should-not (caar acknowledgements))
       (should (= 0 installs))
       (should (equal head (plist-get (niwa-session-publication session) :head)))
       (should-not (niwa-session-pending-publication session)))))

  :doc "retain-failure keeps the frozen batch as recovery and a retry commits it"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((prepare (symbol-function 'niwa-session-publication--prepare-generation))
           (head (plist-get (niwa-session-publication session) :head))
           (failures 0)
           acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-publication--prepare-generation)
                  (lambda (&rest arguments)
                    (if (= 0 failures)
                        (progn (cl-incf failures)
                               (error "Injected immutable generation failure"))
                      (apply prepare arguments)))))
         (niwa-test--with-captured-diagnostics nil
           (niwa-session-publication-submit
            session
            (lambda ()
              (test-niwa-publication-async--transcript-artifacts
               session buffer "segment-9.chat.org" "retained"))
            (lambda (ok err) (push (list ok err) acknowledgements))
            nil t)
           (test-niwa-publication-async--wait (lambda () acknowledgements))
           (should-not (caar acknowledgements))
           (should (equal head (plist-get (niwa-session-publication session) :head)))
           (should (niwa-session-pending-publication session))
           (should (plist-get (niwa-session-pending-publication session) :batches))
           (niwa-session-publication-retry session)))
       (should-not (niwa-session-pending-publication session))
       (should-not (equal head (plist-get (niwa-session-publication session) :head)))
       (should (equal "retained"
                      (niwa-session-artifacts-read-artifact
                       session "segment-9.chat.org" t)))
       (should (= 1 (length acknowledgements))))))

  :doc "without retain-failure the frozen batch is discarded and later mutation proceeds"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((head (plist-get (niwa-session-publication session) :head))
           acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-publication--prepare-generation)
                  (lambda (&rest _) (error "Injected immutable generation failure"))))
         (niwa-session-publication-submit
          session
          (lambda ()
            (test-niwa-publication-async--transcript-artifacts
             session buffer "segment-9.chat.org" "discarded"))
          (lambda (ok err) (push (list ok err) acknowledgements)))
         (test-niwa-publication-async--wait (lambda () acknowledgements)))
       (should-not (caar acknowledgements))
       (should-not (niwa-session-pending-publication session))
       (should (equal head (plist-get (niwa-session-publication session) :head)))
       (should-not (niwa-session-publication-uncommitted-artifact
                    session "segment-9.chat.org")))))

  :doc "a committed head whose result was lost reconciles, adopts, and installs once"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let* ((original (symbol-function 'niwa-session-durability-commit-publication-head-async))
            (install (symbol-function 'niwa-session-checkpoint-install))
            (head (plist-get (niwa-session-publication session) :head))
            (installs 0)
            acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-durability-commit-publication-head-async)
                  (lambda (owner candidate callback)
                    ;; The head really commits; only its result is lost.
                    (funcall original owner candidate
                             (lambda (_success _error)
                               (funcall callback nil '(error "Injected lost result"))))))
                 ((symbol-function 'niwa-session-checkpoint-install)
                  (lambda (owner candidate)
                    (cl-incf installs)
                    (funcall install owner candidate))))
         (niwa-session-publication-submit
          session
          (lambda ()
            (test-niwa-publication-async--transcript-artifacts
             session buffer "segment-9.chat.org" "late"
             (niwa-session-checkpoint-capture session "/root")))
          (lambda (ok err) (push (list ok err) acknowledgements)))
         (test-niwa-publication-async--wait (lambda () acknowledgements)))
       (should (equal '((t nil)) acknowledgements))
       (should (= 1 installs))
       (should-not (equal head (plist-get (niwa-session-publication session) :head)))
       (should-not (niwa-session-pending-publication session))
       (should (equal "late"
                      (niwa-session-artifacts-read-artifact
                       session "segment-9.chat.org" t)))))))

(niwa-deftest niwa-session-publication--async-fixed-operations (:quiet t)
  ,test
  (test)
  :doc "one program proves the lease then ensures each parent level and writes each fixed artifact"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let* ((batch (niwa-session-publication--stage-artifacts
                    session
                    (test-niwa-publication-async--transcript-artifacts
                     session buffer "segment-9.chat.org" "transcript")))
            (plan (niwa-session-publication--async-fixed-operations session batch))
            (operations (car plan)))
       (unwind-protect
           (progn
             ;; The immutable-only transcript contributes nothing; the deep
             ;; ancillary file brings its two parents, the sidecar none.
             (should (equal '(verify-latest make-directory make-directory write write)
                            (mapcar (lambda (operation) (plist-get operation :op))
                                    operations)))
             (should (equal '(3 4) (cdr plan)))
             (should (cl-every (lambda (index)
                                 (eq 'write (plist-get (nth index operations) :op)))
                               (cdr plan)))
             (should (equal ".eld" (plist-get (car operations) :content)))
             (should (cl-every (lambda (operation) (plist-get operation :optional))
                               (seq-filter (lambda (operation)
                                             (eq 'make-directory (plist-get operation :op)))
                                           operations)))
             (should (equal (file-name-concat (niwa-session-save-path session)
                                              "notes/deep/extra.txt")
                            (file-truename (plist-get (nth 3 operations) :path)))))
         (niwa-session-publication--delete-batch batch)))))
  :doc "a session without a bound lease generation plans nothing"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((batch (niwa-session-publication--stage-artifacts
                   session
                   (test-niwa-publication-async--transcript-artifacts
                    session buffer "segment-9.chat.org" "transcript")))
           (lease (niwa-session-lease session)))
       (unwind-protect
           (progn
             (setf (niwa-session-lease session) nil)
             (should (equal '(nil) (niwa-session-publication--async-fixed-operations
                                    session batch))))
         (setf (niwa-session-lease session) lease)
         (niwa-session-publication--delete-batch batch)))))
  :doc "a fixed artifact outside the session directory is refused"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (should-error
      (niwa-session-publication--async-fixed-operations
       session (list :artifacts (list (list :path (make-temp-name "/tmp/niwa-outside-")
                                            :source "/tmp/niwa-source"))))))))

(niwa-deftest niwa-session-publication--project-staged-sidecar (:quiet t)
  ,test
  (test)
  :doc "an identity the checkpoint candidate consumed since freezing leaves the staged sidecar"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let (acknowledgements)
       (test-niwa-publication-async--send
        session "stale-id" (lambda (ok err) (push (list ok err) acknowledgements)))
       (test-niwa-publication-async--wait (lambda () acknowledgements))
       (let* ((mail (test-niwa-publication-async--mail session))
              (id (plist-get (car mail) :id))
              (batch (niwa-session-publication--stage-artifacts
                      session
                      (test-niwa-publication-async--transcript-artifacts
                       session buffer "segment-9.chat.org" "transcript")))
              (marker (niwa-session-publication--batch-marker batch))
              (source (plist-get marker :source)))
         (unwind-protect
             (progn
               (should (member id (test-niwa-publication-async--ids
                                   (plist-get (niwa-session-publication--read-staged-sidecar
                                               source)
                                              :messages))))
               ;; The mail is consumed after the sidecar was frozen, and the
               ;; candidate captured with that consumption retires it.
               (niwa-session-checkpoint-consume session "/root" mail)
               (niwa-agent-control--set-mailbox-queue session "/root" nil)
               (niwa-session-publication--project-staged-sidecar
                session marker (niwa-session-checkpoint-capture session "/root"))
               (should-not (member id (test-niwa-publication-async--ids
                                       (plist-get
                                        (niwa-session-publication--read-staged-sidecar
                                         source)
                                        :messages))))
               (should-not (plist-get marker :source-sha256)))
           (niwa-session-publication--delete-batch batch))))))
  :doc "an already projected sidecar keeps its staged bytes"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let* ((batch (niwa-session-publication--stage-artifacts
                    session
                    (test-niwa-publication-async--transcript-artifacts
                     session buffer "segment-9.chat.org" "transcript")))
            (marker (niwa-session-publication--batch-marker batch))
            (source (plist-get marker :source))
            (before (niwa-session-publication--file-sha256 source)))
       (unwind-protect
           (progn
             (niwa-session-publication--project-staged-sidecar session marker nil)
             (should (equal before (niwa-session-publication--file-sha256 source))))
         (niwa-session-publication--delete-batch batch)))))
  :doc "a session without a checkpoint owner is left untouched"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let* ((batch (niwa-session-publication--stage-artifacts
                    session
                    (test-niwa-publication-async--transcript-artifacts
                     session buffer "segment-9.chat.org" "transcript")))
            (marker (niwa-session-publication--batch-marker batch))
            (source (plist-get marker :source))
            (before (niwa-session-publication--file-sha256 source)))
       (let ((owner (niwa-session-checkpoint-state session)))
         (unwind-protect
             (cl-letf (((symbol-function 'niwa-session-checkpoint-project)
                        (lambda (&rest _) (ert-fail "Projected without an owner"))))
               (setf (niwa-session-checkpoint-state session) nil)
               (niwa-session-publication--project-staged-sidecar session marker nil)
               (should (equal before (niwa-session-publication--file-sha256 source))))
           (setf (niwa-session-checkpoint-state session) owner)
           (niwa-session-publication--delete-batch batch)))))))

(defun test-niwa-publication-async--interleaving (fail &optional latch-first)
  "Interleave checkpoint, observational registry save and latch with delivery.
FAIL refuses the reserved job, otherwise it commits before the other writers.
LATCH-FIRST starts the latch writer, rather than the root checkpoint, mid-job."
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((reserve (symbol-function 'niwa-session-durability-reserve-publication-lease-async))
           continuation acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-durability-reserve-publication-lease-async)
                  (lambda (owner callback)
                    (funcall reserve owner
                             (lambda (ok err)
                               (setq continuation
                                     (lambda ()
                                       (funcall callback (and (not fail) ok)
                                                (if fail '(error "Injected rollback") err)))))))))
         (test-niwa-publication-async--send
          session "interleaved" (lambda (ok err) (push (list ok err) acknowledgements)))
         (test-niwa-publication-async--wait (lambda () continuation))
         (should-not (test-niwa-publication-async--restored-mail session))
         ;; An observational writer must queue PREPARATION, not frozen mail.
         (niwa-session-artifacts-save-agent-registry session buffer)
         (with-current-buffer buffer (goto-char (point-max)) (insert "More streamed text\n"))
         (run-at-time 0.01 nil continuation)
         ;; Both are synchronous callers: they must drain before capturing or
         ;; mutating the generation the active job is proving.
         (when latch-first
           (should (niwa-session-durability-set-unsettled-mutation session t)))
         (niwa-session-artifacts-save session buffer nil t)
         (unless latch-first
           (should (niwa-session-durability-set-unsettled-mutation session t)))
         (test-niwa-publication-async--wait
          (lambda () (not (niwa-session-publication-busy-p session)))))
       (should (= 1 (length acknowledgements)))
       (should (eq (not fail) (and (caar acknowledgements) t)))
       (should (niwa-session-durability-unsettled-mutation-p session))
       (should (= (if fail 0 1) (length (test-niwa-publication-async--restored-mail session))))
       (unless fail
         ;; Consumption after commit must not be resurrected by a deferred save.
         (let ((mail (test-niwa-publication-async--mail session)))
           (niwa-session-checkpoint-consume session "/root" mail)
           (niwa-agent-control--set-mailbox-queue session "/root" nil)
           (niwa-session-artifacts-save-agent-registry session buffer)
           (niwa-session-artifacts-save session buffer nil t)
           (should-not (test-niwa-publication-async--restored-mail session))))))))

(niwa-deftest niwa-session-publication-defer/async (:quiet t)
  ,test
  (test)
  :doc "quit in a queued preparation and its failure handler releases the next entry"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let (acknowledged failures successor diagnostics)
       (niwa-test--with-captured-diagnostics diagnostics
         (test-niwa-publication-async--send
          session "preparation-quit" (lambda (&rest _) (setq acknowledged t)))
         (should (niwa-session-publication-defer
                  session (lambda (_token) (signal 'quit nil))
                  (lambda (err) (push err failures) (signal 'quit nil))))
         (should (niwa-session-publication-defer
                  session (lambda (_token) (setq successor t))))
         (test-niwa-publication-async--wait (lambda () successor)))
       (should acknowledged)
       (should (equal '((quit)) failures))
       (should (string-match-p "Quit" diagnostics))
       (should-not (niwa-session-publication-busy-p session))
       (should-not (niwa-session-publication-preparation-token session)))))

  :doc "a timer cannot borrow a queued synchronous publication's held lease window"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((drain (symbol-function 'niwa-session-publication--drain))
           injected timer-fired entered blocked prepared acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-publication--drain)
                  (lambda (&rest arguments)
                    (when (and (not injected)
                               (niwa-session-publication-preparation-token session))
                      (setq injected t)
                      (should (niwa-session-publication-active-p session))
                      (should-not (niwa-session-publication-job session))
                      (run-at-time
                       0 nil
                       (lambda ()
                         (unwind-protect
                             (condition-case err
                                 (niwa-session-durability-call-with-held-lease
                                  session (lambda ()
                                            (setq entered t)
                                            (niwa-session-durability-set-unsettled-mutation session t)))
                               (user-error (setq blocked err)))
                           (setq timer-fired t))))
                      (test-niwa-publication-async--wait (lambda () timer-fired)))
                    (apply drain arguments))))
         (test-niwa-publication-async--send
          session "lease-window" (lambda (ok err) (push (list ok err) acknowledgements)))
         (should (niwa-session-publication-defer
                  session (lambda (token)
                            (niwa-session-artifacts-save session buffer nil t token)
                            (setq prepared t))))
         (test-niwa-publication-async--wait (lambda () prepared))
         (niwa-session-publication-barrier session))
       (should injected)
       (should timer-fired)
       (should blocked)
       (should-not entered)
       (should-not (niwa-session-durability-unsettled-mutation-p session))
       (should (equal '((t nil)) acknowledgements))
       (should (niwa-session-durability-set-unsettled-mutation session t))
       (should (= 1 (length (test-niwa-publication-async--restored-mail session)))))))

  :doc "a timer during preparation cannot inherit the owner's mutation-gate bypass"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((artifact (symbol-function 'niwa-session-artifacts--sidecar-artifact))
           first-entered preparing timer-fired (nested-freezes 0) acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-artifacts--sidecar-artifact)
                  (lambda (&rest arguments)
                    (when preparing (cl-incf nested-freezes))
                    (unless first-entered
                      (setq first-entered t preparing t)
                      (unwind-protect
                          (progn
                            (run-at-time
                             0 nil
                             (lambda ()
                               (test-niwa-publication-async--send
                                session "timer-second"
                                (lambda (ok err) (push (list "second" ok err) acknowledgements)))
                               (niwa-session-artifacts-save-agent-registry session buffer)
                               (setq timer-fired t)))
                            (test-niwa-publication-async--wait (lambda () timer-fired)))
                        (setq preparing nil)))
                    (apply artifact arguments))))
         (test-niwa-publication-async--send
          session "timer-first"
          (lambda (ok err) (push (list "first" ok err) acknowledgements)))
         (test-niwa-publication-async--wait (lambda () (= 2 (length acknowledgements))))
         (niwa-session-publication-barrier session))
       (should timer-fired)
       (should (= 0 nested-freezes))
       (should (equal '(("first" t nil) ("second" t nil)) (reverse acknowledgements)))
       (should (= 2 (length (test-niwa-publication-async--restored-mail session)))))))

  :doc "checkpoint, registry and latch writers preserve newly committed mail and consumption"
  (test-niwa-publication-async--interleaving nil)
  :doc "a registry save requested during tentative delivery cannot resurrect rolled-back mail"
  (test-niwa-publication-async--interleaving t)
  :doc "a latch change requested during reservation waits without erasing newly committed mail"
  (test-niwa-publication-async--interleaving nil t)
  :doc "a latch change requested during reservation cannot resurrect rolled-back mail"
  (test-niwa-publication-async--interleaving t t))

(niwa-deftest niwa-session-publication--schedule/async (:quiet t)
  ,test
  (test)
  :doc "the gate-open hook runs before the next queued preparation and a failing hook does not stop it"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let (log diagnostics)
       (let ((niwa-session-publication-gate-open-functions
              (list (lambda (owner)
                      (push (list 'hook (eq owner session)
                                  (niwa-session-publication-preparation-token owner)
                                  (niwa-session-publication-job owner)
                                  (length (niwa-session-publication-preparations owner)))
                            log))
                    (lambda (_owner) (error "Injected gate hook failure")))))
         ;; A running preparation keeps the gate closed: no hook, no start.
         (setf (niwa-session-publication-preparation-token session) '(in-flight))
         (should (niwa-session-publication-defer
                  session (lambda (_token) (push 'queued log))))
         (accept-process-output nil 0.05)
         (should-not log)
         (setf (niwa-session-publication-preparation-token session) nil)
         (niwa-test--with-captured-diagnostics diagnostics
           (niwa-session-publication--schedule session)
           (test-niwa-publication-async--wait (lambda () (memq 'queued log)))))
       ;; The hook saw the open gate with the successor still queued.
       (should (equal '((hook t nil nil 1) queued) (reverse log)))
       (should (string-match-p "Injected gate hook failure" diagnostics))
       (should-not (niwa-session-publication-busy-p session))))))

(niwa-deftest niwa-session-publication-barrier/async (:quiet t)
  ,test
  (test)
  :doc "a busy transport rejects a synchronous barrier before entering its wait loop"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let (acknowledgements)
       (test-niwa-publication-async--send
        session "busy-transport" (lambda (ok err) (push (list ok err) acknowledgements)))
       (cl-letf (((symbol-function 'niwa-transport-busy-p) (lambda (&rest _) t))
                 ((symbol-function 'accept-process-output)
                  (lambda (&rest _) (ert-fail "Barrier waited behind its active transport"))))
         (should-error (niwa-session-publication-barrier session) :type 'user-error))
       (should-not acknowledgements)
       (niwa-session-publication-barrier session)
       (should (equal '((t nil)) acknowledgements)))))

  :doc "a synchronous publication owner cannot recursively drain its own queued preparation"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let (acknowledgements)
       (setf (niwa-session-publication-active-p session) t)
       (test-niwa-publication-async--send
        session "active-owner" (lambda (ok err) (push (list ok err) acknowledgements)))
       (should-not (niwa-session-publication-job session))
       (should (niwa-session-publication-preparations session))
       (unwind-protect
           (cl-letf (((symbol-function 'accept-process-output)
                      (lambda (&rest _) (ert-fail "Barrier waited behind its synchronous owner"))))
             (should-error (niwa-session-publication-barrier session) :type 'user-error))
         (setf (niwa-session-publication-active-p session) nil))
       (niwa-session-publication-barrier session)
       (should (equal '((t nil)) acknowledgements)))))

  :doc "a barrier re-kicks an existing job stranded between admission and freeze"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let ((advance (symbol-function 'niwa-session-publication--advance-soon))
           paused acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-publication--advance-soon)
                  (lambda (job)
                    (if (eq 'freeze (niwa-session-publication--job-phase job))
                        (setq paused t)
                      (funcall advance job)))))
         (test-niwa-publication-async--send
          session "rekick" (lambda (ok err) (push (list ok err) acknowledgements)))
         (test-niwa-publication-async--wait (lambda () paused)))
       (should-not acknowledgements)
       (niwa-session-publication-barrier session)
       (should (equal '((t nil)) acknowledgements))
       (should (= 1 (length (test-niwa-publication-async--restored-mail session)))))))

  :doc "a bounded barrier times out without discarding or falsely acknowledging accepted work"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let ((admit (symbol-function 'niwa-session-durability-admit-async))
           continuation acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-durability-admit-async)
                  (lambda (owner callback)
                    (funcall admit owner
                             (lambda (ok err)
                               (setq continuation (lambda () (funcall callback ok err))))))))
         (test-niwa-publication-async--send
          session "timeout" (lambda (ok err) (push (list ok err) acknowledgements)))
         (test-niwa-publication-async--wait (lambda () continuation))
         (let ((niwa-session-publication--barrier-seconds 0))
           (should-error (niwa-session-publication-barrier session) :type 'user-error))
         (should-not acknowledgements)
         (should (niwa-session-publication-busy-p session))
         (funcall continuation)
         (test-niwa-publication-async--wait (lambda () acknowledgements)))
       (should (equal '((t nil)) acknowledgements))
       (should (= 1 (length (test-niwa-publication-async--restored-mail session)))))))

  :doc "owner epoch replacement during admission fails closed with exactly one acknowledgement"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let ((admit (symbol-function 'niwa-session-durability-admit-async))
           continuation acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-durability-admit-async)
                  (lambda (owner callback)
                    (funcall admit owner
                             (lambda (ok err)
                               (setq continuation (lambda () (funcall callback ok err))))))))
         (test-niwa-publication-async--send
          session "epoch" (lambda (ok err) (push (list ok err) acknowledgements)))
         (test-niwa-publication-async--wait (lambda () continuation))
         (niwa-session-checkpoint-seed
          session (niwa-session-artifacts-build-sidecar session (niwa-session-root-buffer session)))
         (funcall continuation)
         (test-niwa-publication-async--wait (lambda () acknowledgements)))
       (should (= 1 (length acknowledgements)))
       (should-not (caar acknowledgements))
       (should-not (test-niwa-publication-async--restored-mail session))
       (should-not (niwa-session-publication-busy-p session)))))

  :doc "expired target lease between reservation and head cannot publish tentative mail"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let ((reserve (symbol-function 'niwa-session-durability-reserve-publication-lease-async))
           continuation acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-durability-reserve-publication-lease-async)
                  (lambda (owner callback)
                    (funcall reserve owner
                             (lambda (ok err)
                               (setq continuation (lambda () (funcall callback ok err))))))))
         (test-niwa-publication-async--send
          session "expired" (lambda (ok err) (push (list ok err) acknowledgements)))
         (test-niwa-publication-async--wait (lambda () continuation))
         (let* ((directory (niwa-session-durability--lease-path (niwa-session-save-path session)))
                (lease (niwa-session-durability-lease-head directory)))
           (setf (plist-get lease :renewed-at) 1 (plist-get lease :expires-at) 2)
           (niwa-session-durability--write-generation directory lease))
         (funcall continuation)
         (test-niwa-publication-async--wait (lambda () acknowledgements)))
       (should (= 1 (length acknowledgements)))
       (should-not (caar acknowledgements))
       (should-not (test-niwa-publication-async--mail session))
       (should-not (test-niwa-publication-async--restored-mail session))))))

(defun test-niwa-publication-async--shutdown (kind)
  "Drain a running and queued delivery through the lifecycle boundary KIND."
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((admit (symbol-function 'niwa-session-durability-admit-async))
           continuation acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-durability-admit-async)
                  (lambda (owner callback)
                    (if continuation (funcall admit owner callback)
                      (funcall admit owner
                               (lambda (ok err)
                                 (setq continuation (lambda () (funcall callback ok err)))))))))
         (dolist (id '("closing-one" "closing-two"))
           (test-niwa-publication-async--send
            session id (lambda (ok err) (push (list id ok err) acknowledgements))))
         (test-niwa-publication-async--wait (lambda () continuation))
         (should-not acknowledgements)
         (run-at-time 0.01 nil continuation)
         (pcase kind
           ('buffer
            (with-current-buffer buffer
              (add-hook 'kill-buffer-query-functions #'niwa-session-persistence-allow-buffer-close-p nil t)
              (add-hook 'kill-buffer-hook #'niwa-session-persistence-release-on-kill nil t)
              (should (kill-buffer buffer))))
           ('exit
            (should (niwa-session-persistence--allow-emacs-exit-p))
            (should-not (niwa-session-persistence--stop-publications)))))
       (should (equal '(("closing-one" t nil) ("closing-two" t nil))
                      (reverse acknowledgements)))
       (should-not (niwa-session-publication-busy-p session))
       (should (niwa-session-publication-stopping-p session))
       (should (= 2 (length (test-niwa-publication-async--restored-mail session))))
       (should-error (test-niwa-publication-async--send session "too-late" #'ignore))))))

(niwa-deftest niwa-session-publication-stopping/async (:quiet t)
  ,test
  (test)
  :doc "buffer kill drains running and queued completions before releasing the lease"
  (test-niwa-publication-async--shutdown 'buffer)
  :doc "Emacs exit query and stop phase drain running and queued completions"
  (test-niwa-publication-async--shutdown 'exit))

(defun test-niwa-publication-async--unresolved (committed action &optional queued)
  "Make a head outcome unobservable, then apply recovery ACTION.
COMMITTED selects whether the real head write ran before its result was lost.
QUEUED adds a second completion while the first job is unresolved."
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((commit (symbol-function 'niwa-session-durability-commit-publication-head-async))
           (observe (symbol-function 'niwa-session-durability-observe-publication-head-async))
           (observations 0) acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-durability-commit-publication-head-async)
                  (lambda (owner head callback)
                    (if committed
                        (funcall commit owner head
                                 (lambda (ok err)
                                   (should ok) (should-not err)
                                   (funcall callback nil '(file-error "Lost head result"))))
                      (funcall callback nil '(file-error "Head write did not run")))))
                 ((symbol-function 'niwa-session-durability-observe-publication-head-async)
                  (lambda (owner callback)
                    (funcall observe owner
                             (lambda (_head _err)
                               (cl-incf observations)
                               (funcall callback nil '(file-error "Head temporarily unreadable")))))))
         (test-niwa-publication-async--send
          session "unresolved" (lambda (ok err) (push (list ok err) acknowledgements)))
         (test-niwa-publication-async--wait
          (lambda ()
            (when-let* ((job (niwa-session-publication-job session)))
              (eq 'unresolved (niwa-session-publication--job-phase job))))))
       (should (= observations 1))
       (should-not acknowledgements)
       (should (niwa-session-publication-busy-p session))
       (should-error (niwa-session-publication-barrier session) :type 'user-error)
       (should (= (if committed 1 0)
                  (length (test-niwa-publication-async--restored-mail session))))
       (when queued
         (test-niwa-publication-async--send
          session "after-unresolved" (lambda (ok err) (push (list ok err) acknowledgements)))
         (should (niwa-session-publication-preparations session)))
       (pcase action
         ('retry
          (should (equal (niwa-session-publication-retry session)
                         (niwa-session-publication session))))
         ('submit-during-retry
          ;; New work offered once the retry holds its claim is refused;
          ;; the barrier still finishes the work accepted before it.
          (let ((barrier (symbol-function 'niwa-session-publication-barrier))
                offered late refused ran)
            (cl-letf (((symbol-function 'niwa-session-publication-barrier)
                       (lambda (&rest arguments)
                         (unless offered
                           (setq offered t)
                           (test-niwa-publication-async--send
                            session "during-retry"
                            (lambda (ok err) (push (list ok err) late)))
                           (niwa-session-publication-enqueue
                            session (lambda (_token) (setq ran t))
                            (lambda (err) (setq refused err))))
                         (apply barrier arguments))))
              (should (equal (niwa-session-publication-retry session)
                             (niwa-session-publication session))))
            (test-niwa-publication-async--wait (lambda () late))
            (should (equal '(nil niwa-session-publication-pending)
                           (list (caar late) (car (cadar late)))))
            (should (eq 'niwa-session-publication-pending (car refused)))
            (should-not ran)))
        ('autosave-queued
         ;; A transcript edit deferred behind the unresolved job was accepted
         ;; before the claim: the retry's barrier finishes it under its token.
         (with-current-buffer buffer
           (goto-char (point-max))
           (insert "\nqueued edit\n"))
         (should-not (niwa-session-persistence-autosave-buffer buffer))
         (should (niwa-session-publication-preparations session))
         (niwa-session-publication-retry session)
         (test-niwa-publication-async--wait
          (lambda () (not (niwa-session-publication-busy-p session))))
         (should-not (buffer-local-value 'niwa-session--save-failed buffer))
         (should (string-match-p
                  "queued edit"
                  (niwa-session-artifacts--read-published-artifact
                   (niwa-session-publication-read (niwa-session-save-path session))
                   "segment-0001.chat.org"))))
        ('transcript-queued
         ;; A retained agent's transcript writer deferred behind the job runs
         ;; under its preparation token, the sidecar's admission included.
         (let (published failed)
           (should (niwa-session-publication-defer
                    session
                    (lambda (token)
                      (setq published
                            (niwa-session-artifacts-publish-transcript-state
                             session buffer
                             (file-name-concat (niwa-session-save-path session)
                                               "segment-9.chat.org")
                             "agent transcript" nil nil nil token)))
                    (lambda (err) (setq failed err))))
           (niwa-session-publication-retry session)
           (test-niwa-publication-async--wait
            (lambda () (not (niwa-session-publication-busy-p session))))
           (should-not failed)
           (should published)
           (should (equal "agent transcript"
                          (niwa-session-artifacts--read-published-artifact
                           (niwa-session-publication-read (niwa-session-save-path session))
                           "segment-9.chat.org")))))
        ('replaced-retry
         (let ((mail (length (test-niwa-publication-async--restored-mail session))))
           (cl-letf (((symbol-function 'niwa-execution-target--local-incarnation)
                      (lambda () "replacement-incarnation")))
             (should-error (niwa-session-publication-retry session) :type 'user-error)
             ;; Refused before the barrier could release the queued work.
             (should (eq 'unresolved (niwa-session-publication--job-phase
                                      (niwa-session-publication-job session))))
             (should (eq (and queued t)
                         (and (niwa-session-publication-preparations session) t)))
             (should (= mail (length (test-niwa-publication-async--restored-mail
                                      session))))
             ;; Replaying onto the replacement stays a deliberate request.
             (niwa-session-publication-retry session t))))
         ('abandon
          (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
            (niwa-session-publication-abandon session))))
       (test-niwa-publication-async--wait
        (lambda () (= (if queued 2 1) (length acknowledgements))))
       (when queued (should (equal '((t nil) (t nil)) acknowledgements)))
       (should (eq committed (and (caar acknowledgements) t)))
       (should-not (niwa-session-publication-busy-p session))
       (should-not (niwa-session-pending-publication session))
       (should (= (+ (if committed 1 0) (if queued 1 0))
                  (length (test-niwa-publication-async--mail session))))
       (should (= (+ (if committed 1 0) (if queued 1 0))
                  (length (test-niwa-publication-async--restored-mail session))))))))

(niwa-deftest niwa-session-publication-retry/async (:quiet t)
  ,test
  (test)
  :doc "explicit retry reconciles an unresolved committed head and completes its original ACK"
  (test-niwa-publication-async--unresolved t 'retry)
  :doc "retry succeeds when draining its queued successor advances the head again"
  (test-niwa-publication-async--unresolved t 'retry t)
  :doc "#5 work offered after the retry entered its barrier is refused; accepted work drains"
  (test-niwa-publication-async--unresolved t 'submit-during-retry t)
  :doc "r5 #4 a transcript autosave queued behind the unresolved job still commits"
  (test-niwa-publication-async--unresolved t 'autosave-queued)
  :doc "r6 #5 a retained agent transcript queued behind the unresolved job commits"
  (test-niwa-publication-async--unresolved t 'transcript-queued)
  :doc "#1 a replaced target refuses before the barrier drains queued work"
  (test-niwa-publication-async--unresolved t 'replaced-retry t))

(niwa-deftest niwa-session-publication-abandon/async (:quiet t)
  ,test
  (test)
  :doc "explicit abandonment releases an unresolved uncommitted job and fails its original ACK"
  (test-niwa-publication-async--unresolved nil 'abandon)

  :doc "abandoning retained checkpoint recovery deletes staging and permits close and exit"
  (dolist (kind '(buffer exit))
    (test-niwa-publication-async--fixture
     (lambda (session buffer)
       (let ((head (plist-get (niwa-session-publication session) :head))
             (commits 0) (observations 0) acknowledgements directories)
         (cl-letf (((symbol-function 'niwa-session-durability-commit-publication-head-async)
                    (lambda (_owner _head callback)
                      (cl-incf commits)
                      (funcall callback nil '(file-error "Head write did not run"))))
                   ((symbol-function 'niwa-session-durability-observe-publication-head-async)
                    (lambda (_owner callback)
                      (cl-incf observations)
                      (funcall callback nil '(file-error "Head temporarily unreadable")))))
           (niwa-session-publication-submit
            session
            (lambda ()
              (test-niwa-publication-async--transcript-artifacts
               session buffer "segment-9.chat.org" "Uncommitted checkpoint"))
            (lambda (ok err) (push (list ok err) acknowledgements)) nil t)
           (test-niwa-publication-async--wait
            (lambda ()
              (when-let* ((job (niwa-session-publication-job session)))
                (eq 'unresolved (niwa-session-publication--job-phase job))))))
         (should (= commits 1))
         (should (= observations 1))
         (should-not acknowledgements)
         (should (niwa-session-pending-publication session))
         (setq directories
               (mapcar (lambda (batch) (plist-get batch :directory))
                       (niwa-session-publication--job-batches
                        (niwa-session-publication-job session))))
         (should directories)
         (dolist (directory directories) (should (file-directory-p directory)))
         (with-current-buffer buffer
           (should-not (niwa-session-persistence-allow-buffer-close-p)))
         (should-not (niwa-session-persistence--allow-emacs-exit-p))
         (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
           (should (niwa-session-publication-abandon session)))
         (should (equal '((nil (error "Session publication was explicitly abandoned")))
                        acknowledgements))
         (should-not (niwa-session-pending-publication session))
         (should-not (niwa-session-publication-job session))
         (should-not (niwa-session-publication-busy-p session))
         (should-not (niwa-session-publication-active-p session))
         (should-not (niwa-session-publication-uncommitted-batches session))
         (should-not (niwa-session-publication-queue session))
         (dolist (directory directories) (should-not (file-exists-p directory)))
         (should (equal head (plist-get (niwa-session-publication session) :head)))
         (should (niwa-session-persistence--allow-emacs-exit-p))
         (with-current-buffer buffer
           (should (niwa-session-persistence-allow-buffer-close-p)))
         (pcase kind
           ('buffer
            (with-current-buffer buffer
              (add-hook 'kill-buffer-query-functions
                        #'niwa-session-persistence-allow-buffer-close-p nil t)
              (add-hook 'kill-buffer-hook #'niwa-session-persistence-release-on-kill nil t)
              (should (kill-buffer buffer))))
           ('exit (should-not (niwa-session-persistence--stop-publications))))
         (accept-process-output nil 0.05)
         (should (= 1 (length acknowledgements)))
         (should-not (niwa-session-pending-publication session)))))))

(niwa-deftest niwa-agent-control-reoffer-mail/async (:quiet t)
  ,test
  (test)
  :doc "a close veto after nested drains reoffers two suppressed wakes once in FIFO order"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((notify (symbol-function 'niwa-agent-control-notify))
           (stop (symbol-function 'niwa-session-publication-stopping))
           reasons wake-tokens acknowledgements stopping-states offers vetoed nested)
       (niwa-agent-control-wait
        session (lambda (reason)
                  (push (niwa-session-publication-preparation-token session) wake-tokens)
                  (push reason reasons)) 10000)
       (should (niwa-agent-control-root-waiting-p session))
       (cl-letf (((symbol-function 'niwa-agent-control-notify)
                  (lambda (owner key function)
                    (funcall notify owner key
                             (lambda () (push (cadr key) offers) (funcall function)))))
                 ((symbol-function 'niwa-session-publication-stopping)
                  (lambda (owner)
                    (prog1 (funcall stop owner)
                      (unless nested
                        (setq nested t)
                        (unwind-protect
                            (niwa-session-persistence--drain-temporarily owner)
                          (setq nested nil)))))))
         (dolist (id '("veto-first" "veto-second"))
           (test-niwa-publication-async--send
            session id
            (lambda (ok err)
              (push (niwa-session-publication-stopping-p session) stopping-states)
              (push (list id ok err) acknowledgements))))
         (with-current-buffer buffer
           (setq-local kill-buffer-query-functions
                       (list #'niwa-session-persistence-allow-buffer-close-p
                             (lambda () (setq vetoed t) nil)))
           (should-not (kill-buffer buffer))))
       (should vetoed)
       (should (buffer-live-p buffer))
       (should (equal '(t t) stopping-states))
       (should (equal '(("veto-first" t nil) ("veto-second" t nil))
                      (reverse acknowledgements)))
       (should-not (niwa-session-publication-stopping-p session))
       (should-not reasons)
       (should-not offers)
       (should (= 2 (length (niwa-session-mail-notifications session))))
       (let ((timer (niwa-session-mail-notification-timer session)))
         (should (timerp timer))
         (niwa-session-persistence--drain-temporarily session)
         (niwa-agent-control-reoffer-mail session)
         (should (eq timer (niwa-session-mail-notification-timer session))))
       (test-niwa-publication-async--wait (lambda () (= 2 (length offers))))
       (should (equal (mapcar (lambda (id) (secure-hash 'sha256 (concat "/root:" id)))
                             '("veto-first" "veto-second"))
                      (reverse offers)))
       (should (equal '(mailbox) reasons))
       (should (equal '(nil) wake-tokens))
       (should-not (niwa-agent-control-root-waiting-p session))
       (niwa-agent-control-reoffer-mail session)
       (accept-process-output nil 0.02)
       (should (= 2 (length offers)))
       (should (equal '(mailbox) reasons))
       (should-not (niwa-session-mail-notification-timer session))
       (should-not (niwa-session-mail-notifications session))
       (should (= 2 (length (test-niwa-publication-async--restored-mail session)))))))

  :doc "a completed close suppresses the query's deferred wake reoffer"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let (reasons acknowledgements)
       (niwa-agent-control-wait session (lambda (reason) (push reason reasons)) 10000)
       (test-niwa-publication-async--send
        session "closed-with-mail" (lambda (ok err) (push (list ok err) acknowledgements)))
       (with-current-buffer buffer
         (setq-local kill-buffer-query-functions
                     (list #'niwa-session-persistence-allow-buffer-close-p)
                     kill-buffer-hook
                     (list #'niwa-session-persistence-release-on-kill
                           #'niwa-view--on-data-killed))
         (should (kill-buffer buffer)))
       (should-not (buffer-live-p buffer))
       (should (equal '((t nil)) acknowledgements))
       (should (niwa-session-publication-stopping-p session))
       (should-not (niwa-session-mail-notifications session))
       (should-not (niwa-session-mail-notification-timer session))
       (accept-process-output nil 0.05)
       (should-not reasons)
       (should (= 1 (length (test-niwa-publication-async--restored-mail session)))))))

  :doc "an idle close query with no suppressed offers allocates no notification timer"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((timers (append timer-list timer-idle-list)))
       (with-current-buffer buffer
         (should (niwa-session-persistence-allow-buffer-close-p)))
       (should-not (niwa-session-mail-notifications session))
       (should-not (niwa-session-mail-notification-timer session))
       (should-not (seq-difference (append timer-list timer-idle-list) timers))))))

(defun test-niwa-publication-async--notification-cancel (uninstall)
  "Cancel transport with pending notifications, using full UNINSTALL if non-nil."
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let ((niwa-transport--enabled-p t)
           (admit (symbol-function 'niwa-session-durability-admit-async))
           (wake (symbol-function 'niwa-agent-control--wake))
           (admissions 0) (offers 0) continuation reasons acknowledgements)
       (niwa-agent-control-wait session (lambda (reason) (push reason reasons)) 10000)
       (cl-letf (((symbol-function 'niwa-session-durability-admit-async)
                  (lambda (owner callback)
                    (cl-incf admissions)
                    (funcall admit owner
                             (lambda (ok err)
                               (if (= admissions 1) (funcall callback ok err)
                                 (setq continuation (lambda () (funcall callback ok err))))))))
                 ((symbol-function 'niwa-agent-control--wake)
                  (lambda (&rest arguments) (cl-incf offers) (apply wake arguments))))
         (dolist (id '("cancel-notify-one" "cancel-notify-two"))
           (test-niwa-publication-async--send
            session id (lambda (ok err) (push (list id ok err) acknowledgements))))
         (test-niwa-publication-async--wait (lambda () continuation))
         ;; The first wake ran when the gate opened before the second job.
         (should (equal '(mailbox) reasons))
         (should (= offers 1))
         (should-not (niwa-session-mail-notifications session))
         ;; Reoffered while that job is in flight, it waits in the FIFO.
         (niwa-agent-control--deliver-mail
          session "/root" (car (test-niwa-publication-async--mail session)))
         (should (= 1 (length (niwa-session-mail-notifications session))))
         (should (niwa-session-mail-notification-timer session))
         (if uninstall
             (progn (niwa-uninstall) (should-not niwa-transport--enabled-p))
           (niwa-transport-cancel-pending))
         (funcall continuation)
         (test-niwa-publication-async--wait
          (lambda () (and (= 2 (length acknowledgements)) (= offers 3))))
         (accept-process-output nil 0.1)
         (should (= offers 3))
         (should (equal '(mailbox) reasons))
         (should (equal '(("cancel-notify-one" t nil) ("cancel-notify-two" t nil))
                        (reverse acknowledgements)))
         (should-not (niwa-session-publication-busy-p session))
         (should-not (niwa-session-mail-notifications session))
         (should-not (niwa-session-mail-notification-timer session))
         (should (= 2 (length (test-niwa-publication-async--restored-mail session)))))))))

(niwa-deftest niwa-agent-control--deliver-mail/async (:quiet t)
  ,test
  (test)
  :doc "a queued delivery wakes its waiter once outside the preparation token"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let (reasons wake-tokens acknowledgements)
       (niwa-agent-control-wait
        session (lambda (reason)
                  (push (niwa-session-publication-preparation-token session) wake-tokens)
                  (push reason reasons)) 10000)
       (dolist (id '("wake-first" "wake-second"))
         (test-niwa-publication-async--send
          session id (lambda (ok err) (push (list id ok err) acknowledgements))))
       (test-niwa-publication-async--wait
        (lambda () (and (= 2 (length acknowledgements)) reasons)))
       (niwa-session-publication-barrier session)
       (accept-process-output nil 0.05)
       (should (equal '(mailbox) reasons))
       (should (equal '(nil) wake-tokens))
       (should (equal '(("wake-first" t nil) ("wake-second" t nil))
                      (reverse acknowledgements)))
       (should (= 2 (length (test-niwa-publication-async--restored-mail session)))))))

  :doc "global transport cancellation cannot strand an accepted coalesced notification"
  (test-niwa-publication-async--notification-cancel nil)

  :doc "full uninstall disables transport without stranding accepted coalesced notifications"
  (with-temp-buffer
    (let ((status
           (call-process
            (expand-file-name invocation-name invocation-directory)
            nil t nil "--batch" "-Q" "--eval"
            (prin1-to-string
             `(progn
                (setq load-path ',load-path)
                (when (native-comp-available-p)
                  (startup-redirect-eln-cache (file-name-concat (getenv "HOME") ".cache" "eln")))
                (require 'niwa)
                (load ,(symbol-file 'test-niwa-publication-async--notification-cancel 'defun) nil t)
                (let (diagnostics)
                  (niwa-test--with-captured-diagnostics diagnostics
                    (test-niwa-publication-async--notification-cancel t))
                  (should (equal "niwa uninstalled successfully\n" diagnostics))))))))
      (ert-info ((buffer-string))
        (should (equal 0 status))
        (should (equal "" (buffer-string))))))

  :doc "successive busy jobs offer each notification at the next gate opening in FIFO order"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let ((admit (symbol-function 'niwa-session-durability-admit-async))
           (notify (symbol-function 'niwa-agent-control-notify))
           (wake (symbol-function 'niwa-agent-control--wake))
           (admissions 0) continuation delivering offers acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-durability-admit-async)
                  (lambda (owner callback)
                    (cl-incf admissions)
                    (funcall admit owner
                             (lambda (ok err)
                               (if (= admissions 1) (funcall callback ok err)
                                 (setq continuation (lambda () (funcall callback ok err))))))))
                 ((symbol-function 'niwa-agent-control-notify)
                  (lambda (owner key function)
                    (funcall notify owner key
                             (lambda ()
                               (let ((previous delivering))
                                 (setq delivering (cadr key))
                                 (unwind-protect (funcall function)
                                   (setq delivering previous)))))))
                 ((symbol-function 'niwa-agent-control--wake)
                  (lambda (&rest arguments)
                    ;; Queued successors may wait, but nothing runs in flight.
                    (should-not (niwa-session-publication-preparation-token session))
                    (should-not (niwa-session-publication-job session))
                    (should-not (niwa-session-publication-active-p session))
                    (push delivering offers)
                    (apply wake arguments))))
         (dolist (id '("fifo-one" "fifo-two" "fifo-three"))
           (test-niwa-publication-async--send
            session id (lambda (ok err) (push (list id ok err) acknowledgements))))
         (dotimes (stage 2)
           ;; The next job is held in admission, so the queue stayed busy
           ;; throughout; the earlier notification still ran when the gate
           ;; opened, before that job started.
           (test-niwa-publication-async--wait (lambda () continuation))
           (should (= (1+ stage) (length acknowledgements)))
           (should (= (1+ stage) (length offers)))
           (should-not (niwa-session-mail-notifications session))
           (should-not (niwa-session-mail-notification-timer session))
           (let ((resume continuation))
             (setq continuation nil)
             (funcall resume)))
         (test-niwa-publication-async--wait (lambda () (= 3 (length offers))))
         (accept-process-output nil 0.05)
         (should (equal (mapcar (lambda (id) (secure-hash 'sha256 (concat "/root:" id)))
                               '("fifo-one" "fifo-two" "fifo-three"))
                        (reverse offers)))
         (should (equal '(("fifo-one" t nil) ("fifo-two" t nil) ("fifo-three" t nil))
                        (reverse acknowledgements)))
         (should-not (niwa-session-mail-notifications session))
         (should-not (niwa-session-mail-notification-timer session))
         (should-not (niwa-session-publication-busy-p session))
         (should (= 3 (length (test-niwa-publication-async--restored-mail session)))))))))

(niwa-deftest niwa-session-publication--job-complete/finishing (:quiet t)
  ,test
  (test)
  :doc "yielding acknowledgement and cleanup keep wakes and successors outside finalization"
  (dolist (phase '(ack cleanup))
    (dolist (cancel '(nil t))
      (test-niwa-publication-async--fixture
       (lambda (session _buffer)
         (let ((complete (symbol-function 'niwa-session-publication--job-complete))
               (deliver (symbol-function 'niwa-agent-control--deliver-mail))
               (delete (symbol-function 'niwa-session-publication--delete-batches))
               finishing injected yielded observations acknowledgements premature-gates diagnostics)
           (let ((niwa-session-publication-gate-open-functions
                  (cons (lambda (_session) (when finishing (push t premature-gates)))
                        niwa-session-publication-gate-open-functions)))
             (cl-labels
                 ((yield-once ()
                    (when (and (not injected)
                               (niwa-session-publication-preparations session))
                      (setq injected t)
                      ;; Force both dispatch paths due now, then wait until a
                      ;; later timer ran.  No wall-clock delay is the oracle.
                      (cancel-timer (niwa-session-mail-notification-timer session))
                      (setf (niwa-session-mail-notification-timer session)
                            (run-at-time 0 nil #'niwa-agent-control--flush-notifications session))
                      (niwa-session-publication--schedule session)
                      (run-at-time 0 nil (lambda () (setq yielded t)))
                      (test-niwa-publication-async--wait (lambda () yielded))
                      (when cancel (signal 'quit nil)))))
               (niwa-test--with-captured-diagnostics diagnostics
                 (cl-letf (((symbol-function 'niwa-session-publication--job-complete)
                            (lambda (&rest args)
                              (let ((previous finishing))
                                (setq finishing t)
                                (unwind-protect (apply complete args)
                                  (setq finishing previous)))))
                           ((symbol-function 'niwa-agent-control--deliver-mail)
                            (lambda (&rest args)
                              (prog1 (apply deliver args)
                                (when (eq phase 'ack) (yield-once)))))
                           ((symbol-function 'niwa-session-publication--delete-batches)
                            (lambda (&rest args)
                              (when (eq phase 'cleanup) (yield-once))
                              (apply delete args))))
                   (niwa-agent-control-wait
                    session
                    (lambda (reason)
                      (push (list reason finishing
                                  (length (niwa-session-publication-preparations session)))
                            observations)) 10000)
                   (dolist (id '("finish-first" "finish-second"))
                     (test-niwa-publication-async--send
                      session id (lambda (ok err) (push (list ok err) acknowledgements))))
                   (test-niwa-publication-async--wait
                    (lambda () (and (= 2 (length acknowledgements)) observations)))))))
           (should injected)
           (should yielded)
           (should-not premature-gates)
           (should (equal '((mailbox nil 1)) observations))
           (should (equal '((t nil) (t nil)) acknowledgements))
           (should (= 2 (length (test-niwa-publication-async--restored-mail session))))
           (should-not (niwa-session-publication-finishing-p session))
           (should-not (niwa-session-publication-busy-p session))
           (if cancel
               (should (string-match-p
                        (if (eq phase 'ack)
                            "Publication acknowledgement failed: Quit"
                          "Session publication cleanup failed: Quit") diagnostics))
             (should (equal "" diagnostics))))))))

  :doc "an acknowledgement's first successor queues until finalization returns"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let ((complete (symbol-function 'niwa-session-publication--job-complete))
           (admit (symbol-function 'niwa-session-durability-admit-async))
           finishing premature-admissions queued yielded acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-publication--job-complete)
                  (lambda (&rest args)
                    (let ((previous finishing))
                      (setq finishing t)
                      (unwind-protect (apply complete args)
                        (setq finishing previous)))))
                 ((symbol-function 'niwa-session-durability-admit-async)
                  (lambda (&rest args)
                    (when finishing (push t premature-admissions))
                    (apply admit args))))
         (test-niwa-publication-async--send
          session "ack-parent"
          (lambda (ok err)
            (push (list ok err) acknowledgements)
            (test-niwa-publication-async--send
             session "ack-child" (lambda (success error) (push (list success error) acknowledgements)))
            (setq queued (and (not (niwa-session-publication-job session))
                              (= 1 (length (niwa-session-publication-preparations session)))))
            (run-at-time 0 nil (lambda () (setq yielded t)))
            (test-niwa-publication-async--wait (lambda () yielded))))
         (test-niwa-publication-async--wait (lambda () (= 2 (length acknowledgements)))))
       (should queued)
       (should yielded)
       (should-not premature-admissions)
       (should (equal '((t nil) (t nil)) acknowledgements))
       (should-not (niwa-session-publication-finishing-p session))
       (should-not (niwa-session-publication-busy-p session))
       (should (= 2 (length (test-niwa-publication-async--restored-mail session))))))))

(niwa-deftest niwa-agent-control--notification-blocked-p/async (:quiet t)
  ,test
  (test)
  :doc "notification admission respects both synchronous ownership and transport activity"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (should-not (niwa-agent-control--notification-blocked-p session))
     (setf (niwa-session-publication-active-p session) t)
     (should (niwa-agent-control--notification-blocked-p session))
     (setf (niwa-session-publication-active-p session) nil)
     (cl-letf (((symbol-function 'niwa-transport-busy-p) (lambda (_) t)))
       (should (niwa-agent-control--notification-blocked-p session)))
     (should-not (niwa-agent-control--notification-blocked-p session))))
  :doc "work in flight blocks notifications but queued preparations alone do not"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (unwind-protect
         (progn
           (setf (niwa-session-publication-preparations session)
                 (list (cons #'ignore nil)))
           (should (niwa-session-publication-busy-p session))
           (should-not (niwa-agent-control--notification-blocked-p session))
           (setf (niwa-session-publication-preparation-token session) '(running))
           (should (niwa-agent-control--notification-blocked-p session)))
       (setf (niwa-session-publication-preparation-token session) nil
             (niwa-session-publication-preparations session) nil)))))

(niwa-deftest niwa-agent-control--queue-notification/async (:quiet t)
  ,test
  (test)
  :doc "duplicate keys coalesce without replacing the original FIFO callback or timer"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let (offers)
       (niwa-agent-control--queue-notification session 'first (lambda () (push 'first offers)))
       (let ((timer (niwa-session-mail-notification-timer session)))
         (niwa-agent-control--queue-notification session 'first (lambda () (push 'duplicate offers)))
         (niwa-agent-control--queue-notification session 'second (lambda () (push 'second offers)))
         (should (eq timer (niwa-session-mail-notification-timer session))))
       (should (= 2 (length (niwa-session-mail-notifications session))))
       (test-niwa-publication-async--wait (lambda () (= 2 (length offers))))
       (should (equal '(first second) (reverse offers)))
       (should-not (niwa-session-mail-notification-timer session))
       (should-not (niwa-session-mail-notification-delay session))))))

(niwa-deftest niwa-agent-control--flush-notifications/async (:quiet t)
  ,test
  (test)
  :doc "a temporary stop retains deferred wake offers without a timer until reoffered"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let (offered)
       (niwa-agent-control--queue-notification session 'stopped (lambda () (setq offered t)))
       (setf (niwa-session-publication-stopping-p session) t)
       (test-niwa-publication-async--wait
        (lambda () (not (niwa-session-mail-notification-timer session))))
       (should-not offered)
       (should (= 1 (length (niwa-session-mail-notifications session))))
       (setf (niwa-session-publication-stopping-p session) nil)
       (niwa-agent-control-reoffer-mail session)
       (should-not offered)
       (test-niwa-publication-async--wait (lambda () offered))
       (should-not (niwa-session-mail-notifications session)))))

  :doc "a notification timer cannot inherit another transaction's dynamically bound authority"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let (inherited)
       (niwa-agent-control--queue-notification
        session 'authority
        (lambda ()
          (setq inherited
                (list niwa-session-durability--transaction-clock
                      niwa-session-durability--commit-riders
                      niwa-session-durability--final-commit
                      niwa-session-durability-async-process-function
                      niwa-session-recovery--mutation-cache))))
       (let ((niwa-session-durability--transaction-clock '(sentinel))
             (niwa-session-durability--commit-riders '(sentinel))
             (niwa-session-durability--final-commit 'sentinel)
             (niwa-session-durability-async-process-function #'ignore)
             (niwa-session-recovery--mutation-cache '(sentinel)))
         (test-niwa-publication-async--wait (lambda () inherited)))
       (should (equal '(nil nil nil nil nil) inherited))))))

(niwa-deftest niwa-agent-control--cancel-notifications/async (:quiet t)
  ,test
  (test)
  :doc "teardown cancels the owned timer and clears every notification slot"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let (offered)
       (niwa-agent-control--queue-notification session 'cancelled (lambda () (setq offered t)))
       (let ((timer (niwa-session-mail-notification-timer session)))
         (niwa-agent-control-teardown-session session)
         (should-not (memq timer timer-list)))
       (accept-process-output nil 0.1)
       (should-not offered)
       (should-not (niwa-session-mail-notifications session))
       (should-not (niwa-session-mail-notification-timer session))
       (should-not (niwa-session-mail-notification-delay session))))))

(niwa-deftest niwa-session-publication-busy-p/async (:quiet t)
  ,test
  (test)
  :doc "accepted jobs stay busy until their acknowledgements settle"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let (acknowledged)
       (should-not (niwa-session-publication-busy-p session))
       (test-niwa-publication-async--send
        session "busy" (lambda (ok err) (should ok) (should-not err) (setq acknowledged t)))
       (should (niwa-session-publication-busy-p session))
       (test-niwa-publication-async--wait (lambda () acknowledged))
       (should-not (niwa-session-publication-busy-p session))))))

(niwa-deftest niwa-session-publication-async-eligible-p/async (:quiet t)
  ,test
  (test)
  :doc "only warm local portable sessions with a live root are eligible"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (should (niwa-session-publication-async-eligible-p session))
     (let ((path (niwa-session-save-path session))
           (root (niwa-session-root-buffer session))
           (publication (niwa-session-publication session)))
       (unwind-protect
           (progn
             (setf (niwa-session-save-path session) "/ssh:uncontacted.invalid:/session/")
             (should-not (niwa-session-publication-async-eligible-p session))
             (setf (niwa-session-save-path session) path
                   (niwa-session-publication session) nil)
             (should-not (niwa-session-publication-async-eligible-p session))
             (setf (niwa-session-publication session) publication
                   (niwa-session-root-buffer session) nil)
             (should-not (niwa-session-publication-async-eligible-p session))
             (setf (niwa-session-root-buffer session) root
                   (niwa-session-publication-stopping-p session) t)
             (should-not (niwa-session-publication-async-eligible-p session)))
         (setf (niwa-session-save-path session) path
               (niwa-session-root-buffer session) root
               (niwa-session-publication session) publication
               (niwa-session-publication-stopping-p session) nil))))))

(niwa-deftest niwa-session-publication--write-diagnostics/async (:quiet t)
  ,test
  (test)
  :doc "exit drain persists an append queued behind an in-flight append and empties the backlog"
  (test-niwa-publication-async--fixture
   (lambda (session _buffer)
     (let ((path (file-name-concat (niwa-session-save-path session) "exit-diagnostics.log"))
           (niwa-session-publication--diagnostic-backlog (make-hash-table :test #'eq))
           (niwa-session-control-fs--async-jobs nil)
           (niwa-session-control-fs--async-wait nil))
       (niwa-session-publication--write-diagnostics
        session (list (cons path "first\n")))
       ;; No event-loop opportunity has occurred: the first program has not
       ;; delivered, so its successor must join the backlog, not start I/O.
       (should niwa-session-control-fs--async-jobs)
       (should (car (gethash session niwa-session-publication--diagnostic-backlog)))
       (niwa-session-publication--write-diagnostics
        session (list (cons path "second\n")))
       (should (equal (list (cons path "second\n"))
                      (cdr (gethash session niwa-session-publication--diagnostic-backlog))))
       (should (niwa-session-publication-diagnostic-backlog-p session))
       (let ((niwa-session-control-fs--async-wait t))
         (niwa-session-publication--write-diagnostics session nil))
       ;; Assert immediately after the exit flush, without a later save or
       ;; explicit wait that could conceal a stranded append.
       (should-not niwa-session-control-fs--async-jobs)
       (should-not (car (gethash session niwa-session-publication--diagnostic-backlog)))
       (should-not (niwa-session-publication-diagnostic-backlog-p session))
       (should (equal "first\nsecond\n"
                      (with-temp-buffer
                        (insert-file-contents path)
                        (buffer-string))))))))

(defun test-niwa-publication-async--staged-submit
    (session buffer select &optional logical content retain)
  "Submit LOGICAL's CONTENT through SESSION with SELECT; return the ack list."
  (let (acknowledgements)
    (niwa-session-publication-submit
     session
     (lambda ()
       (test-niwa-publication-async--transcript-artifacts
        session buffer (or logical "segment-8.chat.org") (or content "Staged text")))
     (lambda (ok err) (push (list ok err) acknowledgements))
     nil retain select)
    (test-niwa-publication-async--wait (lambda () acknowledgements))
    acknowledgements))

(niwa-deftest niwa-session-publication--write-staged-content ()
  ,test
  (test)
  :doc "writes exactly the encoded bytes for Unicode, codings, raw and unibyte content"
  (let ((file (make-temp-file "niwa-staged-write-"))
        (annotated nil))
    (unwind-protect
        (cl-letf (((default-value 'write-region-annotate-functions)
                   (list (lambda (&rest _) (setq annotated t) nil))))
          (dolist (spec `(("λ ünï \U0001F600\nline" utf-8-unix)
                          ("one\ntwo\n" utf-8-dos)
                          (,(string-to-multibyte "raw\200\377") utf-8-unix)
                          (,(unibyte-string 0 1 128 255 10) nil)))
            (let ((content (car spec)) (coding (cadr spec)))
              (with-temp-buffer
                (setq-local buffer-file-coding-system 'iso-8859-1)
                (insert "live buffer text")
                (let ((before (buffer-string)) (point (point)))
                  (niwa-session-publication--write-staged-content
                   file content coding)
                  (should (equal before (buffer-string)))
                  (should (= point (point)))))
              (should (equal (if (multibyte-string-p content)
                                 (encode-coding-string content (or coding 'utf-8-unix))
                               content)
                             (with-temp-buffer
                               (set-buffer-multibyte nil)
                               (insert-file-contents-literally file)
                               (buffer-string))))))
          (should-not annotated))
      (delete-file file))))

(niwa-deftest niwa-session-publication--valid-digest-p ()
  ,test
  (test)
  :doc "accepts only lowercase 64-character hexadecimal digests"
  (should (niwa-session-publication--valid-digest-p (secure-hash 'sha256 "x")))
  (dolist (bad (list nil 1 "" (make-string 64 ?A) (make-string 63 ?a)
                     (make-string 65 ?a) (concat (make-string 63 ?a) "g")
                     (concat (make-string 64 ?a) "\n")))
    (should-not (niwa-session-publication--valid-digest-p bad))))

(niwa-deftest niwa-session-publication--require-digests ()
  ,test
  (test)
  :doc "demands a valid digest on every written artifact and ignores deletions"
  (let ((digest (secure-hash 'sha256 "x")))
    (should-not (niwa-session-publication--require-digests
                 (list (list :logical "a" :source-sha256 digest)
                       (list :logical "b" :delete t))))
    (dolist (bad (list (list :logical "a")
                       (list :logical "a" :source-sha256 "short")))
      (should-error (niwa-session-publication--require-digests (list bad))))))

(niwa-deftest niwa-session-publication--job-digest (:quiet t)
  ,test
  (test)
  :doc "hashes staged files with the real control program and never on the main thread"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let (acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-publication--files-sha256)
                  (lambda (&rest _) (error "Main-thread hash")))
                 ((symbol-function 'niwa-session-publication--file-sha256)
                  (lambda (&rest _) (error "Main-thread hash")))
                 ((symbol-function 'niwa-session-publication--generation-digests)
                  (lambda (&rest _) (error "Main-thread hash"))))
         (setq acknowledgements
               (test-niwa-publication-async--staged-submit
                session buffer nil "segment-9.chat.org" "λ digest me")))
       (should (equal '((t nil)) acknowledgements))
       (should (equal (encode-coding-string "λ digest me" 'utf-8-unix)
                      (niwa-session-artifacts-read-artifact
                       session "segment-9.chat.org" t))))))

  :doc "fails the job and rolls back on a failed, missing or malformed result"
  (dolist (outcome (list (lambda (_ops callback &optional _scope)
                           (funcall callback nil '(file-error "Injected hash failure")) nil)
                         (lambda (_ops callback &optional _scope) (funcall callback nil nil) nil)
                         (lambda (ops callback &optional _scope)
                           (funcall callback
                                    (mapcar (lambda (_) (list :status 'ok :value (list :sha256 "bad")))
                                            ops)
                                    nil)
                           nil)
                         (lambda (ops callback &optional _scope)
                           (funcall callback
                                    (mapcar (lambda (_) (list :status 'failed)) ops) nil)
                           nil)))
    (test-niwa-publication-async--fixture
     (lambda (session buffer)
       (let ((head (plist-get (niwa-session-publication session) :head)))
         (cl-letf (((symbol-function 'niwa-session-control-fs-run-program-async)
                    outcome))
           (let ((acknowledgements
                  (test-niwa-publication-async--staged-submit
                   session buffer nil "segment-9.chat.org" "never published")))
             (should-not (caar acknowledgements))
             (should (cadar acknowledgements))))
         (should (equal head (plist-get (niwa-session-publication session) :head)))
         (should-not (niwa-session-publication-busy-p session))))))
  :doc "hashes undigested sources of retained earlier batches with the same program"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let* ((save-path (niwa-session-save-path session))
            (retained (niwa-session-publication--stage-artifacts
                       session
                       (list (list :path (file-name-concat save-path "segment-6.chat.org")
                                   :content "λ retained"))))
            (hashed nil))
       (should-not (plist-get (car (plist-get retained :artifacts)) :source-sha256))
       (niwa-session-publication--retain-uncommitted-batch session retained)
       (cl-letf* ((orig (symbol-function 'niwa-session-control-fs-run-program-async))
                  ((symbol-function 'niwa-session-control-fs-run-program-async)
                   (lambda (operations callback &optional scope)
                     (setq hashed (append hashed
                                          (mapcar (lambda (op) (plist-get op :path))
                                                  operations)))
                     (funcall orig operations callback scope))))
         (should (equal '((t nil))
                        (test-niwa-publication-async--staged-submit
                         session buffer nil "segment-5.chat.org" "new"))))
       (should (cl-some (lambda (path) (string-match-p "niwa-publication-" path)) hashed))
       ;; Retained and new sources both went through the one program.
       (should (>= (length hashed) 2))
       (should (equal (encode-coding-string "λ retained" 'utf-8-unix)
                      (niwa-session-artifacts-read-artifact
                       session "segment-6.chat.org" t)))
       (should (equal "new" (niwa-session-artifacts-read-artifact
                             session "segment-5.chat.org" t))))))

  :doc "a live root edit during the digest cannot change the frozen published bytes"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((orig (symbol-function 'niwa-session-control-fs-run-program-async))
           edited)
       (cl-letf (((symbol-function 'niwa-session-control-fs-run-program-async)
                  (lambda (operations callback &optional scope)
                    (unless edited
                      (setq edited t)
                      (with-current-buffer buffer
                        (goto-char (point-max))
                        (insert "LIVE EDIT DURING DIGEST")))
                    (funcall orig operations callback scope))))
         (should (equal '((t nil))
                        (test-niwa-publication-async--staged-submit
                         session buffer nil "segment-4.chat.org" "frozen text"))))
       (should edited)
       (should (equal "frozen text"
                      (niwa-session-artifacts-read-artifact
                       session "segment-4.chat.org" t)))
       (with-current-buffer buffer
         (should (string-match-p "LIVE EDIT DURING DIGEST" (buffer-string))))))))

(niwa-deftest niwa-session-publication--job-select (:quiet t)
  ,test
  (test)
  :doc "a nil selector is a clean no-op that commits nothing and leaves no staging"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((head (plist-get (niwa-session-publication session) :head))
           directories)
       (cl-letf* ((orig (symbol-function 'niwa-session-publication--stage-artifacts))
                  ((symbol-function 'niwa-session-publication--stage-artifacts)
                   (lambda (&rest args)
                     (let ((batch (apply orig args)))
                       (push (plist-get batch :directory) directories)
                       batch))))
         (should (equal '((t nil))
                        (test-niwa-publication-async--staged-submit
                         session buffer (lambda (_batch) nil)))))
       (should (equal head (plist-get (niwa-session-publication session) :head)))
       (should directories)
       (dolist (directory directories) (should-not (file-exists-p directory)))
       (should-not (niwa-session-publication-busy-p session)))))

  :doc "the selector sees digests, its batch alone is published and the original is cleaned"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let (seen original-directory)
       (should (equal
                '((t nil))
                (test-niwa-publication-async--staged-submit
                 session buffer
                 (lambda (batch)
                   (setq seen (mapcar (lambda (artifact) (plist-get artifact :source-sha256))
                                      (plist-get batch :artifacts))
                         original-directory (plist-get batch :directory))
                   (let ((copy (copy-sequence batch)))
                     (setf (plist-get copy :artifacts)
                           (cl-remove-if
                            (lambda (artifact)
                              (equal (plist-get artifact :logical) "notes/deep/extra.txt"))
                            (plist-get batch :artifacts)))
                     copy))
                 "segment-7.chat.org" "kept")))
       (should (cl-every #'niwa-session-publication--valid-digest-p seen))
       (should-not (file-exists-p original-directory))
       (should (equal "kept" (niwa-session-artifacts-read-artifact
                              session "segment-7.chat.org" t)))
       (should-not (niwa-session-artifacts-artifact-present-p
                    session "notes/deep/extra.txt" t)))))

  :doc "a selected batch without a valid digest fails before anything is reserved"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((head (plist-get (niwa-session-publication session) :head))
           reserved)
       (cl-letf (((symbol-function 'niwa-session-durability-reserve-publication-lease-async)
                  (lambda (&rest _) (setq reserved t))))
         ;; The same batch comes back, but its commit marker was pruned.
         (let ((acknowledgements
                (test-niwa-publication-async--staged-submit
                 session buffer
                 (lambda (batch)
                   (setf (plist-get batch :artifacts)
                         (cl-remove-if (lambda (artifact) (plist-get artifact :commit-marker))
                                       (plist-get batch :artifacts)))
                   batch))))
           (should-not (caar acknowledgements))
           (should (cadar acknowledgements))))
       (should-not reserved)
       (should (equal head (plist-get (niwa-session-publication session) :head))))))

  :doc "a selected batch without a valid digest fails before anything is reserved"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((head (plist-get (niwa-session-publication session) :head))
           reserved)
       (cl-letf (((symbol-function 'niwa-session-durability-reserve-publication-lease-async)
                  (lambda (&rest _) (setq reserved t))))
         (let ((acknowledgements
                (test-niwa-publication-async--staged-submit
                 session buffer
                 (lambda (batch)
                   (let ((copy (copy-sequence batch)))
                     (setf (plist-get copy :artifacts)
                           (mapcar (lambda (artifact)
                                     (let ((a (copy-sequence artifact)))
                                       (setf (plist-get a :source-sha256) "forged")
                                       a))
                                   (plist-get batch :artifacts)))
                     copy)))))
           (should-not (caar acknowledgements))
           (should (cadar acknowledgements))))
       (should-not reserved)
       (should (equal head (plist-get (niwa-session-publication session) :head))))))
  :doc "a nil selector is refused while retained recovery is pending and keeps it"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let* ((save-path (niwa-session-save-path session))
            (retained (niwa-session-publication--stage-artifacts
                       session
                       (list (list :path (file-name-concat save-path "segment-3.chat.org")
                                   :content "retained recovery"))))
            (head (plist-get (niwa-session-publication session) :head)))
       (niwa-session-publication--retain-uncommitted-batch session retained)
       (let ((acknowledgements
              (test-niwa-publication-async--staged-submit
               session buffer (lambda (_batch) nil))))
         (should-not (caar acknowledgements))
         (should (cadar acknowledgements)))
       (should (equal head (plist-get (niwa-session-publication session) :head)))
       (should (= 1 (length (niwa-session-publication-uncommitted-batches session))))
       (should (file-exists-p (plist-get retained :directory)))
       (should-not (niwa-session-publication-busy-p session)))))
)

(niwa-deftest niwa-session-publication-submit/warm-admission (:quiet t)
  ,test
  (test)
  :doc "a real warm admission decline reaches the acknowledgement with its cause"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let* ((directory (niwa-session-save-path session))
            (head (plist-get (niwa-session-publication-read directory) :head))
            (lease (copy-sequence (niwa-session-lease session)))
            (admit (symbol-function 'niwa-session-durability-admit-async))
            admissions acknowledgements)
       ;; A recovery marker root on the target: the warm program observes it.
       (make-directory (file-name-concat directory ".recovery") t)
       ;; Record the real admission's answer; its behaviour is unchanged.
       (cl-letf (((symbol-function 'niwa-session-durability-admit-async)
                  (lambda (owner callback)
                    (funcall admit owner
                             (lambda (ok error)
                               (push (list ok error) admissions)
                               (funcall callback ok error))))))
         (niwa-session-publication-submit
          session
          (lambda ()
            (test-niwa-publication-async--transcript-artifacts
             session buffer "segment-9.chat.org" "declined transcript"))
          (lambda (ok error) (push (list ok error) acknowledgements)))
         (test-niwa-publication-async--wait (lambda () acknowledgements)))
       (should (= 1 (length admissions)))
       (should-not (caar admissions))
       (should (= 1 (length acknowledgements)))
       (should-not (caar acknowledgements))
       (should (eq 'user-error (car (cadar acknowledgements))))
       (should (equal "Portable session has a pending recovery marker"
                      (error-message-string (cadar acknowledgements))))
       (should (equal head (plist-get (niwa-session-publication-read directory) :head)))
       (should (equal lease (niwa-session-lease session)))
       (should-not (niwa-session-artifacts-artifact-present-p
                    session "segment-9.chat.org" t))
       (should-not (niwa-session-publication-busy-p session))))))

(niwa-deftest niwa-session-publication-submit/lease-update-decline (:quiet t)
  ,test
  (test)
  :doc "a real lease-update decline reaches the acknowledgement with its cause"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let* ((directory (niwa-session-save-path session))
            (reserve (symbol-function
                      'niwa-session-durability-reserve-publication-lease-async))
            acknowledgements)
       ;; Another client takes the bound generation after admission, before
       ;; the reservation reads it.
       (cl-letf (((symbol-function
                   'niwa-session-durability-reserve-publication-lease-async)
                  (lambda (owner callback)
                    (let* ((lease (niwa-session-lease owner))
                           (niwa-session-durability--client-id
                            (make-string 64 ?b)))
                      (niwa-session-durability--write-plist
                       (niwa-session-durability-record-generation-path
                        (niwa-session-durability--lease-path directory)
                        (plist-get lease :generation))
                       (niwa-session-durability-lease-record
                        "*thief*" (plist-get lease :generation) 'active nil nil
                        (plist-get lease :renewed-at))))
                    (funcall reserve owner callback))))
         (niwa-session-publication-submit
          session
          (lambda ()
            (test-niwa-publication-async--transcript-artifacts
             session buffer "segment-9.chat.org" "declined transcript"))
          (lambda (ok error) (push (list ok error) acknowledgements)))
         (test-niwa-publication-async--wait (lambda () acknowledgements)))
       (should-not (caar acknowledgements))
       (should (equal "Portable session lease belongs to another client"
                      (error-message-string (cadar acknowledgements))))
       (should (eq 'user-error (car (cadar acknowledgements))))
       (should-not (niwa-session-publication-busy-p session))))))

(defun test-niwa-publication-async--lapsed-head (mode)
  "Lapse the head commit's deadline once while its generation is written.
The first program proving `before-time' receives a deadline the target clock
already passed, as when the program waited for a busy transport for longer
than the commit's lease window.  MODE `thief' lets another client then hold
the publishing generation; `twice' lapses the recommit too, with the owner's
bytes unchanged.  Return (ACKNOWLEDGEMENTS LAPSES FRESH), FRESH non-nil
when the first program after the lapse read the target clock again."
  (let ((thief (eq mode 'thief))
        result)
    (test-niwa-publication-async--fixture
     (lambda (session buffer)
       (let* ((directory (niwa-session-save-path session))
              (head (plist-get (niwa-session-publication-read directory) :head))
              (run (symbol-function 'niwa-session-control-fs-run-program-async))
              (lapses 0) (fresh 'unset) acknowledgements)
         (cl-letf (((symbol-function 'niwa-session-control-fs-run-program-async)
                    (lambda (operations &rest rest)
                      (when (and (> lapses 0) (eq fresh 'unset))
                        ;; The first program after a lapse must read the clock.
                        (setq fresh (and (seq-find (lambda (op)
                                                     (eq 'target-time (plist-get op :op)))
                                                   operations)
                                         t)))
                      (when (and (or (zerop lapses) (eq mode 'twice))
                                 (assq 'before-time
                                       (mapcar (lambda (op) (cons (plist-get op :op) op))
                                               operations)))
                        (cl-incf lapses)
                        (setq operations
                              (mapcar (lambda (op)
                                        (if (eq 'before-time (plist-get op :op))
                                            (plist-put (copy-sequence op) :content "1")
                                          op))
                                      operations))
                        (when thief
                          (let* ((lease (niwa-session-lease session))
                                 (niwa-session-durability--client-id
                                  (make-string 64 ?b)))
                            (niwa-session-durability--write-plist
                             (niwa-session-durability-record-generation-path
                              (niwa-session-durability--lease-path directory)
                              (plist-get lease :generation))
                             (niwa-session-durability-lease-record
                              "*thief*" (plist-get lease :generation) 'publishing
                              (plist-get lease :publication-head) nil
                              (plist-get lease :renewed-at))))))
                      (apply run operations rest))))
           ;; Retained like an automatic checkpoint's frozen work.
           (niwa-session-publication-submit
            session
            (lambda ()
              (test-niwa-publication-async--transcript-artifacts
               session buffer "segment-9.chat.org" "lapsed transcript"))
            (lambda (ok error) (push (list ok error) acknowledgements))
            nil t)
           (test-niwa-publication-async--wait (lambda () acknowledgements)))
         (setq result (list acknowledgements lapses fresh))
         (if mode
             (progn
               (should (equal head (plist-get (niwa-session-publication-read directory)
                                              :head)))
               ;; A refused recommit keeps the frozen work for recovery.
               (should (niwa-session-pending-publication session))
               (niwa-session-publication-clear-transient session))
           (should-not (niwa-session-pending-publication session))
           (should-not (equal head (plist-get (niwa-session-publication-read directory)
                                              :head)))
           (should (niwa-session-artifacts-artifact-present-p
                    session "segment-9.chat.org" t))
           (should (eq 'active (plist-get (niwa-session-lease session) :status)))))))
    result))

(niwa-deftest niwa-session-publication--job-generation/lapsed-deadline (:quiet t)
  ,test
  (test)
  :doc "a deadline lapsed while the generation was written commits its head afresh"
  (pcase-let ((`(,acks ,lapses ,fresh) (test-niwa-publication-async--lapsed-head nil)))
    (should (= 1 lapses))
    (should (eq t fresh))
    (should (equal '((t nil)) acks)))
  :doc "a foreign holder after the lapse still refuses the head commit"
  (pcase-let ((`(,acks ,lapses ,_) (test-niwa-publication-async--lapsed-head 'thief)))
    (should (= 1 lapses))
    (should (= 1 (length acks)))
    (should-not (caar acks)))
  :doc "a recommit whose own deadline lapses leaves the old head authoritative"
  (pcase-let ((`(,acks ,lapses ,_) (test-niwa-publication-async--lapsed-head 'twice)))
    (should (= 2 lapses))
    (should (= 1 (length acks)))
    (should-not (caar acks))))

(defun test-niwa-publication-async--lapsed-sync (always)
  "Publish a checkpoint synchronously while its deadline lapses once or ALWAYS.
Return (LAPSES FRESH), FRESH non-nil when the first program after the lapse
read the target clock again; assert the head outcome."
  (let (lapses)
    (test-niwa-publication-async--fixture
     (lambda (session buffer)
       (let* ((directory (niwa-session-save-path session))
              (head (plist-get (niwa-session-publication-read directory) :head))
              (run (symbol-function 'niwa-session-control-fs-run-program))
              (count 0) (fresh 'unset))
         (cl-letf (((symbol-function 'niwa-session-control-fs-run-program)
                    (lambda (operations &rest rest)
                      (when (and (> count 0) (eq fresh 'unset))
                        ;; The first program after a lapse must read the clock.
                        (setq fresh (and (seq-find (lambda (op)
                                                     (eq 'target-time (plist-get op :op)))
                                                   operations)
                                         t)))
                      (when (and (or always (zerop count))
                                 (seq-find (lambda (op) (eq 'before-time (plist-get op :op)))
                                           operations))
                        (cl-incf count)
                        (setq operations
                              (mapcar (lambda (op)
                                        (if (eq 'before-time (plist-get op :op))
                                            (plist-put (copy-sequence op) :content "1")
                                          op))
                                      operations)))
                      (apply run operations rest))))
           (let ((artifacts (test-niwa-publication-async--transcript-artifacts
                             session buffer "segment-9.chat.org" "sync transcript")))
             (if always
                 (progn
                   (should-error (niwa-session-publication-publish session artifacts))
                   (should (equal head (plist-get (niwa-session-publication-read directory)
                                                  :head)))
                   (should (niwa-session-pending-publication session))
                   (niwa-session-publication-clear-transient session))
               (niwa-session-publication-publish session artifacts)
               (should-not (equal head (plist-get (niwa-session-publication-read directory)
                                                  :head))))))
         (setq lapses (list count fresh)))))
    lapses))

(niwa-deftest niwa-session-publication--commit-marker-publication/lapsed-deadline
    (:quiet t)
  ,test
  (test)
  :doc "a synchronous recommit after one lapse commits the generation"
  (should (equal '(1 t) (test-niwa-publication-async--lapsed-sync nil)))
  :doc "a synchronous recommit whose own deadline lapses fails closed"
  (should (= 2 (car (test-niwa-publication-async--lapsed-sync t)))))

(defun test-niwa-publication-async--pending (session buffer &optional discard checkpoint)
  "Leave SESSION with a retained checkpoint from BUFFER as pending publication.
DISCARD submits without retaining failure.  CHECKPOINT freezes a root
checkpoint candidate onto the marker.  Return the acknowledgements."
  (let ((reserve (symbol-function
                  'niwa-session-durability-reserve-publication-lease-async))
        acknowledgements)
    (cl-letf (((symbol-function
                'niwa-session-durability-reserve-publication-lease-async)
               (lambda (owner callback)
                 (funcall reserve owner
                          (lambda (_success _error)
                            (funcall callback nil '(error "Injected refusal")))))))
      (niwa-session-publication-submit
       session
       (lambda ()
         (test-niwa-publication-async--transcript-artifacts
          session buffer "segment-9.chat.org" "retained transcript"
          (and checkpoint (niwa-session-checkpoint-capture session "/root"))))
       (lambda (ok error) (push (list ok error) acknowledgements))
       nil (not discard))
      (test-niwa-publication-async--wait (lambda () acknowledgements)))
    (should (eq (not discard)
                (and (niwa-session-pending-publication session) t)))
    acknowledgements))

(niwa-deftest niwa-session-publication-retry-pending (:quiet t)
  ,test
  (test)
  :doc "mutation admission commits a retained publication instead of refusing"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((head (plist-get (niwa-session-publication session) :head)))
       (test-niwa-publication-async--pending session buffer)
       (should (niwa-session-artifacts-assert-mutation-authority session buffer))
       (should-not (niwa-session-pending-publication session))
       (should-not (equal head (plist-get (niwa-session-publication session) :head)))
       (should (niwa-session-artifacts-artifact-present-p
                session "segment-9.chat.org" t)))))
  :doc "a synchronous publication commits a retained one first"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (test-niwa-publication-async--pending session buffer)
     (niwa-session-publication-publish
      session (list (list :path (file-name-concat (niwa-session-save-path session)
                                                  "notes/after.txt")
                          :content "after")))
     (should-not (niwa-session-pending-publication session))
     (should (niwa-session-artifacts-artifact-present-p
              session "segment-9.chat.org" t))))
  :doc "a foreign holder still refuses, and the retry waits for its interval"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((directory (niwa-session-save-path session))
           (retry (symbol-function 'niwa-session-publication-retry))
           (retries 0))
       (test-niwa-publication-async--pending session buffer)
       (let* ((lease (niwa-session-lease session))
              (niwa-session-durability--client-id (make-string 64 ?b)))
         (niwa-session-durability--write-plist
          (niwa-session-durability-record-generation-path
           (niwa-session-durability--lease-path directory)
           (plist-get lease :generation))
          (niwa-session-durability-lease-record
           "*thief*" (plist-get lease :generation) 'active
           (plist-get lease :publication-head) nil
           (plist-get lease :renewed-at))))
       (cl-letf (((symbol-function 'niwa-session-publication-retry)
                  (lambda (&rest arguments)
                    (cl-incf retries)
                    (apply retry arguments))))
         (dotimes (_ 2)
           (should-error (niwa-session-artifacts-assert-mutation-authority
                          session buffer)
                         :type 'user-error)))
       (should (= 1 retries))
       ;; After the interval the next admission retries again.
       (puthash session (cons (- (float-time) 61) nil)
                niwa-session-publication--auto-retries)
       (cl-letf (((symbol-function 'niwa-session-publication-retry)
                  (lambda (&rest arguments)
                    (cl-incf retries)
                    (apply retry arguments))))
         (should-error (niwa-session-artifacts-assert-mutation-authority
                        session buffer)
                       :type 'user-error))
       (should (= 2 retries))
       (should (niwa-session-pending-publication session))
       (niwa-session-publication-clear-transient session))))
  :doc "a replaced target incarnation never receives the retained batch"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((head (plist-get (niwa-session-publication session) :head)))
       (should (niwa-session-execution-target session))
       (test-niwa-publication-async--pending session buffer)
       ;; The lease stays valid and owned; only the host identity changed.
       (cl-letf (((symbol-function 'niwa-execution-target--local-incarnation)
                  (lambda () "replacement-incarnation")))
         (should-not (niwa-session-publication-retry-pending session))
         ;; An explicit retry meets the same proof at the shared boundary.
         (should-error (niwa-session-publication-retry session) :type 'user-error)
         (should (niwa-session-durability-lease-owned-p session))
         (should (niwa-session-pending-publication session))
         (should (equal head (plist-get (niwa-session-publication-read
                                         (niwa-session-save-path session))
                                        :head)))
         ;; Recovery onto the replacement is a distinct, deliberate request.
         (niwa-session-publication-retry session t))
       (should-not (niwa-session-pending-publication session))
       (should (niwa-session-artifacts-artifact-present-p
                session "segment-9.chat.org" t)))))
  :doc "without an acknowledged incarnation the probe's own answer proves nothing"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((head (plist-get (niwa-session-publication session) :head)))
       (test-niwa-publication-async--pending session buffer)
       (setf (niwa-execution-target-incarnation
              (niwa-session-execution-target session))
             nil)
       (cl-letf (((symbol-function 'niwa-execution-target--local-incarnation)
                  (lambda () "replacement-incarnation")))
         (should-not (niwa-session-publication-retry-pending session)))
       (should (niwa-session-pending-publication session))
       (should (equal head (plist-get (niwa-session-publication-read
                                       (niwa-session-save-path session))
                                      :head)))
       (niwa-session-publication-clear-transient session))))
  :doc "a retry reentered after running past its interval does not start a second one"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((retry (symbol-function 'niwa-session-publication-retry))
           (retries 0) nested)
       (test-niwa-publication-async--pending session buffer)
       (cl-letf (((symbol-function 'niwa-session-publication-retry)
                  (lambda (&rest arguments)
                    (cl-incf retries)
                    ;; A slow retry outlives the interval it claimed.
                    (setcar (gethash session niwa-session-publication--auto-retries)
                            (- (float-time) 61))
                    (push (niwa-session-publication-retry-pending session) nested)
                    (apply retry arguments))))
         (should (niwa-session-publication-retry-pending session)))
       (should (= 1 retries))
       (should (equal '(nil) nested))
       (should-not (niwa-session-pending-publication session)))))
  :doc "a busy transport defers the retry without claiming its interval"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (test-niwa-publication-async--pending session buffer)
     (cl-letf (((symbol-function 'niwa-transport-busy-p) (lambda (&rest _) t)))
       (should-not (niwa-session-publication-retry-pending session)))
     (should-not (gethash session niwa-session-publication--auto-retries))
     (should (niwa-session-publication-retry-pending session))))
  :doc "a quit during recovery keeps the frozen batches, which replay once the head proves unchanged"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((drain (symbol-function 'niwa-session-publication--drain))
           (quits 0))
       (test-niwa-publication-async--pending session buffer)
       (cl-letf (((symbol-function 'niwa-session-publication--drain)
                  (lambda (&rest arguments)
                    (if (zerop quits)
                        (progn (cl-incf quits) (signal 'quit nil))
                      (apply drain arguments)))))
         (should (eq 'quit (condition-case err
                               (niwa-session-publication-retry session)
                             (quit (car err))))))
       (should (= 1 quits))
       (should (plist-get (niwa-session-pending-publication session) :batches))
       (should (niwa-session-artifacts-assert-mutation-authority session buffer))
       (should-not (niwa-session-pending-publication session))
       (should (niwa-session-artifacts-artifact-present-p
                session "segment-9.chat.org" t)))))
  :doc "a quit after the head landed is adopted by the next retry, not republished"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((commit (symbol-function 'niwa-session-durability-commit-publication-head))
           (commits 0) landed)
       (test-niwa-publication-async--pending session buffer)
       (cl-letf (((symbol-function 'niwa-session-durability-commit-publication-head)
                  (lambda (session head)
                    (prog1 (funcall commit session head)
                      (setq landed head)
                      (signal 'quit nil)))))
         (condition-case nil (niwa-session-publication-retry session) (quit nil)))
       (should landed)
       (should (niwa-session-pending-publication session))
       (should-not (equal landed (plist-get (niwa-session-publication session) :head)))
       (cl-letf (((symbol-function 'niwa-session-durability-commit-publication-head)
                  (lambda (&rest arguments)
                    (cl-incf commits)
                    (apply commit arguments))))
         (niwa-session-publication-retry session))
       (should (= 0 commits))
       (should-not (niwa-session-pending-publication session))
       (should (equal landed (plist-get (niwa-session-publication session) :head)))
       (should (equal landed (niwa-session-durability-publication-head
                              (niwa-session-save-path session))))
       (should (niwa-session-artifacts-artifact-present-p
                session "segment-9.chat.org" t)))))
  :doc "an unrelated target head refuses recovery instead of replaying over it"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (test-niwa-publication-async--pending session buffer)
     (let ((observe (symbol-function
                     'niwa-session-durability-observe-publication-head)))
       (cl-letf (((symbol-function 'niwa-session-durability-observe-publication-head)
                  (lambda (owner)
                    (plist-put (funcall observe owner) :publication-head
                               ".publications/unrelated/manifest.eld"))))
         (should-error (niwa-session-publication-retry session) :type 'user-error)))
     (should (plist-get (niwa-session-pending-publication session) :batches))
     (niwa-session-publication-clear-transient session)))
  :doc "a quit after one of two batches committed retains only the uncommitted one"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let* ((directory (niwa-session-save-path session))
            (after (file-name-concat directory "notes/after.txt"))
            (commit (symbol-function 'niwa-session-durability-commit-publication-head))
            (publish (symbol-function 'niwa-session-publication--publish-batch))
            (calls 0))
       (test-niwa-publication-async--pending session buffer)
       (cl-letf (((symbol-function 'niwa-session-durability-commit-publication-head)
                  (lambda (&rest arguments)
                    (prog1 (apply commit arguments)
                      ;; Work queued reentrantly while the first batch commits.
                      (setf (niwa-session-publication-queue session)
                            (list (niwa-session-publication--stage-artifacts
                                   session (list (list :path after :content "after"))))))))
                 ((symbol-function 'niwa-session-publication--publish-batch)
                  (lambda (session batch)
                    (if (= 2 (cl-incf calls))
                        (signal 'quit nil)
                      (funcall publish session batch)))))
         (should (eq 'quit (condition-case err
                               (niwa-session-publication-retry session)
                             (quit (car err))))))
       (should (niwa-session-artifacts-artifact-present-p
                session "segment-9.chat.org" t))
       (should (= 1 (length (plist-get (niwa-session-pending-publication session)
                                       :batches))))
       (should-not (file-exists-p after))
       (niwa-session-publication-retry session)
       (should-not (niwa-session-pending-publication session))
       (should (file-exists-p after)))))
  :doc "a failed recovery warns once per retained transaction and cause"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((warnings 0))
       (test-niwa-publication-async--pending session buffer)
       (cl-letf (((symbol-function 'niwa-diagnostic-warning)
                  (lambda (_scope _type message &rest _)
                    (when (string-prefix-p "Critical session publication failed"
                                           message)
                      (cl-incf warnings)))))
         (dolist (cause '("first cause" "first cause" "second cause" "second cause"))
           (cl-letf (((symbol-function 'niwa-session-publication--commit-marker-publication)
                      (lambda (&rest _) (error "%s" cause))))
             (should-error (niwa-session-publication-retry session)))))
       ;; The independent second cause still warns.
       (should (= 2 warnings))
       (should (plist-get (niwa-session-pending-publication session) :batches))
       (niwa-session-publication-clear-transient session))))
  :doc "mutation admission refuses while recovery drains, and admits once it is done"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((drain (symbol-function 'niwa-session-publication--drain))
           admitted)
       (test-niwa-publication-async--pending session buffer)
       (cl-letf (((symbol-function 'niwa-session-publication--drain)
                  (lambda (&rest arguments)
                    (setq admitted
                          (condition-case err
                              (niwa-session-artifacts-assert-mutation-authority
                               session buffer)
                            (error (car err))))
                    (apply drain arguments))))
         (niwa-session-publication-retry session))
       (should (eq 'niwa-session-publication-pending admitted))
       (should-not (niwa-session-pending-publication session))
       (should (niwa-session-artifacts-assert-mutation-authority session buffer))))))

(defun test-niwa-publication-async--take-over (session)
  "Activate a foreign client's newer generation over SESSION's lease head."
  (let* ((directory (niwa-session-durability--lease-path
                     (niwa-session-save-path session)))
         (head (niwa-session-durability-lease-head directory))
         (generation (1+ (plist-get head :generation)))
         (niwa-session-durability--client-id (make-string 64 ?b)))
    (niwa-session-durability--write-plist
     (niwa-session-durability-record-generation-path directory generation)
     (niwa-session-durability-lease-record
      "*thief*" generation 'active (plist-get head :publication-head) nil
      (plist-get head :renewed-at)))))

(defun test-niwa-publication-async--pending-batches (session two)
  "Return SESSION's pending marker batch A and, when TWO, stage fixed batch B."
  (let ((pending (niwa-session-pending-publication session)))
    (when two
      (plist-put pending :batches
                 (append (plist-get pending :batches)
                         (list (niwa-session-publication--stage-artifacts
                                session
                                (list (list :path (file-name-concat
                                                   (niwa-session-save-path session)
                                                   "notes/after.txt")
                                            :content "after")))))))
    (plist-get pending :batches)))

(defun test-niwa-publication-async--around (symbol before &optional after)
  "Return a `cl-letf' binding running BEFORE and AFTER around SYMBOL's calls."
  (let ((original (symbol-function symbol)))
    (lambda (&rest arguments)
      (when before (funcall before))
      (prog1 (apply original arguments)
        (when after (funcall after))))))

(niwa-deftest niwa-session-publication-retry/recovery-claim (:quiet t)
  ,test
  (test)
  :doc "#2 a cause seen before stays reported: A, B, A warns twice, A, B, C three times"
  (dolist (case '((("A" "B" "A") . 2) (("A" "B" "C") . 3)))
    (test-niwa-publication-async--fixture
     (lambda (session buffer)
       (let ((warnings 0))
         (test-niwa-publication-async--pending session buffer)
         (cl-letf (((symbol-function 'niwa-diagnostic-warning)
                    (lambda (_scope _type message &rest _)
                      (when (string-prefix-p "Critical session publication failed"
                                             message)
                        (cl-incf warnings)))))
           (dolist (cause (car case))
             (cl-letf (((symbol-function
                         'niwa-session-publication--commit-marker-publication)
                        (lambda (&rest _) (error "%s" cause))))
               (should-error (niwa-session-publication-retry session)))))
         (should (= (cdr case) warnings))
         (niwa-session-publication-clear-transient session)))))
  :doc "#3 a retained async failure acknowledges the reported refusal; autosave keeps only its mark"
  (dolist (discard '(nil t))
    (test-niwa-publication-async--fixture
     (lambda (session buffer)
       (let* ((acknowledgements
               (test-niwa-publication-async--pending session buffer discard))
              (err (cadr (car acknowledgements)))
              warnings)
         (should (eq (if discard 'error 'niwa-session-publication-pending)
                     (car err)))
         (should (string-match-p "Injected refusal" (error-message-string err)))
         (cl-letf (((symbol-function 'niwa-diagnostic-warning)
                    (lambda (_scope _type message &rest _) (push message warnings))))
           (niwa-session-persistence--note-autosave-failure buffer err))
         (should (buffer-local-value 'niwa-session--save-failed buffer))
         ;; Control: an unretained failure was never reported, so it warns.
         (should (eq discard (and (seq-find (lambda (message)
                                              (string-prefix-p "Could not auto-save"
                                                               message))
                                            warnings)
                                  t)))
         (niwa-session-publication-clear-transient session)))))
  :doc "#4 failed normalization after marker A deletes only A, never staged B"
  (dolist (fail '(t nil))
    (test-niwa-publication-async--fixture
     (lambda (session buffer)
       (let* ((batches (test-niwa-publication-async--pending session buffer))
              (pending (niwa-session-pending-publication session))
              (staged (niwa-session-publication--stage-artifacts
                       session (list (list :path (file-name-concat
                                                  (niwa-session-save-path session)
                                                  "segment-10.chat.org")
                                           :content "staged b"))))
              (finish (symbol-function
                       'niwa-session-durability--finish-publication-lease)))
         (ignore batches)
         (plist-put pending :batches (append (plist-get pending :batches)
                                             (list staged)))
         (cl-letf (((symbol-function 'niwa-session-durability--finish-publication-lease)
                    (lambda (owner) (and (not fail) (funcall finish owner)))))
           (if fail
               (should-error (niwa-session-publication-retry session))
             (niwa-session-publication-retry session)))
         (should (niwa-session-artifacts-artifact-present-p
                  session "segment-9.chat.org" t))
         ;; B awaits the next marker: pending after the failure, retained
         ;; otherwise, and its staged bytes survive either way.
         (should (file-directory-p (plist-get staged :directory)))
         (should (equal "staged b"
                        (with-temp-buffer
                          (insert-file-contents
                           (plist-get (car (plist-get staged :artifacts)) :source))
                          (buffer-string))))
         (should (eq fail (and (niwa-session-pending-publication session) t)))
         (niwa-session-publication-clear-transient session)))))
  :doc "#5 a collection quit while adopting a landed candidate still consumes it"
  (dolist (quit-collection '(t nil))
    (test-niwa-publication-async--fixture
     (lambda (session buffer)
       (let ((commit (symbol-function 'niwa-session-durability-commit-publication-head))
             (commits 0))
         (test-niwa-publication-async--pending session buffer)
         (cl-letf (((symbol-function 'niwa-session-durability-commit-publication-head)
                    (lambda (&rest arguments)
                      (prog1 (apply commit arguments)
                        (cl-incf commits)
                        (signal 'quit nil)))))
           (condition-case nil (niwa-session-publication-retry session) (quit nil)))
         (cl-letf (((symbol-function 'niwa-session-collection-schedule)
                    (lambda (&rest _) (when quit-collection (signal 'quit nil))))
                   ((symbol-function 'niwa-session-durability-commit-publication-head)
                    (lambda (&rest arguments)
                      (cl-incf commits)
                      (apply commit arguments))))
           (condition-case nil (niwa-session-publication-retry session) (quit nil))
           (should-not (niwa-session-pending-publication session))
           (should-error (niwa-session-publication-retry session) :type 'user-error))
         (should (= 1 commits))
         (should (niwa-session-artifacts-artifact-present-p
                  session "segment-9.chat.org" t))))))
  :doc "#6 a takeover between renewal and a landed candidate's adoption is bound, not owned"
  (dolist (take-over '(t nil))
    (test-niwa-publication-async--fixture
     (lambda (session buffer)
       (let ((commit (symbol-function 'niwa-session-durability-commit-publication-head)))
         (test-niwa-publication-async--pending session buffer)
         (cl-letf (((symbol-function 'niwa-session-durability-commit-publication-head)
                    (lambda (&rest arguments)
                      (prog1 (apply commit arguments) (signal 'quit nil)))))
           (condition-case nil (niwa-session-publication-retry session) (quit nil)))
         (cl-letf (((symbol-function 'niwa-session-durability-lease-renew)
                    (test-niwa-publication-async--around
                     'niwa-session-durability-lease-renew nil
                     (lambda ()
                       (when take-over
                         (test-niwa-publication-async--take-over session))))))
           (niwa-session-publication-retry session))
         ;; The committed bytes are adopted either way.
         (should-not (niwa-session-pending-publication session))
         (should (niwa-session-artifacts-artifact-present-p
                  session "segment-9.chat.org" t))
         (should (eq (not take-over)
                     (and (niwa-session-durability-lease-owned-p session) t)))
         (if take-over
             (should-error (niwa-session-artifacts-assert-mutation-authority
                            session buffer))
           (should (niwa-session-artifacts-assert-mutation-authority
                    session buffer)))))))
  :doc "#7 #8 nested admission and publication refuse from the claim's first yield"
  (dolist (nested '(t nil))
    (test-niwa-publication-async--fixture
     (lambda (session buffer)
       (let* ((path (file-name-concat (niwa-session-save-path session)
                                      "notes/nested.txt"))
              (publish (lambda ()
                         (condition-case err
                             (progn (niwa-session-publication-publish
                                     session (list (list :path path :content "nested")))
                                    t)
                           (error (car err)))))
              (admit (lambda ()
                       (condition-case err
                           (niwa-session-artifacts-assert-mutation-authority
                            session buffer)
                         (error (car err)))))
              admitted published)
         (test-niwa-publication-async--pending session buffer)
         (cl-letf (((symbol-function 'niwa-session-artifacts--probe-target-incarnation)
                    (test-niwa-publication-async--around
                     'niwa-session-artifacts--probe-target-incarnation
                     (lambda () (when (and nested (null admitted))
                                  (setq admitted (funcall admit))))))
                   ((symbol-function 'niwa-session-durability-commit-publication-head)
                    (test-niwa-publication-async--around
                     'niwa-session-durability-commit-publication-head
                     (lambda () (when (and nested (null published))
                                  (setq published (funcall publish)))))))
           (niwa-session-publication-retry session))
         (should-not (niwa-session-pending-publication session))
         (when nested
           (should (eq 'niwa-session-publication-pending admitted))
           (should (eq 'niwa-session-publication-pending published))
           (should-not (file-exists-p path)))
         ;; Control: the same calls succeed once the claim is released.
         (should (eq t (funcall admit)))
         (should (eq t (funcall publish)))
         (should (file-exists-p path)))))))

(niwa-deftest niwa-session-publication-publish/retained-failure (:quiet t)
  ,test
  (test)
  :doc "admission, reservation and commit retain the cause and signal one pending refusal"
  (dolist (point '(niwa-session-durability-lease-owned-p
                   niwa-session-durability-call-with-reserved-lease
                   niwa-session-durability-commit-publication-head))
    (test-niwa-publication-async--fixture
     (lambda (session buffer)
       (let ((artifacts (test-niwa-publication-async--transcript-artifacts
                         session buffer "segment-9.chat.org" "checkpoint"))
             (cause (list "Injected publication failure")))
         (cl-letf (((symbol-function point)
                    (lambda (&rest _) (signal 'error cause))))
           (let ((err (should-error (niwa-session-publication-publish session artifacts)
                                    :type 'niwa-session-publication-pending)))
             (should (equal (cdr err) cause))
             (should (equal (plist-get (niwa-session-pending-publication session) :error)
                            (cons 'error cause)))))
         (niwa-session-publication-clear-transient session)))))
  :doc "a retained commit quit still reaches the synchronous caller as quit"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (cl-letf (((symbol-function 'niwa-session-durability-commit-publication-head)
                (lambda (&rest _) (signal 'quit nil))))
       (should (condition-case nil
                   (niwa-session-publication-publish
                    session (test-niwa-publication-async--transcript-artifacts
                             session buffer "segment-9.chat.org" "checkpoint"))
                 (quit t)
                 (:success nil)))
       (should (equal '(quit) (plist-get (niwa-session-pending-publication session) :error))))
     (niwa-session-publication-clear-transient session))))

(niwa-deftest niwa-session-persistence-autosave-buffer/retained-failure (:quiet t)
  ,test
  (test)
  :doc "#6 a synchronous autosave whose failure was retained warns once, from either entry point"
  (dolist (case '((autosave pending) (fallback pending) (autosave quit) (autosave unrelated)))
    (test-niwa-publication-async--fixture
     (lambda (session buffer)
       (let ((critical 0) (autosave 0))
         (with-current-buffer buffer
           (goto-char (point-max))
           (insert "\nunsaved turn\n"))
         (cl-letf (((symbol-function 'niwa-diagnostic-warning)
                    (lambda (_scope _type message &rest _)
                      (cond ((string-prefix-p "Critical session publication failed" message)
                             (cl-incf critical))
                            ((string-prefix-p "Could not auto-save" message)
                             (cl-incf autosave)))))
                   ((symbol-function 'niwa-session-durability-commit-publication-head)
                    (lambda (&rest _)
                      (if (eq 'quit (cadr case)) (signal 'quit nil)
                        (error "Injected head failure"))))
                   ((symbol-function 'niwa-session-artifacts-save)
                    (if (eq 'unrelated (cadr case))
                        (lambda (&rest _) (error "Unrelated save failure"))
                      (symbol-function 'niwa-session-artifacts-save)))
                   ((symbol-function 'niwa-session-publication-async-eligible-p)
                    #'ignore))
           (if (eq 'fallback (car case))
               (niwa-session-persistence-checkpoint-buffer buffer)
             (niwa-session-persistence-autosave-buffer buffer)))
         (should (buffer-local-value 'niwa-session--save-failed buffer))
         ;; Control: a failure nobody retained still warns, exactly once.
         (should (equal (if (eq 'unrelated (cadr case)) '(0 1) '(1 0))
                        (list critical autosave)))
         (should (equal (pcase (cadr case)
                          ('pending '(error "Injected head failure"))
                          ('quit '(quit)))
                        (plist-get (niwa-session-pending-publication session) :error)))
         (when (eq 'unrelated (cadr case))
           (should-not (niwa-session-pending-publication session)))
         (niwa-session-publication-clear-transient session)))))
  :doc "an unrelated autosave quit still warns with a checkpoint already pending"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (test-niwa-publication-async--pending session buffer)
     (let ((pending (niwa-session-pending-publication session))
           (warnings 0) fired)
       (should (plist-get pending :batches))
       (cl-letf (((symbol-function 'niwa-session-artifacts-save)
                  (lambda (&rest _) (setq fired t) (signal 'quit nil)))
                 ((symbol-function 'niwa-diagnostic-warning)
                  (lambda (_scope _type message &rest _)
                    (when (string-prefix-p "Could not auto-save" message)
                      (cl-incf warnings)))))
         (niwa-session-persistence-autosave-buffer buffer))
       (should fired)
       (should (= 1 warnings))
       (should (eq pending (niwa-session-pending-publication session)))
       (niwa-session-publication-clear-transient session))))
  :doc "r5 #6 another failure with the retained failure's text still warns"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((warnings 0))
       (cl-letf (((symbol-function 'niwa-diagnostic-warning)
                  (lambda (_scope _type message &rest _)
                    (when (string-prefix-p "Could not auto-save" message)
                      (cl-incf warnings)))))
         (niwa-session-publication--record-pending
          session nil '(error "Same text"))
         (niwa-session-persistence--note-autosave-failure buffer '(error "Same text")))
       (should (= 1 warnings))
       (niwa-session-publication-clear-transient session))))
  :doc "r6 #7 a quit or the retained data list, not retained by this autosave, warns"
  (dolist (retained (list '(quit) (list 'error "Shared data")))
    (test-niwa-publication-async--fixture
     (lambda (session buffer)
       (let ((warnings 0))
         (cl-letf (((symbol-function 'niwa-diagnostic-warning)
                    (lambda (_scope _type message &rest _)
                      (when (string-prefix-p "Could not auto-save" message)
                        (cl-incf warnings))))
                   ((symbol-function 'niwa-session-publication-async-eligible-p)
                    #'ignore))
           (niwa-session-publication--record-pending session nil retained)
           ;; The same condition and data object, but another failure.
           (cl-letf (((symbol-function 'niwa-session-artifacts-save)
                      (lambda (&rest _) (signal (car retained) (cdr retained)))))
             (niwa-session-persistence-autosave-buffer buffer)))
         (should (= 1 warnings))
         (niwa-session-publication-clear-transient session))))))

(niwa-deftest niwa-session-persistence--allow-emacs-exit-p/cold-publication (:quiet t)
  ,test
  (test)
  :doc "r5 #5 the exit query works before session publication has loaded"
  (test-niwa-publication-async--fixture
   (lambda (_session _buffer)
     (cl-letf (((symbol-function 'niwa-session-publication-recovering-p) nil))
       (should (niwa-session-persistence--allow-emacs-exit-p))))))

(niwa-deftest niwa-session-publication-submit/interrupted-adoption (:quiet t)
  ,test
  (test)
  :doc "a quit inside asynchronous adoption reconciles and adopts the landed head again"
  (test-niwa-publication-async--fixture
   (lambda (session buffer)
     (let ((directory (niwa-session-save-path session))
           (install (symbol-function 'niwa-session-checkpoint-install))
           (installs 0) acknowledgements)
       (cl-letf (((symbol-function 'niwa-session-checkpoint-install)
                  (lambda (owner candidate)
                    (when (= 1 (cl-incf installs)) (signal 'quit nil))
                    (funcall install owner candidate))))
         (niwa-session-publication-submit
          session
          (lambda ()
            (test-niwa-publication-async--transcript-artifacts
             session buffer "segment-9.chat.org" "checkpointed"
             (niwa-session-checkpoint-capture session "/root")))
          (lambda (ok err) (push (list ok err) acknowledgements)))
         (test-niwa-publication-async--wait (lambda () acknowledgements)))
       (should (equal '((t nil)) acknowledgements))
       (should (= 2 installs))
       (should (equal (plist-get (niwa-session-publication session) :head)
                      (niwa-session-durability-publication-head directory)))
       ;; The NEXT publication builds on the adopted head.
       (niwa-session-publication-publish
        session (test-niwa-publication-async--transcript-artifacts
                 session buffer "segment-10.chat.org" "next"))
       (should (assoc "segment-9.chat.org"
                      (plist-get (niwa-session-publication-read directory)
                                 :artifacts)))))))

(defconst test-niwa-publication-async--yield-points
  '((working-directory niwa-session-artifacts-recover-working-directory)
    (incarnation niwa-session-artifacts--probe-target-incarnation)
    (renewal niwa-session-durability-lease-renew)
    (observation niwa-session-durability-observe-publication-head)
    (observed-head niwa-session-durability--read-records after observing)
    (observed-clock niwa-session-durability-target-time nil observing)
    (observed-rebind niwa-session-durability--read-records after observing (rebind))
    (final-clock niwa-session-durability-target-time nil final
                 (takeover unreadable unreadable-old retain))
    (final-read niwa-session-durability--read-records nil final (rebind retain))
    (post-clock niwa-session-durability-target-time nil post (rebind retain))
    (barrier niwa-session-publication-barrier)
    (reservation niwa-session-durability--renew-publication-lease)
    (artifact niwa-session-publication--publish-artifact)
    (commit niwa-session-durability-commit-publication-head)
    (committed niwa-session-durability-commit-publication-head after)
    (adopt niwa-session-publication--adopt)
    (install niwa-session-checkpoint-install)
    (collection niwa-session-collection-schedule)
    (finish niwa-session-durability--finish-publication-lease))
  "Recovery yield points: (NAME FUNCTION [after] [WHERE] [INJECTIONS]).
Each is disturbed once, before its call or, with `after', once it returns;
WHERE `observing' fires only inside the publication-head observation, `final'
only inside the one admission takes after its recovery returned, listing
first and then reading the records, and `post' at the first clock reading
after that observation, in the public admission wrapper.  INJECTIONS replaces
the default set.")

(defun test-niwa-publication-async--recovery-rows (seed buffer)
  "Fail one real submission on SEED and BUFFER; return a fresh fixture per row."
  (let ((snapshot (make-temp-file "recovery-" t)) warning)
    (cl-letf (((symbol-function 'niwa-diagnostic-warning)
               (lambda (_scope _type message &rest _)
                 (when (string-prefix-p "Critical session publication failed" message)
                   (should-not warning)
                   (setq warning message)))))
      (test-niwa-publication-async--pending seed buffer nil t))
    (should warning)
    (niwa-session-durability--cancel-renewal seed)
    ;; Preserve absolute paths in staged sources, leases and manifests.
    (let* ((batch (car (plist-get (niwa-session-pending-publication seed) :batches)))
           (paths (list (directory-file-name (niwa-session-save-path seed))
                        (directory-file-name (plist-get batch :directory))))
           (ledger (list (cons (plist-get batch :directory) warning))))
      (dolist (path paths)
        (should (file-in-directory-p path temporary-file-directory))
        (rename-file path (file-name-as-directory snapshot)))
      (lambda (body)
        (dolist (path paths)
          (when (file-directory-p path) (delete-directory path t))
          (copy-directory (file-name-concat snapshot (file-name-nondirectory path)) path t))
        (let* ((session (copy-niwa-session seed))
               (niwa--session nil) ; Hide the seed from exit queries.
               (lease (niwa-session-checkpoint--copy (niwa-session-lease seed)))
               (timers (append timer-list timer-idle-list))
               (niwa-session-publication--generation-cache
                (copy-hash-table niwa-session-publication--generation-cache))
               (niwa-session-publication--facts-cache
                (copy-hash-table niwa-session-publication--facts-cache)))
          ;; Include checkpoint records, retaining the shared epoch symbol.
          (setf (niwa-session-lease session) lease
                (niwa-session-checkpoint-state session)
                (copy-tree (niwa-session-checkpoint-state seed) t)
                (niwa-session-pending-publication session)
                (copy-tree (niwa-session-pending-publication seed) t)
                (niwa-session-publication session) (copy-tree (niwa-session-publication seed)))
          (unwind-protect
              (with-temp-buffer
                (org-mode)
                (insert-buffer-substring buffer)
                (setq-local niwa--session session)
                (niwa-session-set-root-buffer session (current-buffer))
                (niwa-session-durability--bind-lease
                 session lease (plist-get lease :state) (plist-get lease :bytes))
                (funcall body session (current-buffer) ledger))
            (niwa-session-durability--cancel-renewal session)
            (dolist (timer (seq-difference (append timer-list timer-idle-list) timers))
              (cancel-timer timer))))))))

(defun test-niwa-publication-async--interleave (fixture point injection two)
  "Disturb one recovery at POINT with INJECTION over one or TWO batches.
FIXTURE supplies an independent copy of the failed submission.
TWO `landed' instead leaves one batch whose head already landed, and the
disturbed recovery is mutation admission adopting it; `landed-retry' leaves
the same and the disturbed recovery is an explicit retry.
INJECTION is `quit', `takeover', `takeover-quit' (a takeover the quit
leaves for the next retry to observe), `reentry' or `teardown' (the
buffer-close and exit queries).  Inside admission's final observation it
is also `unreadable' (a newer generation that does not parse, later
removed), `unreadable-old' (an older one that does not parse, later
restored), `rebind' (a takeover a nested renewal binds) or `retain' (another
asynchronous checkpoint retains a failed batch).  Return (FIRED .
VIOLATIONS), checking the invariants after the disturbed retry and an
undisturbed one."
  (let ((landed (eq two 'landed))
        (landed-retry (eq two 'landed-retry))
        (two (eq two t))
        fired violations)
    (funcall fixture
     (lambda (session buffer ledger)
       (let* ((directory (niwa-session-save-path session))
              (after-path (file-name-concat directory "notes/after.txt"))
              (nested-path (file-name-concat directory "notes/nested.txt"))
              (spec (alist-get point test-niwa-publication-async--yield-points))
              (symbol (car spec))
              (commit (symbol-function 'niwa-session-durability-commit-publication-head))
              (recover (symbol-function 'niwa-session-publication--recover))
              (record (symbol-function 'niwa-session-publication--record-pending))
              (commits 0) (nested-recoveries 0)
              (recorded (plist-get (niwa-session-pending-publication session) :batches))
              armed injecting taken-over reentry batches following
              observing landing admitted final unreadable observed
              old-path old-bytes
              (teardown
               (lambda ()
                 (list (with-current-buffer buffer
                         (niwa-session-persistence-allow-buffer-close-p))
                       (niwa-session-persistence--allow-emacs-exit-p))))
              torn-down
              (disturb
               (lambda ()
                 (pcase injection
                   ('quit (signal 'quit nil))
                   ('takeover
                    (setq taken-over t)
                    (test-niwa-publication-async--take-over session))
                   ('takeover-quit
                    (setq taken-over t)
                    (test-niwa-publication-async--take-over session)
                    (signal 'quit nil))
                   ('unreadable
                    (setq unreadable
                          (niwa-session-durability-record-generation-path
                           (niwa-session-durability--lease-path directory)
                           (1+ (plist-get (niwa-session-lease session) :generation))))
                    (write-region "(:generation" nil unreadable nil 'silent))
                   ('unreadable-old
                    (setq old-path
                          (niwa-session-durability-record-generation-path
                           (niwa-session-durability--lease-path directory)
                           (1- (plist-get (niwa-session-lease session) :generation)))
                          old-bytes (and (file-exists-p old-path)
                                         (with-temp-buffer
                                           (insert-file-contents-literally old-path)
                                           (buffer-string))))
                    (write-region "(:generation" nil old-path nil 'silent))
                   ('rebind
                    (setq taken-over t)
                    (test-niwa-publication-async--take-over session)
                    (ignore-errors (niwa-session-durability-lease-renew session)))
                   ('retain
                    (niwa-session-publication--record-pending
                     session
                     (list (niwa-session-publication--stage-artifacts
                            session (list (list :path (file-name-concat
                                                       directory "notes/retained.txt")
                                                :content "retained"))))
                     '(error "Injected asynchronous failure")))
                   ('teardown
                    (setq injecting t)
                    (unwind-protect (setq torn-down (funcall teardown))
                      (setq injecting nil)))
                   ('reentry
                    (setq injecting t)
                    (unwind-protect
                        (setq reentry
                              (list
                               (condition-case err
                                   (niwa-session-artifacts-assert-mutation-authority
                                    session buffer)
                                 (error (car err)))
                               (condition-case err
                                   (niwa-session-publication-retry-pending session)
                                 (error (car err)))
                               (condition-case err
                                   (niwa-session-publication-publish
                                    session (list (list :path nested-path
                                                        :content "nested")))
                                 (error (car err)))))
                      (setq injecting nil)))))))
         (cl-letf* (((symbol-function 'niwa-session-publication--record-pending)
                     (lambda (owner recovery err)
                       (setq recorded recovery)
                       (funcall record owner recovery err)))
                    ;; Invariant 5: every critical warning names a new
                    ;; (batch, cause) pair.
                    ((symbol-function 'niwa-diagnostic-warning)
                     (lambda (_scope _type message &rest _)
                       (when (string-prefix-p "Critical session publication failed"
                                              message)
                         (let ((pairs (mapcar (lambda (batch)
                                                (cons (plist-get batch :directory)
                                                      message))
                                              recorded)))
                           (unless (cl-some (lambda (pair) (not (member pair ledger)))
                                            pairs)
                             (push (list 'warned-twice message) violations))
                           (setq ledger (append pairs ledger))))))
                    ((symbol-function 'niwa-session-durability-commit-publication-head)
                     (lambda (&rest arguments)
                       (prog1 (apply commit arguments)
                         (cl-incf commits)
                         (when landing (signal 'quit nil)))))
                    ((symbol-function 'niwa-session-publication--recover)
                     (lambda (&rest arguments)
                       (when injecting (cl-incf nested-recoveries))
                       (apply recover arguments)))
                    ;; Admission's own observation follows its recovery.
                    ((symbol-function 'niwa-session-publication-retry-pending)
                     (test-niwa-publication-async--around
                      'niwa-session-publication-retry-pending nil
                      (lambda () (when (and armed (not injecting)) (setq final t)))))
                    ;; The control-transfer poll is a timer: it can finish a
                    ;; deferred control-loss transition inside the follow-up,
                    ;; after the retry read pending and before it reconciles.
                    ((symbol-function 'niwa-session-durability-observe-publication-head)
                     (test-niwa-publication-async--around
                      'niwa-session-durability-observe-publication-head
                      (lambda ()
                        (setq observing t)
                        (when (and following
                                   (eq 'taken-over (plist-get (niwa-session-control-transfer
                                                               session)
                                                              :state)))
                          (niwa-session-control-transfer-taken-over
                           session (niwa-session-lease session))))
                      (lambda () (setq observing nil) (when final (setq observed t)))))
                    ;; Wraps whatever is bound by now, the counter included.
                    ((symbol-function symbol)
                     (let ((inner (symbol-function symbol)))
                       (lambda (&rest arguments)
                         (let ((now (and armed (not fired) (not injecting)
                                         (pcase (nth 2 spec)
                                           ('observing observing)
                                           ('final (and observing final))
                                           ('post (and observed (not observing)))
                                           (_ t)))))
                           (when now (setq fired t))
                           (when (and now (not (eq 'after (cadr spec))))
                             (funcall disturb))
                           (prog1 (apply inner arguments)
                             (when (and now (eq 'after (cadr spec)))
                               (funcall disturb))))))))
           (setq batches (test-niwa-publication-async--pending-batches session two))
           (when (or landed landed-retry)
             (setq landing t)
             (condition-case nil (niwa-session-publication-retry session) (quit nil))
             (setq landing nil))
           (let ((check
                  (lambda (stage)
                    (let* ((pending (plist-get (niwa-session-pending-publication session)
                                               :batches))
                           (target (niwa-session-publication-read directory))
                           (kept (lambda (batch)
                                   (or (and (member (plist-get batch :directory)
                                                    (mapcar (lambda (b) (plist-get b :directory))
                                                            pending))
                                            (niwa-session-publication--batch-live-p batch))
                                       ;; Documented control loss: an observed
                                       ;; takeover clears local unpublished work.
                                       (and taken-over (null pending)
                                            (memq (plist-get (niwa-session-control-transfer
                                                              session)
                                                             :state)
                                                  '(taken-over following)))))))
                      ;; Invariant 1: a batch is committed or still staged and pending.
                      (unless (or (assoc "segment-9.chat.org" (plist-get target :artifacts))
                                  (funcall kept (car batches)))
                        (push (list stage 'lost 'a) violations))
                      ;; Pending recovery never names a batch whose sources are gone.
                      (dolist (batch pending)
                        (unless (niwa-session-publication--batch-live-p batch)
                          (push (list stage 'dead-pending
                                      (if (eq batch (car batches)) 'a 'b))
                                violations)))
                      (when two
                        (unless (or (and (file-exists-p after-path)
                                         (equal "after" (with-temp-buffer
                                                          (insert-file-contents after-path)
                                                          (buffer-string))))
                                    (funcall kept (cadr batches)))
                          (push (list stage 'lost 'b) violations)))
                      ;; Invariant 2: A's content commits at most one head.
                      (when (> commits 1)
                        (push (list stage 'commits commits) violations))
                      ;; Invariant 3.  A takeover after the recovery's last
                      ;; lease write is seen at the next one, the heartbeat.  So
                      ;; is one a quit left unobserved; checking it before the
                      ;; follow-up would discard the pending work it reconciles.
                      (when (and taken-over
                                 (not (and (eq injection 'takeover-quit)
                                           (eq stage 'disturbed))))
                        (when (or (eq injection 'takeover-quit)
                                  (and (not two) (not landed)
                                       (memq point '(committed adopt install
                                                     collection finish))))
                          (niwa-session-durability-lease-renew session))
                        (when (niwa-session-durability-lease-owned-p session)
                          (push (list stage 'owned-after-takeover) violations))
                        (when (condition-case nil
                                  (niwa-session-artifacts-assert-mutation-authority
                                   session buffer)
                                (error nil))
                          (push (list stage 'admitted-after-takeover) violations)))
                      ;; Invariant 4: reentry refused while the claim was held.
                      (when (eq injection 'reentry)
                        (when (and fired
                                   (not (equal (list 'niwa-session-publication-pending
                                                     'niwa-session-publication-pending)
                                               (list (nth 0 reentry) (nth 2 reentry)))))
                          (push (list stage 'reentry-admitted reentry) violations))
                        (when (> nested-recoveries 0)
                          (push (list stage 'nested-recovery) violations))
                        (when (file-exists-p nested-path)
                          (push (list stage 'nested-published) violations)))))))
             (setq armed t)
             (if landed
                 ;; Admission recovers, then must prove authority afresh.
                 (setq admitted (condition-case err
                                    (if (eq 'post (nth 2 spec))
                                        (with-current-buffer buffer
                                          (niwa-session-artifacts-assert-new-mutation-authority
                                           session))
                                      (niwa-session-artifacts-assert-mutation-authority
                                       session buffer))
                                  ((error quit) (car err))))
               (condition-case nil (niwa-session-publication-retry session)
                 ((error quit) nil)))
             (setq armed nil)
             (when (and landed taken-over fired (eq t admitted))
               (push (list 'disturbed 'recovery-admitted-after-takeover) violations))
             ;; Admission decides from its last observation: unknown
             ;; ownership or work retained while it read refuses.
             (when (and fired (memq injection '(unreadable rebind retain))
                        (eq t admitted))
               (push (list 'disturbed 'admitted-from-stale-observation) violations))
             ;; An inconclusive proof keeps refusing until one succeeds.
             (when (and fired (eq injection 'unreadable)
                        (eq t (condition-case nil
                                  (niwa-session-artifacts-assert-mutation-authority
                                   session buffer)
                                (error nil))))
               (push (list 'disturbed 'admitted-after-inconclusive-proof) violations))
             ;; A superseded predecessor proves nothing either way.
             (when (eq injection 'unreadable-old)
               (unless (eq t admitted)
                 (push (list 'disturbed 'refused-for-superseded-predecessor admitted)
                       violations))
               (if old-bytes
                   (write-region old-bytes nil old-path nil 'silent)
                 (when old-path (delete-file old-path))))
             (when unreadable (delete-file unreadable))
             (funcall check 'disturbed)
             ;; Teardown is vetoed while the claim is held, not waited on.
             (when (and (eq injection 'teardown) fired
                        (not (equal '(nil nil) torn-down)))
               (push (list 'disturbed 'teardown-allowed torn-down) violations))
             (setq following t)
             (condition-case nil (niwa-session-publication-retry session)
               ((error quit) nil))
             (funcall check 'follow-up)
             ;; Control: the same queries allow teardown once recovery is done.
             (when (eq injection 'teardown)
               (let ((allowed (funcall teardown)))
                 (unless (equal '(t t) allowed)
                   (push (list 'follow-up 'teardown-refused allowed) violations))))
             ;; Liveness: without a takeover, the follow-up recovered all.
             (unless taken-over
               (when (niwa-session-pending-publication session)
                 (push (list 'follow-up 'still-pending) violations))
               ;; The NEXT publication builds on every committed batch: an
               ;; interrupted adoption must not leave it a stale local head.
               (condition-case err
                   (niwa-session-publication-publish
                    session (test-niwa-publication-async--transcript-artifacts
                             session buffer "segment-10.chat.org" "next"))
                 ((error quit) (push (list 'next 'refused err) violations)))
               (let ((listed (plist-get (niwa-session-publication-read directory)
                                        :artifacts)))
                 (dolist (logical '("segment-9.chat.org" "segment-10.chat.org"))
                   (unless (assoc logical listed)
                     (push (list 'next 'dropped logical) violations)))))
             (niwa-session-publication-clear-transient session))))))
    (cons fired violations)))

(niwa-deftest niwa-session-publication-retry/interleaving (:quiet t)
  ,test
  (test)
  :doc "every yield point x {quit, takeover, reentry} x {one, two batches} keeps the invariants"
  (let (rows reached)
    (dolist (spec test-niwa-publication-async--yield-points)
      (test-niwa-publication-async--fixture
       (lambda (session buffer)
         (let ((fixture (test-niwa-publication-async--recovery-rows session buffer))
               (point (car spec)))
           (dolist (injection (or (nth 4 spec) '(quit takeover takeover-quit reentry teardown)))
             ;; Adoption skips publication.  Keep barrier as the clean landed
             ;; control instead of repeating it at every skipped write.
             (dolist (two (cond ((memq point '(final-clock final-read post-clock)) '(landed))
                                ((eq point 'observed-rebind) '(landed-retry))
                                ((and (eq injection 'takeover)
                                      ;; On dff7b191 these five landed rows never fired.
                                      (not (memq point '(reservation artifact commit
                                                                     committed finish))))
                                 '(nil t landed))
                                (t '(nil t))))
               (pcase-let ((`(,fired . ,violations)
                            (test-niwa-publication-async--interleave fixture point injection two)))
                 (when fired (cl-pushnew point reached))
                 (unless (eq fired (not (and (eq point 'barrier) (eq two 'landed))))
                   (push (list 'unexpected-reachability fired) violations))
                 (when violations
                   (push (list point injection (pcase two ('nil 'one) ('t 'two) (_ two))
                               violations)
                         rows)))))))))
    ;; Printed whole: ERT elides nested lists.
    (should (equal "" (let ((print-level nil) (print-length nil))
                        (if rows (format "%S" rows) ""))))
    ;; Every yield point was reached in some row.
    (should (equal nil (cl-set-difference
                        (mapcar #'car test-niwa-publication-async--yield-points)
                        reached)))))

(provide 'test-niwa-session-publication-async)
;;; test-niwa-session-publication-async.el ends here
