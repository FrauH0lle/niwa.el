;;; test-niwa-role-cutover.el --- Role rights without listing tools -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise independent fresh and converted roles on offline provider requests.

;;; Code:

(require 'niwa-roster-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-roster-test-support"))
(require 'niwa-execution-test-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-execution-test-helpers"))
(require 'niwa-session-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-test-support"))
(require 'niwa-migrate-session
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           ".." "scripts" "migrate-sessions.el"))
(require 'niwa-agent-exec)

(niwa-deftest niwa-role-cutover-builtins (:quiet t)
  (niwa-roster-test--with-engines :no-presets t
    (dolist (name '("worker" "explorer" "verifier" "reviewer"))
      (ert-info (name)
        (should (niwa-agent-invocation-create (niwa-agent-freeze (niwa-agent-get name))))))))

(defconst niwa-cutover--history
  "Earlier I called ListExecutions and ToolSearch. See niwa://tools/execution.md.")

(defun niwa-cutover--convert (root session name old-tools native)
  "Convert v0.9.0 NAME under ROOT and install its retained record in SESSION.
OLD-TOOLS are the legacy specs; NATIVE lists frozen request tools.
Return the path for a follow-up through the decoded configuration."
  (let* ((source (file-name-concat root "old"))
         (destination (file-name-concat root "converted"))
         (path (concat "/root/" name))
         (config (test-niwa-session-persistence--agent-configuration))
         (agent (niwa-agent-configuration-agent config))
         (snapshot (copy-niwa-session session)))
    (setf (niwa-agent-name agent) name
          (niwa-agent-system-prompt agent) niwa-cutover--history
          (niwa-agent-configuration-request-locals config)
          (let ((gptel-tools nil) (gptel-system-prompt niwa-cutover--history)
                (gptel-use-tools t))
            (niwa-agent-exec-request-snapshot (list :backend gptel-backend :model gptel-model)))
          (niwa-session-agent-registry snapshot)
          (list (cons path (niwa-agent-record--create
                            :id (concat "opaque-" name) :path path :parent-path "/root"
                            :role name :activity 'idle :configuration config
                            :conversation-location (concat "agents/" name ".chat.org")))))
    ;; Write legacy specs into data, not through a current role validator.
    (let* ((data (niwa-session-codec-serialize snapshot))
           (record (car (plist-get data :agent-registry)))
           (saved (plist-get record :configuration)))
      (setf (plist-get data :version) "v0.9.0"
            (plist-get (plist-get saved :agent) :tools) old-tools
            (alist-get 'gptel-tools (plist-get saved :request-locals)) native)
      (make-directory (file-name-concat source ".lease") t)
      (niwa-migrate-session--write
       (file-name-concat source ".lease/00000000000000000001.eld")
       (list :generation 1 :transfer-generation 1 :status 'released
             :publication-head nil :unsettled-mutation nil
             :client-id (make-string 64 ?a) :renewed-at 1 :expires-at 2))
      (niwa-migrate-session--write (file-name-concat source "session.meta.eld") data))
    (should (= 1 (niwa-migrate-session-copy source destination)))
    (let* ((data (niwa-migrate-session--read (file-name-concat destination "session.meta.eld")))
           (registry (niwa-agent-persistence-deserialize-registry
                      (plist-get data :agent-registry) (niwa-session-execution-target session)))
           (record (should (cdr (assoc path registry))))
           (restored (niwa-agent-configuration-agent (niwa-agent-record-configuration record))))
      (should (equal (plist-get data :version) niwa-session-codec-format-version))
      (should (equal (niwa-agent-system-prompt restored) niwa-cutover--history))
      (should (equal niwa-cutover--history
                     (alist-get 'gptel-system-prompt
                                (niwa-agent-configuration-request-locals
                                 (niwa-agent-record-configuration record)))))
      ;; Give the decoded identity an idle conversation for a real follow-up.
      (setf (niwa-session-agent-registry session) registry
            (niwa-agent-record-conversation-buffer record)
            (niwa-agent-conversation-open (niwa-agent-invocation-create restored) (current-buffer)))
      (with-current-buffer (niwa-agent-record-conversation-buffer record)
        (let ((file (file-name-concat (niwa-session-save-path session)
                                      (niwa-agent-record-conversation-location record))))
          (make-directory (file-name-directory file) t)
          (set-visited-file-name file t t)))
      path)))

(defun niwa-cutover--parent ()
  "Keep parent grants independent from both the old and new role specs."
  (niwa-define-preset niwa-cutover :description "Offline parent"
    :tools ((:tool "read")) :system "Delegate the task.")
  (niwa-preset-apply 'niwa-cutover))

(defun niwa-cutover--fresh (name tools)
  "Build a fresh bounded NAME snapshot with exactly TOOLS, without named-role additions."
  (niwa-agent--create :name name :description "Fresh test role" :frozen-p t
                      :system-prompt "Inspect the fixture." :tools (copy-tree tools)))

(niwa-deftest niwa-role-cutover-named (:quiet t)
  (niwa-roster-test--with-engines :no-presets t
    (niwa-cutover--parent)
    (with-temp-file (file-name-concat root "check.el") (insert "(defun local-check () t)\n"))
    ;; Unlike the bounded controls, this real named role gets implicit promotion.
    (let ((explorer (niwa-agent-get "explorer")))
      (should-not (niwa-agent-frozen-p explorer))
      (pcase-let ((`(,names ,input ,_ ,_ (,reply))
                   (niwa-roster-test--turn "Explore the fixture."
                                           '(("imenu" :file_path "check.el")) nil explorer)))
        (should (string-search "Explore the fixture." input))
        (dolist (name '("read" "imenu" "send-message" "note-write"))
          (should (member name names)))
        (should-not (member "eval" names))
        (should (string-search "local-check" reply))))))

(defun niwa-cutover--specialist (migrated promote)
  "Check MIGRATED or fresh specialist and the control without PROMOTE rights."
  (niwa-roster-test--with-engines :no-presets t
    (niwa-cutover--parent)
    (with-temp-file (file-name-concat root "check.el") (insert "(defun local-check () t)\n"))
    (let ((role
           (cond
            ((and migrated promote)
             (niwa-cutover--convert
              root session "specialist"
              '((:tool "read") (:tool "ToolSearch") (:discoverable (:tool "Imenu")))
              '(("niwa" "read") ("niwa" "ToolSearch"))))
            (migrated
             (niwa-cutover--convert root session "plain"
                                    '((:tool "read") (:discoverable (:tool "Imenu")))
                                    '(("niwa" "read"))))
            (promote
             (niwa-cutover--fresh "specialist"
                                  '((:tool "read") (:inspect tools) (:discoverable (:tool "imenu")))))
            (t (niwa-cutover--fresh "plain" '((:tool "read") (:discoverable (:tool "imenu"))))))))
      (pcase-let ((`(,names ,input ,_ ,_ (,catalog ,reply))
                   (niwa-roster-test--turn "Check local definitions."
                                           '(("read" :file_path "tools://")
                                             ("imenu" :file_path "check.el")) nil role)))
        (should (string-search "Check local definitions." input))
        (should (equal (sort names #'string<) (if promote '("imenu" "read") '("read"))))
        (if promote
            (should (string-search "local-check" reply))
          (should-not (string-search "tools://imenu" catalog))
          (should-not (string-search "local-check" reply))
          (should (string-search (if (eq engine 'gptel) "Unknown tool imenu" "lacks its admitted tool")
                                 reply)))))))

(niwa-deftest niwa-role-cutover-specialist (:quiet t)
  ,test
  (test)
  :doc "fresh bounded snapshot without promotion" (niwa-cutover--specialist nil nil)
  :doc "converted without promotion" (niwa-cutover--specialist t nil)
  :doc "fresh bounded snapshot with promotion" (niwa-cutover--specialist nil t)
  :doc "converted with promotion" (niwa-cutover--specialist t t))

(defun niwa-cutover--observer (kind)
  "Check status-only KIND against a live command owned by the dispatched agent."
  (niwa-roster-test--with-engines :no-presets t
    (niwa-cutover--parent)
    (with-temp-file (file-name-concat root "file.txt") (insert "ordinary-file-marker"))
    (let* ((name (if (eq kind 'default) "default" "observer"))
           (owner (concat "/root/" name))
           (role (if (eq kind 'fresh)
                     (niwa-cutover--fresh name '((:inspect executions)))
                   ;; The default child inherited only the native request tool.
                   (niwa-cutover--convert root session name
                                          (unless (eq kind 'default) '((:tool "ListExecutions")))
                                          '(("niwa" "ListExecutions")))))
           (niwa-execution-mailbox-delivery-function #'niwa-tool-exec-handle-execution-event)
           (run (symbol-function 'niwa-agent-exec-run))
           (stop (list "execution-stop" :execution_id nil))
           id)
      (unwind-protect
          ;; Attach the real job only once the invocation and owner buffer exist.
          (cl-letf (((symbol-function 'niwa-agent-exec-run)
                     (lambda (callback type description invocation conversation)
                       (let ((job (test-niwa-execution--start-managed
                                   session root '("sh" "-c" "printf 'private-%s' marker; : > emitted; exec sleep 60")
                                   :owner owner :owner-context invocation :data-buffer conversation)))
                         (setq id (plist-get (plist-get job :facts) :execution-id))
                         (should (stringp id))
                         (setf (plist-get (cdr stop) :execution_id) id)
                         (niwa-test--await 5 "Missing private output"
                           (file-exists-p (file-name-concat root "emitted"))))
                       (funcall run callback type description invocation conversation))))
            (pcase-let ((`(,names ,input ,result ,schemas (,status ,output ,tools ,file ,action))
                         (niwa-roster-test--turn
                          "Check my running commands."
                          `(("read" :file_path "sessions://current/executions/")
                            ("read" :file_path "sessions://current/executions/output/")
                            ("read" :file_path "tools://") ("read" :file_path "file.txt") ,stop)
                          nil role (lambda () (should (niwa-execution-owner-live-p session owner)) id))))
              (should-not (niwa-execution-owner-live-p session owner))
              (should (string-search "Check my running commands." input))
              (should (equal names '("read")))
              (should (string-search "sessions://current/executions/" (plist-get (elt schemas 0) :description)))
              (should (string-search id status))
              (should-not (string-match-p "private-marker\\|ordinary-file-marker\\|output_path=" result))
              (dolist (denial (list output tools file))
                (should (string-search "Outside this inspection" denial)))
              (should (string-search (if (eq engine 'gptel) "Unknown tool execution-stop"
                                       "lacks its admitted tool") action))))
        ;; The turn stops the job; only an interrupted fixture needs cleanup.
        (when (and id (niwa-execution-owner-live-p session owner))
          (test-niwa-execution--stop-all session owner (list id)))))))

(niwa-deftest niwa-role-cutover-observer (:quiet t)
  ,test
  (test)
  :doc "fresh bounded status-only snapshot" (niwa-cutover--observer 'fresh)
  :doc "converted status-only role" (niwa-cutover--observer 'converted)
  :doc "converted default with only a frozen native grant" (niwa-cutover--observer 'default))

(provide 'test-niwa-role-cutover)
;;; test-niwa-role-cutover.el ends here
