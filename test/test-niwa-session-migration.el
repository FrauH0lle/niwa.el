;;; test-niwa-session-migration.el --- Explicit migration tests -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the standalone converter on real files, then use the normal reader.

;;; Code:

(require 'gptel-request)
(require 'niwa-plugin-registry)
(require 'niwa-agent-control)
(require 'niwa-agent-conversation)
(require 'niwa-claude-code-history)
(require 'niwa-coordination)
(require 'niwa-engine)
(require 'niwa-memory-notes)
(require 'niwa-goal)
(require 'niwa-hooks)
(require 'niwa-memory-store)
(require 'niwa-mentions)
(require 'niwa-pipeline)
(require 'niwa-roster-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-roster-test-support"))
(require 'niwa-session-artifacts)
(require 'niwa-session-durability)
(require 'niwa-session-persistence)
(require 'niwa-session-rewind)
(require 'niwa-selection)
(require 'niwa-session-seal)
(require 'niwa-view-history)
(require 'niwa-view-markdown)
(require 'niwa-workspace-inbox)
(require 'niwa-history-test-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-history-test-helpers"))
(require 'niwa-session-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-test-support"))
(require 'niwa-workspace-schedule)
(require 'niwa-session-seal-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-seal-test-support"))
;; Name the source: stale bytecode beside the script would otherwise shadow the
;; converter under test.
(require 'niwa-migrate-session
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           ".." "scripts" "migrate-sessions.el"))

(defun niwa-migration-test--stable-attributes (file)
  "Return FILE's attributes except access time, which reads may change."
  (let ((attributes (file-attributes file)))
    (setf (nth 4 attributes) nil)
    attributes))

(defconst niwa-migration-test--steps
  `(("v0.5.99" ,niwa-session-codec-format-version identity))
  "Test-only upgrade to exercise staging and installation.")

(defmacro niwa-migration-test--with-source (version &rest body)
  "Run BODY with a two-head VERSION session and a separate destination."
  (declare (indent 1) (debug t))
  `(let* ((root (make-temp-file "niwa-migration-" t))
          (source (file-name-concat root "old"))
          (destination (file-name-concat root "converted"))
          (session (test-niwa-session-persistence--make-session root))
          (old (niwa-session-codec-serialize session))
          (head ".publications/generation-bbbbbbbbbbbbbbbbbbbb/manifest.eld")
          (lease-file (file-name-concat source ".lease/00000000000000000001.eld")))
     (unwind-protect
         (progn
           (setq old (plist-put old :version ,version))
           ;; The native writer shares equal object identities with #N=/#N#.
           (setq old (plist-put old :first-user-message "Shared preview"))
           (setq old (plist-put old :latest-user-message (plist-get old :first-user-message)))
           (make-directory (file-name-concat source ".lease") t)
           (niwa-migrate-session--write (file-name-concat source "session.meta.eld") old)
           (dolist (name '("aaaaaaaaaaaaaaaaaaaa" "bbbbbbbbbbbbbbbbbbbb"))
             (let* ((directory (concat ".publications/generation-" name))
                    (meta (concat directory "/000001.data"))
                    (chat (concat directory "/000002.data")))
               (make-directory (file-name-concat source directory) t)
               (niwa-migrate-session--write (file-name-concat source meta) old)
               (with-temp-file (file-name-concat source chat)
                 (insert "#+title: Kept transcript\nUser and assistant text.\n"))
               (niwa-migrate-session--write
                (file-name-concat source directory "manifest.eld")
                (list :sidecar "session.meta.eld" :artifacts
                      (list (list "session.meta.eld" :published meta :sha256
                                  (niwa-migrate-session--hash (file-name-concat source meta)))
                            (list "segment-0001.chat.org" :published chat :sha256
                                  (niwa-migrate-session--hash (file-name-concat source chat))))))))
           (niwa-migrate-session--write
            lease-file (list :generation 1 :transfer-generation 1 :status 'released
                             :publication-head head :unsettled-mutation nil
                             :client-id (make-string 64 ?a) :renewed-at 1 :expires-at 2))
           ,@body)
       (delete-directory root t)
       (niwa-workspace-clear-registry))))

(defun niwa-migration-test--old-edit (kind id slots &optional stale)
  "Insert a legacy KIND exchange ID and selection SLOTS, optionally STALE."
  (let* ((native (eq kind 'native-selection))
         (open (unless native (niwa--format-hook-audit-record
                               (list :type 'provider-tool-batch-start :id id))))
         (text (propertize (format "#+begin_tool bash\n(:name \"bash\" :args nil)\n\nresult-%s\n#+end_tool\n" id)
                           'gptel (cons 'tool id)))
         (hash (with-temp-buffer
                 (niwa--transcript-org-mode)
                 (insert text)
                 (niwa-transcript-normalize-properties)
                 (if native
                     (let ((group (car (niwa-selection-groups (point-min) (point-max)))))
                       (should group)
                       (plist-get (car group) :source-hash))
                   (niwa-history--prepared-hash (buffer-string))))))
    (unless native (insert open))
    (insert text)
    (unless native
      (insert (niwa--format-hook-audit-record
               (list :type 'provider-tool-batch :id id :opening-length (length open)
                     :source-length (length text) :source-hash hash :messages [(:role "assistant")]))))
    (insert (niwa--format-hook-audit-record
             (list :type kind :keys (list (cons id (if stale "changed" hash))) :slots slots))
            (niwa--format-hook-audit-record '(:type working-context-edit :before 123 :after 45)))))

(niwa-deftest niwa-migrate-session--v0.13.0-sidecar/prompts (:quiet t)
  (dolist (suffix '("Your working context is yours to manage.
In live eval, `(niwa-context-buffer)` returns an Org buffer of your completed tool exchanges.
You can edit it to remove, shorten or reorganize anything and add notes; your version is what gets sent next.
`(niwa-context-buffer t)` returns the unedited originals for recovering passages.
Good context management should reduce overhead and remove irrelevant information from the context so you can stay more focused and do better work.
After each turn the harness appends one line with the turn number, the current context size against its limit, tokens so far and elapsed time.
A request over the limit gets one automatic summary as a last resort and stops before sending if it still does not fit."
                    "Your working context is yours to manage.
In live eval, `(niwa-context-buffer)` returns an Org buffer of your completed tool exchanges.
You can edit it to remove, shorten or reorganize anything and add notes; your version is what gets sent next.
`(niwa-context-buffer t)` returns the unedited originals for recovering passages.
Good context management should reduce overhead and remove irrelevant information from the context so you can stay more focused and do better work.
After each turn the harness appends one line with the turn number, the current context size against its limit, tokens so far and elapsed time.
There are no automatic summaries; oversized requests stop before sending."
                    "Your working context is yours to manage.
In live eval, `(niwa-context-buffer)` returns an Org buffer of your completed tool exchanges.
You can edit it to remove, shorten or reorganize anything and add notes; your version is what gets sent next.
`(niwa-context-buffer t)` returns the unedited originals for recovering passages.
Good context management should reduce overhead and remove irrelevant information from the context so you can stay more focused and do better work.
The harness reports measured context usage when available.
After a confirmed stop, edits start a fresh Claude conversation with selected text evidence, not native history or prior tool images.
Native auto-compaction can still occur."))
    (dolist (kind '(enabled disabled custom))
      (let* ((prompt (concat "Private instructions\n\n" suffix (when (eq kind 'custom) "!")))
             (agent (list :system-prompt prompt))
             (configuration (list :agent agent :context-editing (not (eq kind 'disabled))))
             (registry (list (list :configuration configuration))))
        (niwa-migrate-session--v0.13.0-sidecar (list :agent-registry registry))
        (let ((updated (plist-get agent :system-prompt)))
          (if (eq kind 'enabled)
              (progn
                (should (string-prefix-p "Private instructions\n\n" updated))
                (should (string-search "current question" updated))
                (should-not (string-search "completed tool exchanges" updated))
                (should-not (string-search "There are no automatic summaries" updated)))
            (should (equal prompt updated)))
          (should (eq (plist-get configuration :context-editing) (not (eq kind 'disabled)))))))))

(niwa-deftest niwa-migrate-session--v0.13.0-sidecar (:quiet t)
  ,test
  (test)
  :doc "seeds checkout ancestry from the worktree source"
  (dolist (source '(nil "/repo" "/ssh:example:/repo/"))
    (let ((data (niwa-migrate-session--v0.13.0-sidecar (list :worktree-source-root source))))
      (should (plist-member data :ancestor-checkout-roots))
      (should (equal (and source '("/repo/")) (plist-get data :ancestor-checkout-roots)))
      (should (equal source (plist-get data :worktree-source-root)))))
  :doc "records the canonical working directory only for an existing local checkout"
  (let* ((base (file-name-as-directory (file-truename (make-temp-file "niwa-migrate-cwd-" t))))
         (link (file-name-as-directory (file-name-concat base "link"))))
    (unwind-protect
        (progn
          (make-directory (file-name-concat base "real"))
          (make-symbolic-link (file-name-concat base "real") (directory-file-name link))
          (pcase-dolist (`(,directory ,cwd ,expected)
                         `((,(file-name-concat base ".niwa/sessions/s/") ,link ,(file-name-concat base "real/"))
                           (,(file-name-concat base ".niwa/sessions/s/") ,(file-name-concat base "gone/") nil)
                           ;; An absolute sessions directory may hold a remote workspace's sessions.
                           ("/var/niwa-sessions/s/" ,link nil)
                           ("/ssh:example:/sessions/" ,link nil)
                           (nil ,link nil)))
            (let* ((niwa-migrate-session--directory directory)
                   (data (niwa-migrate-session--v0.13.0-sidecar
                          (list :workspace (list :target-native-root base) :working-directory cwd))))
              (should (equal expected (plist-get data :canonical-working-directory)))
              (should (eq (and expected t) (and (plist-member data :canonical-working-directory) t))))))
      (delete-directory base t))))

(defun niwa-migration-test--refused-or-full (case source destination name head)
  "Check that migrating SOURCE turns its stale selection into full history.
Any other CASE is refused, leaving no DESTINATION.  NAME is the root transcript published by HEAD."
  (if (not (eq case 'stale))
      (progn (should-error (niwa-migrate-session-copy source destination))
             (should-not (file-exists-p destination)))
    (let ((report (cdar (niwa-migrate-sessions source))))
      (should (equal '(migrated 1) (list (plist-get report :status) (plist-get report :stale-selections))))
      (with-temp-buffer
        (niwa-history-search-restore-artifact (niwa-session-publication-read source head) name)
        (let ((projected (niwa-selection-project (point-min) (point-max))))
          ;; Only the exchange whose selection still matches stays removed.
          (should (string-search "result-first" projected))
          (should-not (string-search "Literal note" projected))
          (should-not (string-search "result-second" projected)))
        (should (= 2 (length (niwa-transcript-audit-buffer-spans 'working-context-edit))))))))

(defun niwa-migration-test--separate-positions (source name &rest heads)
  "Check that HEADS sharing one sidecar in SOURCE index their own NAME."
  (should (eq 'migrated (plist-get (cdar (niwa-migrate-sessions source)) :status)))
  (let (positions)
    (dolist (head heads)
      (let* ((publication (niwa-session-publication-read source head))
             (prompt (cadar (plist-get (niwa-migrate-session--read (plist-get publication :sidecar))
                                       :prompt-index))))
        (with-temp-buffer
          (niwa-history-search-restore-artifact publication name)
          (goto-char (plist-get prompt :pos))
          (should (looking-at-p "Next prompt"))
          (should (= (plist-get prompt :transcript-cutoff)
                     (plist-get (car (niwa-transcript-audit-buffer-spans 'fork-point)) :end))))
        (push (plist-get prompt :pos) positions)))
    (should-not (apply #'= positions))
    (should (eq 'current (plist-get (cdar (niwa-migrate-sessions source)) :status)))))

(defun niwa-migration-test--later-step (source head name)
  "Check that a step after v0.14.0 leaves NAME, published by HEAD in SOURCE, as it is."
  (let* ((later (concat source "-later")) (current niwa-session-codec-format-version)
         (niwa-session-codec-format-version "v0.14.1")
         (niwa-migrate-session--steps
          (append niwa-migrate-session--steps (list (list current "v0.14.1" #'identity))))
         (text (lambda (directory)
                 (let ((manifest (niwa-migrate-session--read (file-name-concat directory head))))
                   (niwa-migrate-session--hash
                    (file-name-concat directory (plist-get (cdr (assoc name (plist-get manifest :artifacts)))
                                                           :published)))))))
    (niwa-migrate-session-copy source later)
    (should (equal (funcall text source) (funcall text later)))
    (delete-directory later t)))

(defun niwa-migration-test--backfill (case)
  "Migrate a publication containing mixed edits for CASE."
  (let ((native (memq case '(native-root native-child unknown interior beyond))))
    (niwa-migration-test--with-source "v0.13.0"
      (let* ((file (file-name-concat source head))
             (manifest (niwa-migrate-session--read file))
             (meta (car (plist-get manifest :artifacts)))
             (chat (cadr (plist-get manifest :artifacts)))
             (child (memq case '(child native-child archived displaced state)))
             (name (if child "agents/a.chat.org" (car chat)))
             (path (file-name-concat source (plist-get (cdr chat) :published)))
             (sidecar (file-name-concat source (plist-get (cdr meta) :published)))
             (other ".publications/generation-aaaaaaaaaaaaaaaaaaaa/manifest.eld")
             (shared (file-name-concat (file-name-directory other) "000002.data")))
        (setcar chat name)
        (setf (plist-get old :current-segment) 1)
        (cl-remf old :source-index)
        (cl-remf old :ancestor-checkout-roots)
        (when child
          ;; This publication has no root transcript.
          (setf (plist-get old :prompt-index) nil
                (plist-get old :worktree-source-root) "/parent/"))
        (setf (plist-get old :workspace-instruction-hashes) '((("/root" . "/tmp/") . "old")))
        (with-temp-buffer
          (niwa--transcript-org-mode)
          (insert "User question \u03bb\n")
          (if (eq case 'state)
              (insert (niwa--format-hook-audit-record
                       '(:type injected-reminders :native "old" :state-prefix t :items
                         ((:type context-workspace-config :body "Obsolete state")
                          (:type hook-context :body "One event")))))
            (niwa-migration-test--old-edit 'working-context "first" '(("Literal note")) (eq case 'stale)))
          (let ((task (point-marker)))
            (when child
              (when native (insert "Tail after the copy\n") (set-marker task (point)))
              (insert "* Agent Task: work\n:PROPERTIES:\n:NIWA_AGENT_PATH: /root/work\n:END:\n"))
            (niwa-migration-test--old-edit 'native-selection "second" '(nil))
            (insert (niwa--format-hook-audit-record '(:type injected-reminders :native "old" :items nil)))
            (insert "Next prompt\n")
            (unless child
              (insert (propertize "Response" 'gptel 'response)
                      (niwa--format-hook-audit-record
                       '(:type fork-point :segment 1 :file-turn 2 :cum-turn 2 :fork-point-id "point"))))
            (when child
              (let ((prefix (buffer-substring-no-properties
                             (point-min) (- task (if native (length "Tail after the copy\n") 0)))))
                (niwa-session-artifacts--property-put-direct
                 "NIWA_INHERITED" (format "%d %s" (length prefix) (secure-hash 'sha256 prefix)))))
            (niwa-session-artifacts-stabilize-gptel-bounds)
            (if child
                (setf (plist-get old :agent-transcripts)
                      (list (list "a" :path name :agent-path "/root/work" :task-offset
                                  (- task (niwa-session-artifacts-content-start (current-buffer))))))
              ;; Earlier saves can leave absolute offsets inside an old
              ;; receipt. The verified turn and fork point still identify it.
              (let ((stale (+ 4 (plist-get (car (niwa-transcript-audit-buffer-spans 'working-context)) :start))))
                (setf (plist-get old :prompt-index)
                      (list (list 1 (list :turn 2 :file-turn 2 :cum-turn 2 :preview "Next prompt"
                                          :fork-point-id "point" :pos stale :transcript-cutoff stale))))))
            (when native
              (goto-char (point-min))
              (search-forward "Next prompt")
              (let* ((body (niwa-session-artifacts-content-start (current-buffer)))
                     (segment (if child 0 1))
                     (end (pcase case
                            ('interior
                             (+ 5 (plist-get (car (niwa-transcript-audit-buffer-spans 'working-context)) :start)))
                            ('beyond (+ (point-max) 7))
                            (_ (point))))
                     (history (list :engine 'claude-code :state 'uncertain :host "host" :directory "/tmp/" :id "id"
                                    :input-boundary (cons segment (- end body))
                                    :boundaries (list (list :turn 1 :host "host" :directory "/tmp/" :id "id"
                                                            :message-id "msg" :input-boundary
                                                            (cons segment (- (point) (length "Next prompt") body)))))))
                (when (eq case 'unknown) (setf (plist-get history :future-offset) 23))
                (setf (plist-get old :external-conversations)
                      (list (cons (if child "/root/work" "root") history)))))
            (write-region (point-min) (point-max) path nil 'silent)
            (when (eq case 'shared)
              ;; A retained generation can name this sidecar and a transcript
              ;; from before a row changed.
              (goto-char (point-min))
              (search-forward "User question")
              (insert " at first")
              (niwa-session-artifacts-stabilize-gptel-bounds)
              (write-region (point-min) (point-max) (file-name-concat source shared) nil 'silent))))
        (unless (or child (eq case 'shared))
          (with-temp-buffer
            (insert-file-contents path)
            (let ((body (buffer-substring (niwa-session-artifacts-content-start (current-buffer)) (point-max))))
              (setf (plist-get old :history-copy-boundary)
                    (list (plist-get old :session-id) 1 (format "%d %s" (length body) (secure-hash 'sha256 body)))))))
        (niwa-migrate-session--write sidecar old)
        (setf (plist-get (cdr meta) :sha256) (niwa-migrate-session--hash sidecar)
              (plist-get (cdr chat) :sha256) (niwa-migrate-session--hash path))
        (when child
          (let ((archive (copy-tree chat)))
            (setcar archive "agents/a.compact-0001.chat.org")
            (setf (plist-get (cdr archive) :published)
                  (concat (file-name-directory (plist-get (cdr archive) :published)) "000003.data"))
            (copy-file path (file-name-concat source (plist-get (cdr archive) :published)))
            (when (memq case '(archived displaced))
              ;; No retained generation published these bytes as the child's own.
              (with-temp-buffer
                (insert-file-contents (file-name-concat source (plist-get (cdr archive) :published)))
                (goto-char (point-min))
                (search-forward (if (eq case 'archived) "Next prompt" "* Agent Task"))
                (replace-match (if (eq case 'archived) "Last prompt" "= Agent Task"))
                (write-region (point-min) (point-max)
                              (file-name-concat source (plist-get (cdr archive) :published)) nil 'silent))
              (setf (plist-get (cdr archive) :sha256)
                    (niwa-migrate-session--hash (file-name-concat source (plist-get (cdr archive) :published)))))
            (push archive (plist-get manifest :artifacts))))
        (niwa-migrate-session--write file manifest)
        (when (eq case 'shared)
          (niwa-migrate-session--write
           (file-name-concat source other)
           (list :sidecar "session.meta.eld" :artifacts
                 (list (copy-tree meta)
                       (list name :published shared :sha256
                             (niwa-migrate-session--hash (file-name-concat source shared)))))))
        (pcase case
          ((or 'stale 'unknown 'displaced)
           (niwa-migration-test--refused-or-full case source destination name head))
          ('shared (niwa-migration-test--separate-positions source name head other))
          (_
          (niwa-migrate-session-copy source destination)
          (let* ((pub (niwa-session-publication-read destination head))
                 (data (niwa-migrate-session--read (plist-get pub :sidecar))))
            (should (eq 'current (plist-get (cdar (niwa-migrate-sessions destination)) :status)))
            (niwa-migration-test--later-step destination head name)
            (when (eq case 'state)
              (dolist (copy (list name "agents/a.compact-0001.chat.org"))
                (with-temp-buffer
                  (niwa-history-search-restore-artifact pub copy)
                  (should (equal '((:type hook-context :body "One event"))
                                 (plist-get (car (niwa-transcript-audit-records (buffer-string) 'injected-reminders))
                                            :items))))))
            (when child
              (with-temp-buffer
                (niwa-history-search-restore-artifact pub "agents/a.compact-0001.chat.org")
                (should-not (string-search "result-first" (buffer-string)))
                (should (= 1 (length (niwa-transcript-audit-buffer-spans 'working-context))))))
            (should (eq 'manifest (plist-get data :source-index)))
            (should (equal (and child '("/parent/")) (plist-get data :ancestor-checkout-roots)))
            (should-not (cdar (plist-get data :workspace-instruction-hashes)))
            (with-temp-buffer
              (niwa-history-search-restore-artifact pub name)
              (setq-local niwa--session session)
              (when child
                (setq-local niwa--agent-invocation
                            (niwa-agent-invocation--create :path "/root/work" :parent-session session))
                (niwa-agent-conversation--restore-task niwa--agent-invocation (cdar (plist-get data :agent-transcripts))))
              (when (eq case 'child)
                (let ((excerpt (decode-coding-string (json-serialize (niwa-claude-code-history-content session t (point-max))) 'utf-8)))
                  (should-not (string-search "result-first" (buffer-string)))
                  (should (string-search "User question λ" excerpt))
                  (should (string-search "Literal note" excerpt))
                  (should (string-search "Next prompt" excerpt))
                  (should-not (string-search "result-first" excerpt))
                  (should-not (string-search "result-second" excerpt))))
              (when native
                (let* ((histories (plist-get data :external-conversations))
                       (history (cdar histories))
                       (answer (car (plist-get history :boundaries)))
                       (origin (niwa-session-artifacts-content-start (current-buffer)))
                       (segment (if child 0 1)))
                  (goto-char origin)
                  (search-forward "Next prompt")
                  (should (equal (list (if child 2 1)
                                       (secure-hash 'sha256 (niwa--format-hook-audit-record
                                                             (niwa-working-context-record))))
                                 (plist-get answer :selection)))
                  (should (equal (cons segment
                                       (- (pcase case
                                            ('interior (plist-get (car (niwa-transcript-audit-buffer-spans
                                                                        'working-context)) :end))
                                            ('beyond (+ (point-max) 7))
                                            (_ (point)))
                                          origin))
                                 (plist-get history :input-boundary)))
                  (should (equal (cons segment (- (point) (length "Next prompt") origin)) (plist-get answer :input-boundary)))
                  (when child
                    (setf (niwa-session-external-conversations session) histories)
                    (niwa-engine-record-history-edit (1- (point)) (point))
                    (should (eq 'diverged (plist-get history :state))))))
              (let ((receipt (car (niwa-transcript-audit-records (buffer-string) 'injected-reminders))))
                (should (equal "old" (plist-get receipt :historical-native)))
                (should-not (plist-get receipt :native)))
              (unless child
                (should (= (point-max) (niwa-history-search--prefix-end (caddr (plist-get data :history-copy-boundary)))))
                (should (equal name (niwa-history-search-range-name
                                     pub (plist-get data :session-id)
                                     (list :session-id (plist-get data :session-id)
                                           :sha256 (plist-get (cdr chat) :sha256)
                                           :published (plist-get (cdr chat) :published)))))
                (let* ((entry (cdr (assoc name (plist-get pub :artifacts))))
                       (new (plist-get entry :sha256))
                       (live (current-buffer)) (reads 0))
                  (setf (niwa-session-publication session) pub
                        (plist-get entry :sha256) (plist-get (cdr chat) :sha256))
                  (cl-letf (((symbol-function 'niwa-session-artifacts-transcript-segments)
                             (lambda (&rest _) '((:number 1 :status readable))))
                            ((symbol-function 'niwa-session-durability-lease-owned-p) #'ignore)
                            ((symbol-function 'niwa-session-artifacts-read-transcript-segment)
                             (lambda (&rest _) (cl-incf reads) (generate-new-buffer " *archive*"))))
                    (let ((before (niwa-collaboration--prior-execution-ids session live)))
                      (should (eq before (niwa-collaboration--prior-execution-ids session live)))
                      (setf (plist-get entry :sha256) new)
                      (should-not (eq before (niwa-collaboration--prior-execution-ids session live)))
                      (should (= 2 reads))))))
              (let ((rows (niwa-transcript-audit-records (buffer-string) 'working-context)))
                (should (= (if child 1 2) (length rows)))
                (should-not (niwa-transcript-audit-buffer-spans 'native-selection))
                (unless child
                  (should (member '(:note "Literal note") (plist-get (car rows) :selection)))
                  (should (equal (plist-get (car rows) :selection) (plist-get (cadr rows) :selection)))
                  (let ((projected (niwa-selection-project (point-min) (point-max))))
                    (should (string-search "Literal note" projected))
                    (should (string-search "Next prompt" projected))
                    (should-not (string-search "result-first" projected))
                    (should-not (string-search "result-second" projected))))
                (dolist (row rows)
                  (should-not (plist-member row :keys))
                  (should (= (plist-get row :frontier) (length (plist-get row :sources)))))
                (should (equal (niwa-transcript-audit-records (buffer-string) 'working-context-edit)
                               (make-list (if (eq case 'state) 1 2) '(:type working-context-edit :before 123 :after 45)))))
              (if child
                  (progn (goto-char (+ (niwa-session-artifacts-content-start (current-buffer))
                                       (plist-get (cdar (plist-get data :agent-transcripts)) :task-offset)))
                         (should (looking-at-p "\\* Agent Task"))
                         (should (= (- (point) (if native (length "Tail after the copy\n") 0))
                                    (niwa-history-search-inherited-end)))
                         (let* ((row (plist-get (car (last (niwa-transcript-audit-buffer-spans 'working-context))) :record))
                                (group (car (niwa-selection-groups (point) (point-max))))
                                (batch (car (last (plist-get row :sources)))))
                           (should (niwa-selection-resolve (point-min) (point-max) row nil nil (point)))
                           (should (eq 'batch (plist-get batch :role)))
                           (should (= (plist-get batch :begin)
                                      (+ (cadr group) (plist-get (cdar (plist-get data :agent-transcripts)) :task-offset))))))
                (goto-char (plist-get (cadar (plist-get data :prompt-index)) :pos))
                (should (looking-at-p "Next prompt"))
                (should (= (plist-get (cadar (plist-get data :prompt-index)) :transcript-cutoff)
                           (plist-get (car (niwa-transcript-audit-buffer-spans 'fork-point)) :end))))))))))))

(defun niwa-migration-test--convert (child task insert)
  "Convert the transcript written by INSERT for CHILD's TASK.
Return (LAYOUT TEXT PROJECTED DELIVERED)."
  (let ((path (make-temp-file "niwa-convert-")))
    (unwind-protect
        (progn
          (with-temp-buffer
            (niwa--transcript-org-mode)
            (funcall insert)
            (niwa-session-artifacts-stabilize-gptel-bounds)
            (write-region (point-min) (point-max) path nil 'silent))
          (let ((layout (niwa-migrate-session--convert-transcript path child task nil)))
            (with-temp-buffer
              (niwa-history-search--restore (niwa-session-artifacts-read-file-raw path))
              (list layout (buffer-string)
                    (niwa-selection-project (point-min) (point-max))
                    (cl-loop for record in (niwa-transcript-audit-records (buffer-string) 'injected-reminders)
                             append (plist-get record :items))))))
      (delete-file path))))

(niwa-deftest niwa-migrate-session--convert-transcript (:quiet t)
  ,test
  (test)
  :doc "a native selection survives an edited gptel batch, whose tools v0.13.0 never counted as native"
  (pcase-let ((`(,layout ,text ,projected . ,_)
               (niwa-migration-test--convert
                nil nil
                (lambda ()
                  (let ((open (niwa--format-hook-audit-record '(:type provider-tool-batch-start :id "first"))))
                    (insert "Question\n" open
                            (propertize "#+begin_tool bash\n(:name \"bash\" :args nil)\n\nresult-first\n#+end_tool\n"
                                        'gptel '(tool . "first"))
                            (niwa--format-hook-audit-record
                             (list :type 'provider-tool-batch :id "first" :opening-length (length open)
                                   :source-length 60 :source-hash "changed" :messages [(:role "assistant")]))))
                  (niwa-migration-test--old-edit 'native-selection "second" '(nil))))))
    (should (= 0 (plist-get layout :stale)))
    (should (string-search "result-second" text))
    (should (string-search "result-first" projected))
    (should-not (string-search "result-second" projected)))
  :doc "a child's valid selection does not hide its stale inherited one"
  (pcase-let* ((prefix nil)
               (insert (lambda ()
                         (insert "Question\n")
                         (niwa-migration-test--old-edit 'working-context "first" '(("Literal note")) t)
                         (setq prefix (point))
                         (insert "* Agent Task: work\n:PROPERTIES:\n:NIWA_AGENT_PATH: /root/work\n:END:\n")
                         (niwa-migration-test--old-edit 'native-selection "second" '(nil))))
               (offset (with-temp-buffer (niwa--transcript-org-mode) (funcall insert) (1- prefix)))
               (`(,layout . ,_) (niwa-migration-test--convert t (list offset "/root/work") insert)))
    (should (= 1 (plist-get layout :stale))))
  :doc "an unproven archive converts from the agent's only task heading, or not at all"
  (dolist (case '(sole quoted missing))
    (let* ((heading "* Agent Task: work\n:PROPERTIES:\n:NIWA_AGENT_PATH: /root/work\n:END:\n")
           (convert (lambda ()
                      (niwa-migration-test--convert
                       t '(0 "/root/work" t)
                       (lambda ()
                         (insert "Question\n"
                                 (niwa--format-hook-audit-record
                                  '(:type injected-reminders :native "old" :state-prefix t :items
                                    ((:type context-workspace-config :body "Obsolete state")
                                     (:type hook-context :body "One event")))))
                         (unless (eq case 'missing) (insert heading))
                         (when (eq case 'quoted) (insert heading))
                         (insert "Work\n"))))))
      (if (not (eq case 'sole)) (should-error (funcall convert))
        (should (equal '((:type hook-context :body "One event")) (nth 3 (funcall convert))))))))

(niwa-deftest niwa-migrate-session--v0.13.0-backfill (:quiet t)
  ,test
  (test)
  :doc "convert mixed receipts and preserve audit rows"
  (niwa-migration-test--backfill 'root)
  :doc "use the full history for a selection its transcript no longer matches"
  (niwa-migration-test--backfill 'stale)
  :doc "drop inherited current state without a parent edit, keeping its event"
  (niwa-migration-test--backfill 'state)
  :doc "project the parent's selected evidence independently from the child's"
  (niwa-migration-test--backfill 'child)
  :doc "rebase root submitted inputs and historical answer boundaries"
  (niwa-migration-test--backfill 'native-root)
  :doc "rebase child submitted inputs once despite archived copies"
  (niwa-migration-test--backfill 'native-child)
  :doc "convert an archive whose own bytes no generation published as the child's"
  (niwa-migration-test--backfill 'archived)
  :doc "refuse such an archive without the child's task heading at its place"
  (niwa-migration-test--backfill 'displaced)
  :doc "give generations sharing a sidecar their own transcript positions"
  (niwa-migration-test--backfill 'shared)
  :doc "reject unknown coordinates before installing a migration"
  (niwa-migration-test--backfill 'unknown)
  :doc "keep protecting submitted input whose old position is inside a receipt or past the end"
  (dolist (case '(interior beyond)) (niwa-migration-test--backfill case)))

(defun niwa-migration-test--seal-source (&optional row)
  "Return (SESSION-DIRECTORY WORKSPACE . TEMPDIR) of a closed v0.13.0 session.
Its real saves publish one head per multibyte turn, with fork points and an
old working-context edit.  An older manifest names the head's exact files.
Turn 2 calls the tool of ROW, if non-nil."
  (pcase-let* ((`(,session . ,tempdir) (test-niwa-session-persistence--make-materialized-session))
               (directory (directory-file-name (niwa-session-save-path session)))
               (buf (get-buffer "*test-data-buf*"))
               (niwa-session-seal-threshold most-positive-fixnum))
    (with-current-buffer buf
      (setq-local niwa--session session)
      ;; `gptel-mode' persists the bounds from this hook in a chat buffer.
      (add-hook 'before-save-hook #'niwa-session-artifacts-stabilize-gptel-bounds nil t)
      (delete-region (niwa-session-artifacts-content-start buf) (point-max))
      (dotimes (i 6)
        (goto-char (point-max))
        (insert (format "Frage %d — ü日本\n" i)
                (propertize (format "Antwort %d — ä語 %s\n" i (make-string (- 2000 (* 300 i)) ?ö))
                            'gptel 'response))
        (when (= i 1) (niwa-migration-test--old-edit 'working-context "first" '(("Notiz — 要約"))))
        (when (and row (= i 2)) (insert row))
        (niwa-session-artifacts-save session buf t))
      (setf (niwa-session-external-conversations session)
            (list (list "root" :engine 'claude-code :state 'ready :host "host" :directory "/tmp/" :id "native"
                        :input-boundary
                        (cons 1 (- (save-excursion (goto-char (point-max)) (search-backward "Antwort 5"))
                                   (niwa-session-artifacts-content-start buf))))))
      (niwa-session-artifacts-save session buf t))
    (let ((head (niwa-session-publication-valid-head-p
                 (niwa-session-durability-publication-head directory)))
          (relative (niwa-session-durability-publication-head directory))
          (workspace (niwa-session-workspace session)) sidecars)
      (should head)
      (test-niwa-session-persistence--release-and-kill buf session)
      ;; Spell every retained generation as v0.13.0 published it.
      (dolist (file (directory-files-recursively (file-name-concat directory ".publications") "\\`manifest\\.eld\\'"))
        (let ((manifest (niwa-migrate-session--read file)))
          (dolist (entry (plist-get manifest :artifacts))
            (cl-remf (cdr entry) :range)
            (when (equal (car entry) "session.meta.eld")
              (let ((path (file-name-concat directory (plist-get (cdr entry) :published))))
                (unless (member path sidecars)
                  (push path sidecars)
                  (let ((data (niwa-migrate-session--read path)))
                    (dolist (key '(:source-index :ancestor-checkout-roots :canonical-working-directory))
                      (cl-remf data key))
                    (niwa-migrate-session--write path (plist-put data :version "v0.13.0"))))
                (setf (plist-get (cdr entry) :sha256) (niwa-migrate-session--hash path)))))
          (niwa-migrate-session--write file manifest)))
      (let ((twin (file-name-concat directory ".publications/generation-00000000000000000000/manifest.eld")))
        (make-directory (file-name-directory twin))
        (copy-file (file-name-concat directory relative) twin))
      (cons directory (cons workspace tempdir)))))

(defun niwa-migration-test--seal-run (directory threshold)
  "Migrate a copy of DIRECTORY with sealing THRESHOLD in place of the original.
Return (REPORT . TREE) and leave the migrated session at DIRECTORY."
  (let* ((niwa-session-seal-threshold threshold)
         (report (cdar (niwa-migrate-sessions directory))))
    (should (equal '(migrated nil) (list (plist-get report :status) (plist-get report :reason))))
    (cons report (niwa-migration-test--tree directory))))

(defmacro niwa-migration-test--with-seal (&rest body)
  "Run BODY with a v0.13.0 seal fixture at `directory' and its control.
`control' is the (REPORT . TREE) of an unsealed migration, `reset' puts the
original back at `directory', and `size' is the converted segment's size."
  (declare (indent 0) (debug t))
  `(pcase-let* ((`(,directory ,workspace . ,tempdir) (niwa-migration-test--seal-source))
                (original (file-name-concat tempdir "original")))
     (ignore workspace)
     (unwind-protect
         (cl-flet ((reset ()
                     (delete-directory directory t)
                     (copy-directory original directory t t t)))
           (copy-directory directory original t t t)
           (let* ((control (niwa-migration-test--seal-run directory most-positive-fixnum))
                  (size (plist-get (niwa-migration-test--seal-entry directory "segment-0001.chat.org") :size)))
             (ignore control size)
             ,@body))
       (test-niwa-session-persistence--cleanup tempdir))))

(defun niwa-migration-test--seal-entry (directory name &optional head)
  "Return NAME's manifest properties at HEAD of DIRECTORY, with its file :size."
  (when-let* ((entry (cdr (assoc name (plist-get (niwa-session-publication-read directory head) :artifacts)))))
    (append (list :size (file-attribute-size (file-attributes (plist-get entry :published)))) entry)))

(defun niwa-migration-test--seal-prompts (session)
  "Return SESSION's prompts with the texts their positions name in their files."
  (dolist (prompt (cdr (assoc 1 (niwa-session-prompt-index session))))
    (should (eq (and (plist-get prompt :part) t)
                (< (plist-get prompt :turn)
                   (plist-get (cl-find-if-not (lambda (p) (plist-get p :part))
                                              (cdr (assoc 1 (niwa-session-prompt-index session)))) :turn)))))
  (cl-loop for prompt in (cdr (assoc 1 (niwa-session-prompt-index session)))
           for text = (if-let* ((name (plist-get prompt :part)))
                          (niwa-session-seal-part-text
                           session (cl-find name (niwa-selection-sealed-parts)
                                    :key #'niwa-sealed-part-logical :test #'equal))
                        (buffer-string))
           for at = (1- (plist-get prompt :pos)) for cutoff = (1- (plist-get prompt :transcript-cutoff))
           collect (list (cl-loop for (key value) on prompt by #'cddr
                                  unless (memq key '(:pos :transcript-cutoff :part)) append (list key value))
                         (substring-no-properties text at (+ at 12))
                         (substring-no-properties text (- cutoff 80) cutoff))))

(defun niwa-migration-test--seal-view (directory workspace)
  "Reopen DIRECTORY in WORKSPACE through the real restore path and describe it.
Return a plist of what readers of the whole conversation get."
  (let ((niwa-session-seal--cache nil) restored)
    (unwind-protect
        (progn
          (setq restored (niwa-session-persistence-restore directory nil nil workspace))
          (with-current-buffer restored
            (setq-local gptel-backend (gptel--make-openai) gptel-model 'fixture)
            (let* ((resolved (niwa-working-context-resolve))
                   (publication (niwa-session-publication niwa--session))
                   (draft (point-max)))
              (list :parts (length (niwa-selection-sealed-parts))
                    :wire (test-niwa-seal-request--wire)
                    :seed (prin1-to-string (niwa-claude-code-history-content niwa--session nil (point-max)))
                    :record (plist-get resolved :record)
                    :projection (substring-no-properties
                                 (niwa-session-seal--projection (plist-get resolved :record)))
                    :prompts (niwa-migration-test--seal-prompts niwa--session)
                    :history (with-temp-buffer
                               (niwa-history-search-restore-artifact publication "segment-0001.chat.org")
                               (niwa-agent-conversation-project-history (current-buffer)))
                    :draft-state (progn
                                   (niwa-engine-record-history-edit draft draft)
                                   (plist-get (cdar (niwa-session-external-conversations niwa--session)) :state))
                    :input-state (progn
                                   (goto-char (point-max))
                                   (search-backward "Frage 5")
                                   (remove-text-properties (point) (point-max) '(gptel nil))
                                   (niwa-engine-record-history-edit (point) (point))
                                   (plist-get (cdar (niwa-session-external-conversations niwa--session)) :state))))))
      (test-niwa-session-persistence--release-and-kill
       restored (and (buffer-live-p restored) (buffer-local-value 'niwa--session restored))))))

(niwa-deftest niwa-migrate-session--v0.13.0-seal (:quiet t)
  ,test
  (test)
  :doc "a sealed head reopens like the uncut control and leaves older manifests alone"
  (niwa-migration-test--with-seal
    (let ((uncut (niwa-migration-test--seal-view directory workspace)) sealed)
      (reset)
      (let* ((result (niwa-migration-test--seal-run directory (1- size)))
             (head (niwa-session-durability-publication-head directory))
             (part (niwa-migration-test--seal-entry directory "segment-0001.p0001.sealed.org"))
             (tail (niwa-migration-test--seal-entry directory "segment-0001.chat.org")))
        (should (numberp (plist-get (car result) :seal-seconds)))
        (should-not (plist-get (car result) :unsealed))
        (should-not (plist-get (car result) :oversized-tail))
        (should-not (plist-member (car control) :seal-seconds))
        (should part)
        (should (niwa-migration-test--seal-entry directory "segment-0001.p0001.index.eld"))
        (should (< 0 (plist-get (plist-get part :range) :end)))
        (should (equal (plist-get (plist-get part :range) :end) (plist-get (plist-get tail :range) :begin)))
        ;; Only the head manifest changes; every other migrated file keeps its bytes.
        (dolist (file (cdr control))
          (unless (equal (car file) head)
            (should (equal file (assoc (car file) (cdr result))))))
        (let ((older 0))
          (dolist (file (cdr result))
            (when (and (string-suffix-p "/manifest.eld" (car file)) (not (equal head (car file))))
              (cl-incf older)
              (should-not (niwa-migration-test--seal-entry directory "segment-0001.p0001.sealed.org" (car file)))
              (with-temp-buffer
                (niwa-history-search-restore-artifact
                 (niwa-session-publication-read directory (car file)) "segment-0001.chat.org")
                (should (string-search "Frage 0" (buffer-string))))))
          (should (> older 1))))
      (setq sealed (niwa-migration-test--seal-view directory workspace))
      (should (equal '(0 1) (list (plist-get uncut :parts) (plist-get sealed :parts))))
      (should (string-search "Notiz — 要約" (decode-coding-string (plist-get uncut :wire) 'utf-8)))
      (should (equal '(ready diverged) (list (plist-get uncut :draft-state) (plist-get uncut :input-state))))
      (cl-loop for (key value) on uncut by #'cddr
               unless (eq key :parts)
               do (ert-info ((format "%s" key)) (should (equal value (plist-get sealed key)))))))

  :doc "a segment at the threshold migrates byte for byte as before"
  (niwa-migration-test--with-seal
    (reset)
    (let ((result (niwa-migration-test--seal-run directory size)))
      (should-not (plist-member (car result) :seal-seconds))
      (should (equal (cdr control) (cdr result)))))

  :doc "preserved turns above the threshold stay in the tail and are reported"
  (niwa-migration-test--with-seal
    (reset)
    (let ((report (car (niwa-migration-test--seal-run directory 10))))
      (should (equal (plist-get report :oversized-tail)
                     (plist-get (niwa-migration-test--seal-entry directory "segment-0001.chat.org") :size)))))

  :doc "a refusal, a mismatch in the written files or an error leaves the session unsealed but migrated"
  (niwa-migration-test--with-seal
    (dolist (fault '(refused index part))
      (ert-info ((format "%s" fault))
        (reset)
        (let* ((index (symbol-function 'niwa-session-seal--index-text))
               (prepare (symbol-function 'niwa-session-seal-prepare))
               (result
                (cl-letf (((symbol-function 'niwa-session-seal-prepare)
                           (lambda (&rest args)
                             (if (eq fault 'refused) "forced mismatch"
                               (let ((plan (apply prepare args)))
                                 (when (eq fault 'part)
                                   ;; Same length, other text: only the comparison can see it.
                                   (let ((text (string-replace "Frage 0" "Frage 9" (plist-get plan :part))))
                                     (plist-put plan :part text)
                                     (setf (niwa-sealed-part-sha256 (plist-get plan :entry))
                                           (secure-hash 'sha256 (encode-coding-string text 'utf-8-unix)))))
                                 plan))))
                          ((symbol-function 'niwa-session-seal--index-text)
                           (lambda (&rest args)
                             (if (eq fault 'index) "(:version 1 :parts nil)" (apply index args)))))
                  (niwa-migration-test--seal-run directory 10))))
          (should (stringp (plist-get (car result) :unsealed)))
          (when (eq fault 'refused) (should (equal "forced mismatch" (plist-get (car result) :unsealed))))
          (should (equal (cdr control) (cdr result)))))))

  :doc "the command line reports each session's sealing time, reason and the total"
  (niwa-migration-test--with-seal
    (reset)
    (let ((sealed (niwa-migration-test--cli directory '(setq niwa-session-seal-threshold 10))))
      (should (zerop (car sealed)))
      (should (string-match-p "MIGRATED (.*; sealed in [0-9.]+ s; WARNING: [0-9]+ bytes stay in the live segment)" (cdr sealed)))
      (should (string-match-p "^Sealing took [0-9.]+ s in total\\.$" (cdr sealed))))
    (reset)
    (let ((refused (niwa-migration-test--cli
                    directory '(progn (setq niwa-session-seal-threshold 10)
                                      (advice-add 'niwa-session-seal-prepare :override
                                                  (lambda (&rest _) "forced mismatch"))))))
      (should (zerop (car refused)))
      (should (string-match-p "; WARNING: left unsealed after [0-9.]+ s: forced mismatch)" (cdr refused))))
    (reset)
    (should-not (string-match-p "[Ss]eal" (cdr (niwa-migration-test--cli directory)))))

  :doc "an interruption after the parts are written leaves the source untouched"
  (niwa-migration-test--with-seal
    (reset)
    (let ((before (niwa-migration-test--tree directory)))
      (should (= 71 (car (niwa-migration-test--cli
                          directory '(progn (setq niwa-session-seal-threshold 10)
                                            (advice-add 'niwa-session-seal-restore :before
                                                        (lambda (&rest _) (kill-emacs 71))))))))
      (should (equal before (niwa-migration-test--tree directory))))))

(niwa-deftest niwa-migrate-session--v0.13.0-seal/running (:quiet t)
  (let ((facts '(:kind monitor :execution-id "x1" :state running :live-execution-p t))
        (restore-monitors (symbol-function 'niwa-agent-control-restore-lost-monitors)))
    (dolist (nested '(nil t))
      (pcase-let* ((data (if nested `(:kind eval :calls ((:id "s1/1" :tool "monitor" :render-data ,facts))) facts))
                   (`(,directory ,workspace . ,tempdir)
                    (niwa-migration-test--seal-source
                     (propertize (concat "#+begin_tool (eval)\n(:name \"eval\" :args nil)\n\nok ü\n"
                                         (niwa-tool-render-data-format data "s1") "#+end_tool\n")
                                 'gptel '(tool . "s1"))))
                   (original (file-name-concat tempdir "original")))
        (unwind-protect
            (cl-flet ((view (threshold)
                        (delete-directory directory t)
                        (copy-directory original directory t t t)
                        (niwa-migration-test--seal-run directory threshold)
                        (let ((niwa-session-seal--cache nil) restored lost)
                          (unwind-protect
                              (cl-letf (((symbol-function 'niwa-agent-control-restore-lost-monitors)
                                         (lambda (session monitors &rest rest)
                                           (setq lost (mapcar (lambda (facts) (plist-get facts :execution-id))
                                                              monitors))
                                           (apply restore-monitors session monitors rest))))
                                (setq restored (niwa-session-persistence-restore directory nil nil workspace))
                                (with-current-buffer restored
                                  (list (length (niwa-selection-sealed-parts))
                                        (and (string-search "Frage 2" (buffer-string)) t)
                                        (and (string-search "Frage 1" (buffer-string)) t)
                                        lost
                                        (let ((text (niwa-session-seal-transcript-text niwa--session restored)))
                                          (and (string-match ":state \\([a-z]+\\)" text) (match-string 1 text))))))
                            (test-niwa-session-persistence--release-and-kill
                             restored (and restored (buffer-local-value 'niwa--session restored)))))))
              (copy-directory directory original t t t)
              (ert-info ((format "nested %S" nested))
                ;; The row stays in the tail, where the reopen can repair it.
                (should (equal '(0 t t ("x1") "lost") (view most-positive-fixnum)))
                (should (equal '(1 t nil ("x1") "lost") (view 10)))))
          (test-niwa-session-persistence--cleanup tempdir))))))

(niwa-deftest niwa-session-codec-validate-current-sidecar/epoch (:quiet t)
  (niwa-migration-test--with-source niwa-session-codec-format-version
    (dolist (number '(1 2 3 0 "unknown"))
      (let ((data (copy-tree old)))
        (setf (plist-get data :current-segment) 2
              (plist-get data :external-conversations)
              `(("root" :engine claude-code :state unstarted
                 :boundaries ((:turn 1 :detached t :selection (,number ,(make-string 64 ?a)))))))
        (if (memq number '(1 2))
            (should (niwa-session-codec-validate-current-sidecar data))
          (should-error (niwa-session-codec-validate-current-sidecar data)))))))

(niwa-deftest niwa-migrate-session--receipts (:quiet t)
  ,test
  (test)
  :doc "reads each part of a transcript once, however many edits it holds"
  (with-temp-buffer
    (niwa--transcript-org-mode)
    (insert "Question \u03bb\n")
    (niwa-migration-test--old-edit 'working-context "first" '(("Literal note")))
    (insert "Next\n")
    (niwa-migration-test--old-edit 'native-selection "second" '(nil))
    (insert "Last\n")
    (let ((groups (symbol-function 'niwa-selection-groups)) (niwa-migrate-session--stale-selections 0) (seen (list (point-min))))
      (cl-letf (((symbol-function 'niwa-selection-groups)
                 (lambda (begin end)
                   (should (= begin (car seen)))
                   (push end seen)
                   (funcall groups begin end))))
        (should (= 2 (length (niwa-migrate-session--receipts (point-min) (point-max) (point-min)))))
        (should (= 3 (length seen))))
      (dolist (record (niwa-transcript-audit-records (buffer-string) 'working-context))
        (should (niwa-selection-resolve (point-min) (point-max) record))))))

(niwa-deftest niwa-migrate-sessions/retired-fields (:quiet t)
  ,test
  (test)
  :doc "drops retired fields, but refuses a session with an unknown one"
  (pcase-dolist (`(,fields . ,status)
                 '(((:sandbox-mode best-effort :ptc-checkpoints ((:id "call" :state running))) . migrated)
                   ((:sandbox-mode nil :ptc-checkpoints nil) . migrated)
                   ((:sandbox-mode nil :other-field nil) . failed)))
    (niwa-migration-test--with-source "v0.13.0"
      (let* ((file (file-name-concat source head))
             (manifest (niwa-migrate-session--read file))
             (meta (car (plist-get manifest :artifacts)))
             (sidecar (file-name-concat source (plist-get (cdr meta) :published))))
        (setf (plist-get old :current-segment) 1
              (plist-get old :prompt-index) nil)
        (niwa-migrate-session--write sidecar (append old fields))
        (setf (plist-get (cdr meta) :sha256) (niwa-migrate-session--hash sidecar))
        (niwa-migrate-session--write file manifest)
        (let ((result (cdar (niwa-migrate-sessions source)))
              (data (niwa-migrate-session--read sidecar)))
          (should (eq status (plist-get result :status)))
          (if (eq status 'failed)
              (should (string-search ":other-field" (plist-get result :reason)))
            (should-not (plist-member data :sandbox-mode))
            (should-not (plist-member data :ptc-checkpoints))))))))

(niwa-deftest niwa-migrate-sessions/no-receipt (:quiet t)
  (dolist (orphan '(nil t))
    (niwa-migration-test--with-source "v0.13.0"
      (let* ((file (file-name-concat source head))
             (manifest (niwa-migrate-session--read file))
             (meta (car (plist-get manifest :artifacts)))
             (sidecar (file-name-concat source (plist-get (cdr meta) :published))))
        (setf (plist-get old :current-segment) 1
              (plist-get old :prompt-index) nil
              (plist-get old :external-conversations)
              '(("root" :engine claude-code :state unstarted :boundaries ((:turn 1 :detached t)))
                ("/root/absent" :engine claude-code :state unstarted :boundaries ((:turn 1 :detached t)))))
        (when orphan
          (let* ((chat (cadr (plist-get manifest :artifacts)))
                 (path (file-name-concat source (plist-get (cdr chat) :published))))
            (with-temp-buffer
              (niwa--transcript-org-mode)
              (insert "Input" (niwa--format-hook-audit-record '(:type working-context-edit :status applied)))
              (niwa-session-artifacts-stabilize-gptel-bounds)
              (write-region (point-min) (point-max) path nil 'silent))
            (setf (plist-get (cdr chat) :sha256) (niwa-migrate-session--hash path))))
        (niwa-migrate-session--write sidecar old)
        (setf (plist-get (cdr meta) :sha256) (niwa-migrate-session--hash sidecar))
        (niwa-migrate-session--write file manifest)
        (let ((result (cdar (niwa-migrate-sessions source))))
          (should (eq 'migrated (plist-get result :status)))
          (should (equal (if orphan 0 1) (plist-get result :no-selection)))
          (should (equal (if orphan 2 1) (plist-get result :unverifiable)))
          (should (equal (plist-get old :external-conversations)
                         (plist-get (niwa-migrate-session--read sidecar) :external-conversations))))))))

(niwa-deftest niwa-migrate-session-copy (:quiet t)
  ,test
  (test)
  :doc "drops retained generations and fixed caches no reader accepts"
  (niwa-migration-test--with-source niwa-session-codec-format-version
    (let* ((stale ".publications/generation-aaaaaaaaaaaaaaaaaaaa")
           (data (concat stale "/000001.data"))
           (manifest-file (file-name-concat source stale "manifest.eld"))
           (manifest (niwa-migrate-session--read manifest-file)))
      (niwa-migrate-session--write (file-name-concat source data)
                                      (plist-put (copy-tree old) :version "v0.5.5"))
      (setf (plist-get (cdar (plist-get manifest :artifacts)) :sha256)
            (niwa-migrate-session--hash (file-name-concat source data)))
      (niwa-migrate-session--write manifest-file manifest)
      (niwa-migrate-session--write (file-name-concat source "session.meta.eld")
                                      (plist-put (copy-tree old) :version "v0.5.5"))
      (should (niwa-migrate-session-copy source destination))
      (should-not (file-exists-p (file-name-concat destination stale "manifest.eld")))
      (should (file-exists-p (file-name-concat destination data)))
      (should-not (file-exists-p (file-name-concat destination "session.meta.eld")))
      (should (file-exists-p (file-name-concat destination head)))
      (let ((before (niwa-migrate-session--snapshot source)))
        (should (eq 'current (plist-get (cdar (niwa-migrate-sessions source)) :status)))
        (should (equal before (niwa-migrate-session--snapshot source))))))

  :doc "takes an expired active lease, left by a crash, as closed"
  (niwa-migration-test--with-source niwa-session-codec-format-version
    (niwa-migrate-session--write
     lease-file (plist-put (niwa-migrate-session--read lease-file) :status 'active))
    (should (niwa-migrate-session-copy source destination)))

  :doc "refuses corrupt, unsupported, live and unsafe sources without changing them"
  (dolist (fault '(version checksum path active unsettled missing-lease lock recovery symlink))
    (niwa-migration-test--with-source niwa-session-codec-format-version
      (pcase fault
        ;; The published head's sidecar; a stale fixed cache would be dropped.
        ('version
         (let* ((data ".publications/generation-bbbbbbbbbbbbbbbbbbbb/000001.data")
                (file (file-name-concat source head))
                (manifest (niwa-migrate-session--read file)))
           (niwa-migrate-session--write (file-name-concat source data)
                                           (plist-put (copy-tree old) :version "v0.5.0"))
           (setf (plist-get (cdar (plist-get manifest :artifacts)) :sha256)
                 (niwa-migrate-session--hash (file-name-concat source data)))
           (niwa-migrate-session--write file manifest)))
        ('checksum (with-temp-file (file-name-concat source ".publications/generation-aaaaaaaaaaaaaaaaaaaa/000002.data")
                     (insert "corrupt")))
        ('path (let* ((file (file-name-concat source head))
                      (manifest (niwa-migrate-session--read file)))
                 (setf (plist-get (cdar (plist-get manifest :artifacts)) :published) "../../outside")
                 (niwa-migrate-session--write file manifest)))
        ((or 'active 'unsettled)
         (let ((lease (niwa-migrate-session--read lease-file)))
           ;; A live holder still renews its lease.
           (setq lease (if (eq fault 'active)
                           (plist-put (plist-put lease :status 'active)
                                      :expires-at (+ (float-time) 600))
                         (plist-put lease :unsettled-mutation t)))
           (niwa-migrate-session--write lease-file lease)))
        ('missing-lease (delete-directory (file-name-concat source ".lease") t))
        ('lock (with-temp-file (file-name-concat source ".lock") (insert "held")))
        ('recovery (make-directory (file-name-concat source ".recovery"))
                   (with-temp-file (file-name-concat source ".recovery/pending") (insert "repair")))
        ('symlink (make-symbolic-link root (file-name-concat source "escape"))))
      (let ((before (niwa-migrate-session--hash (file-name-concat source "session.meta.eld"))))
        (should-error (niwa-migrate-session-copy source destination))
        (should-not (file-exists-p destination))
        (should (equal before (niwa-migrate-session--hash (file-name-concat source "session.meta.eld")))))))

  :doc "never overwrites an existing destination or copies into itself"
  (niwa-migration-test--with-source niwa-session-codec-format-version
    (make-directory destination)
    (should-error (niwa-migrate-session-copy source destination))
    (should (file-directory-p destination))
    (should-error (niwa-migrate-session-copy source (file-name-concat source "nested")))
    (should-not (file-exists-p (file-name-concat source "nested")))))

(niwa-deftest niwa-migrate-session--read ()
  (dolist (text '("#1=(:a #1#)" "(:a 1) (:b 2)" "(:a 1 :a 2)" "(setq migration-executed t)"))
    (let ((file (make-temp-file "niwa-migration-read-")))
      (unwind-protect
          (progn
            (with-temp-file file (insert text))
            (should-error (niwa-migrate-session--read file)))
        (delete-file file)))))

(niwa-deftest niwa-migrate-session-main (:quiet t)
  ,test
  (test)
  :doc "help needs no directory and invalid argument lists fail"
  (let ((command-line-args-left '("--" "--help")))
    (should (string-search "DIRECTORY" (with-output-to-string (niwa-migrate-session-main))))
    (should-not command-line-args-left))
  (dolist (args '(nil ("--") ("--" "one" "two") ("--unknown")))
    (let ((command-line-args-left args))
      (should-error (niwa-migrate-session-main)))))

(niwa-deftest niwa-migrate-sessions (:quiet t)
  ,test
  (test)
  :doc "in-place migration preserves original bytes in a backup and reruns are a no-op"
  (niwa-migration-test--with-source "v0.5.99"
    (let* ((niwa-migrate-session--steps niwa-migration-test--steps)
           (before (mapcar (lambda (file)
                            (cons (file-relative-name file source)
                                  (niwa-migrate-session--hash file)))
                          (directory-files-recursively source ".")))
           (row (cdar (niwa-migrate-sessions source)))
           (backup (plist-get row :backup)))
      (should (eq 'migrated (plist-get row :status)))
      (should (file-directory-p backup))
      (should-not (file-in-directory-p backup source))
      (dolist (entry before)
        (should (equal (cdr entry)
                       (niwa-migrate-session--hash (file-name-concat backup (car entry))))))
      (let ((files (directory-files root t))
            (attributes (niwa-migration-test--stable-attributes (file-name-concat source head))))
        (should (eq 'current (plist-get (cdar (niwa-migrate-sessions source)) :status)))
        (should (equal files (directory-files root t)))
        (should (equal attributes (niwa-migration-test--stable-attributes
                                   (file-name-concat source head)))))
      (should (equal "v0.5.99"
                     (plist-get (niwa-migrate-session--read
                                 (file-name-concat backup "session.meta.eld")) :version)))))

  :doc "a successful install replaces the session's older backups, not others'"
  (niwa-migration-test--with-source "v0.5.99"
    (let* ((niwa-migrate-session--steps niwa-migration-test--steps)
           (parent (file-name-directory (directory-file-name source)))
           (name (file-name-nondirectory (directory-file-name source)))
           (old (file-name-concat parent (concat ".migration-backup-" name "-Old123")))
           (other (file-name-concat parent (concat ".migration-backup-" name "x-Kept12"))))
      (make-directory (file-name-concat old "session") t)
      (make-directory (file-name-concat other "session") t)
      (let ((backup (plist-get (cdar (niwa-migrate-sessions source)) :backup)))
        (should (file-directory-p backup))
        (should-not (file-exists-p old))
        (should (file-directory-p other)))))

  :doc "already-current metadata is not rewritten or backed up"
  (niwa-migration-test--with-source niwa-session-codec-format-version
    (let ((before (directory-files root t))
          (attributes (niwa-migration-test--stable-attributes
                       (file-name-concat source "session.meta.eld"))))
      (should (eq 'current (plist-get (cdar (niwa-migrate-sessions source)) :status)))
      (should (equal before (directory-files root t)))
      (should (equal attributes (niwa-migration-test--stable-attributes
                                 (file-name-concat source "session.meta.eld"))))))

  :doc "project migration continues after unsupported sessions and leaves them unchanged"
  (niwa-migration-test--with-source niwa-session-codec-format-version
    (let* ((sessions (file-name-concat root ".niwa" "sessions"))
           (good (file-name-concat sessions "good"))
           (bad (file-name-concat sessions "unsupported")))
      (make-directory sessions t)
      (rename-file source good)
      (make-directory bad)
      (make-directory (file-name-concat sessions ".migration-backup-hidden"))
      (niwa-migrate-session--write (file-name-concat bad "session.meta.eld")
                                      '(:version "v0.5.16"))
      (let* ((before (niwa-migrate-session--hash (file-name-concat bad "session.meta.eld")))
             (report (niwa-migrate-sessions root)))
        (should (eq 'current (plist-get (cdr (assoc "good" report)) :status)))
        (should (eq 'failed (plist-get (cdr (assoc "unsupported" report)) :status)))
        (should (string-search "unsupported version v0.5.16"
                               (plist-get (cdr (assoc "unsupported" report)) :reason)))
        (should (equal before (niwa-migrate-session--hash
                               (file-name-concat bad "session.meta.eld")))))
      ;; Backups/staging must not become newly discoverable sessions;
      ;; sessions migrate in reverse name (newest-first) order.
      (should (equal '("unsupported" "good")
                     (mapcar #'car (niwa-migrate-sessions sessions))))))

  :doc "a project with a live session is refused before any other session is changed"
  (niwa-migration-test--with-source niwa-session-codec-format-version
    (let* ((sessions (file-name-concat root ".niwa" "sessions"))
           (good (file-name-concat sessions "a-closed"))
           (live (file-name-concat sessions "z-live")))
      (make-directory sessions t)
      (rename-file source good)
      (make-directory live)
      (niwa-migrate-session--write (file-name-concat live "session.meta.eld") old)
      (with-temp-file (file-name-concat live ".lock") (insert "held"))
      (let ((before (niwa-migrate-session--hash (file-name-concat good "session.meta.eld"))))
        (should-error (niwa-migrate-sessions root))
        (should (equal before (niwa-migrate-session--hash
                               (file-name-concat good "session.meta.eld")))))))

  :doc "installation failure restores the original instead of leaving its path missing"
  (niwa-migration-test--with-source "v0.5.99"
    (let ((niwa-migrate-session--steps niwa-migration-test--steps)
          (rename (symbol-function 'rename-file))
          (before (niwa-migrate-session--hash (file-name-concat source "session.meta.eld")))
          injected)
      (cl-letf (((symbol-function 'rename-file)
                 (lambda (from to &optional overwrite)
                   (if (and (not injected)
                            (equal (directory-file-name to) (directory-file-name source)))
                       (progn (setq injected t) (error "Injected install failure"))
                     (funcall rename from to overwrite)))))
        (let ((row (cdar (niwa-migrate-sessions source))))
          (should injected)
          (should (eq 'failed (plist-get row :status)))
          (should (string-search "Injected install failure" (plist-get row :reason)))))
      (should (equal before (niwa-migrate-session--hash
                             (file-name-concat source "session.meta.eld"))))))

  :doc "source changes during staging abort replacement"
  (niwa-migration-test--with-source niwa-session-codec-format-version
    (let ((copy (symbol-function 'niwa-migrate-session-copy))
          (chat (file-name-concat source ".publications/generation-bbbbbbbbbbbbbbbbbbbb/000002.data"))
          injected)
      (cl-letf (((symbol-function 'niwa-migrate-session-copy)
                 (lambda (&rest args)
                   (prog1 (apply copy args)
                     (unless injected
                       (setq injected t)
                       (write-region "\nConcurrent edit" nil chat t 'silent))))))
        (let ((row (cdar (niwa-migrate-sessions source))))
          (should injected)
          (should (eq 'failed (plist-get row :status)))))
      (should (equal niwa-session-codec-format-version
                     (plist-get (niwa-migrate-session--read
                                 (file-name-concat source "session.meta.eld")) :version)))
      (should (string-suffix-p "Concurrent edit"
                               (with-temp-buffer (insert-file-contents chat) (buffer-string))))))

  :doc "project state links are refused rather than migrating their target"
  (niwa-migration-test--with-source niwa-session-codec-format-version
    (let* ((state (file-name-concat root "elsewhere"))
           (sessions (file-name-concat state "sessions"))
           (actual (file-name-concat sessions "session")))
      (rename-file (file-name-concat root ".niwa") state)
      (make-directory sessions t)
      (rename-file source actual)
      (make-symbolic-link state (file-name-concat root ".niwa"))
      (let ((before (niwa-migrate-session--hash (file-name-concat actual "session.meta.eld"))))
        (should-error (niwa-migrate-sessions root))
        (should (equal before (niwa-migrate-session--hash
                               (file-name-concat actual "session.meta.eld")))))))

  :doc "an existing migration lock blocks replacement and is not removed by the contender"
  (niwa-migration-test--with-source niwa-session-codec-format-version
    (let ((lock (file-name-concat root ".migration-lock"))
          (before (niwa-migrate-session--hash (file-name-concat source "session.meta.eld"))))
      (make-directory lock)
      (should-error (niwa-migrate-sessions source))
      (should (file-directory-p lock))
      (should (equal before (niwa-migrate-session--hash
                             (file-name-concat source "session.meta.eld"))))))

  :doc "nil authoritative metadata is invalid, not an unpublished empty session"
  (dolist (authority '(fixed portable))
    (niwa-migration-test--with-source niwa-session-codec-format-version
      (if (eq authority 'fixed)
          (progn
            (delete-directory (file-name-concat source ".lease") t)
            (delete-directory (file-name-concat source ".publications") t)
            (niwa-migrate-session--write (file-name-concat source "session.meta.eld") nil))
        (let* ((file (file-name-concat source (file-name-directory head) "000001.data"))
               (manifest-file (file-name-concat source head))
               (manifest (niwa-migrate-session--read manifest-file)))
          (niwa-migrate-session--write file nil)
          (setf (plist-get (cdar (plist-get manifest :artifacts)) :sha256)
                (niwa-migrate-session--hash file))
          (niwa-migrate-session--write manifest-file manifest)))
      (let ((before (directory-files root t))
            (row (cdar (niwa-migrate-sessions source))))
        (should (eq 'failed (plist-get row :status)))
        (should (stringp (plist-get row :reason)))
        (should (equal before (directory-files root t))))))

  :doc "unsupported, future and missing versions fail without a source rewrite"
  (dolist (version '("v0.5.16" "v99.0.0" nil))
    (niwa-migration-test--with-source niwa-session-codec-format-version
      (delete-directory (file-name-concat source ".lease") t)
      (delete-directory (file-name-concat source ".publications") t)
      (niwa-migrate-session--write (file-name-concat source "session.meta.eld")
                                      (list :version version))
      (let ((before (directory-files root t))
            (digest (niwa-migrate-session--hash (file-name-concat source "session.meta.eld"))))
        (let ((row (cdar (niwa-migrate-sessions source))))
          (should (eq 'failed (plist-get row :status)))
          (should (string-search (format "unsupported version %s" version)
                                 (plist-get row :reason))))
        (should (equal before (directory-files root t)))
        (should (equal digest (niwa-migrate-session--hash
                               (file-name-concat source "session.meta.eld"))))))))

(niwa-deftest niwa-migrate-session-cli (:quiet t)
  ,test
  (test)
  :doc "batch reports progress, accepts current sessions and rejects unsupported versions"
  (niwa-migration-test--with-source "v0.13.0"
    (let ((script (file-name-concat (file-name-directory (locate-library "niwa"))
                                   "scripts" "migrate-sessions.el")))
      (dolist (expected '(migrated current failed))
        (when (eq expected 'failed)
          (delete-directory (file-name-concat source ".lease") t)
          (delete-directory (file-name-concat source ".publications") t)
          (niwa-migrate-session--write (file-name-concat source "session.meta.eld")
                                          '(:version "v0.5.16")))
        (with-temp-buffer
          (let ((status (call-process
                         (expand-file-name invocation-name invocation-directory) nil t nil
                         "--batch" "-Q" "--eval"
                         (prin1-to-string `(setq load-path ',load-path debug-on-error nil))
                         "-l" script "-f" "niwa-migrate-session-main" "--" source)))
            (should (string-search "Checking session old" (buffer-string)))
            (if (not (eq expected 'failed))
                (progn
                  (should (zerop status))
                  (when (eq expected 'migrated)
                    (should (string-search "Indexing segment-0001.chat.org" (buffer-string))))
                  (should (string-search (format "old: %s" (upcase (symbol-name expected))) (buffer-string))))
              (should-not (zerop status))
              (should (string-search "old: FAILED" (buffer-string)))
              (should (string-search "unsupported version v0.5.16" (buffer-string))))))))))

(defun niwa-migration-test--respell-legacy (source)
  "Respell SOURCE, a current-format fixture, as the v0.6.0 layout.
Data files end `.el', and manifests and leases record those names.  This is
independent of the converter: plain text substitution, no shared helpers."
  (dolist (file (directory-files-recursively source "\\.eld\\(\\.1\\)?\\'"))
    (rename-file file (replace-regexp-in-string "\\.eld\\(\\.1\\)?\\'" ".el\\1" file)))
  (dolist (file (append (directory-files-recursively source "\\`manifest\\.el\\'")
                        (directory-files (file-name-concat source ".lease") t "\\.el\\'")))
    (let ((text (with-temp-buffer (insert-file-contents file) (buffer-string))))
      (with-temp-file file
        (insert (replace-regexp-in-string "\\.eld\"" ".el\"" text))))))

(defun niwa-migration-test--put (base relative &optional content)
  "Write CONTENT, default RELATIVE, to RELATIVE below BASE, creating parents."
  (let ((file (file-name-concat base relative)))
    (make-directory (file-name-directory file) t)
    (with-temp-file file (insert (or content relative)))
    file))

(defun niwa-migration-test--text (file)
  "Return FILE's content, or nil when it does not exist."
  (when (file-exists-p file)
    (with-temp-buffer (insert-file-contents file) (buffer-string))))

(defun niwa-migration-test--cli (directory &optional setup)
  "Run the standalone converter on DIRECTORY after optional SETUP in batch Emacs.
Return (EXIT-STATUS . OUTPUT)."
  (with-temp-buffer
    (let ((status (call-process
                   (expand-file-name invocation-name invocation-directory) nil t nil
                   "--batch" "-Q" "--eval"
                   (prin1-to-string `(setq load-path ',load-path debug-on-error nil))
                   "-l" (file-name-concat (file-name-directory (locate-library "niwa"))
                                          "scripts" "migrate-sessions.el")
                   "--eval" (prin1-to-string setup)
                   "-f" "niwa-migrate-session-main" "--" directory)))
      (cons status (buffer-string)))))

(defun niwa-migration-test--tree (root)
  "Record all relative names and exact file bytes below ROOT, including hidden files."
  (mapcar (lambda (path)
            (cons (file-relative-name path root)
                  (unless (file-directory-p path)
                    (with-temp-buffer
                      (insert-file-contents-literally path)
                      (secure-hash 'sha256 (current-buffer))))))
          (directory-files-recursively root "." t)))

(niwa-deftest niwa-migrate-project (:quiet t)
  ,test
  (test)
  :doc "a workspace collision, lock or unreadable expiry record blocks session publication"
  (dolist (fault '(collision lock expiry))
    (niwa-migration-test--with-source "v0.9.0"
      (let* ((state (file-name-concat root ".niwa"))
             (sessions (file-name-concat state "sessions")))
        (make-directory sessions t)
        (rename-file source (file-name-concat sessions "old"))
        (niwa-migration-test--put state "permissions.el")
        (pcase fault
          ('collision (niwa-migration-test--put state "permissions.eld"))
          ('lock (make-directory (file-name-concat state ".migration-lock")))
          ('expiry (niwa-migration-test--put
                    state (concat "state/journal/expiry/" (make-string 64 ?a) ".json") "{invalid")))
        (let ((before (niwa-migration-test--tree state))
              (result (niwa-migration-test--cli root)))
          (should-not (zerop (car result)))
          (should-not (string-search "old: MIGRATED" (cdr result)))
          (should (equal before (niwa-migration-test--tree state)))))))

  :doc "retry refuses a hidden-only interrupted swap until the verified original is restored"
  (niwa-migration-test--with-source "v0.9.0"
    (let* ((state (file-name-concat root ".niwa"))
           (sessions (file-name-concat state "sessions"))
           (active (file-name-concat sessions "old"))
           (lock (file-name-concat sessions ".migration-lock"))
           (original (niwa-migration-test--tree source)))
      (make-directory sessions t)
      (rename-file source active)
      ;; Stop the child after the real rename, before it can install or unwind.
      (should (= 71 (car (niwa-migration-test--cli
                          root `(advice-add 'rename-file :after
                                            (lambda (from &rest _)
                                              (when (equal from ,active) (kill-emacs 71))))))))
      (should-not (file-exists-p active))
      (should (file-directory-p lock))
      (should (directory-files sessions nil "\\`\\.migration-stage-"))
      (let* ((backups (directory-files sessions t "\\`\\.migration-backup-old-"))
             (backup (file-name-concat (car backups) "session"))
             (interrupted (niwa-migration-test--tree state)))
        (should (length= backups 1))
        (should (equal original (niwa-migration-test--tree backup)))
        (dolist (entry (list root sessions))
          (let ((retry (niwa-migration-test--cli entry)))
            (should-not (zerop (car retry)))
            (should (string-search lock (cdr retry)))
            (should (equal interrupted (niwa-migration-test--tree state)))))
        (copy-directory backup active)
        (should (equal original (niwa-migration-test--tree active)))
        (delete-directory lock)
        (let ((restored (niwa-migration-test--cli root)))
          (should (zerop (car restored)))
          (should (string-search "old: MIGRATED" (cdr restored))))
        ;; The rerun's backup holds the same original and supersedes the
        ;; interrupted run's.
        (let ((remaining (directory-files sessions t "\\`\\.migration-backup-old-")))
          (should (length= remaining 1))
          (should-not (file-exists-p backup))
          (should (equal original (niwa-migration-test--tree
                                   (file-name-concat (car remaining) "session")))))
        (let ((once (niwa-migration-test--tree state))
              (again (niwa-migration-test--cli root)))
          (should (zerop (car again)))
          (should (string-search "old: CURRENT" (cdr again)))
          (should (equal once (niwa-migration-test--tree state))))))))

(niwa-deftest niwa-migrate-project/note-history
  (:quiet t :doc "recalled note and reference bindings never follow a reused display number")
  (let* ((root (make-temp-file "niwa-recall-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (session (niwa-session-create "recall" workspace))
         (file (file-name-concat root "source.txt"))
         (state (file-name-concat root ".niwa"))
         (niwa--instruction-states (make-hash-table :test #'equal))
         buffer id uuid)
    (unwind-protect
        (progn
          (with-temp-file file (insert "Selected code\n"))
          (setq buffer (find-file-noselect file))
          (with-current-buffer buffer
            (setq-local niwa--workspace workspace)
            (let ((note (niwa-note-create "Original")))
              (setq id (niwa--instruction-id note) uuid (overlay-get note 'niwa-uuid))
              (with-temp-buffer
                (setq-local niwa--session session)
                (dolist (kind '(note ref))
                  (niwa-view-history-add
                   (niwa-mentions-prepare-user-input (format "@%s:%d" kind id) session)))
                (niwa-view-history-save))
              (niwa--delete-instruction note buffer t)
              (push id (niwa--instruction-retired-ids))
              (should (= id (niwa--instruction-id (niwa-note-create "Replacement"))))))
          (kill-buffer buffer)
          (niwa--clear-instruction-state workspace)
          (rename-file (file-name-concat state "input-history.eld") (file-name-concat state "input-history.el"))
          (should (zerop (car (niwa-migration-test--cli root))))
          (with-temp-buffer
            (niwa-view-history-load session)
            (let ((entries (niwa-view-history--entries)))
              (should (length= entries 2))
              (dolist (entry entries)
                (let* ((binding (get-text-property 0 'niwa-mention-binding entry))
                       (key (if (string-prefix-p "@note:" entry) :note-uuid :reference-uuid))
                       (fresh (niwa-mentions-prepare-user-input (substring-no-properties entry) session)))
                  (should (equal uuid (plist-get binding key)))
                  (should (string-search "Replacement" (prin1-to-string (niwa-mentions-expand-user-input fresh session))))
                  (let ((expanded (niwa-mentions-expand-user-input entry session)))
                    (should (string-search "unavailable" (plist-get expanded :text)))
                    (should-not (string-search "Replacement" (prin1-to-string expanded)))))))))
      (when (buffer-live-p buffer) (kill-buffer buffer))
      (delete-directory root t)
      (niwa-workspace-clear-registry))))

(defun niwa-migration-test--tool (name &rest args)
  "Run registered tool NAME with ARGS as the current session."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome
     (niwa-tool-ensure name) (lambda (value) (setq outcome value)) args)
    (niwa-test--await 15 (format "Pending: %s %S" name args) outcome)
    (ert-info ((format "%S" outcome))
      (should (eq 'success (plist-get outcome :status)))
      (plist-get outcome :result))))

(niwa-deftest niwa-migrate-project/memory
  (:quiet t :doc "a retained review reads its captured document, not a replacement shared note")
  (let* ((root (make-temp-file "niwa-review-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (niwa-memory-dirs '(".agents/memory" ".niwa/memory"))
         (id "work://shared/report.md")
         (body "Original finding: failed.\n")
         (note (niwa-migration-test--put root ".niwa/shared/report.md" body))
         claim)
    (unwind-protect
        (progn
          (niwa-workspace-identity-ensure root)
          (set-file-times note (time-subtract nil (days-to-time 15)))
          (dolist (dir niwa-memory-dirs)
            (niwa-migration-test--put root (concat dir "/MEMORY.md") "- [Same](topic.md)\n")
            (niwa-migration-test--put root (concat dir "/topic.md") (concat dir " cites " id "\n")))
          (setq claim (niwa-journal-claim-acquire (niwa-memory-store--claim-directory workspace) 180))
          (let* ((scope (niwa-memory-scope-capture workspace))
                 (row (plist-get (niwa-memory-notes-capture workspace nil :citation-scope scope) :root))
                 (record (assoc "report.md" (plist-get (cdr row) :notes))))
            (should record)
            ;; The historical evidence ID belongs to this snapshot, not the live resolver.
            (setf (plist-get (cdr record) :id) id
                  (plist-get scope :roots) (append (plist-get scope :roots) (list row)))
            (let* ((prepared (niwa-memory-store-prepare workspace claim scope nil ""))
                   (pass (plist-get prepared :id))
                   (dir (niwa-memory-store--directory workspace pass)))
              (rename-file (file-name-concat dir "prepared.eld") (file-name-concat dir "prepared.el"))
              (niwa-migration-test--put root ".niwa/shared/report.md" "Replacement: passed.\n")
              (should (zerop (car (niwa-migration-test--cli root))))
              (let* ((saved (niwa-memory-store-read workspace pass))
                     (docs (niwa-memory-notes-documents (plist-get saved :scope))))
                (should (equal (plist-get prepared :hash) (plist-get saved :hash)))
                (should (length= docs 1))
                (should (equal id (plist-get (car docs) :id)))
                (should (equal body (plist-get (car docs) :body)))
                (should (plist-get (car docs) :cited)))))
          (should (string-search "still reference" (niwa-memory-notes-citation-hold workspace "report.md")))
          (with-temp-buffer
            (setq-local niwa--session (niwa-session-create "memory" workspace) niwa--data-buffer (current-buffer))
            (let ((index (niwa-migration-test--tool "read" :file_path "memory://")))
              (cl-mapc (lambda (owner dir)
                         (let ((link (concat "memory://" owner "/topic.md")))
                           (should (string-search link index))
                           (should (string-search (concat dir " cites " id)
                                                  (niwa-migration-test--tool "read" :file_path link)))))
                       '("local-agents" "local-niwa") niwa-memory-dirs))))
      (when claim (niwa-journal-claim-settle claim 'cancelled ""))
      (delete-directory root t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-migrate-project/private-report
  (:quiet t :doc "a copied 0.9 publication retains REPORT bytes but cannot claim them by lineage")
  (let* ((root (make-temp-file "niwa-old-copy-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (source (test-niwa-history-search--source workspace "copy" ""))
         (session (car source)) (buffer (cdr source))
         (directory (niwa-session-save-path session)))
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (let ((niwa-session-codec-format-version "v0.9.0"))
              (goto-char (point-max))
              (insert "Public question.\n\n" (propertize "Done.\n" 'gptel 'response))
              (setf (niwa-session-forked-from-session-id session) "source"
                    (niwa-session-forked-from-fork-point-id session) "stale"
                    (niwa-session-messages session)
                    '((:id "report:r-123" :type REPORT :sender "session:task" :recipient "/root"
                           :meta (:request-id "r-123") :payload "Private report.")))
              (niwa-tools--handle-message-inject
               (gptel-make-fsm :info (list :buffer buffer :backend nil :data (list :messages []))))
              (niwa-session-artifacts-save session buffer)))
          (test-niwa-session-persistence--release-and-kill buffer session)
          (let* ((pub (niwa-session-publication-read directory))
                 (file (plist-get (cdr (assoc "segment-0001.chat.org" (plist-get pub :artifacts))) :published))
                 (before (niwa-migration-test--text file)))
            (should (string-search "Private report." before))
            (should (zerop (car (niwa-migration-test--cli root))))
            (should (equal before (niwa-migration-test--text file))))
          (setq buffer (niwa-session-persistence-restore directory nil nil workspace)
                session (buffer-local-value 'niwa--session buffer))
          (with-current-buffer buffer
            (let ((history (niwa-migration-test--tool "read" :file_path "sessions://current/history/root")))
              (should (string-search "Public question." history))
              (should-not (string-search "Private report." history)))))
      (when (buffer-live-p buffer) (test-niwa-session-persistence--release-and-kill buffer session))
      (delete-directory root t)
      (niwa-workspace-clear-registry))))

(defun niwa-migration-test--follow (peer handoff link)
  "Have PEER read HANDOFF and follow its rendered LINK to the earlier turn."
  (with-temp-buffer
    (setq-local niwa--session peer niwa--data-buffer (current-buffer))
    (let ((text (niwa-migration-test--tool "read" :file_path handoff))
          (catalog (format "*%s*" link)))
      (should (equal (concat "See " link "\n") (replace-regexp-in-string "^ *[0-9]+\t" "" text)))
      (insert text)
      (niwa-view--decorate-markdown-in-range (point-min) (point-max))
      (goto-char (point-min))
      (search-forward link)
      (should-not (get-buffer catalog))
      (save-window-excursion
        (unwind-protect
            (progn
              (button-activate (button-at (match-beginning 0)))
              (should (get-buffer-window catalog))
              (niwa-test--await 15 "No evidence loaded"
                (with-current-buffer catalog (string-search "Earlier?" (buffer-string))))
              (with-current-buffer catalog
                (should (equal (concat "--- evidence item; provenance: user ---\nEarlier?\n--- end evidence item ---\n\n"
                                       "--- evidence item; provenance: assistant ---\nPassed.\n--- end evidence item ---")
                               (buffer-string)))))
          (when (get-buffer catalog) (kill-buffer catalog)))))))

(niwa-deftest niwa-migrate-project/reopen (:quiet t)
  ,test
  (test)
  :doc "a continued range survives project migration and local then TRAMP reopen"
  (let* ((root (make-temp-file "niwa-reopen-" t))
         (workspace (test-niwa-session-persistence--make-workspace root))
         (logical "segment-0002.chat.org")
         (expected (concat "--- evidence item; provenance: user ---\nResult?\n--- end evidence item ---\n\n"
                           "--- evidence item; provenance: assistant ---\nChecking.\n--- end evidence item ---\n\n"
                           "--- evidence item; provenance: assistant ---\nFailed.\n--- end evidence item ---"))
         (handoff "workspace://work/handoff.md")
         (plan "Keep work://plans/current.md and memory://root as written.")
         sid dir proof link accepted)
    (unwind-protect
        (progn
          (let* ((niwa-session-codec-format-version "v0.9.0")
                 (source (test-niwa-history-search--source workspace "legacy" ""))
                 (session (car source)) (buffer (cdr source))
                 (tail (concat "Result?\n\n" (propertize "Checking." 'gptel 'response) "\n\n")))
            (unwind-protect
                (with-current-buffer buffer
                  (setq dir (niwa-session-save-path session) sid (niwa-session-session-id session))
                  (setq accepted (plist-get (niwa-plan-accept plan session buffer t) :accepted))
                  (setf (niwa-session-goal session)
                        (niwa-goal--create :id "legacy" :objective "Verify" :status 'paused
                                           :reason "Review the handoff"
                                           :tokens-used 0 :time-used-seconds 0 :turns-run 0
                                           :created-at "created" :updated-at "updated"
                                           :plan-reference (plist-get accepted :path)))
                  (goto-char (point-max))
                  (insert "Earlier?\n" (propertize "Passed." 'gptel 'response))
                  (cl-incf (niwa-session-turn-count session))
                  (niwa-session-artifacts-save session buffer t)
                  (goto-char (point-max))
                  (insert "\n\n" tail)
                  (niwa-session-artifacts-rotate-segment session buffer "Summary" :tail-text tail)
                  ;; A v0.9 successor recorded no exact copied-prefix bounds.
                  (org-entry-delete (point-min) "NIWA_INHERITED")
                  (goto-char (point-max))
                  (insert (propertize "Failed." 'gptel 'response))
                  (niwa-migration-test--set-roles
                   session '(("checker" (Read (:discoverable WebFetch)) (("niwa" "Read")) "Old WebFetch receipt")))
                  (niwa-session-publication-publish
                   session (list (list :path (file-name-concat dir "agents/checker.chat.org")
                                       :content "* Agent Task: checker\nOld WebFetch receipt\n")))
                  (niwa-session-artifacts-save session buffer))
              (test-niwa-session-persistence--release-and-kill buffer session)))
          (let* ((publication (niwa-session-publication-read dir))
                 (entry (cdr (assoc logical (plist-get publication :artifacts))))
                 (published (file-relative-name (plist-get entry :published) dir))
                 (digest (plist-get entry :sha256))
                 (run (niwa-migration-test--cli root)))
            (ert-info ((cdr run))
              (should (zerop (car run)))
              (should (string-search (concat sid ": MIGRATED") (cdr run))))
            (setq proof (niwa-migrate-session-history-range dir sid logical published digest)))
          (niwa-test--with-local-shell-tramp '("reopen")
            (dolist (prefix '("" "/niwamock:reopen:"))
              (let* ((project (test-niwa-session-persistence--make-workspace (concat prefix root)))
                     (peer (niwa-session-create "peer" project))
                     (niwa-session-durability--disclosed-targets (make-hash-table :test #'equal))
                     (niwa-session-durability--client-id (make-string 64 (if (equal prefix "") ?a ?b))))
                (puthash (niwa-execution-target-identity (niwa-session-execution-target peer))
                         t niwa-session-durability--disclosed-targets)
                (let* ((buffer (niwa-session-persistence-restore (concat prefix dir) nil nil project))
                       (owner (buffer-local-value 'niwa--session buffer)))
                  (unwind-protect
                      (progn
                        (should (equal sid (niwa-session-session-id owner)))
                        (should (equal prefix (or (file-remote-p (niwa-session-save-path owner)) "")))
                        (let* ((record (cdr (assoc "/root/checker" (niwa-session-agent-registry owner))))
                               (config (niwa-agent-record-configuration record))
                               (rewound (niwa-session-rewind--rewind-candidate owner '(:segment 1 :cum-turn 1))))
                          (should (eq 'idle (niwa-agent-record-activity record)))
                          (should (equal "Old WebFetch receipt" (niwa-agent-record-settled-result record)))
                          (should (equal '((:tool ("niwa" "read")) (:discoverable (:tool ("niwa" "web-fetch"))))
                                         (niwa-agent-tools (niwa-agent-configuration-agent config))))
                          (should (equal '("read") (mapcar #'gptel-tool-name
                                                          (alist-get 'gptel-tools (niwa-agent-configuration-request-locals config)))))
                          (should-not (niwa-session-agent-registry rewound))
                          (should-not (niwa-session-messages rewound)))
                        (let ((artifact (list :path (niwa-goal-plan-reference (niwa-session-goal owner))
                                              :hash (plist-get (niwa-session-plan-metadata owner) :accepted-hash))))
                          (should (equal accepted artifact))
                          (should (equal plan (niwa-plan-read-artifact owner artifact))))
                        (should (equal expected (niwa-history-search-read-evidence peer sid proof)))
                        (if (equal prefix "")
                            (with-current-buffer buffer
                              (let* ((turns (format "sessions://%s/history/turns/" sid))
                                     (listing (niwa-migration-test--tool "read" :file_path turns)))
                                (should (string-match (concat (regexp-quote turns) "[[:xdigit:]]+") listing))
                                (setq link (match-string 0 listing)))
                              (niwa-migration-test--tool
                               "apply-patch" :patch
                               (format "*** Begin Patch\n*** Add File: %s\n+See %s\n*** End Patch" handoff link)))
                          (should-not (equal sid (niwa-session-session-id peer)))
                          (niwa-migration-test--follow peer handoff link)
                          (niwa-coordination-register-task project (niwa-session-session-id peer) t)
                          (should-error (niwa-history-search-read-evidence peer sid proof))))
                    (test-niwa-session-persistence--release-and-kill buffer owner)))))))
      (delete-directory root t)
      (niwa-workspace-clear-registry))))

(niwa-deftest niwa-migrate-session-v0.8.0 (:quiet t)
  ,test
  (test)
  :doc "an obsolete Goal policy refuses loading instead of dropping saved work"
  (niwa-migration-test--with-source niwa-session-codec-format-version
    (let* ((goal (niwa-session-codec--goal-to-plist
                  (niwa-goal--create :id "legacy" :objective "Keep this Goal" :status 'active
                                     :tokens-used 0 :time-used-seconds 0 :turns-run 0
                                     :created-at "created" :updated-at "updated")))
           (policy '(:model-provider "Provider:Model" :reasoning-effort high :permission-mode ask))
           (path (file-name-concat source "session.meta.eld")))
      (niwa-migrate-session--write path (plist-put old :goal (plist-put goal :implementation-policy policy)))
      (let ((bytes (niwa-migration-test--text path)))
        (should (string-search "scripts/migrate-sessions.el"
                               (error-message-string
                                (should-error (niwa-session-persistence-load-sidecar path)))))
        (should-error (niwa-session-codec-deserialize
                       (niwa-migrate-session--read path) (niwa-session-workspace session)))
        (should (equal bytes (niwa-migration-test--text path))))))

  :doc "migrates published Goal policy without guessing a mode or dropping other fields"
  (niwa-migration-test--with-source "v0.8.0"
    (let* ((manifest-path (file-name-concat source head))
           (manifest (niwa-migrate-session--read manifest-path))
           (entry (cdr (assoc "session.meta.eld" (plist-get manifest :artifacts))))
           (relative (plist-get entry :published))
           (data (file-name-concat source relative))
           (policy (list :model-provider "Provider:Model" :reasoning-effort 'high :permission-mode 'bogus))
           (goal (niwa-session-codec--goal-to-plist
                  (niwa-goal--create :id "legacy" :objective "Keep this Goal" :status 'active
                                     :token-budget 500 :tokens-used 20 :time-used-seconds 4 :turns-run 2
                                     :created-at "created" :updated-at "updated"))))
      (setq old (plist-put old :goal (plist-put goal :implementation-policy policy)))
      (cl-labels ((write-head ()
                    (niwa-migrate-session--write data old)
                    (setf (plist-get entry :sha256) (niwa-migrate-session--hash data))
                    (niwa-migrate-session--write manifest-path manifest)))
        (write-head)
        (let ((before (niwa-migrate-session--snapshot source)))
          (should-error (niwa-migrate-session-copy source destination)
                        :type 'niwa-migrate-invalid-permission-policy)
          (should (equal before (niwa-migrate-session--snapshot source))))
        (setf (plist-get policy :permission-mode) 'edits)
        (write-head)
        (should (niwa-migrate-session-copy source destination))
        (let* ((saved (niwa-session-persistence-load-sidecar (file-name-concat destination relative)))
               (restored (niwa-session-goal
                          (plist-get (niwa-session-codec-deserialize saved (niwa-session-workspace session))
                                     :session))))
          (should (equal "Keep this Goal" (niwa-goal-objective restored)))
          (should (= 500 (niwa-goal-token-budget restored)))
          (should (= 20 (niwa-goal-tokens-used restored)))
          (should (= 2 (niwa-goal-turns-run restored)))
          (should (equal '(:model-provider "Provider:Model" :reasoning-effort high)
                         (niwa-goal-implementation-policy restored))))
        (should (eq 'current (plist-get (cdar (niwa-migrate-sessions destination)) :status)))))))

(defun niwa-migration-test--set-roles (session roles)
  "Set frozen ROLES in SESSION.
Each role supplies name, specs, native paths, optional evidence and hooks."
  (niwa-tools-register)
  (setf (niwa-session-agent-registry session)
        (cl-loop for (name specs paths evidence hooks) in roles
                 for path = (concat "/root/" name)
                 for config = (test-niwa-session-persistence--agent-configuration)
                 for agent = (niwa-agent-configuration-agent config)
                 do (setf (niwa-agent-name agent) name
                          (niwa-agent-tools agent) specs
                          (niwa-agent-hook-rules agent) hooks
                          (niwa-agent-description agent) "ListExecutions and ToolSearch"
                          (niwa-agent-system-prompt agent) "Use ToolSearch or read niwa://tools/execution.md"
                          (alist-get 'gptel-tools (niwa-agent-configuration-request-locals config))
                          (cl-loop for (category tool) in paths
                                   collect (gptel--make-tool-internal :category category :name tool)))
                 collect (cons path (niwa-agent-record--create
                                     :id name :path path :parent-path "/root" :role name
                                     :configuration config :activity 'idle
                                     :settled-outcome 'completed
                                     :settled-result (or evidence "(:tool \"ListExecutions\")")
                                     :conversation-location (concat "agents/" name ".chat.org"))))))

(defun niwa-migration-test--write-roles (source head old session roles &optional active)
  "Publish ROLES in SESSION under OLD's format at SOURCE's HEAD, first role optionally ACTIVE."
  (niwa-migration-test--set-roles session roles)
  (when active
    (let ((record (cdar (niwa-session-agent-registry session))))
      (setf (niwa-agent-record-activity record) 'running
            (niwa-agent-record-settled-outcome record) nil
            (niwa-agent-record-settled-result record) nil)))
  (let* ((file (file-name-concat source head))
         (manifest (niwa-migrate-session--read file))
         (entry (cdr (assoc "session.meta.eld" (plist-get manifest :artifacts))))
         (meta (file-name-concat source (plist-get entry :published)))
         (data (niwa-session-codec-serialize session)))
    (setf (plist-get data :version) (plist-get old :version))
    (niwa-migrate-session--write meta data)
    (setf (plist-get entry :sha256) (niwa-migrate-session--hash meta))
    (niwa-migrate-session--write file manifest)
    (plist-get data :agent-registry)))

(niwa-deftest niwa-migrate-session--v0.11.0-sidecar (:quiet t)
  ,test
  (test)
  :doc "retire only the Niwa ToolCall path without promoting Eval or losing custom groups"
  (niwa-migration-test--with-source "v0.11.0"
    (niwa-migration-test--write-roles
     source head old session
     '(("worker" ((:discoverable (:tool ("niwa" "ToolCall"))) (:tool ("niwa" "read"))
                  (:tool "ToolCall") (:discoverable (:tool ToolCall))
                  ToolCall (:group ToolCall) (:discoverable ToolCall))
        (("niwa" "ToolCall") ("niwa" "read")))
       ("custom" ((:tool ("niwa" "ToolCall")) (:tool "ToolCall")) (("other" "ToolCall")))))
    (let ((niwa-tool--registry (copy-hash-table niwa-tool--registry)))
      (puthash '("other" "probe") (niwa-tool--create :name "probe" :category "other" :groups '(ToolCall))
               niwa-tool--registry)
      (should (niwa-tool-group-exists-p 'ToolCall))
      (niwa-migrate-session-copy source destination))
    (let* ((saved (niwa-session-persistence-load-sidecar
                   (plist-get (niwa-session-publication-read destination head) :sidecar)))
           (registry (plist-get saved :agent-registry))
           (worker (plist-get (car registry) :configuration))
           (custom (plist-get (cadr registry) :configuration)))
      (should (equal '((:tool ("niwa" "read")) ToolCall (:group ToolCall) (:discoverable ToolCall))
                     (plist-get (plist-get worker :agent) :tools)))
      (should (equal '(("niwa" "read")) (alist-get 'gptel-tools (plist-get worker :request-locals))))
      (should (equal '((:tool "ToolCall")) (plist-get (plist-get custom :agent) :tools)))
      (should (equal '(("other" "ToolCall")) (alist-get 'gptel-tools (plist-get custom :request-locals))))
      (let ((before (niwa-migration-test--tree destination)))
        (should (eq 'current (plist-get (cdar (niwa-migrate-sessions destination)) :status)))
        (should (equal before (niwa-migration-test--tree destination))))))
  :doc "a migrated exact ToolCall selector no longer breaks idle agent invocation"
  (niwa-migration-test--with-source "v0.11.0"
    (niwa-migration-test--write-roles source head old session
                                     '(("worker" ((:tool "ToolCall")) (("niwa" "ToolCall")))))
    (niwa-migrate-session-copy source destination)
    (let* ((saved (niwa-session-persistence-load-sidecar
                   (plist-get (niwa-session-publication-read destination head) :sidecar)))
           (restored (niwa-session-codec-deserialize saved (niwa-session-workspace session)))
           (record (cdar (niwa-session-agent-registry (plist-get restored :session))))
           (agent (niwa-agent-configuration-agent (niwa-agent-record-configuration record))))
      (should-not (niwa-agent-tools agent))
      (should (niwa-agent-invocation-create agent))))
  :doc "refuse bad agents before SessionStart, lease acquisition or publication"
  (dolist (fault '(native spec unpublished missing checksum))
    (niwa-migration-test--with-source niwa-session-codec-format-version
      (setf (niwa-session-current-segment session) 1
            (niwa-session-working-directory session) root)
      (niwa-migration-test--write-roles
       source head old session
       (pcase fault
         ('native '(("bad" nil (("niwa" "MissingTool"))) ("good")))
         ('spec '(("bad" ((:tool "ToolCall")))))
         (_ '(("bad"))))
       (eq fault 'checksum))
      (let* ((file (file-name-concat source head))
             (manifest (niwa-migrate-session--read file))
             (relative (concat (file-name-directory head) "000003.data"))
             (data (file-name-concat source relative)))
        (unless (eq fault 'unpublished)
          (with-temp-file data (insert "* Agent Task: bad\n"))
          (push (list "agents/bad.chat.org" :published relative :sha256 (niwa-migrate-session--hash data))
                (plist-get manifest :artifacts))
          (niwa-migrate-session--write file manifest)
          (pcase fault
            ('missing (delete-file data))
            ('checksum (with-temp-file data (insert "corrupt"))))))
      (let* ((before (niwa-migration-test--tree source))
             (lease (niwa-migrate-session--read lease-file))
             started
             (niwa-session-start-hook (list (lambda () (setq started t))))
             (err (should-error (niwa-session-persistence-restore source nil nil (niwa-session-workspace session))
                                :type 'user-error)))
        (should-not started)
        (should (equal head (plist-get (niwa-session-publication-read source) :head)))
        (should (equal lease (niwa-migrate-session--read lease-file)))
        (should (equal before (niwa-migration-test--tree source)))
        (dolist (text (list "/root/bad" "migrate-sessions.el" "backup"
                            (pcase fault
                              ('native "MissingTool") ('spec "ToolCall") ('unpublished "not published")
                              ('missing "000003.data") ('checksum "failed verification"))))
          (should (string-search text (error-message-string err)))))))
  :doc "keep pre-origin sessions on user retention even after an automatic turn"
  (niwa-migration-test--with-source "v0.12.0"
    (cl-remf old :origin)
    (setf (plist-get old :last-turn-trigger) 'workspace-schedule)
    (should (eq 'user (plist-get (niwa-migrate-session--sidecar old) :origin))))
  :doc "rename only the selected preset and preserve restricted frozen roles and prose"
  (niwa-migration-test--with-source "v0.11.0"
    (setf (niwa-session-preset-name session) 'niwa-lean)
    (let ((expected (niwa-migration-test--write-roles
                     source head old session '(("watcher" nil nil "niwa-lean niwa-bash")))))
      (should (eq 'migrated (plist-get (cdar (niwa-migrate-sessions source)) :status)))
      (let ((saved (niwa-session-persistence-load-sidecar
                    (plist-get (niwa-session-publication-read source head) :sidecar))))
        (should (equal "v0.14.0" (plist-get saved :version)))
        (should (eq 'niwa-standard (plist-get saved :preset-name)))
        (should (equal expected (plist-get saved :agent-registry)))
        (should (eq 'current (plist-get (cdar (niwa-migrate-sessions source)) :status))))))
  :doc "separate note identity from the preset without reviving forks or retired drafts"
  (niwa-migration-test--with-source "v0.11.0"
    (setf (plist-get old :preset-name) 'niwa-note)
    (cl-remf old :note-conversation)
    (should (eq t (plist-get (niwa-migrate-session--sidecar old) :note-conversation)))
    (pcase-dolist (`(,name ,note ,fork ,new ,flag)
                   '((niwa-implement nil nil niwa-standard nil)
                     (niwa-bash t nil niwa-minimal t)
                     (niwa-note nil nil niwa-standard t)
                     (niwa-note discarded nil niwa-standard discarded)
                     (niwa-note nil "parent" niwa-standard nil)
                     (custom-restricted nil nil custom-restricted nil)
                     (nil nil nil nil nil)))
      (setf (plist-get old :preset-name) name
            (plist-get old :note-conversation) note
            (plist-get old :forked-from-session-id) fork
            (plist-get old :first-user-message) "niwa-implement niwa-bash niwa-note")
      (let ((expected (copy-tree old)))
        (dolist (entry (plist-get expected :workspace-instruction-hashes)) (setcdr entry nil))
        (setf (plist-get expected :version) "v0.14.0"
              (plist-get expected :preset-name) new
              (plist-get expected :note-conversation) flag)
        (should (equal expected (niwa-migrate-session--sidecar old))))))
  :doc "current readers use a preset symbol literally, never as the old note marker"
  (niwa-migration-test--with-source niwa-session-codec-format-version
    (setf (plist-get old :preset-name) 'niwa-note)
    (let ((restored (plist-get (niwa-session-codec-deserialize old (niwa-session-workspace session))
                               :session)))
      (should (eq 'niwa-note (niwa-session-preset-name restored)))
      (should-not (niwa-session-note-conversation restored))
      (should-not (niwa-session-persistence--note-p old)))))

(niwa-deftest niwa-migrate-session-preset-offer
  (:quiet t :doc "Cold-open a converted copy and check the first native offer on both engines")
  (niwa-roster-test--with-engines
    (let* ((provider (niwa-session-model-provider session))
           (backup (file-name-concat root "closed"))
           (source (let ((niwa-session-codec-format-version "v0.11.0"))
                     (test-niwa-history-search--source workspace "legacy" "Earlier question")))
           (owner (car source)) (chat (cdr source)) (dir (niwa-session-save-path owner)))
      (unwind-protect
          (let ((niwa-session-codec-format-version "v0.11.0"))
            (setf (niwa-session-preset-name owner) ,old
                  (niwa-session-model-provider owner) provider)
            (niwa-session-artifacts-save owner chat t))
        (test-niwa-session-persistence--release-and-kill chat owner))
      (rename-file dir backup)
      (let ((before (niwa-migrate-session--snapshot backup)))
        (should (> (niwa-migrate-session-copy backup dir) 0))
        (let ((restored (niwa-session-persistence-restore dir nil nil workspace)))
          (unwind-protect
              (with-current-buffer restored
                (should (equal (niwa-session-session-id owner) (niwa-session-session-id niwa--session)))
                (should (string-search "Earlier question" (buffer-string)))
                (should (eq ,new (niwa-session-preset-name niwa--session)))
                (should (equal provider (niwa-session-model-provider niwa--session)))
                (should (eq (eq engine 'acp) (not (null (niwa-claude-code-backend-p gptel-backend)))))
                (should (equal ,tools (sort (car (niwa-roster-test--turn "Continue." nil)) #'string<))))
            (kill-buffer restored)))
        (should (equal before (niwa-migrate-session--snapshot backup))))))
  (old new tools)
  'niwa-implement 'niwa-standard '("apply-patch" "bash" "eval" "read")
  'niwa-lean 'niwa-standard '("apply-patch" "bash" "eval" "read")
  'niwa-bash 'niwa-minimal '("bash" "eval"))

(niwa-deftest niwa-migrate-session-frozen-hooks
  (:quiet t :doc "Guard renamed tools without rewriting roles, commands or evidence")
  (niwa-migration-test--with-source "v0.10.0"
    (niwa-migration-test--write-roles
     source head old session
     '(("checker" (ApplyPatch (:discoverable WebFetch) (:discoverable (:tool ("extra" "Bash"))))
        (("niwa" "ApplyPatch") ("custom" "Read")) "tools://ApplyPatch"
        ((PreToolUse (:matcher "ApplyPatch|WebFetch|Read|Bash" :hooks ((:type command :command "guard ApplyPatch"))))
         (PostToolUse (:matcher ApplyPatch)) (SubagentStart (:matcher "Read"))))))
    (should (eq 'migrated (plist-get (cdar (niwa-migrate-sessions source)) :status)))
    (let* ((data (niwa-session-persistence-load-sidecar
                  (plist-get (niwa-session-publication-read source head) :sidecar)))
           (entry (car (plist-get data :agent-registry)))
           (agent (plist-get (plist-get entry :configuration) :agent)))
      (should (equal "tools://ApplyPatch" (plist-get entry :settled-result)))
      (should (equal (plist-get agent :hook-rules)
                     '((PreToolUse (:matcher "apply-patch|web-fetch|Read|Bash"
                                    :hooks ((:type command :command "guard ApplyPatch"))))
                       (PostToolUse (:matcher apply-patch)) (SubagentStart (:matcher "Read"))))))))

(niwa-deftest niwa-migrate-session-foreign-target
  (:quiet t :doc "Qualify foreign tools that collide with new built-in names")
  (niwa-migration-test--with-source "v0.10.0"
    (niwa-migration-test--write-roles
     source head old session
     '(("checker" (read eval (:tool "read") (:discoverable bash)) (("extra" "read") ("extra" "bash")))))
    (should (niwa-migrate-session-copy source destination))
    (let* ((data (niwa-session-persistence-load-sidecar
                  (plist-get (niwa-session-publication-read destination head) :sidecar)))
           (config (plist-get (car (plist-get data :agent-registry)) :configuration)))
      (should (equal '(read eval (:tool ("extra" "read")) (:discoverable (:tool ("extra" "bash"))))
                     (plist-get (plist-get config :agent) :tools))))))

(niwa-deftest niwa-migrate-session-frozen-conflict
  (:quiet t :doc "Refuse ambiguous grants and lost guards before changing the source")
  (niwa-migration-test--with-source "v0.10.0"
    (niwa-migration-test--write-roles source head old session (list ,role))
    (let ((before (niwa-migrate-session--snapshot source)))
      (pcase-let ((`(,status . ,output) (niwa-migration-test--cli source)))
        (should-not (zerop status))
        (should (string-search ,diagnostic output)))
      (should (equal before (niwa-migrate-session--snapshot source)))))
  (diagnostic role)
  "Ambiguous frozen tool name"
  '("checker" (Read) (("niwa" "Read") ("custom" "Read")))
  "Ambiguous frozen tool name"
  '("checker" ((:discoverable (:tool "read"))) nil)
  "Ambiguous frozen tool name ApplyPatch"
  '("checker" ((:tool ("extra" "ApplyPatch")) (:discoverable edit)) (("extra" "ApplyPatch")) nil
    ((PreToolUse (:matcher "ApplyPatch" :hooks ((:type command :command "guard"))))))
  "Ambiguous frozen tool name Bash"
  '("checker" ((:discoverable (:group eval))) (("extra" "Bash")) nil
    ((PreToolUse (:matcher "Read|Bash" :hooks ((:type command :command "guard"))))))
  "frozen tool regexp"
  '("checker" (ApplyPatch) (("niwa" "ApplyPatch")) nil
    ((PreToolUse (:matcher "^Apply.*" :hooks ((:type command :command "guard"))))))
  "frozen tool regexp"
  '("checker" ((:discoverable (:tool ("extra" "Bash")))) nil nil
    ((PreToolUse (:matcher "^bash$" :hooks ((:type command :command "guard")))))))

(defun niwa-migration-test--unknown-tools (text)
  "Return stale manual links, contracts and literal bridge targets in active TEXT."
  (let ((case-fold-search nil) (start 0)
        (known (mapcar #'caddr niwa-migrate-session--v0.10.0-tool-identities)))
    (cl-loop while (string-match (rx (or (seq (or "tools://" (seq "(niwa-call-tool" (+ space) (* "\\") "\""))
                                              (group (+ (any alnum "_%/-"))))
                                         (seq "niwa://docs/tools/" (group (+ (any alnum "_-")) ".md")))) text start)
             for name = (match-string 1 text)
             for manual = (match-string 2 text)
             do (setq start (match-end 0))
             unless (if manual
                        (file-regular-p (file-name-concat (file-name-directory (locate-library "niwa")) "docs/tools" manual))
                      (or (member name known) (member name '("NAME" "ENCODED-NAME"))))
             collect (or name manual))))

(niwa-deftest niwa-migrate-session-guidance
  (:quiet t :doc "Resolve shipped tool references and reject obsolete names and broken manuals")
  (let ((root (file-name-directory (locate-library "niwa"))))
    (should (equal '("missing.md") (niwa-migration-test--unknown-tools
                                    "Read `niwa://docs/tools/missing.md`.")))
    (should (equal '("WebFetch") (niwa-migration-test--unknown-tools
                                  (prin1-to-string "(niwa-call-tool \"WebFetch\" :url link)"))))
    (should (equal '("ApplyPatch" "web-fetc")
                   (niwa-migration-test--unknown-tools
                    "(niwa-call-tool \"ApplyPatch\" :patch text) or read `tools://web-fetc`.")))
    ;; Only shipped instructions, not historical ADRs, benchmarks or other protocols.
    (dolist (file (cons (file-name-concat root "docs/tools.md")
                        (cl-loop for directory in '("docs/tools" "prompts" "skills" ".niwa/skills")
                                 append (directory-files-recursively
                                         (file-name-concat root directory) "\\.md\\'"))))
      (ert-info (file)
        (should-not (niwa-migration-test--unknown-tools (niwa-test--read-file file)))))))

(niwa-deftest niwa-migrate-session-contracts
  (:quiet t :doc "Check offered tool contracts on both engines under eligible Goal states")
  (niwa-roster-test--with-engines
    (let* ((table niwa-migrate-session--v0.10.0-tool-identities)
           (names (mapcar #'caddr table))
           (native (if ,deferred '("eval") names))
           (specs (cl-loop for (_ . path) in table for spec = (list :tool path)
                           collect (if (member (cadr path) native) spec (list :discoverable spec)))))
      (should (= 35 (length (delete-dups (copy-sequence names)))))
      (niwa-coordination--with-store
       workspace (lambda (store) (niwa-coordination--write
                                  workspace (plist-put store :chat-id (niwa-session-session-id session)))))
      (niwa-workspace-inbox--tx workspace "route" "issue:2" nil
                                (lambda (thread) (plist-put thread :events '((:event-id "note:1" :epoch 1 :phase claimed)))))
      (niwa-define-preset audit :description "Audit contracts" :tools `((:discoverable (:inspect tools)) ,@specs)
                          :agents nil :system "Inspect the offered contracts.")
      (niwa-preset-apply 'audit)
      (dolist (entry table) (should-not (niwa-tool-ensure (cadar entry))))
      (cl-labels ((inspect (name)
                    (let ((address (concat "tools://" name)))
                      (if ,deferred
                          (list "eval" :expression (prin1-to-string `(niwa-call-tool "read" :file_path ,address)))
                        (list "read" :file_path address)))))
        (pcase-let* ((`(,offered ,input ,_ ,schemas (,listing . ,contracts))
                      (niwa-roster-test--turn "Check each contract."
                                              (mapcar #'inspect (cons "" (remove "goal-update" names))))))
          (should-not (niwa-migration-test--unknown-tools input))
          (should-not (niwa-migration-test--unknown-tools listing))
          (should (equal (sort offered #'string<)
                         (sort (if (eq engine 'acp) (copy-sequence native) (remove "goal-update" native)) #'string<)))
          (seq-doseq (schema schemas)
            (should-not (niwa-migration-test--unknown-tools (plist-get schema :description)))
            (should (equal "object" (plist-get (or (plist-get schema :parameters)
                                                   (plist-get schema :inputSchema)) :type))))
          (should (= (length contracts) (1- (length names))))
          (cl-loop for name in (remove "goal-update" names) for contract in contracts do
                   (ert-info (name)
                     (should (string-search (format "tools://%s %s [" name name) listing))
                     (should (string-search (if (member name native) (format "Native: call %s directly." name)
                                              (format "(niwa-call-tool %S" name)) contract))
                     (should-not (niwa-migration-test--unknown-tools contract)))))
        ;; The two Goal actions are never simultaneously eligible.
        (cl-letf (((symbol-function 'niwa-goal-schedule-continuation) #'ignore))
          (niwa-goal-start "Check the active Goal contract")
          (pcase-let ((`(,active ,prompt ,_ ,_ (,listing ,contract))
                       (niwa-roster-test--turn nil (mapcar #'inspect '("" "goal-update")) nil 'goal)))
            (should (eq (not ,deferred) (not (null (member "goal-update" active)))))
            (should-not (niwa-migration-test--unknown-tools prompt))
            (should-not (niwa-migration-test--unknown-tools listing))
            (should (string-search "tools://goal-update goal-update [" listing))
            (should (string-search (if ,deferred "(niwa-call-tool \"goal-update\""
                                     "Native: call goal-update directly.") contract))
            (should-not (niwa-migration-test--unknown-tools contract)))))))
  (deferred) nil t)

(niwa-deftest niwa-migrate-session-role-offer
  (:quiet t :doc "Reopened exact tools stay narrow at dispatch and after compaction")
  (niwa-migration-test--with-source "v0.10.0"
    (niwa-migration-test--write-roles
     source head old session
     `(("checker" (Read Eval (:inspect tools) (:discoverable WebFetch) (:discoverable (:tool ("niwa" "Skill"))))
        (("niwa" "Read") ("niwa" "Eval") ,@(when ,native '(("niwa" "Skill")))))))
    (should (zerop (car (niwa-migration-test--cli source))))
    (let ((data (niwa-session-persistence-load-sidecar
                 (plist-get (niwa-session-publication-read source head) :sidecar)))
          (source-workspace (niwa-session-workspace session)))
      (niwa-roster-test--with-engines
        (niwa-preset-apply 'niwa-standard)
        (niwa-skills-test--write-skill (file-name-concat root ".niwa/skills") "proof"
                                       "name: proof\ndescription: Check" "Retained skill guidance")
        (niwa-skills-install session buffer)
        (let* ((niwa-agent-conversation-save-debounce 0)
               (restored (niwa-session-codec-deserialize data source-workspace))
               (record (cdar (niwa-session-agent-registry (plist-get restored :session))))
               (configuration (niwa-agent-record-configuration record))
               (role (niwa-agent-configuration-agent configuration))
               (saved (alist-get 'gptel-tools (niwa-agent-configuration-request-locals configuration))))
          (dolist (origin (list role "/root/checker"))
            (when (stringp origin)
              (let* ((child (cdr (assoc origin (niwa-session-agent-registry session))))
                     (resident (niwa-agent-record-conversation-buffer child))
                     (locals (niwa-agent-configuration-request-locals (niwa-agent-record-configuration child))))
                ;; Restore the actual native offer, not one regenerated by spawning the role today.
                (setf (alist-get 'gptel-tools locals) saved)
                (should (buffer-live-p resident))
                (kill-buffer resident)))
            (pcase-let ((`(,names ,_ ,_ ,_ (,web ,denied ,skill . ,extra))
                         (niwa-roster-test--turn
                          "Check the contract."
                          `(("read" :file_path "tools://web-fetch") ("read" :file_path "tools://bash")
                            ("read" :file_path "tools://skill")
                            ,@(when (stringp origin)
                                (if ,native '(("skill" :name "proof"))
                                  '(("eval" :expression "(progn (niwa-call-tool \"skill\" :name \"proof\") t)")))))
                          (stringp origin) origin)))
              (should (equal (if (and ,native (stringp origin)) '("eval" "read" "skill") '("eval" "read"))
                             (sort names #'string<)))
              (should (string-search "niwa-call-tool \"web-fetch\"" web))
              (should (string-search (if (and ,native (stringp origin)) "Native: call skill directly."
                                       "niwa-call-tool \"skill\"") skill))
              (when (stringp origin) (should (string-search "Retained skill guidance" (car extra))))
              (should (string-search "Tool unavailable to this caller" denied))))))))
  (native) nil t)

(niwa-deftest niwa-migrate-session-frozen-tool-paths
  (:quiet t :doc "Rewrite only frozen paths whose original binding is a built-in")
  (niwa-migration-test--with-source "v0.10.0"
    (let ((niwa-migrate-session--v0.10.0-tool-identities
           '((("old" "Probe") . ("niwa" "read")) (("old" "Later") . ("niwa" "later"))))
          (expected (niwa-migration-test--write-roles
                     source head old session
                     '(("local" (read Probe (:group Probe) (:tool Probe :description "Probe")
                                 (:discoverable (:tool ("old" "Probe"))) (:discoverable (:tool "Later")))
                        (("old" "Probe")))
                       ("foreign" ((:tool "Probe")) (("extra" "Probe")))))))
      (should (niwa-migrate-session-copy source destination))
      (let* ((saved (niwa-session-persistence-load-sidecar
                     (plist-get (niwa-session-publication-read destination head) :sidecar)))
             (config (plist-get (cl-find "local" expected :key (lambda (entry) (plist-get entry :role))
                                        :test #'equal) :configuration)))
        (setf (plist-get (plist-get config :agent) :tools)
              '(read (:tool ("niwa" "read")) (:group Probe) (:tool ("niwa" "read") :description "Probe")
                     (:discoverable (:tool ("niwa" "read"))) (:discoverable (:tool ("niwa" "later"))))
              (alist-get 'gptel-tools (plist-get config :request-locals)) '(("niwa" "read")))
        (should (equal expected (plist-get saved :agent-registry)))))))

(niwa-deftest niwa-migrate-session-patch-grants
  (:quiet t :doc "Migrate patch grants without changing foreign tools or file snapshots")
  (niwa-migration-test--with-source "v0.10.0"
    (setf (niwa-session-file-snapshots session)
          '((1 ("/project/ApplyPatch.el" :backup-name "after" :pre-backup-name "before" :version 1))))
    (let* ((expected (niwa-migration-test--write-roles
                      source head old session
                      '(("editor" ((:tool "ApplyPatch" :description "ApplyPatch") (:discoverable edit))
                         (("niwa" "ApplyPatch")))
                        ("foreign" ((:tool "ApplyPatch")) (("extra" "ApplyPatch"))))))
           (editor (plist-get (cl-find "editor" expected :key (lambda (entry) (plist-get entry :role))
                                       :test #'equal) :configuration)))
      (setf (plist-get (plist-get editor :agent) :tools)
            '((:tool ("niwa" "apply-patch") :description "ApplyPatch") (:discoverable edit))
            (alist-get 'gptel-tools (plist-get editor :request-locals)) '(("niwa" "apply-patch")))
      (should (niwa-migrate-session-copy source destination))
      (let ((saved (niwa-session-persistence-load-sidecar
                    (plist-get (niwa-session-publication-read destination head) :sidecar))))
        (should (equal (niwa-session-file-snapshots session) (plist-get saved :file-snapshots)))
        (should (equal expected (plist-get saved :agent-registry)))))))

(niwa-deftest niwa-migrate-session-rewind-effects
  (:quiet t :doc "Rewind warns about uncovered migrated effects without rewriting reasons")
  (niwa-migration-test--with-source "v0.10.0"
    (setf (niwa-session-untracked-effects session) (list (list 1 (cons ,source-name "Bash ran"))))
    (niwa-migration-test--write-roles source head old session nil)
    (niwa-migrate-session-copy source destination)
    (let* ((saved (niwa-session-persistence-load-sidecar
                   (plist-get (niwa-session-publication-read destination head) :sidecar)))
           (restored (plist-get (niwa-session-codec-deserialize saved (niwa-session-workspace session)) :session)))
      (should (eq ,warn (and (plist-get (car (niwa-session-rewind-review-plan restored 1)) :snapshot-gap) t)))
      (should (equal (niwa-session-untracked-effects restored) (list (list 1 (cons ,key "Bash ran")))))))
  (source-name key warn)
  "Bash" "bash" t
  "Eval" "eval" t
  "custom" "custom" nil)

(niwa-deftest niwa-migrate-session-execution-tools
  (:quiet t :doc "Rename execution grants and inherited native tools together")
  (niwa-migration-test--with-source "v0.10.0"
    (let ((expected (niwa-migration-test--write-roles
                     source head old session
                     '(("runner" (Bash (:tool "Monitor") (:inspect executions)
                                  (:discoverable (:tool "WriteStdin"))
                                  (:discoverable (:tool ("niwa" "StopExecution"))))
                        (("niwa" "Bash") ("niwa" "Monitor")))))))
      (should (niwa-migrate-session-copy source destination))
      (let* ((saved (niwa-session-persistence-load-sidecar
                     (plist-get (niwa-session-publication-read destination head) :sidecar)))
             (config (plist-get (car expected) :configuration)))
        (setf (plist-get (plist-get config :agent) :tools)
              '((:tool ("niwa" "bash")) (:tool ("niwa" "monitor")) (:inspect executions)
                (:discoverable (:tool ("niwa" "execution-io")))
                (:discoverable (:tool ("niwa" "execution-stop"))))
              (alist-get 'gptel-tools (plist-get config :request-locals))
              '(("niwa" "bash") ("niwa" "monitor")))
        (should (equal expected (plist-get saved :agent-registry)))))))

(niwa-deftest niwa-migrate-session-tool-identities
  (:quiet t :doc "Preserve group selectors, custom bindings and historical role evidence")
  (niwa-migration-test--with-source "v0.10.0"
    (let ((expected
           (niwa-migration-test--write-roles
            source head old session
            '(("observer" (read (:tool ("niwa" "Read") :description "Read or Eval")
                           (:inspect tasks) (:tool ("extra" "Read"))
                           (:group read) Glob (:discoverable (:tool "Grep")))
               (("niwa" "Read") ("extra" "Read") ("niwa" "Glob")))
              ("default" (eval (:group eval) (:tool "Eval") (:discoverable (:tool ("niwa" "Skill"))))
               (("niwa" "Eval") ("niwa" "Skill")))
              ("external" ((:tool "Skill")) (("extra" "Skill")))
              ("interaction" ((:discoverable (:tool ("niwa" "Ask"))) (:tool "Notify")
                              (:tool "Schedule" :description "Schedule") (:tool ("other" "Ask")))
               (("niwa" "Ask") ("niwa" "Notify") ("niwa" "Schedule") ("other" "Ask")))
              ("restricted" nil nil)))))
      (let* ((role (seq-find (lambda (item) (equal (plist-get item :role) "interaction")) expected))
             (config (plist-get role :configuration)))
        (setf (plist-get (plist-get config :agent) :tools)
              '((:discoverable (:tool ("niwa" "ask"))) (:tool ("niwa" "notify"))
                (:tool ("niwa" "schedule") :description "Schedule") (:tool ("other" "Ask")))
              (alist-get 'gptel-tools (plist-get config :request-locals))
              '(("niwa" "ask") ("niwa" "notify") ("niwa" "schedule") ("other" "Ask"))))
      (should (eq 'migrated (plist-get (cdar (niwa-migrate-sessions source)) :status)))
      (let* ((saved (niwa-session-persistence-load-sidecar
                     (plist-get (niwa-session-publication-read source head) :sidecar)))
             (snapshot (niwa-migrate-session--snapshot source)))
        (let ((config (plist-get (cl-find "default" expected :key (lambda (entry) (plist-get entry :role))
                                          :test #'equal) :configuration)))
          (setf (plist-get (plist-get config :agent) :tools)
                '(eval (:group eval) (:tool ("niwa" "eval")) (:discoverable (:tool ("niwa" "skill"))))
                (alist-get 'gptel-tools (plist-get config :request-locals)) '(("niwa" "eval") ("niwa" "skill"))))
        (let* ((entry (cl-find "observer" expected :key (lambda (item) (plist-get item :role)) :test #'equal))
               (config (plist-get entry :configuration)))
          (setf (plist-get (plist-get config :agent) :tools)
                '(read (:tool ("niwa" "read") :description "Read or Eval")
                       (:inspect tasks) (:tool ("extra" "Read"))
                       (:group read) (:tool ("niwa" "glob")) (:discoverable (:tool ("niwa" "grep"))))
                (alist-get 'gptel-tools (plist-get config :request-locals))
                '(("niwa" "read") ("extra" "Read") ("niwa" "glob"))))
        (should (equal "v0.14.0" (plist-get saved :version)))
        (should (equal expected (plist-get saved :agent-registry)))
        (should (eq 'current (plist-get (cdar (niwa-migrate-sessions source)) :status)))
        (should (equal snapshot (niwa-migrate-session--snapshot source)))))))

(niwa-deftest niwa-migrate-session-web
  (:quiet t :doc "Move built-in web grants to niwa without capturing foreign tools")
  (niwa-migration-test--with-source "v0.10.0"
    (let ((expected
           (niwa-migration-test--write-roles
            source head old session
            '(("observer" (web (:discoverable (:tool ("niwa-web" "WebFetch") :description "WebFetch"))))
              ("native" (WebFetch (:tool "WebSearch")) (("niwa-web" "WebFetch") ("niwa-web" "WebSearch")))
              ("foreign" (WebFetch (:tool ("extra" "WebSearch"))) (("extra" "WebFetch") ("extra" "WebSearch")))))))
      (should (eq 'migrated (plist-get (cdar (niwa-migrate-sessions source)) :status)))
      (dolist (entry expected)
        (let* ((config (plist-get entry :configuration))
               (agent (plist-get config :agent)))
          (pcase (plist-get entry :role)
            ("observer"
             (setf (plist-get agent :tools)
                   '(web (:discoverable (:tool ("niwa" "web-fetch") :description "WebFetch")))))
            ("native"
             (setf (plist-get agent :tools) '((:tool ("niwa" "web-fetch")) (:tool ("niwa" "web-search")))
                   (alist-get 'gptel-tools (plist-get config :request-locals))
                   '(("niwa" "web-fetch") ("niwa" "web-search")))))))
      (let ((saved (niwa-session-persistence-load-sidecar
                    (plist-get (niwa-session-publication-read source head) :sidecar))))
        (should (equal expected (plist-get saved :agent-registry)))))))

(niwa-deftest niwa-migrate-session-artifact-tools
  (:quiet t :doc "Rename artifact operations but keep third-party edit grants")
  (niwa-migration-test--with-source "v0.10.0"
    (niwa-migration-test--write-roles
     source head old session
     '(("artist" (edit (:tool "SharedCreate") (:discoverable (:tool ("niwa" "SharedEdit")))
                      (:tool ("extra" "SharedEdit")))
        (("niwa" "SharedCreate") ("niwa" "SharedSaveImage") ("extra" "SharedEdit")))))
    (should (niwa-migrate-session-copy source destination))
    (let* ((saved (niwa-session-persistence-load-sidecar
                   (plist-get (niwa-session-publication-read destination head) :sidecar)))
           (config (plist-get (car (plist-get saved :agent-registry)) :configuration)))
      (should (equal '(edit (:tool ("niwa" "artifact-create"))
                           (:discoverable (:tool ("niwa" "artifact-edit"))) (:tool ("extra" "SharedEdit")))
                     (plist-get (plist-get config :agent) :tools)))
      (should (equal '(("niwa" "artifact-create") ("niwa" "artifact-save-image") ("extra" "SharedEdit"))
                     (alist-get 'gptel-tools (plist-get config :request-locals)))))))

(niwa-deftest niwa-migrate-session-thread-tools
  (:quiet t :doc "Migrate inbox, delegation and delivery without changing foreign outbox grants")
  (niwa-migration-test--with-source "v0.10.0"
    (niwa-migration-test--write-roles
     source head old session
     '(("observer" ((:inspect inbox) (:discoverable (:tool ("niwa" "Inbox")))
                    (:tool "Delegate") (:tool ("extra" "Outbox")))
        (("niwa" "Delegate") ("niwa" "Outbox") ("extra" "Outbox")))))
    (should (niwa-migrate-session-copy source destination))
    (let* ((saved (niwa-session-persistence-load-sidecar
                   (plist-get (niwa-session-publication-read destination head) :sidecar)))
           (config (plist-get (car (plist-get saved :agent-registry)) :configuration)))
      (should (equal '((:inspect inbox) (:discoverable (:tool ("niwa" "inbox")))
                       (:tool ("niwa" "delegate")) (:tool ("extra" "Outbox")))
                     (plist-get (plist-get config :agent) :tools)))
      (should (equal '(("niwa" "delegate") ("niwa" "outbox") ("extra" "Outbox"))
                     (alist-get 'gptel-tools (plist-get config :request-locals)))))))

(niwa-deftest niwa-migrate-session-editor-tools
  (:quiet t :doc "Preserve foreign editor tools while renaming built-in inspection grants")
  (niwa-migration-test--with-source "v0.10.0"
    (niwa-migration-test--write-roles
     source head old session
     '(("editor" (code (:tool ("niwa" "EmacsDescribe") :description "EmacsDescribe")
                       (:discoverable (:tool "EmacsFind")) (:tool ("extra" "Imenu")))
        (("niwa" "EmacsDescribe") ("niwa" "Imenu") ("niwa" "Treesitter")
         ("niwa" "XrefDefinitions") ("niwa" "XrefReferences") ("extra" "Imenu")))))
    (should (niwa-migrate-session-copy source destination))
    (let* ((saved (niwa-session-persistence-load-sidecar
                   (plist-get (niwa-session-publication-read destination head) :sidecar)))
           (config (plist-get (car (plist-get saved :agent-registry)) :configuration)))
      (should (equal '(code (:tool ("niwa" "emacs-describe") :description "EmacsDescribe")
                           (:discoverable (:tool ("niwa" "emacs-find"))) (:tool ("extra" "Imenu")))
                     (plist-get (plist-get config :agent) :tools)))
      (should (equal '(("niwa" "emacs-describe") ("niwa" "imenu") ("niwa" "tree-sitter")
                       ("niwa" "xref-definitions") ("niwa" "xref-references") ("extra" "Imenu"))
                     (alist-get 'gptel-tools (plist-get config :request-locals)))))))

(niwa-deftest niwa-migrate-session-eval-history
  (:quiet t :doc "Leave recorded Eval expressions and results byte-for-byte intact")
  (niwa-migration-test--with-source "v0.10.0"
    (let* ((manifest (file-name-concat source head))
           (data (niwa-migrate-session--read manifest))
           (entry (assoc "segment-0001.chat.org" (plist-get data :artifacts)))
           (chat (file-name-concat source (plist-get (cdr entry) :published))))
      (with-temp-file chat
        (insert "#+begin_tool (Eval)\n"
                (prin1-to-string '(:name "Eval" :args (:expression "(niwa-call-tool \"Read\" :file_path \"Skill\")")))
                "\n\nSkill"
                (niwa-tool-render-data-format
                 '(:kind eval :calls ((:tool "Read" :status success :unknown "Eval"))) "call")
                "\n#+end_tool\n"))
      (setf (plist-get (cdr entry) :sha256) (niwa-migrate-session--hash chat))
      (niwa-migrate-session--write manifest data)
      (should (niwa-migrate-session-copy source destination))
      (should (equal (niwa-migrate-session--hash chat)
                     (niwa-migrate-session--hash (file-name-concat destination (plist-get (cdr entry) :published))))))))

(niwa-deftest niwa-migrate-session-task-write
  (:quiet t :doc "Migrate explicit task writers without granting observers write access")
  (niwa-migration-test--with-source "v0.10.0"
    (niwa-migration-test--write-roles
     source head old session
     '(("worker" ((:discoverable (:tool "TaskWrite")) (:discoverable (:inspect tasks))))
       ("writer" ((:tool ("niwa" "TaskWrite") :description "TaskWrite") tasks) (("niwa" "TaskWrite")))
       ("observer" ((:inspect tasks)))))
    (should (niwa-migrate-session-copy source destination))
    (let* ((saved (niwa-session-persistence-load-sidecar
                   (plist-get (niwa-session-publication-read destination head) :sidecar)))
           (restored (niwa-session-codec-deserialize saved (niwa-session-workspace session)))
           (registry (niwa-session-agent-registry (plist-get restored :session))))
      (should (niwa-session-agent-registry (plist-get restored :session)))
      (cl-flet ((config (path) (niwa-agent-record-configuration (cdr (assoc path registry)))))
        (should (equal (niwa-agent-tools (niwa-agent-configuration-agent (config "/root/worker")))
                       '((:discoverable (:tool ("niwa" "task-write"))) (:discoverable (:inspect tasks)))))
        (should (equal (niwa-agent-tools (niwa-agent-configuration-agent (config "/root/observer")))
                       '((:inspect tasks))))
        (let ((writer (config "/root/writer")))
          (should (equal (niwa-agent-tools (niwa-agent-configuration-agent writer))
                         '((:tool ("niwa" "task-write") :description "TaskWrite") tasks)))
          (should (equal (mapcar #'gptel-tool-name (alist-get 'gptel-tools (niwa-agent-configuration-request-locals writer)))
                         '("task-write"))))))))

(niwa-deftest niwa-migrate-session-goal-controls
  (:quiet t :doc "Keep Goal creation and update authority separate")
  (niwa-migration-test--with-source "v0.10.0"
    (niwa-migration-test--write-roles
     source head old session
     '(("creator" (CreateGoal) (("niwa" "CreateGoal")))
       ("updater" ((:discoverable (:tool ("niwa" "UpdateGoal")))))))
    (should (niwa-migrate-session-copy source destination))
    (let ((saved (niwa-session-persistence-load-sidecar
                  (plist-get (niwa-session-publication-read destination head) :sidecar))))
      (should (equal '("creator" "updater")
                     (sort (mapcar (lambda (entry) (plist-get entry :role))
                                   (plist-get saved :agent-registry)) #'string<)))
      (dolist (entry (plist-get saved :agent-registry))
        (let* ((config (plist-get entry :configuration))
               (create (equal "creator" (plist-get entry :role))))
          (should (equal (plist-get (plist-get config :agent) :tools)
                         (if create '((:tool ("niwa" "goal-create")))
                           '((:discoverable (:tool ("niwa" "goal-update")))))))
          (should (equal (alist-get 'gptel-tools (plist-get config :request-locals))
                         (when create '(("niwa" "goal-create"))))))))))

(niwa-deftest niwa-migrate-session-notes
  (:quiet t :doc "Rename note grants without rewriting recorded operations or foreign tools")
  (niwa-migration-test--with-source "v0.10.0"
    (let ((expected (niwa-migration-test--write-roles
                     source head old session
                     '(("review" (notes (:discoverable (:tool ("niwa" "NoteWrite"))))
                        (("niwa" "NoteWrite"))
                        "(:tool \"NoteWrite\" :operations [(:action \"done\" :id \"old\")]) done Note #1")
                       ("foreign" (NoteWrite) (("extra" "NoteWrite")))))))
      (should (niwa-migrate-session-copy source destination))
      (let* ((saved (niwa-session-persistence-load-sidecar
                     (plist-get (niwa-session-publication-read destination head) :sidecar)))
             (config (plist-get (cl-find "review" expected :key (lambda (entry) (plist-get entry :role))
                                        :test #'equal) :configuration)))
        (setf (plist-get (plist-get config :agent) :tools)
              '(notes (:discoverable (:tool ("niwa" "note-write"))))
              (alist-get 'gptel-tools (plist-get config :request-locals)) '(("niwa" "note-write")))
        (should (equal expected (plist-get saved :agent-registry)))))))

(niwa-deftest niwa-migrate-session-agent-tools
  (:quiet t :doc "Migrate agent control and mail grants without adding authority")
  (niwa-migration-test--with-source "v0.10.0"
    (niwa-migration-test--write-roles
     source head old session
     '(("worker" ((:tool "SendMessage") (:discoverable Agent)
                  (:discoverable (:tool ("niwa" "InterruptAgent")))
                  (:discoverable (:tool WaitAgent :description "WaitAgent")))
        (("niwa" "SendMessage")))))
    (should (niwa-migrate-session-copy source destination))
    (let* ((saved (niwa-session-persistence-load-sidecar
                   (plist-get (niwa-session-publication-read destination head) :sidecar)))
           (restored (niwa-session-codec-deserialize saved (niwa-session-workspace session)))
           (again (niwa-session-codec-serialize (plist-get restored :session)))
           (config (plist-get (car (plist-get again :agent-registry)) :configuration)))
      (should (niwa-session-agent-registry (plist-get restored :session)))
      (should (equal '(("niwa" "send-message")) (alist-get 'gptel-tools (plist-get config :request-locals))))
      (should (equal '((:tool ("niwa" "send-message")) (:discoverable (:tool ("niwa" "agent-start")))
                       (:discoverable (:tool ("niwa" "interrupt-turn")))
                       (:discoverable (:tool ("niwa" "wait-for-mail") :description "WaitAgent")))
                     (plist-get (plist-get config :agent) :tools))))))

(niwa-deftest niwa-migrate-session-inspections (:quiet t)
  ,test
  (test)
  :doc "Convert explicit role grants and keep deferred groups, controls and prose"
  (niwa-migration-test--with-source "v0.9.0"
    (let* ((expected
            (niwa-migration-test--write-roles
             source head old session
             '(("observer" ((:tool "ListExecutions")))
               ("specialist" ((:tool "ToolSearch") (:discoverable (:tool "Imenu"))))
               ("plain" ((:discoverable (:tool "Imenu"))))
               ("mixed" (ListSkills (:tool TaskList) (:tool ("niwa" "GetGoal"))
                         (:tool "ListAgents" :description "See agent state")
                         (:discoverable SubscriptionUsage) (:discoverable (:tool "InboxLookup"))
                         (:discoverable (:tool ("niwa" "EmacsManual")))
                         (:group agents) tasks (:discoverable util) (:discoverable (:group elisp))
                         (:tool ("third-party" "ToolSearch")) (:tool "Read" :description "ToolSearch"))))))
           (result (niwa-migration-test--cli source)))
      (ert-info ((cdr result)) (should (zerop (car result))) (should (string-search "MIGRATED" (cdr result))))
      (dolist (entry expected)
        (let ((agent (plist-get (plist-get entry :configuration) :agent)))
          (pcase (plist-get entry :role)
            ("observer" (setf (plist-get agent :tools) '((:inspect executions))))
            ("specialist" (setf (plist-get agent :tools) '((:inspect tools) (:discoverable (:tool ("niwa" "imenu"))))))
            ("plain" (setf (plist-get agent :tools) '((:discoverable (:tool ("niwa" "imenu"))))))
            ("mixed"
             (setf (plist-get agent :tools)
                   '((:inspect skills) (:inspect tasks) (:inspect goal) (:inspect agents)
                     (:discoverable (:inspect quotas)) (:discoverable (:inspect inbox))
                     (:discoverable (:inspect info))
                     (:group agents) tasks (:discoverable util) (:discoverable (:group elisp))
                     (:tool ("third-party" "ToolSearch")) (:tool ("niwa" "read") :description "ToolSearch")))))))
      (let ((saved (niwa-session-persistence-load-sidecar
                    (plist-get (niwa-session-publication-read source head) :sidecar))))
        (should (= 4 (length expected)))
        (should (equal expected (plist-get saved :agent-registry))))))

  :doc "A short name frozen against another category gives no Niwa inspection right"
  (niwa-migration-test--with-source "v0.9.0"
    (let ((expected (niwa-migration-test--write-roles
                     source head old session
                     '(("custom" ((:tool "ListExecutions") ToolSearch (:group ListAgents)
                                  (:tool "ListSkillsExtra") (:tool ("niwa-extra" "TaskList")))
                        (("extra" "ListExecutions") ("extra" "ToolSearch")
                         ("niwa" "ListSkillsExtra") ("niwa-extra" "TaskList")))))))
      (should (niwa-migrate-session-copy source destination))
      (let ((saved (niwa-session-persistence-load-sidecar
                    (plist-get (niwa-session-publication-read destination head) :sidecar))))
        (should (equal expected (plist-get saved :agent-registry))))))

  :doc "Move native rights through the oldest chain, reopen each head and save again"
  (niwa-migration-test--with-source "v0.6.0"
    (let ((prior ".publications/generation-aaaaaaaaaaaaaaaaaaaa/manifest.eld")
          (gptel--known-tools (copy-tree gptel--known-tools)))
      (niwa-migration-test--write-roles
       source prior old session '(("default" nil (("niwa" "ListExecutions")))))
      (niwa-migration-test--write-roles
       source head old session
       '(("specialist" ((:tool "ToolSearch") (:discoverable (:tool "Imenu"))
                        (:tool ("extra" "ListExecutions")) (:tool "Read"))
          (("extra" "ListExecutions") ("niwa" "ToolSearch") ("niwa" "Read")))))
      (niwa-migration-test--respell-legacy source)
      (pcase-let ((`(,status . ,output) (niwa-migration-test--cli source)))
        (ert-info (output) (should (zerop status)) (should (string-search "MIGRATED" output))))
      (gptel-make-tool :category "extra" :name "ListExecutions" :description "Another tool"
                       :args nil :function #'ignore)
      (dolist (manifest (list prior head))
        (let* ((saved (niwa-session-persistence-load-sidecar
                       (plist-get (niwa-session-publication-read source manifest) :sidecar)))
               (registry (plist-get saved :agent-registry))
               (config (plist-get (car registry) :configuration))
               (specs (plist-get (plist-get config :agent) :tools))
               (native (assq 'gptel-tools (plist-get config :request-locals))))
          (should (equal "v0.14.0" (plist-get saved :version)))
          (should (= 1 (length registry)))
          (if (equal manifest prior)
              (progn
                (should (equal '((:inspect executions)) specs))
                (should (equal '(gptel-tools) native)))
            (should (equal '((:inspect tools) (:discoverable (:tool ("niwa" "imenu")))
                             (:tool ("extra" "ListExecutions")) (:tool ("niwa" "read"))) specs))
            (should (equal '(gptel-tools ("extra" "ListExecutions") ("niwa" "read")) native)))
          (let ((restored (niwa-session-codec-deserialize saved (niwa-session-workspace session))))
            (should (niwa-session-agent-registry (plist-get restored :session)))
            (should (equal registry (plist-get (niwa-session-codec-serialize (plist-get restored :session))
                                               :agent-registry))))))
      (let ((before (niwa-migration-test--tree root)))
        (pcase-let ((`(,status . ,output) (niwa-migration-test--cli source)))
          (ert-info (output) (should (zerop status)) (should (string-search "CURRENT" output))))
        (should (equal before (niwa-migration-test--tree root)))))))

(niwa-deftest niwa-migrate-session-agent-choices
  (:quiet t :doc "Retire only derived role state before cold reopen and follow-up")
  (test-niwa-session-persistence--cold-agent-tree-round-trip
   (lambda (workspace directory)
     (test-niwa-session-persistence--edit-published-sidecar
      workspace directory
      (lambda (data)
        (setf (plist-get data :version) "v0.9.0"
              (plist-get data :agent-types-snapshot) '(("checker" . "Check"))
              (plist-get data :latest-user-message) "Historical agent-listing-delta")
        (dolist (entry (plist-get data :agent-registry))
          (let ((agent (plist-get (plist-get entry :configuration) :agent)))
            (setf (plist-get agent :reminders) '((plan-mode) (agent-listing-delta) (date-change)))))
        data))
     (should (eq 'migrated (plist-get (cdar (niwa-migrate-sessions directory)) :status)))
     (let ((saved (niwa-migrate-session--read (plist-get (niwa-session-publication-read directory) :sidecar))))
       (should-not (plist-member saved :agent-types-snapshot))
       (should (equal "Historical agent-listing-delta" (plist-get saved :latest-user-message)))))))

(niwa-deftest niwa-migrate-session-history-copy (:quiet t)
  (niwa-migration-test--with-source "v0.9.0"
    (let* ((manifest-file (file-name-concat source head))
           (manifest (niwa-migrate-session--read manifest-file))
           (entry (cdar (plist-get manifest :artifacts)))
           (file (file-name-concat source (plist-get entry :published))))
      (cl-labels ((write-head ()
                    (niwa-migrate-session--write file old)
                    (setf (plist-get entry :sha256) (niwa-migrate-session--hash file))
                    (niwa-migrate-session--write manifest-file manifest)))
        (setf (plist-get old :forked-from-session-id) "fork"
              (plist-get old :forked-from-fork-point-id) "stale"
              (plist-get old :history-copy-boundary) (list (plist-get old :session-id) 1 "0 bogus"))
        (write-head)
        (should-error (niwa-migrate-session-copy source destination))
        (cl-remf old :history-copy-boundary)
        (write-head)
        (should (niwa-migrate-session-copy source destination))
        (let ((saved (niwa-session-persistence-load-sidecar
                      (file-name-concat destination (plist-get entry :published)))))
          (should (equal "stale" (plist-get saved :forked-from-fork-point-id)))
          (should-not (plist-get saved :history-copy-boundary)))))))

(niwa-deftest niwa-migrate-session-attachment (:quiet t)
  (niwa-migration-test--with-source "v0.9.0"
    (let* ((manifest-file (file-name-concat source head))
           (manifest (niwa-migrate-session--read manifest-file))
           (entry (cdar (plist-get manifest :artifacts)))
           (file (file-name-concat source (plist-get entry :published)))
           (path (file-name-concat source "state/media/guest-1.txt"))
           (queued (list :id 3 :category 'follow-up :input (concat "@file:" path) :guest-paths (list path))))
      (cl-labels ((write-head ()
                    (setf (plist-get old :pending-follow-ups) (list queued))
                    (niwa-migrate-session--write file old)
                    (setf (plist-get entry :sha256) (niwa-migrate-session--hash file))
                    (niwa-migrate-session--write manifest-file manifest)))
        (setf (plist-get queued :submissions) '((0 3 fake)))
        (write-head)
        (should-error (niwa-migrate-session-copy source destination))
        (cl-remf queued :submissions)
        (write-head)
        (should (niwa-migrate-session-copy source destination))
        (let ((saved (niwa-session-persistence-load-sidecar
                      (file-name-concat destination (plist-get entry :published)))))
          (should (equal (list queued) (plist-get saved :pending-follow-ups)))
          (should-not (string-search ":attachments" (prin1-to-string (plist-get saved :prompt-index)))))
        (should (eq 'current (plist-get (cdar (niwa-migrate-sessions destination)) :status)))))))

(niwa-deftest niwa-migrate-session-v0.7.0 (:quiet t)
  (dolist (receipt '(nil (:delivered-at 1800 :late-seconds 90)))
    (niwa-migration-test--with-source "v0.7.0"
      (let* ((manifest-file (file-name-concat source head))
             (manifest (niwa-migrate-session--read manifest-file))
             (entry (cdar (plist-get manifest :artifacts)))
             (published (plist-get entry :published))
             (file (file-name-concat source published)))
        ;; The release had no receipt key; development sessions can have one
        ;; even after the delivery mail has been consumed.
        (if receipt (setf (plist-get old :latest-late-delivery) receipt)
          (cl-remf old :latest-late-delivery))
        (niwa-migrate-session--write file old)
        (let ((digest (niwa-migrate-session--hash file)))
          (setf (plist-get entry :sha256) digest)
          (niwa-migrate-session--write manifest-file manifest)
          (let* ((row (cdar (niwa-migrate-sessions source)))
                 (backup (plist-get row :backup)))
            (should (eq 'migrated (plist-get row :status)))
            (should (equal digest (niwa-migrate-session--hash
                                   (file-name-concat backup published))))
            (let ((saved (niwa-migrate-session--read
                          (plist-get (niwa-session-publication-read source head) :sidecar))))
              (should (equal "v0.14.0" (plist-get saved :version)))
              (should (plist-member saved :latest-late-delivery))
              (should (equal receipt (plist-get saved :latest-late-delivery)))
              (should-not (plist-get saved :messages)))))))))

(niwa-deftest niwa-migrate-session-legacy-card (:quiet t)
  (niwa-migration-test--with-source "v0.6.0"
    (let* ((sessions (file-name-concat root ".niwa/sessions"))
           (peer (file-name-concat sessions "a-safe"))
           (blocked (file-name-concat sessions "z-blocked"))
           (path "shared://landing/files/site.css")
           (manifest (file-name-concat source head))
           (data (niwa-migrate-session--read manifest))
           (entry (assoc "segment-0001.chat.org" (plist-get data :artifacts)))
           (chat (file-name-concat source (plist-get (cdr entry) :published))))
      (make-directory sessions t)
      (delete-file (file-name-concat source "session.meta.eld"))
      (copy-directory source peer nil t t)
      (niwa-migration-test--respell-legacy peer)
      (with-temp-file chat
        (org-mode)
        (insert ":PROPERTIES:\n:GPTEL_BOUNDS: nil\n:END:\n\n#+begin_tool (ApplyPatch)\n"
                (propertize (concat "(:name \"ApplyPatch\" :args nil)\n\nApplied."
                                    (niwa-tool-render-data-format
                                     `(:kind patch :applied 1 :files ((:kind update :path ,path :size 20))) "call"))
                            'gptel '(tool . "call")) "\n#+end_tool\n")
        (niwa-session-artifacts-stabilize-gptel-bounds))
      (setf (plist-get (cdr entry) :sha256) (niwa-migrate-session--hash chat))
      (niwa-migrate-session--write manifest data)
      (copy-directory source blocked nil t t)
      (niwa-migration-test--respell-legacy blocked)
      (should-not (directory-files-recursively blocked "\\.chat\\.org\\'"))
      ;; The same tool can also survive only in a never-published fixed segment.
      (rename-file chat (file-name-concat source (car entry)))
      (delete-directory (file-name-concat source ".publications") t)
      (niwa-migrate-session--write lease-file (plist-put (niwa-migrate-session--read lease-file) :publication-head nil))
      (niwa-migration-test--respell-legacy source)
      (dolist (target (list root source))
        (with-temp-buffer
          (let* ((dirs (list peer blocked source))
                 (before (mapcar #'niwa-migrate-session--snapshot dirs))
                 (script (file-name-concat (file-name-directory (locate-library "niwa")) "scripts/migrate-sessions.el"))
                 (status (call-process (expand-file-name invocation-name invocation-directory) nil t nil
                                       "--batch" "-Q" "--eval" (prin1-to-string `(setq load-path ',load-path debug-on-error nil))
                                       "-l" script "-f" "niwa-migrate-session-main" "--" target)))
            (ert-info ((buffer-string))
              (should-not (zerop status))
              (should (string-search "artifact card" (buffer-string)))
              (should-not (string-search "MIGRATED" (buffer-string)))
              (should (equal before (mapcar #'niwa-migrate-session--snapshot dirs)))))))
      (should (eq 'migrated (plist-get (cdar (niwa-migrate-sessions peer)) :status))))))

(niwa-deftest niwa-migrate-session-v0.6.0 (:quiet t)
  ,test
  (test)
  :doc "renames every data family, rewrites recorded names, and keeps all else"
  (niwa-migration-test--with-source "v0.6.0"
    (niwa-migration-test--respell-legacy source)
    (let ((families '("telemetry-log.el" "telemetry-log.el.1" "hook-log.el"
                      "permission-log.el" "repair-log.el" "segment-repair-backups.el"
                      "segment-repair-backups.el.1"
                      "tool-results/media/media-0123abcd.el"
                      ".lease/fences/fence-00000000000000000001.el"
                      ".lease/requests/request-00000000000000000002.el"
                      ".lease/requests/decision-00000000000000000002.el"))
          (kept '("plans/plan.md" "tool-results/executions/execution-A.log"
                  "file-history/old.el" "notes.el" "hooks.el" "agents/a/segment.chat.org")))
      (dolist (name (append families kept))
        (niwa-migration-test--put source name))
      (let* ((row (cdar (niwa-migrate-sessions source)))
             (backup (plist-get row :backup))
             (lease (niwa-migrate-session--read
                     (file-name-concat source ".lease/00000000000000000001.eld")))
             (manifest (niwa-migrate-session--read (file-name-concat source head))))
        (should (eq 'migrated (plist-get row :status)))
        (dolist (name families)
          (let ((new (replace-regexp-in-string "\\.el\\(\\.1\\)?\\'" ".eld\\1" name)))
            (should (equal name (niwa-migration-test--text (file-name-concat source new))))
            (should-not (file-exists-p (file-name-concat source name)))
            (should (equal name (niwa-migration-test--text (file-name-concat backup name))))))
        (dolist (name kept)
          (should (equal name (niwa-migration-test--text (file-name-concat source name)))))
        (should (equal head (plist-get lease :publication-head)))
        (should (equal "session.meta.eld" (plist-get manifest :sidecar)))
        (should (equal '("session.meta.eld" "segment-0001.chat.org")
                       (mapcar #'car (plist-get manifest :artifacts))))
        ;; Only the unmigrated kept controls still end `.el'.
        (should (equal (sort (copy-sequence '("file-history/old.el" "hooks.el" "notes.el")) #'string<)
                       (sort (mapcar (lambda (file) (file-relative-name file source))
                                     (directory-files-recursively source "\\.el\\'"))
                             #'string<)))
        ;; The current runtime reads the converted session.
        (should (plist-get (niwa-session-publication-read source head) :sidecar))
        (should (equal niwa-session-codec-format-version
                       (plist-get (niwa-migrate-session--read
                                   (plist-get (niwa-session-publication-read source head)
                                              :sidecar))
                                  :version)))
        (should (eq 'current (plist-get (cdar (niwa-migrate-sessions source)) :status))))))

  :doc "renames the logical name of a published media artifact"
  (niwa-migration-test--with-source "v0.6.0"
    (let* ((logical "tool-results/media/media-0123abcd.el")
           (manifest-file (file-name-concat source ".publications/generation-bbbbbbbbbbbbbbbbbbbb/manifest.eld"))
           (manifest (niwa-migrate-session--read manifest-file))
           (data ".publications/generation-bbbbbbbbbbbbbbbbbbbb/000003.data"))
      (niwa-migration-test--put source data "media")
      (setf (plist-get manifest :artifacts)
            (append (plist-get manifest :artifacts)
                    (list (list logical :published data :sha256
                                (niwa-migrate-session--hash (file-name-concat source data))))))
      (niwa-migrate-session--write manifest-file manifest)
      (niwa-migration-test--respell-legacy source)
      (niwa-migration-test--put source logical "media")
      (let ((row (cdar (niwa-migrate-sessions source))))
        (should (eq 'migrated (plist-get row :status)))
        (should (member (concat logical "d")
                        (mapcar #'car (plist-get (niwa-migrate-session--read
                                                  (file-name-concat source head))
                                                 :artifacts)))))))

  :doc "respells the heads a pending journal capture pins"
  (niwa-migration-test--with-source "v0.6.0"
    (niwa-migration-test--respell-legacy source)
    (let ((pin (concat ".journal-pins/" (make-string 64 ?a) ".json"))
          (text (format "{\"capture-id\":\"%s\",\"heads\":[\"%s\"]}"
                        (make-string 64 ?a) (string-remove-suffix "d" head))))
      (niwa-migration-test--put source pin text)
      (should (eq 'migrated (plist-get (cdar (niwa-migrate-sessions source)) :status)))
      (should (equal (string-replace "/manifest.el\"" "/manifest.eld\"" text)
                     (niwa-migration-test--text (file-name-concat source pin))))))

  :doc "refuses when a family file exists under both spellings"
  (niwa-migration-test--with-source "v0.6.0"
    (niwa-migration-test--respell-legacy source)
    (niwa-migration-test--put source "hook-log.el")
    (niwa-migration-test--put source "hook-log.eld")
    (let* ((before (niwa-migrate-session--snapshot source))
           (row (cdar (niwa-migrate-sessions source))))
      (should (eq 'failed (plist-get row :status)))
      (should (string-search "Both" (plist-get row :reason)))
      (should (equal before (niwa-migrate-session--snapshot source)))))

  :doc "a later layout collision leaves the entire project untouched"
  (niwa-migration-test--with-source "v0.6.0"
    (niwa-migration-test--respell-legacy source)
    (let* ((state (file-name-concat root ".niwa"))
           (sessions (file-name-concat state "sessions"))
           (later (file-name-concat sessions "z-later")))
      (make-directory sessions t)
      (copy-directory source later nil t t)
      (rename-file source (file-name-concat sessions "a-peer"))
      (niwa-migration-test--put state "permissions.el")
      (niwa-migration-test--put later "hook-log.el")
      (niwa-migration-test--put later "hook-log.eld")
      (let ((before (niwa-migrate-session--snapshot state))
            (command-line-args-left (list "--" root)))
        (should-error (with-output-to-string (niwa-migrate-session-main)))
        (should (equal before (niwa-migrate-session--snapshot state))))))

  :doc "a live v0.6.0 session blocks the project before another session changes"
  (niwa-migration-test--with-source "v0.6.0"
    (niwa-migration-test--respell-legacy source)
    (let* ((sessions (file-name-concat root ".niwa" "sessions"))
           (closed (file-name-concat sessions "a-closed"))
           (live (file-name-concat sessions "z-live"))
           (lease (file-name-concat live ".lease/00000000000000000001.el")))
      (make-directory sessions t)
      (copy-directory source live nil t t)
      (rename-file source closed)
      (niwa-migrate-session--write
       lease (plist-put (plist-put (niwa-migrate-session--read lease) :status 'active)
                        :expires-at (+ (float-time) 600)))
      (let ((before (niwa-migrate-session--snapshot closed)))
        (should-error (niwa-migrate-sessions root))
        (should (equal before (niwa-migrate-session--snapshot closed))))))

  :doc "a session that never published is renamed and reported as migrated"
  (let* ((root (make-temp-file "niwa-migration-" t))
         (source (file-name-concat root "never")))
    (unwind-protect
        (progn
          (niwa-migrate-session--write
           (niwa-migration-test--put source ".lease/00000000000000000001.el")
           (list :generation 1 :transfer-generation 1 :status 'released
                 :publication-head nil :unsettled-mutation nil
                 :client-id (make-string 64 ?a) :renewed-at 1 :expires-at 2))
          (niwa-migration-test--put source "hook-log.el")
          (let ((row (cdar (niwa-migrate-sessions source))))
            (ert-info ((prin1-to-string row))
              (should (eq 'migrated (plist-get row :status)))))
          (should (file-exists-p (file-name-concat source ".lease/00000000000000000001.eld")))
          (should (file-exists-p (file-name-concat source "hook-log.eld")))
          ;; Migrated, it is the ordinary unpublished session again.
          (should (eq 'empty (plist-get (cdar (niwa-migrate-sessions source)) :status))))
      (delete-directory root t))))

(defconst niwa-migration-test--workspace-families
  `("permissions.el" "input-history.el" "instructions.el" "plugins.el" "skills-state.el"
    "artifacts/.state/doc/meta.el" "artifacts/.state/doc/versions/index.el"
    "schedules/s1/schedule.el" "schedules/s1/runs/1700000000.el"
    "leases/artifacts/doc/00000000000000000001.el"
    "leases/artifacts/doc/requests/request-00000000000000000002.el"
    "leases/instructions/00000000000000000003.el"
    "state/diagnostics/telemetry-log.el" "state/diagnostics/telemetry-log.el.1"
    "state/shared-notes/cycle.el" "state/shared-notes/observation.el"
    ,(concat "state/journal/passes/" (make-string 64 ?a) "/prepared.el")
    ,(concat "state/journal/passes/" (make-string 64 ?a) "/accepted.el")
    ,(concat "state/journal/decision-slots/" (make-string 64 ?b) ".el")
    ,(concat "state/journal/decisions/" (make-string 64 ?b) ".el")
    ,(concat "state/journal/writes/" (make-string 64 ?b) ".el"))
  "Workspace data files of v0.6.0, relative to `.niwa'.")

(defconst niwa-migration-test--workspace-kept
  `("hooks.el" "sessions/s/notes.el" "shared/example.el" "artifacts/doc/index.html"
    "leases/artifacts/doc/notes.el"
    "state/media/clipboard-1-1.png" "skills/s/SKILL.md"
    ,(concat "state/journal/coverage/" (make-string 64 ?c) ".json")
    ,(concat "state/journal/captures/" (make-string 64 ?d) "/seal.json"))
  "Files a workspace migration must leave alone, relative to `.niwa'.")

(niwa-deftest niwa-migrate-workspace (:quiet t)
  ,test
  (test)
  :doc "renames every workspace data family and keeps everything else"
  (let* ((root (make-temp-file "niwa-migration-workspace-" t))
         (state (file-name-concat root ".niwa")))
    (unwind-protect
        (progn
          (dolist (name (append niwa-migration-test--workspace-families
                                niwa-migration-test--workspace-kept))
            (niwa-migration-test--put state name (pcase name
                                                   ("plugins.el" "nil")
                                                   ("instructions.el" "(:format 2 :files nil)"))))
          (let ((row (niwa-migrate-workspace root)))
            (should (eq 'migrated (plist-get row :status)))
            (should (= (length niwa-migration-test--workspace-families) (plist-get row :files))))
          (dolist (name niwa-migration-test--workspace-families)
            (let ((new (pcase name
                         ("instructions.el" "state/instructions.eld")
                         ("plugins.el" "state/plugins.eld")
                         (_ (replace-regexp-in-string "\\.el\\(\\.1\\)?\\'" ".eld\\1" name)))))
              (should (equal (pcase name
                               ("plugins.el" "nil")
                               ("instructions.el" "(:format 2 :files nil)")
                               (_ name))
                             (niwa-migration-test--text (file-name-concat state new))))
              (should-not (file-exists-p (file-name-concat state name)))))
          (dolist (name niwa-migration-test--workspace-kept)
            (should (equal name (niwa-migration-test--text (file-name-concat state name)))))
          (should (eq 'current (plist-get (niwa-migrate-workspace root) :status))))
      (delete-directory root t)))

  :doc "project migration moves untracked activation once and ignores workspace consent"
  (let* ((root (make-temp-file "niwa-migration-plugins-" t))
         (niwa-user-dir (file-name-concat root "user"))
         (state (file-name-concat root ".niwa"))
         (text (niwa-plugins--state-text '(("demo" :enabled t :hooks-enabled t :hooks-fingerprint "x"))))
         (legacy (niwa-migration-test--put state "plugins.eld" text))
         (local (file-name-concat state "state" "plugins.eld"))
         (default-directory (file-name-as-directory root)))
    (unwind-protect
        (progn
          (should (zerop (process-file "git" nil nil nil "init" "-q")))
          (rename-file legacy (file-name-concat state "plugins.el"))
          (should (zerop (process-file "git" nil nil nil "add" ".niwa/plugins.el")))
          (should-error (niwa-migrate-project root))
          (should (zerop (process-file "git" nil nil nil "mv" ".niwa/plugins.el" ".niwa/plugins.eld")))
          (should (eq 'current (plist-get (cdr (assoc "workspace" (niwa-migrate-project root))) :status)))
          (should (equal text (niwa-migration-test--text legacy)))
          (should (zerop (process-file "git" nil nil nil "rm" "--cached" ".niwa/plugins.eld")))
          (should (eq 'migrated (plist-get (cdr (assoc "workspace" (niwa-migrate-project root))) :status)))
          (should-not (file-exists-p legacy))
          (should (equal text (niwa-migration-test--text local)))
          (should (equal '(("demo" :enabled t))
                         (niwa-plugins--read-state (niwa-workspace--create :root root))))
          (let ((base (niwa-migration-test--put state "state/plugins-legacy.eld" text))
                (other (niwa-migration-test--put state "state/plugins-legacy.eld.copy" text)))
            (should (zerop (process-file "git" nil nil nil "add" "-f" base)))
            (should (eq 'current (plist-get (niwa-migrate-workspace root) :status)))
            (should (equal text (niwa-migration-test--text base)))
            (should (zerop (process-file "git" nil nil nil "rm" "--cached" base)))
            (should (eq 'migrated (plist-get (niwa-migrate-workspace root) :status)))
            (should-not (file-exists-p base))
            (make-symbolic-link other base)
            (should (eq 'current (plist-get (niwa-migrate-workspace root) :status)))
            (should (file-symlink-p base))
            (should (equal text (niwa-migration-test--text other)))
            (should (equal text (niwa-migration-test--text local))))
          (should (eq 'current (plist-get (niwa-migrate-workspace root) :status))))
      (delete-directory root t)))

  :doc "a broken Git pointer leaves activation in place and explains why once"
  (let* ((root (make-temp-file "niwa-migration-plugins-" t))
         (project (niwa-migration-test--put root ".niwa/plugins.eld" "nil"))
         (command-line-args-left (list "--" root)))
    (unwind-protect
        (progn
          (niwa-migration-test--put root ".git" "gitdir: /nonexistent/worktrees/gone\n")
          (with-temp-buffer
            (let ((standard-output (current-buffer))) (niwa-migrate-session-main))
            (should (= 1 (how-many "plugins.eld.*Git" (point-min) (point-max)))))
          (should (equal "nil" (niwa-migration-test--text project))))
      (delete-directory root t)))

  :doc "plugin conflicts and malformed inputs block unrelated moves"
  (let* ((root (make-temp-file "niwa-migration-plugins-" t))
         (state (file-name-concat root ".niwa"))
         (other (niwa-migration-test--put state "permissions.el" "nil"))
         (legacy (niwa-migration-test--put state "plugins.eld" "nil"))
         (local (niwa-migration-test--put state "state/plugins.eld" "()")))
    (unwind-protect
        (progn
          (should-error (niwa-migrate-project root))
          (should (equal "nil" (niwa-migration-test--text legacy)))
          (should (equal "()" (niwa-migration-test--text local)))
          (delete-file local)
          (niwa-migration-test--put state "plugins.eld" "(")
          (should-error (niwa-migrate-project root))
          (should (equal "(" (niwa-migration-test--text legacy)))
          (delete-file legacy)
          (make-symbolic-link other legacy)
          (should-error (niwa-migrate-project root))
          (should (file-symlink-p legacy))
          (should (file-exists-p other)))
      (delete-directory root t)))

  :doc "moves instruction bytes and rebuilds the prior overlap index without changing runs"
  (let* ((root (make-temp-file "niwa-migration-workspace-" t))
         (state (file-name-concat root ".niwa"))
         (job-value '(:id "s-abcdef" :last-scheduled-at 20 :name "Retain" :prompt "Check"
                      :created-at 0 :due 80 :status active :timing (:kind interval :seconds 60)
                      :preset default :overlap skip
                      :policy (:model-provider "Provider:Model" :reasoning-effort high :permission-mode ask)))
         (job-bytes (prin1-to-string job-value))
         (note-bytes "(:format 2 :files nil :rewinds nil)")
         (legacy (niwa-migration-test--put state "instructions.eld" note-bytes))
         (job (niwa-migration-test--put state "schedules/s-abcdef/schedule.eld" job-bytes))
         (current (file-name-concat state "state" "instructions.eld"))
         runs)
    (unwind-protect
        (progn
          (dolist (run '((10 claimed) (20 skipped) (30 claimed)))
            (let ((bytes (format "(:schedule-id \"s-abcdef\" :scheduled-at %s :fired-at %s :status %s)"
                                 (car run) (car run) (cadr run))))
              (push (cons (niwa-migration-test--put
                           state (format "schedules/s-abcdef/runs/%s.eld" (car run)) bytes)
                          bytes) runs)))
          (niwa-migration-test--put state "state/instructions.eld" "different current store")
          (should-error (niwa-migrate-workspace root))
          (should (equal note-bytes (niwa-migration-test--text legacy)))
          (should (equal "different current store" (niwa-migration-test--text current)))
          (should (equal job-bytes (niwa-migration-test--text job)))
          (rename-file current (concat current ".copy"))
          ;; This newer claim must not displace the earlier, consumable claim.
          (let ((file (niwa-migration-test--put
                       state "schedules/s-abcdef/runs/15.eld"
                       "(:schedule-id \"s-abcdef\" :scheduled-at 15 :status claimed)")))
            (should-error (niwa-migrate-workspace root))
            (should (equal note-bytes (niwa-migration-test--text legacy)))
            (should-not (file-exists-p current))
            (should (equal job-bytes (niwa-migration-test--text job)))
            (delete-file file))
          (let ((result (niwa-migrate-workspace root)))
            (should (= 1 (plist-get result :overlap)))
            (should (= 1 (plist-get result :policies))))
          (should-not (file-exists-p legacy))
          (should (equal note-bytes (niwa-migration-test--text current)))
          (let* ((workspace (niwa-workspace--create :root root))
                 (saved (niwa-workspace-schedule-get workspace "s-abcdef"))
                 (previous (niwa-workspace-schedule--previous-run workspace saved)))
            (should (equal "Retain" (plist-get saved :name)))
            (should (equal '(:model-provider "Provider:Model" :reasoning-effort high)
                           (plist-get saved :policy)))
            (should (eql 10 (plist-get previous :scheduled-at))))
          (dolist (run runs)
            (should (equal (cdr run) (niwa-migration-test--text (car run)))))
          (should (eq 'current (plist-get (niwa-migrate-workspace root) :status))))
      (delete-directory root t)))

  :doc "a file under both spellings refuses the pass before any rename"
  (let* ((root (make-temp-file "niwa-migration-workspace-" t))
         (state (file-name-concat root ".niwa")))
    (unwind-protect
        (progn
          (niwa-migration-test--put state "input-history.el")
          (niwa-migration-test--put state "permissions.el")
          (niwa-migration-test--put state "permissions.eld")
          (should-error (niwa-migrate-workspace root))
          (should (file-exists-p (file-name-concat state "input-history.el")))
          (should-not (file-exists-p (file-name-concat state "input-history.eld")))
          (should-not (file-exists-p (file-name-concat state ".migration-lock"))))
      (delete-directory root t)))

  :doc "a conflict or an unreadable expiry record refuses before any write"
  (dolist (fault '(conflict unreadable))
    (let* ((root (make-temp-file "niwa-migration-workspace-" t))
           (state (file-name-concat root ".niwa"))
           (pass (make-string 64 ?a))
           (record (concat "state/journal/expiry/" (make-string 64 ?f) ".json"))
           (text (format "{\"generation\":1,\"entries\":[{\"private\":[{\"file\":\"passes/%s/prepared.el\",\"sha256\":\"x\"}]}]}"
                         pass)))
      (unwind-protect
          (progn
            (niwa-migration-test--put state (concat "state/journal/passes/" pass "/prepared.el"))
            (niwa-migration-test--put state "input-history.el")
            (niwa-migration-test--put state record text)
            (if (eq fault 'conflict)
                (progn (niwa-migration-test--put state "permissions.el")
                       (niwa-migration-test--put state "permissions.eld"))
              (niwa-migration-test--put state (concat "state/journal/expiry/" (make-string 64 ?e) ".json")
                                        "{not json"))
            (should-error (niwa-migrate-workspace root))
            (should (equal text (niwa-migration-test--text (file-name-concat state record))))
            (should (file-exists-p (file-name-concat state "input-history.el")))
            (should (file-exists-p (file-name-concat state "state/journal/passes" pass "prepared.el"))))
        (delete-directory root t))))

  :doc "a live session refuses a direct workspace pass"
  (niwa-migration-test--with-source niwa-session-codec-format-version
    (let ((sessions (file-name-concat root ".niwa" "sessions")))
      (make-directory sessions t)
      (rename-file source (file-name-concat sessions "live"))
      (with-temp-file (file-name-concat sessions "live" ".lock") (insert "held"))
      (niwa-migration-test--put (file-name-concat root ".niwa") "permissions.el")
      (should-error (niwa-migrate-workspace root))
      (should (file-exists-p (file-name-concat root ".niwa" "permissions.el")))))

  :doc "a capture whose source revision does not match its head refuses the pass"
  (let* ((root (make-temp-file "niwa-migration-workspace-" t))
         (state (file-name-concat root ".niwa"))
         (capture (concat "state/journal/captures/" (make-string 64 ?e) "/capture.json")))
    (unwind-protect
        (progn
          (niwa-migration-test--put state "permissions.el")
          (niwa-migration-test--put
           state capture
           (format "{\"metadata\":{\"source-revision\":\"%s\"},\"head\":\"%s\",\"sources\":[]}"
                   (make-string 64 ?0)
                   ".publications/generation-bbbbbbbbbbbbbbbbbbbb/manifest.el"))
          (should-error (niwa-migrate-workspace root))
          (should (file-exists-p (file-name-concat state "permissions.el"))))
      (delete-directory root t)))

  :doc "a linked project state directory is refused"
  (let* ((root (make-temp-file "niwa-migration-workspace-" t))
         (elsewhere (file-name-concat root "elsewhere")))
    (unwind-protect
        (progn
          (niwa-migration-test--put elsewhere "permissions.el")
          (make-symbolic-link elsewhere (file-name-concat root ".niwa"))
          (should-error (niwa-migrate-workspace root))
          (should (file-exists-p (file-name-concat elsewhere "permissions.el"))))
      (delete-directory root t)))

  :doc "a project run reports its workspace after its sessions"
  (niwa-migration-test--with-source niwa-session-codec-format-version
    (let ((sessions (file-name-concat root ".niwa" "sessions")))
      (make-directory sessions t)
      (rename-file source (file-name-concat sessions "one"))
      (niwa-migration-test--put (file-name-concat root ".niwa") "permissions.el")
      (let ((report (niwa-migrate-project root)))
        (should (equal '("one" "workspace") (mapcar #'car report)))
        (should (eq 'migrated (plist-get (cdr (assoc "workspace" report)) :status)))
        (should (file-exists-p (file-name-concat root ".niwa" "permissions.eld")))))))

(niwa-deftest niwa-migrate-user (:quiet t)
  ,test
  (test)
  :doc "renames user data families and leaves plugins, hooks and libraries alone"
  (let* ((root (make-temp-file "niwa-migration-user-" t))
         (niwa-user-dir (file-name-concat root "user/"))
         (xdg (file-name-concat root "xdg"))
         (process-environment (cons (concat "XDG_STATE_HOME=" xdg) process-environment))
         (md5 (md5 "x"))
         (families (list "permissions.el" "trusted-hooks.el" "lobbies.el"
                         "plugin-update-check.el" (concat "wake-ups/" md5 ".el")
                         (concat "workspace-schedules/" md5 ".el")))
         (kept '("hooks.el" "hooks.json" "remote-artifacts.eld" "plugins/p/lib.el"
                 "whiteboard-libraries/l.el" "wake-ups/other.txt")))
    (unwind-protect
        (progn
          (dolist (name (append families kept))
            (niwa-migration-test--put niwa-user-dir name))
          (niwa-migration-test--put xdg "niwa/remote-notes.el")
          (niwa-migration-test--put xdg "niwa/other.el")
          (let ((row (niwa-migrate-user)))
            (should (eq 'migrated (plist-get row :status)))
            (should (= 7 (plist-get row :files))))
          (dolist (name families)
            (should (equal name (niwa-migration-test--text
                                 (file-name-concat niwa-user-dir (concat name "d")))))
            (should-not (file-exists-p (file-name-concat niwa-user-dir name))))
          (should (equal "niwa/remote-notes.el"
                         (niwa-migration-test--text (file-name-concat xdg "niwa/remote-notes.eld"))))
          (dolist (name kept)
            (should (equal name (niwa-migration-test--text (file-name-concat niwa-user-dir name)))))
          (should (file-exists-p (file-name-concat xdg "niwa/other.el")))
          (should (eq 'current (plist-get (niwa-migrate-user) :status))))
      (delete-directory root t)))

  :doc "absent state directories are already current"
  (let* ((root (make-temp-file "niwa-migration-user-" t))
         (niwa-user-dir (file-name-concat root "missing/"))
         (process-environment (cons (concat "XDG_STATE_HOME=" (file-name-concat root "nowhere"))
                                    process-environment)))
    (unwind-protect
        (should (eq 'current (plist-get (niwa-migrate-user) :status)))
      (delete-directory root t)))

  :doc "an existing migration lock blocks the pass"
  (let* ((root (make-temp-file "niwa-migration-user-" t))
         (niwa-user-dir (file-name-concat root "user/")))
    (unwind-protect
        (progn
          (niwa-migration-test--put niwa-user-dir "permissions.el")
          (make-directory (file-name-concat niwa-user-dir ".migration-lock"))
          (should-error (niwa-migrate-user))
          (should (file-exists-p (file-name-concat niwa-user-dir "permissions.el")))
          (should (file-directory-p (file-name-concat niwa-user-dir ".migration-lock"))))
      (delete-directory root t))))

(niwa-deftest niwa-migrate-session-user-cli (:quiet t)
  ,test
  (test)
  :doc "a real batch invocation with --user renames the user state under HOME"
  (let* ((root (make-temp-file "niwa-migration-user-cli-" t))
         (script (file-name-concat (file-name-directory (locate-library "niwa"))
                                   "scripts" "migrate-sessions.el"))
         (process-environment (append (list (concat "HOME=" root)
                                            (concat "XDG_STATE_HOME=" root "/state"))
                                      process-environment)))
    (unwind-protect
        (progn
          (niwa-migration-test--put (file-name-concat root ".niwa") "permissions.el")
          (with-temp-buffer
            (let ((status (call-process
                           (expand-file-name invocation-name invocation-directory) nil t nil
                           "--batch" "-Q" "--eval"
                           (prin1-to-string `(setq load-path ',load-path debug-on-error nil))
                           "-l" script "-f" "niwa-migrate-session-main" "--" "--user")))
              (should (zerop status))
              (should (string-search "user: MIGRATED (1 files renamed)" (buffer-string)))))
          (should (file-exists-p (file-name-concat root ".niwa" "permissions.eld"))))
      (delete-directory root t))))

(niwa-deftest niwa-migrate-workspace--store-writes (:quiet t)
  ,test
  (test)
  :doc "migrate job, note and launch presets once without rewriting other settings or history"
  (let* ((root (make-temp-file "niwa-migration-presets-" t))
         (state (file-name-concat root ".niwa"))
         (note '(:format 2 :files
                 (("niwa-lean.el" :instructions
                   ((:properties (niwa-note-text "niwa-lean"
                                  niwa-note-settings (:preset niwa-lean :effort high)))
                    (:properties (niwa-note-settings (:preset restricted))))))))
         (job '(:id "s-abcdef" :preset niwa-bash :prompt "niwa-bash" :policy (:model-provider "A:B")))
         (request '(:requests ((:id "a" :launch (:preset niwa-implement :provider "A:B")
                                :report "niwa-implement"))))
         (inbox '(:threads ((:router (:assignment (:launch (:preset niwa-bash :effort low)
                                                   :assignment "niwa-bash"))
                              :events ((:preset niwa-bash))))))
         (job-path (niwa-migration-test--put state "schedules/s-abcdef/schedule.eld" (prin1-to-string job)))
         (custom (niwa-migration-test--put state "schedules/s-aaaabb/schedule.eld"
                                           "(:id \"s-aaaabb\" :preset restricted :prompt \"niwa-bash\")\n"))
         (run (niwa-migration-test--put state "schedules/s-abcdef/runs/50.eld" "(:preset niwa-bash)"))
         (coord (niwa-migration-test--put state "state/coordination.eld" (prin1-to-string request)))
         (router (niwa-migration-test--put state "state/inbox.eld" (prin1-to-string inbox)))
         (notes (file-name-concat state "state" "instructions.eld")))
    (unwind-protect
        (progn
          (niwa-migration-test--put state "instructions.el" (prin1-to-string note))
          (let ((result (cdr (assoc "workspace" (niwa-migrate-project root)))))
            (should (eq 'migrated (plist-get result :status)))
            (should (= 1 (plist-get result :presets))))
          (should (equal (plist-put (copy-sequence job) :preset 'niwa-minimal)
                         (niwa-migrate-session--read job-path)))
          (should (equal "(:id \"s-aaaabb\" :preset restricted :prompt \"niwa-bash\")\n"
                         (niwa-migration-test--text custom)))
          (should (equal "(:preset niwa-bash)" (niwa-migration-test--text run)))
          (should (equal '(:format 2 :files
                           (("niwa-lean.el" :instructions
                             ((:properties (niwa-note-text "niwa-lean"
                                            niwa-note-settings (:preset niwa-standard :effort high)))
                              (:properties (niwa-note-settings (:preset restricted)))))))
                         (niwa-migrate-session--read notes)))
          (should (equal '(:requests ((:id "a" :launch (:preset niwa-standard :provider "A:B")
                                       :report "niwa-implement" :state ready)))
                         (niwa-migrate-session--read coord)))
          (should (equal '(:threads ((:router (:assignment (:launch (:preset niwa-minimal :effort low)
                                                            :assignment "niwa-bash"))
                                      :events ((:preset niwa-bash)))))
                         (niwa-migrate-session--read router)))
          (should (eq 'current (plist-get (niwa-migrate-workspace root) :status))))
      (delete-directory root t)))
  :doc "refuse unreadable or linked stores before editing a valid job"
  (let* ((root (make-temp-file "niwa-migration-presets-" t))
         (state (file-name-concat root ".niwa"))
         (bytes "(:id \"s-abcdef\" :preset niwa-bash)")
         (job (niwa-migration-test--put state "schedules/s-abcdef/schedule.eld" bytes))
         (store (niwa-migration-test--put state "state/instructions.eld" "(")))
    (unwind-protect
        (progn
          (should-error (niwa-migrate-project root))
          (should (equal bytes (niwa-migration-test--text job)))
          (delete-file store)
          (make-symbolic-link job store)
          (should-error (niwa-migrate-project root))
          (should (equal bytes (niwa-migration-test--text job)))
          (delete-file store)
          (let ((data '(:format 99 :files (("f" :instructions
                                            ((:properties (niwa-note-settings (:preset niwa-note)))))))))
            (niwa-migrate-session--write store data)
            (should-error (niwa-migrate-project root))
            (should (equal data (niwa-migrate-session--read store)))
            (should (equal bytes (niwa-migration-test--text job)))
            (setq data (plist-put (copy-sequence data) :format 2))
            (niwa-migrate-session--write store data)
            (should (eq 'migrated (plist-get (niwa-migrate-workspace root) :status)))
            (should (equal '(:format 2 :files (("f" :instructions
                                                ((:properties (niwa-note-settings (:preset niwa-standard)))))))
                           (niwa-migrate-session--read store)))))
      (delete-directory root t))))

(niwa-deftest niwa-migrate-workspace/report-state
  (:quiet t)
  ,test (test)
  :doc "gives an unsettled free-text report a state, once, and leaves the rest"
  (let* ((root (make-temp-file "niwa-migration-report-" t))
         (state (file-name-concat root ".niwa"))
         (file (niwa-migration-test--put
                state "state/coordination.eld"
                (prin1-to-string
                 '(:chat-id "chat"
                   :requests ((:id "a" :status reported :report "Old body.")
                              (:id "b" :status reported :report "Refused." :assignment-refused t)
                              (:id "c" :status awaiting)
                              (:id "d" :status reported :report "New." :state failed)
                              (:id "e" :status delivered :state ready)))))))
    (unwind-protect
        (progn
          (should (eq 'migrated (plist-get (niwa-migrate-workspace root) :status)))
          (let ((requests (plist-get (niwa-migrate-session--read file) :requests)))
            (should (equal '(ready dropped nil failed ready)
                           (mapcar (lambda (r) (plist-get r :state)) requests)))
            (should (equal "Old body." (plist-get (car requests) :report))))
          (should (eq 'current (plist-get (niwa-migrate-workspace root) :status))))
      (delete-directory root t))))

(provide 'test-niwa-session-migration)
;;; test-niwa-session-migration.el ends here
