;;; test-niwa-collaboration-projection-sealed.el --- Sealed parts in the browser projection -*- lexical-binding: t -*-

;;; Commentary:

;; A room of a sealed transcript shows the records of its uncut control, and
;; projects each sealed part once.

;;; Code:

(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name)) "helpers"))
(require 'niwa-session-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-test-support"))
(require 'gptel)
(require 'niwa-chat)
(require 'niwa-collaboration)
(require 'niwa-collaboration-agent)
(require 'niwa-collaboration-artifact-history)
(require 'niwa-collaboration-background)
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-history)
(require 'niwa-collaboration-projection)
(require 'niwa-models)
(require 'niwa-session-artifacts)
(require 'niwa-session-persistence)
(require 'niwa-session-rewind)
(require 'niwa-session-seal)
(require 'niwa-tool-render-data)
(require 'niwa-tools)

(defun test-niwa-sealed-projection--tool (id name args result &optional data)
  "Insert a settled call ID of tool NAME with ARGS, RESULT and render DATA."
  (insert "#+begin_tool\n"
          (propertize (concat (prin1-to-string (list :name name :args args)) "\n" result "\n"
                              (if data (niwa-tool-render-data-format data id) ""))
                      'gptel (cons 'tool id))
          "#+end_tool\n"))

(defun test-niwa-sealed-projection--audit (&rest record)
  "Insert the hidden audit RECORD."
  (insert (niwa--format-hook-audit-record record)))

(defun test-niwa-sealed-projection--mail (type sender id body)
  "Insert mail of TYPE from SENDER about execution ID, or none, with BODY."
  (insert (format "<agent-message type=%S sender=%S%s>\n%s\n</agent-message>\n"
                  type sender
                  (if id (format " execution_id=%S command=\"make ü\" termination=\"exited\" outcome=\"success\" exit_code=\"0\"" id)
                    "")
                  body)))

(defun test-niwa-sealed-projection--turns (from to)
  "Append settled multibyte turns FROM below TO to the current buffer.
Prompts, answers, mail, calls and summaries repeat across turns, so their
identities depend on every earlier turn."
  (goto-char (point-max))
  (cl-loop for i from from below to do
           (niwa--insert-user-turn (if (cl-evenp i) "Weiter — ü" (format "Frage %d 日本" i)))
           (pcase (mod i 6)
             ((or 1 5) (test-niwa-sealed-projection--audit
                 :type 'guest-prompt :name "Gäst"
                 :shared (list :itemId "doc" :questionId (format "q%d" i) :title "Dök")))
             (2 (test-niwa-sealed-projection--audit :type 'guest-prompt :name "Bö"))
             (4 (test-niwa-sealed-projection--audit :type 'background-event)))
           (insert "#+begin_reasoning\n" (propertize "Denke — ü\n" 'gptel 'ignore) "#+end_reasoning\n")
           (dotimes (n 4)
             (test-niwa-sealed-projection--tool
              (format "read-%d-%d" i n) "read" (list :file_path (format "/tmp/ü%d" n)) "gelesen 日本"))
           (test-niwa-sealed-projection--tool nil "grep" '(:pattern "ü") "gleich")
           (test-niwa-sealed-projection--tool
            (format "bash-%d" i) "bash" (list :command "make 日本") "fertig"
            (list :kind 'bash :state 'completed :status 'success :outcome 'success :termination 'exited
                  :exit-code 0 :execution-id (format "exec-%d" i) :execution-output (format "Ausgabe %d ü" i)))
           (test-niwa-sealed-projection--audit
            :type 'execution-breadcrumb :owner "/root" :execution-id (format "exec-%d" i)
            :tool-use-id (format "bash-%d" i) :command "make 日本" :facts '(:kind bash :outcome success))
           ;; Delivered again every turn: only the first one is a record.
           (test-niwa-sealed-projection--mail "EXECUTION" "/root/kind" "exec-shared" "geteilt ü")
           (test-niwa-sealed-projection--mail "EXECUTION" "/root/kind" (format "kind-%d" i) (format "Kind %d 語" i))
           (test-niwa-sealed-projection--mail "MAIL" "/root/kind" nil "Hallo — 日本")
           (test-niwa-sealed-projection--mail "MONITOR" "/root" "watch" "bereit ü")
           (insert (propertize "Antwort gleich — 語\n" 'gptel 'response)
                   (niwa-tool-render-data-format
                    '(:kind request-summary :elapsed-seconds 75
                      :started-at 1761730000.0 :finished-at 1761730075.0))
                   "\n")
           (test-niwa-sealed-projection--audit
            :type 'fork-point :fork-point-id (format "fork-%d" i) :cum-turn (1+ i))))

(defun test-niwa-sealed-projection--save (session buffer)
  "Save settled SESSION's BUFFER without sealing it."
  (niwa-session-artifacts-stabilize-gptel-bounds)
  (let ((niwa-session-seal-threshold most-positive-fixnum))
    (niwa-session-artifacts-save session buffer t)))

(defun test-niwa-sealed-projection--cut (session buffer)
  "Seal SESSION's settled BUFFER, or fail with the reason it stayed uncut."
  (or (niwa-session-seal-turn session buffer)
      (ert-fail (list "Not sealed" niwa-session-seal--skipped))))

(defun test-niwa-sealed-projection--seal (session buffer from to)
  "Append turns FROM below TO to SESSION's BUFFER, save and seal them."
  (test-niwa-sealed-projection--turns from to)
  (setf (niwa-session-turn-count session) to)
  (test-niwa-sealed-projection--save session buffer)
  (test-niwa-sealed-projection--cut session buffer))

(defmacro test-niwa-sealed-projection--with-session (&rest body)
  "Run BODY in the root buffer `buf' of an empty saved `session'.
FRAMES collects what its `room' broadcasts, newest first."
  (declare (indent 0))
  `(cl-destructuring-bind (session . tempdir)
       (test-niwa-session-persistence--make-materialized-session)
     (unwind-protect
         (let* ((buf (get-buffer "*test-data-buf*")) (niwa-session-seal-threshold 10)
                (niwa-session-seal--cache nil) (niwa-compact-evidence-tail-turns 1)
                (room (test-niwa-sealed-projection--room session buf)) frames)
           (ignore room)
           (niwa-tools-register)
           (cl-letf (((symbol-function 'niwa-collaboration--broadcast)
                      (lambda (_room frame) (push frame frames))))
             (with-current-buffer buf
               (setq-local niwa--session session)
               (niwa-session-set-root-buffer session buf)
               (delete-region (niwa-session-artifacts-content-start buf) (point-max))
               ,@body)))
       (test-niwa-session-persistence--cleanup tempdir))))

(defun test-niwa-sealed-projection--room (session buffer)
  "Return an unconnected room for SESSION's BUFFER."
  (list :session session :data-buffer buffer :transport 'test :records nil
        :pending-tools nil :guests (make-hash-table :test #'eql)
        :tool-call-occurrences (make-hash-table :test #'equal)))

(defun test-niwa-sealed-projection--uncut (session buffer &optional path)
  "Return the records of SESSION's BUFFER joined with its sealed parts.
PATH is the owner of a child transcript."
  (let ((text (niwa-session-seal-transcript-text session buffer))
        (directory (buffer-local-value 'default-directory buffer)))
    (with-temp-buffer
      (niwa--transcript-org-mode)
      (setq-local niwa--session session default-directory directory)
      (insert text)
      (niwa-collaboration--canonical-records (current-buffer) nil nil nil path))))

(defun test-niwa-sealed-projection--record-frames (frames)
  "Return the record and remove frames among FRAMES."
  (cl-remove-if-not (lambda (frame) (member (plist-get frame :t) '("record" "remove"))) frames))

(defun test-niwa-sealed-projection--same (expected actual)
  "Assert that records ACTUAL equal EXPECTED, naming the first difference."
  (cl-loop for old in expected for new in actual for n from 0
           unless (equal old new) do (ert-fail (list n :uncut old :sealed new)))
  (should (= (length expected) (length actual))))

(niwa-deftest niwa-collaboration--canonical-records/sealed (:quiet t)
  ,test
  (test)
  :doc "one and several sealed parts project the uncut records, with and without a cache"
  (test-niwa-sealed-projection--with-session
    (insert (niwa-session-artifacts-summary-block "Übergabe — 日本"))
    (test-niwa-sealed-projection--turns 0 3)
    (let ((cache (niwa-collaboration--projection-cache-create)) (n 0))
      ;; The later cuts are at two guests' prompts and a background event.
      (dolist (range '((3 . 4) (4 . 6) (6 . 9) (9 . 11)))
        (test-niwa-sealed-projection--turns (car range) (cdr range))
        (setf (niwa-session-turn-count session) (cdr range))
        (test-niwa-sealed-projection--save session buf)
        (let ((uncut (niwa-collaboration--canonical-records buf nil nil cache)))
          (test-niwa-sealed-projection--cut session buf)
          (should (= (cl-incf n) (length (niwa-selection-sealed-parts))))
          (test-niwa-sealed-projection--same uncut (niwa-collaboration--canonical-records buf nil nil cache))
          (test-niwa-sealed-projection--same uncut (niwa-collaboration--canonical-records buf))
          (test-niwa-sealed-projection--same uncut (test-niwa-sealed-projection--uncut session buf))))
      :doc "the fixture reaches every kind of cross-part state"
      (let ((records (niwa-collaboration--canonical-records buf nil nil cache)))
        (should (equal "compaction" (plist-get (car records) :kind)))
        (dolist (kind '("user" "assistant" "thinking" "tool" "execution" "agent-notice"
                        "monitor-event" "request-summary"))
          (should (cl-find kind records :key (lambda (r) (plist-get r :kind)) :test #'equal)))
        (dolist (key '(:guest :shared :item :forkPoint :activity))
          (should (cl-some (lambda (r) (plist-get r key)) records)))
        (should (= (length records) (length (delete-dups (mapcar (lambda (r) (plist-get r :id)) records)))))
        (should (= 1 (cl-count "exec-shared" records :test #'equal
                               :key (lambda (r) (plist-get (plist-get r :execution) :id)))))
        :doc "callers own the records they get"
        (dolist (record records)
          (plist-put record :id "rewritten")
          (plist-put record :guest "rewritten"))
        (test-niwa-sealed-projection--same (niwa-collaboration--canonical-records buf)
                                           (niwa-collaboration--canonical-records buf nil nil cache))))))

(niwa-deftest niwa-collaboration--publish/sealed (:quiet t)
  ,test
  (test)
  :doc "a seal changes no record of an open room, and later publishes read no part"
  (test-niwa-sealed-projection--with-session
    (test-niwa-sealed-projection--turns 0 4)
    (test-niwa-sealed-projection--save session buf)
    (niwa-collaboration--publish room)
    (should (test-niwa-sealed-projection--record-frames frames))
    (cl-loop for (from . to) in '((4 . 7) (7 . 10)) do
             (test-niwa-sealed-projection--turns from to)
             (setf (niwa-session-turn-count session) to)
             (test-niwa-sealed-projection--save session buf)
             (niwa-collaboration--publish room)
             (let ((before (copy-tree (plist-get room :records))))
               (setq frames nil)
               (test-niwa-sealed-projection--cut session buf)
               (niwa-collaboration--publish room)
               (should-not (test-niwa-sealed-projection--record-frames frames))
               (test-niwa-sealed-projection--same before (plist-get room :records))))
    (let ((reads niwa-session-seal-reads))
      (niwa-collaboration--publish room)
      (test-niwa-sealed-projection--turns 10 11)
      (niwa-collaboration--publish room)
      (should (= reads niwa-session-seal-reads))
      (should (test-niwa-sealed-projection--record-frames frames))
      (test-niwa-sealed-projection--same (test-niwa-sealed-projection--uncut session buf)
                                         (niwa-collaboration--room-canonical-records room))))
  :doc "a room opened after a seal and after a cold reopen shows the uncut records"
  (test-niwa-sealed-projection--with-session
    (test-niwa-sealed-projection--turns 0 4)
    (test-niwa-sealed-projection--save session buf)
    (let ((uncut (niwa-collaboration--canonical-records buf))
          (directory (niwa-session-save-path session)) restored)
      (test-niwa-sealed-projection--cut session buf)
      (test-niwa-sealed-projection--same uncut (niwa-collaboration--room-canonical-records room))
      (test-niwa-session-persistence--release-and-kill buf session)
      (unwind-protect
          (progn
            (setq restored (niwa-session-persistence-restore
                            directory nil nil (niwa-session-workspace session)))
            (let ((room (test-niwa-sealed-projection--room
                         (buffer-local-value 'niwa--session restored) restored)))
              (should (niwa-selection-sealed-parts restored))
              (test-niwa-sealed-projection--same uncut (niwa-collaboration--room-canonical-records room))
              (let ((reads niwa-session-seal-reads))
                (test-niwa-sealed-projection--same uncut (niwa-collaboration--room-canonical-records room))
                (should (= reads niwa-session-seal-reads)))))
        (test-niwa-session-persistence--release-and-kill
         restored (and (buffer-live-p restored) (buffer-local-value 'niwa--session restored)))))))

(niwa-deftest niwa-collaboration--canonical-records/sealed-rewind (:quiet t)
  ,test
  (test)
  :doc "Rewind into a part drops its cache entry, keeps the earlier one and shows the uncut records"
  (test-niwa-sealed-projection--with-session
    (test-niwa-sealed-projection--seal session buf 0 4)
    (test-niwa-sealed-projection--seal session buf 4 7)
    (niwa-collaboration--room-canonical-records room)
    (let* ((cache (plist-get room :projection-cache))
           (first (niwa-sealed-part-sha256 (car (niwa-selection-sealed-parts))))
           (keys (lambda () (hash-table-keys (niwa-collaboration--projection-cache-parts cache)))))
      (should (= 2 (length (funcall keys))))
      (niwa-session-rewind--commit-rewind
       session buf (niwa-session-rewind-resolve-fork-target session '(:fork-point-id "fork-4")) nil nil)
      (should (= 1 (length (niwa-selection-sealed-parts))))
      (let ((reads niwa-session-seal-reads) (records (niwa-collaboration--room-canonical-records room)))
        (should (= reads niwa-session-seal-reads))
        (test-niwa-sealed-projection--same (test-niwa-sealed-projection--uncut session buf) records))
      (should (equal (list first) (funcall keys))))))

(niwa-deftest niwa-collaboration--canonical-records/sealed-live-inputs (:quiet t)
  ,test
  (test)
  :doc "a completion in the tail, then in a later part, settles an earlier sealed row"
  (test-niwa-sealed-projection--with-session
    (insert "Start ü\n")
    (test-niwa-sealed-projection--tool "bash-late" "bash" '(:command "sleep 語") "gestartet"
                                       '(:kind bash :state yielded :status success :execution-id "late"))
    (insert (propertize "Läuft\n" 'gptel 'response))
    (test-niwa-sealed-projection--seal session buf 0 4)
    (cl-flet ((row () (cl-find "tool-bash-late" (niwa-collaboration--room-canonical-records room)
                               :key (lambda (r) (plist-get r :id)) :test #'equal)))
      (should-not (string-search "zu spät" (plist-get (row) :result)))
      (goto-char (point-max))
      (test-niwa-sealed-projection--audit
       :type 'execution-completion :tool-use-id "bash-late"
       :render-data '(:kind bash :state completed :status success :outcome success
                      :execution-id "late" :execution-output "zu spät ü"))
      (should (equal "zu spät ü" (plist-get (row) :result)))
      (test-niwa-sealed-projection--seal session buf 4 7)
      (should (= 2 (length (niwa-selection-sealed-parts))))
      (should (equal "zu spät ü" (plist-get (row) :result)))
      (let ((reads niwa-session-seal-reads))
        (should (equal "zu spät ü" (plist-get (row) :result)))
        (should (= reads niwa-session-seal-reads)))
      (test-niwa-sealed-projection--same (test-niwa-sealed-projection--uncut session buf)
                                         (niwa-collaboration--room-canonical-records room))))
  :doc "a sealed agent start, direct or from Lisp, shows its agent's current status"
  (test-niwa-sealed-projection--with-session
    (insert "Starte ü\n")
    (cl-flet ((facts (name) (list :kind 'collaboration-event :event 'started :path (concat "/root/" name)
                                  :agent-id name :status 'running))
              (statuses ()
                (cl-loop with records = (niwa-collaboration--room-canonical-records room)
                         for id in '("tool-s1" "tool-e1")
                         for row = (cl-find id records :key (lambda (r) (plist-get r :id)) :test #'equal)
                         collect (plist-get (plist-get row :presentation) :status)))
              (settle (status)
                (dolist (entry (niwa-session-agent-transcripts session))
                  (setf (plist-get (cdr entry) :status) status))))
      (test-niwa-sealed-projection--tool "s1" "agent-start" '(:task_name "a1" :message "m") "Gestartet" (facts "a1"))
      (test-niwa-sealed-projection--tool
       "e1" "eval" '(:expression "(niwa-call-tool \"agent-start\" :task_name \"a2\" :message \"m\")") "Result:\n{}"
       (list :kind 'eval :direct-tool "agent-start" :status 'success
             :calls (list (list :id "e1/1" :order 1 :tool "agent-start" :args '(:task_name "a2" :message "m")
                                :status 'success :result "{}" :render-data (facts "a2")))))
      (insert (propertize "Läuft\n" 'gptel 'response))
      (setf (niwa-session-agent-transcripts session)
            (cl-loop for name in '("a1" "a2") collect (list name :agent-path (concat "/root/" name) :status 'running)))
      (test-niwa-sealed-projection--seal session buf 0 4)
      ;; The session retains no such agent yet.
      (should (equal '("unknown" "unknown") (statuses)))
      (setf (niwa-session-agent-registry session)
            (cl-loop for name in '("a1" "a2") for path = (concat "/root/" name)
                     collect (cons path (niwa-agent-record--create :id name :path path :activity 'running))))
      (should (equal '("running" "running") (statuses)))
      (pcase-dolist (`(,status . ,shown) '((error . "failed") (aborted . "cancelled") (incomplete . "unknown")))
        (settle status)
        (should (equal (list shown shown) (statuses))))
      (settle 'completed)
      (should (equal '("completed" "completed") (statuses)))
      (test-niwa-sealed-projection--same (test-niwa-sealed-projection--uncut session buf)
                                         (niwa-collaboration--room-canonical-records room))))
  :doc "an edited artifact updates its sealed card without reading the part"
  (test-niwa-sealed-projection--with-session
    (let ((path (file-name-concat (niwa-artifact-store-directory (niwa-session-workspace session))
                                  "seite" "index.html")))
      (make-directory (file-name-directory path) t)
      (write-region "eins" nil path nil 'silent)
      (insert "Zeichne ü\n")
      (test-niwa-sealed-projection--tool
       "patch-1" "apply-patch" '(:patch "*** ü") "Applied patch"
       (list :kind 'patch :files (list (list :kind 'add :added 1 :deleted 0 :diff "" :path path))))
      (insert (propertize "Fertig\n" 'gptel 'response))
      (test-niwa-sealed-projection--seal session buf 0 4)
      (cl-flet ((size () (plist-get (cl-find-if (lambda (r) (plist-get r :artifact))
                                                (niwa-collaboration--room-canonical-records room))
                                    :size)))
        (should (= 4 (size)))
        (write-region "zwei und mehr" nil path nil 'silent)
        (niwa-collaboration--artifact-stat-invalidate)
        (let ((reads niwa-session-seal-reads))
          (should (= 13 (size)))
          (should (= reads niwa-session-seal-reads))))))
  :doc "leaving plan mode reprojects only a sealed response with an open proposal"
  (test-niwa-sealed-projection--with-session
    (insert "Plane ü\n" (propertize "Plan:\n<proposed_plan>\n# Schritt 日本\n" 'gptel 'response))
    (test-niwa-sealed-projection--seal session buf 0 4)
    (setf (niwa-session-plan-mode session) t)
    (niwa-collaboration--room-canonical-records room)
    (setf (niwa-session-plan-mode session) nil)
    (test-niwa-sealed-projection--same (test-niwa-sealed-projection--uncut session buf)
                                       (niwa-collaboration--room-canonical-records room))))

(niwa-deftest niwa-collaboration--project-records/sealed (:quiet t)
  ,test
  (test)
  :doc "a pending call keeps its place and binds its row when a seal moves earlier records out"
  (test-niwa-sealed-projection--with-session
    (test-niwa-sealed-projection--turns 0 4)
    (test-niwa-sealed-projection--save session buf)
    (niwa-collaboration--publish room)
    (let ((niwa-collaboration--rooms (make-hash-table :test #'eq)))
      (puthash buf room niwa-collaboration--rooms)
      (niwa-collaboration--pre-tool '(:name "grep" :args (:pattern "neu"))))
    (let* ((entry (car (plist-get room :pending-tools)))
           (id (plist-get entry :id))
           (order (mapcar (lambda (r) (plist-get r :id)) (plist-get room :records))))
      (should (= (plist-get entry :baseline-record-count) (1- (length order))))
      (setq frames nil)
      (test-niwa-sealed-projection--cut session buf)
      (niwa-collaboration--publish room)
      (should-not (test-niwa-sealed-projection--record-frames frames))
      (should (equal order (mapcar (lambda (r) (plist-get r :id)) (plist-get room :records))))
      :doc "its end-of-transcript mark moves with the seal"
      (should (= (point-max) (plist-get entry :baseline-buffer-end)))
      (goto-char (point-max))
      (test-niwa-sealed-projection--tool nil "grep" '(:pattern "neu") "da ü")
      (niwa-collaboration--publish room)
      (should-not (plist-get room :pending-tools))
      (should (equal id (plist-get (car (last (plist-get room :records))) :id))))))

(niwa-deftest niwa-collaboration-sealed-evidence (:quiet t)
  ,test
  (test)
  :doc "result, evidence and source lookups find rows and mail in sealed parts"
  (test-niwa-sealed-projection--with-session
    (test-niwa-sealed-projection--turns 0 1)
    (test-niwa-sealed-projection--tool
     "outer" "ToolCall" '(:expression "ü") "ok"
     '(:kind ptc :outcome completed
       :calls ((:id "outer/1" :tool "bash" :status success
                :render-data (:execution-id "exec-nested" :state completed :execution-output "innen 日本")))))
    (insert (propertize "Gut\n" 'gptel 'response))
    (test-niwa-sealed-projection--turns 1 4)
    (test-niwa-sealed-projection--save session buf)
    (cl-flet ((answers ()
                (niwa-collaboration--publish room)
                (list (niwa-collaboration--forwarded-evidence room "/root/kind" "kind-0")
                      (niwa-collaboration--forwarded-evidence room "/root/kind" "fremd")
                      (plist-get (niwa-collaboration--execution-row-facts buf "bash-0" "exec-0" nil)
                                 :execution-output)
                      (plist-get (niwa-collaboration--execution-row-facts buf "outer/1" "exec-nested" nil)
                                 :execution-output)
                      (niwa-collaboration--background-source room '(:owner "/root" :id "exec-0"))
                      (niwa-collaboration--background-source room '(:owner "/root" :id "exec-nested"))
                      (condition-case nil
                          (niwa-collaboration--background-source room '(:owner "/root" :id "fremd"))
                        (user-error 'unavailable)))))
      (let ((uncut (answers)))
        (should (nth 0 uncut))
        (should (equal "Ausgabe 0 ü" (nth 2 uncut)))
        (should (equal "innen 日本" (nth 3 uncut)))
        (should (equal "outer/1" (plist-get (nth 5 uncut) :toolUseId)))
        (test-niwa-sealed-projection--cut session buf)
        (should (equal uncut (answers))))))
  :doc "a cold session's item history includes its current segment's sealed turns"
  (test-niwa-sealed-projection--with-session
    (test-niwa-sealed-projection--turns 0 7)
    (test-niwa-sealed-projection--save session buf)
    (cl-flet ((texts ()
                (mapcar (lambda (record) (plist-get record :text))
                        (append (plist-get (niwa-collaboration-artifact-history--project session nil "doc")
                                           :conversation)
                                nil))))
      (let ((uncut (texts)))
        (should (member "Frage 1 日本" uncut))
        (test-niwa-sealed-projection--cut session buf)
        (should (equal uncut (texts)))))))

(provide 'test-niwa-collaboration-projection-sealed)
;;; test-niwa-collaboration-projection-sealed.el ends here
