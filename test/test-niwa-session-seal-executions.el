;;; test-niwa-session-seal-executions.el --- Executions and agents across a seal -*- lexical-binding: t -*-

;;; Commentary:

;; Reopen, Fork, native compaction, request evidence and agent rows look for
;; an earlier execution, message or agent by identity.  Each answers alike
;; whether the turn holding it is sealed or not.

;;; Code:

(require 'niwa-acp-compaction)
(require 'niwa-agent-control)
(require 'niwa-chat)
(require 'niwa-collaboration)
(require 'niwa-collaboration-projection)
(require 'niwa-compact-evidence)
(require 'niwa-execution)
(require 'niwa-execution-transcript)
(require 'niwa-history-search)
(require 'niwa-models)
(require 'niwa-prompt-index)
(require 'niwa-session-fork)
(require 'niwa-session-persistence)
(require 'niwa-session-rewind)
(require 'niwa-session-seal)
(require 'niwa-tool-render-data)
(require 'niwa-workspace-resource)
(require 'niwa-compact-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-compact-test-support"))
(require 'niwa-session-seal-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-seal-test-support"))
(require 'niwa-session-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-test-support"))

(niwa-deftest niwa-session-persistence-reconcile-lost-execution-segments/sealed (:quiet t)
  (pcase-dolist (`(,seal ,nested) '((nil nil) (t nil) (nil t) (t t)))
    (ert-info ((format "sealed %S, nested %S" seal nested))
      (test-niwa-session-seal-executions--with-root
       (lambda (session buffer)
         (test-niwa-session-seal-executions--succeeded session buffer seal nested)
         ;; Reopening repairs every older segment from the current one, and
         ;; a third segment finds the completion in the second.
         (dolist (rotate '(nil t))
           (when rotate
             (should (niwa-session-artifacts-rotate-segment session buffer "Zusammenfassung — ü")))
           (let ((reads niwa-session-seal-reads) lost repaired)
             (niwa-session-persistence-reconcile-lost-execution-segments
              session
              (niwa-session-artifacts-segment-path
               (niwa-session-save-path session) (niwa-session-current-segment session))
              (lambda (artifact) (push artifact repaired)) (lambda (facts) (push facts lost)))
             (should-not lost)
             (should (equal '("archived") (mapcar (lambda (artifact) (test-niwa-session-seal-executions--state
                                                                      (plist-get artifact :content)))
                                                  repaired)))
             (should (= reads niwa-session-seal-reads)))))))))

(niwa-deftest niwa-session-fork-create/sealed-successor (:quiet t)
  (dolist (seal '(nil t))
    ;; Turn 6 is in the tail; turn 2 cuts inside the part, after the completion.
    (dolist (id '("fork-6" "fork-2"))
      (ert-info ((format "%s, sealed %S" id seal))
        (test-niwa-session-seal-executions--with-root
         (lambda (session buffer)
           (test-niwa-session-seal-executions--succeeded session buffer seal)
           (let ((child (cl-letf (((symbol-function 'niwa--run-session-start-hooks) #'ignore)
                                  ((symbol-function 'niwa-model-apply-session-policy) #'ignore))
                          (niwa-session-fork-create
                           buffer (niwa-session-rewind-resolve-fork-target session (list :fork-point-id id))
                           'conversation))))
             (unwind-protect
                 (should (equal "archived"
                                (test-niwa-session-seal-executions--state
                                 (niwa-session-persistence--segment-text
                                  (buffer-local-value 'niwa--session child)
                                  (niwa-session-artifacts-segment-path
                                   (niwa-session-save-path (buffer-local-value 'niwa--session child)) 1)))))
               (test-niwa-session-persistence--release-and-kill
                child (buffer-local-value 'niwa--session child))))))))))

(defun test-niwa-session-seal-executions--native (seal)
  "Return a child's transcript after native compaction, first sealed when SEAL."
  (let (result)
    (test-niwa-compact--with-persisted-agent
        (agent-buffer invocation session canonical-path parent-buffer)
      (with-current-buffer parent-buffer (niwa-session-artifacts-save session parent-buffer t))
      (setq-local niwa--session session)
      (test-niwa-compact--insert-agent-task invocation "original" "Preserve the task — ü.")
      (insert (test-niwa-session-seal-executions--row
               "t0" '(:kind bash :execution-id "x0" :state completed :execution-output "Ausgabe — 語"))
              (propertize "Erste Antwort\n" 'gptel 'response))
      (test-niwa-session-seal-executions--turns 1 7)
      (should (niwa-agent-conversation-save invocation))
      (when seal
        (let ((niwa-session-seal-threshold 10)) (should (niwa-session-seal-child invocation)))
        (should-not (string-search "x0" (buffer-string))))
      (setf (niwa-engine-info invocation) (list :buffer agent-buffer :position (point-max-marker)))
      (goto-char (point-max))
      (dolist (update '(((status . "in_progress"))
                        ((status . "completed") (summary . [((type . "text") (text . "Neue Zusammenfassung"))]))))
        (niwa-acp-compaction-observe
         invocation "native" (append '((sessionUpdate . "compaction_update") (compactionId . "child")) update)))
      (setq result (list (buffer-substring-no-properties
                          (niwa-session-artifacts-content-start (current-buffer)) (point-max))
                         (plist-get (niwa-execution-transcript-pending-render-data agent-buffer "t0")
                                    :execution-output))))
    result))

(niwa-deftest niwa-acp-compaction-observe/sealed-execution (:quiet t)
  (let ((control (test-niwa-session-seal-executions--native nil)))
    (should (string-search "Neue Zusammenfassung" (car control)))
    (should (equal "Ausgabe — 語" (cadr control)))
    (should (equal control (test-niwa-session-seal-executions--native t)))))

(defun test-niwa-session-seal-executions--received (seal)
  "Return the retained request in a later segment's tail, sealed before it when SEAL."
  (test-niwa-session-seal-executions--with-root
   (lambda (session buffer)
     (test-niwa-session-seal-executions--turns 0 2)
     (niwa-session-artifacts-save session buffer t)
     (should (niwa-session-artifacts-rotate-segment
              session buffer "Zusammenfassung — ü"
              :tail-text (concat "Alte Frage — ü\n" (propertize "Alte Antwort\n" 'gptel 'response))))
     (test-niwa-session-seal-executions--turns 2 8)
     (insert (propertize (concat "<agent-message type=\"REQUEST\" sender=\"S\" recipient=\"/root\""
                                 " request_id=\"R\" task_session=\"T\">\nAuftrag — ü\n</agent-message>\n")
                         'gptel 'ignore)
             (niwa--format-hook-audit-record '(:type mailbox-receipt :id "request:R")))
     (test-niwa-session-seal-executions--settle session buffer seal)
     (should (eq seal (and (niwa-selection-sealed-parts) t)))
     (niwa-workspace-resource--received "request:R" 'REQUEST "S" "T" "R" 2))))

(niwa-deftest niwa-workspace-resource--received/sealed (:quiet t)
  (dolist (seal '(nil t))
    (ert-info ((format "sealed %S" seal))
      (should (equal "Auftrag — ü" (test-niwa-session-seal-executions--received seal))))))

(niwa-deftest niwa-session-seal--cut/running-work (:quiet t)
  (test-niwa-session-seal-executions--with-root
   (lambda (session buffer)
     (cl-flet ((start (id facts)
                 (niwa--insert-user-turn (format "Starte %s — ü" id))
                 (insert (test-niwa-session-seal-executions--row id facts)
                         (propertize "Gestartet\n" 'gptel 'response)))
               (tail () (let ((cut (niwa-session-seal--cut buffer)))
                          (buffer-substring-no-properties cut (min (point-max) (+ cut 9))))))
       (test-niwa-session-seal-executions--turns 0 2)
       (start "s1" '(:kind collaboration-event :event started :path "/root/a1" :agent-id "a1" :status running))
       (test-niwa-session-seal-executions--turns 3 5)
       (start "x1" '(:kind bash :execution-id "e1" :state running :live-execution-p t))
       (test-niwa-session-seal-executions--turns 6 9)
       (setf (niwa-session-agent-registry session)
             (list (cons "/root/a1" (niwa-agent-record--create :id "a1" :path "/root/a1" :activity 'running))))
       ;; A running agent's row is sealed; a running execution's stays.
       (should (equal "Starte x1" (tail)))
       (should (niwa-tool-render-data-update buffer "x1" '(:state completed :live-execution-p nil)))
       (should (string-prefix-p "Frage 7" (tail)))))))

;; A command can run for many turns, and every settled one attempts a seal.
(niwa-deftest niwa-session-seal-turn/running-cost (:quiet t)
  (test-niwa-session-seal-executions--with-root
   (lambda (session buffer)
     (let ((searches 0) (running t)
           (collect (symbol-function 'niwa-session-artifacts-collect-prompts))
           (blocks (symbol-function 'niwa-tool-render-data-blocks)))
       (cl-labels ((start (id)
                     (niwa--insert-user-turn "Starte — ü")
                     (insert (test-niwa-session-seal-executions--row
                              id (list :kind 'bash :execution-id (concat "e" id) :state 'running :live-execution-p t))
                             (propertize "Gestartet\n" 'gptel 'response)))
                   (settle (from to)
                     (test-niwa-session-seal-executions--turns from to)
                     (setf (niwa-session-turn-count session) (+ to 2))
                     (test-niwa-session-seal-executions--settle session buffer nil)
                     (setq searches 0)
                     (let ((niwa-session-seal-threshold 10))
                       (cl-letf (((symbol-function 'niwa-session-artifacts-collect-prompts)
                                  (lambda (&rest args) (cl-incf searches) (apply collect args)))
                                 ((symbol-function 'niwa-tool-render-data-blocks)
                                  (lambda (&rest args) (cl-incf searches) (apply blocks args)))
                                 ;; Each row's facts are read in one pass, not searched for by id.
                                 ((symbol-function 'niwa-tool-render-data-segment-bounds)
                                  (lambda (&rest _) (error "Searched the transcript for a row")))
                                 ((symbol-function 'niwa-execution-live-p)
                                  (lambda (_ id) (and running (equal id "ex1")))))
                         (niwa-session-seal-turn session buffer)))))
         (start "x1")
         (should-not (settle 0 4))
         (should (< 0 searches))
         ;; It still runs: later turns look for nothing.
         (should-not (settle 4 5))
         (should-not (settle 5 6))
         (should (= 0 searches))
         (should (equal 3 (car niwa-session-seal--skipped)))
         ;; Rotated away, it no longer concerns this segment.
         (should (niwa-session-artifacts-rotate-segment session buffer "Zusammenfassung — ü"))
         (should (settle 6 11)))))))

(niwa-deftest niwa-session-seal-turn/running-settles (:quiet t)
  (test-niwa-session-seal-executions--with-root
   (lambda (session buffer)
     (let ((running t) (niwa-session-seal-threshold 10))
       (cl-letf (((symbol-function 'niwa-execution-live-p) (lambda (&rest _) running)))
         (niwa--insert-user-turn "Starte — ü")
         (insert (test-niwa-session-seal-executions--row
                  "x1" '(:kind bash :execution-id "ex1" :state running :live-execution-p t))
                 (propertize "Gestartet\n" 'gptel 'response))
         (test-niwa-session-seal-executions--turns 0 6)
         (setf (niwa-session-turn-count session) 7)
         (niwa-session-artifacts-stabilize-gptel-bounds)
         (niwa-session-artifacts-save session buffer t)
         (niwa-session-seal-settled session buffer)
         (should-not niwa-selection-sealed)
         (should (equal "ex1" (car niwa-session-seal--blocked)))
         (should (niwa-tool-render-data-update buffer "x1" '(:state completed :live-execution-p nil)))
         (setq running nil)
         (niwa-session-artifacts-save session buffer t)
         (niwa-session-seal-settled session buffer)
         (should niwa-selection-sealed)
         (should-not niwa-session-seal--blocked))))))

;; A Fork retains no agents, so none of its rows runs.
(niwa-deftest niwa-session-fork-create/sealed-agent-start (:quiet t)
  (dolist (seal '(nil t))
    (dolist (status '(running completed))
      (ert-info ((format "%s, sealed %S" status seal))
        (test-niwa-session-seal-executions--with-root
         (lambda (session buffer)
           (niwa--insert-user-turn "Starte — ü")
           (insert (test-niwa-session-seal-executions--row
                    "s1" '(:kind collaboration-event :event started :path "/root/a1" :agent-id "a1" :status running))
                   (propertize "Gestartet\n" 'gptel 'response))
           (setf (niwa-session-turn-count session) 1
                 (niwa-session-agent-transcripts session)
                 (list (list "a1" :agent-path "/root/a1" :status status :parent-turn 1)))
           (test-niwa-session-seal-executions--turns 0 7)
           (setf (niwa-session-turn-count session) 8)
           (test-niwa-session-seal-executions--settle session buffer seal)
           (let ((child (cl-letf (((symbol-function 'niwa--run-session-start-hooks) #'ignore)
                                  ((symbol-function 'niwa-model-apply-session-policy) #'ignore))
                          (niwa-session-fork-create
                           buffer (niwa-session-rewind-resolve-fork-target session '(:fork-point-id "fork-6"))
                           'conversation))))
             (unwind-protect
                 (with-current-buffer child
                   (should (assoc "a1" (niwa-session-agent-transcripts niwa--session)))
                   (should (eq (and (eq status 'completed) status) (niwa-view-agent-start-status "a1" 'running))))
               (test-niwa-session-persistence--release-and-kill
                child (buffer-local-value 'niwa--session child))))))))))

;; An execution running at the cut, in its own row or below an eval, then
;; lost with Emacs or settled late: the sealed transcript reads as the uncut.
(defun test-niwa-session-seal-executions--running (seal nested settled &optional poll)
  "Return what readers say of an execution running at a cut, made when SEAL.
NESTED puts it below an eval call.  With SETTLED it finishes and a second
seal may pass it, else the reopen loses it; with `row' nothing but its start
row says so.  A poll sees it running first:
with POLL `sealed' its row precedes the second cut, with `tail' it stays
behind it, and with `resealed' a third seal passes it."
  (let ((id (if nested "s1/1" "s1")) (turn 3) result)
    (test-niwa-session-seal-executions--with-root
     (lambda (session buffer)
       (cl-flet ((turns (count)
                   (test-niwa-session-seal-executions--turns turn (cl-incf turn count))
                   (setf (niwa-session-turn-count session) (1+ turn)))
                 (poll ()
                   (goto-char (point-max))
                   (niwa--insert-user-turn "Nachfrage — ü")
                   (insert (test-niwa-session-seal-executions--row
                            "p1" '(:kind monitor :execution-id "x1" :state running
                                   :execution-control poll :control-succeeded-p t))
                           (propertize "Läuft noch\n" 'gptel 'response))
                   (setf (niwa-session-turn-count session) (1+ (cl-incf turn)))))
         (let ((facts '(:kind monitor :execution-id "x1" :state running :live-execution-p t))
               (restore-monitors (symbol-function 'niwa-agent-control-restore-lost-monitors))
               (directory (niwa-session-save-path session)) restored lost)
           (test-niwa-session-seal-executions--turns 0 2)
           (niwa--insert-user-turn "Starte — ü")
           (insert (test-niwa-session-seal-executions--row
                    "s1" (if nested (list :kind 'eval :calls (list (list :id id :tool "monitor" :render-data facts)))
                           facts))
                   (propertize "Gestartet\n" 'gptel 'response))
           (when (eq poll 'sealed) (poll))
           (turns 5)
           (test-niwa-session-seal-executions--settle session buffer seal)
           (when seal
             (should (= 1 (length (niwa-selection-sealed-parts))))
             (should (string-search "Starte" (buffer-string))))
           (when (memq poll '(tail resealed)) (poll))
           (when settled
             (if (eq settled 'row)
                 (should (niwa-tool-render-data-update buffer "s1" '(:state completed :live-execution-p nil)))
               (niwa-execution-transcript-handle-event
                (list :type 'terminal :session session :data-buffer buffer :tool-use-id id
                      :facts '(:kind monitor :execution-id "x1" :state completed :outcome success)
                      :whole-output "fertig — 語")))
             (turns (if (memq poll '(tail resealed)) 1 4))
             (test-niwa-session-seal-executions--settle session buffer seal)
             (when seal
               (should (= 2 (length (niwa-selection-sealed-parts))))
               (should-not (string-search "Starte" (buffer-string)))
               (should (eq (and (memq poll '(tail resealed)) t)
                           (and (string-search "Nachfrage" (buffer-string)) t))))
             (when (eq poll 'resealed)
               (turns 4)
               (test-niwa-session-seal-executions--settle session buffer seal)
               (when seal
                 (should (= 3 (length (niwa-selection-sealed-parts))))
                 (should-not (string-search "Nachfrage" (buffer-string))))))
           (test-niwa-session-persistence--release-and-kill buffer session)
           (cl-letf (((symbol-function 'niwa-agent-control-restore-lost-monitors)
                      (lambda (session monitors &rest rest)
                        (setq lost (mapcar (lambda (facts) (plist-get facts :execution-id)) monitors))
                        (apply restore-monitors session monitors rest))))
             (unwind-protect
                 (progn
                   (setq restored (niwa-session-persistence-restore directory))
                   (with-current-buffer restored
                     (let ((text (niwa-session-seal-transcript-text niwa--session restored)))
                       (setq result
                             (list :lost lost
                                   :states (let ((at 0) states)
                                             (while (string-match ":state \\([a-z]+\\)" text at)
                                               (push (match-string 1 text) states)
                                               (setq at (match-end 0)))
                                             states)
                                   :browser (cl-loop for record in (niwa-collaboration--canonical-records restored)
                                                     when (equal "tool" (plist-get record :kind))
                                                     collect (list (plist-get record :id) (plist-get record :status)
                                                                   (plist-get record :result))))))
                     ;; What a compaction carries into the next segment.
                     (setq result
                           (append result
                                   (cl-loop for (kind entries) on
                                            (niwa-execution-transcript-prepare-archive
                                             restored
                                             (append (niwa-transcript-audit-facts 'archived)
                                                     (niwa-compact-evidence-archived-tool-use-ids
                                                      (point-min) (point-max))))
                                            by #'cddr
                                            append (list kind (cl-loop for (id . data) in (cl-sort entries #'string< :key #'car)
                                                                       collect (list id (plist-get data :execution-id)
                                                                                     (plist-get data :state)))))))))
               (test-niwa-session-persistence--release-and-kill
                restored (and restored (buffer-local-value 'niwa--session restored)))))))))
    result))

(niwa-deftest niwa-session-seal--live-limit/matrix (:quiet t)
  (let ((control (test-niwa-session-seal-executions--running nil ,nested ',settled ',poll))
        (sealed (test-niwa-session-seal-executions--running t ,nested ',settled ',poll)))
    (should (equal ',expected (list (plist-get control :lost) (plist-get control :states))))
    (should (assoc "tool-s1" (plist-get control :browser)))
    ;; A reopen archives a finished execution's poll row.  One in an
    ;; immutable part keeps the state it saw; no other reading differs.
    (when (and ',settled (memq ',poll '(sealed resealed)))
      (should (equal "running" (car (plist-get sealed :states))))
      (setcar (plist-get sealed :states) "archived"))
    (should (equal control sealed)))
  (nested settled poll expected)
  nil nil nil (("x1") ("lost"))
  t nil nil (("x1") ("lost"))
  nil t nil (nil ("completed"))
  t t nil (nil ("completed"))
  nil nil sealed (("x1" "x1") ("lost" "lost"))
  nil t sealed (nil ("archived" "completed"))
  nil t tail (nil ("archived" "completed"))
  nil t resealed (nil ("archived" "completed"))
  nil row sealed (nil ("archived" "completed"))
  nil row tail (nil ("archived" "completed"))
  nil row resealed (nil ("archived" "completed"))
  t t sealed (nil ("archived" "completed"))
  t t tail (nil ("archived" "completed"))
  t t resealed (nil ("archived" "completed")))

;; Uncut and not reopened, where the poll row still says `running'.
(niwa-deftest niwa-execution-transcript-prepare-archive/ended-poll (:quiet t)
  (test-niwa-session-seal-executions--with-root
   (lambda (_session buffer)
     (cl-flet ((row (id &rest facts)
                 (insert (test-niwa-session-seal-executions--row id (append facts '(:state running)))))
               (ids (kind) (mapcar #'car (plist-get (niwa-execution-transcript-prepare-archive buffer '("p1" "p2"))
                                                    kind))))
       (niwa--insert-user-turn "Überwache — ü")
       (row "p1" :kind 'monitor :execution-id "x1" :execution-control 'poll)
       (row "p2" :kind 'monitor :execution-id "x2" :execution-control 'poll)
       (should (equal '("p1" "p2") (ids :live)))
       ;; An eval call started it, so only a record of its nested call ends it.
       (insert (niwa--format-hook-audit-record
                '(:type execution-completion :tool-use-id "s1/1"
                  :render-data (:kind monitor :execution-id "x1" :state completed))))
       (should (equal '("p2") (ids :live)))
       (should (equal '("p1") (ids :completed)))))))

(niwa-deftest niwa-session-artifacts--live-sidecar/fork-first-prompt (:quiet t)
  (pcase-dolist (`(,seal ,rotate) '((nil nil) (t nil) (nil t) (t t)))
    ;; Turn 6 keeps the sealed part, turn 2 cuts inside it.
    (dolist (id '("fork-6" "fork-2"))
      (ert-info ((format "%s, sealed %S, compacted %S" id seal rotate))
        (test-niwa-session-seal-executions--with-root
         (lambda (session buffer)
           (niwa--insert-user-turn (concat "Erste Frage — ü" (make-string 90 ?x)))
           (insert (propertize "Antwort\n" 'gptel 'response))
           (when rotate
             (setf (niwa-session-turn-count session) 1)
             (test-niwa-session-seal-executions--settle session buffer nil)
             (should (niwa-session-artifacts-rotate-segment session buffer "Zusammenfassung — ü")))
           (test-niwa-session-seal-executions--turns 0 7)
           (setf (niwa-session-turn-count session) 8)
           (test-niwa-session-seal-executions--settle session buffer seal)
           (let ((child (cl-letf (((symbol-function 'niwa--run-session-start-hooks) #'ignore)
                                  ((symbol-function 'niwa-model-apply-session-policy) #'ignore))
                          (niwa-session-fork-create
                           buffer (niwa-session-rewind-resolve-fork-target session (list :fork-point-id id))
                           'conversation))))
             (unwind-protect
                 (should (equal (concat "Erste Frage — ü" (make-string 90 ?x))
                                (niwa-session-checkpoint-first-user-message
                                 (buffer-local-value 'niwa--session child))))
               (test-niwa-session-persistence--release-and-kill
                child (buffer-local-value 'niwa--session child))))))))))

(provide 'test-niwa-session-seal-executions)
;;; test-niwa-session-seal-executions.el ends here
