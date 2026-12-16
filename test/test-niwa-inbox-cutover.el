;;; test-niwa-inbox-cutover.el --- Offline forge views through Read -*- lexical-binding: t -*-

;;; Commentary:
;; Run the packaged wire loops with fixture HTTP instead of reproducing
;; their configured messages, view predicates or revision checks in Lisp.

;;; Code:

(require 'niwa-coordination-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-coordination-test-support"))
(require 'niwa-recording-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-recording-test-support"))
(require 'niwa-pipeline)
(require 'niwa-tools)
(require 'niwa-workspace-inbox)

(defconst niwa-cutover-test--forges
  '(("github" "pr" "pr:2:opened") ("gitlab" "mr" "mr:2:opened:2026-01-02T00:00:00Z")))

(defconst niwa-cutover-test--packages
  (expand-file-name "../connectors" (file-name-directory (or load-file-name buffer-file-name))))

(defconst niwa-cutover-test--offline
  "import json, os, sys, time
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import main, wire

state = Path(os.environ['NIWA_CONNECTOR_STATE_DIR'])
base, head = 'a'*40, 'b'*40
repo = dict(id=7, full_name='org/demo')

class HTTP:
    retry_at = {}
    def call(self, path):
        revision = 'c'*40 if (state/'moved').exists() else head
        if hasattr(main, 'GitHub'):
            rows = {
                '/user': dict(id=1, login='casey'),
                '/repos/org/demo': repo,
                '/repos/org/demo/issues?state=all&per_page=1': [],
                '/repos/org/demo/issues/comments?per_page=1': [],
                '/repos/org/demo/issues/2': dict(number=2, pull_request={}, body='Live message 472'),
                '/repos/org/demo/pulls/2': dict(number=2, base=dict(repo=repo, sha=base),
                                               head=dict(sha=head), changed_files=2),
                f'/repos/org/demo/compare/{base}...{head}': dict(
                    base_commit=dict(sha=base), commits=[dict(sha=revision)],
                    files=[dict(filename='demo.txt', patch='+Reviewed patch')])}
            return rows[path], None, {}
        version = dict(id=4, merge_request_id=9, base_commit_sha=base, head_commit_sha=head)
        rows = {
            '/user': dict(id=1, username='casey'),
            '/projects/7': dict(id=7, path_with_namespace='org/demo', web_url='https://example.test/org/demo'),
            '/projects/7/merge_requests?scope=all&per_page=1': [],
            '/projects/7/merge_requests/2': dict(id=9, iid=2, project_id=7, sha=head,
                diff_refs=dict(base_sha=base, head_sha=head),
                created_at='2026-01-02T00:00:00Z', description='Live message 472'),
            '/projects/7/merge_requests/2/versions?per_page=1': [version],
            '/projects/7/merge_requests/2/versions/4': dict(version, head_commit_sha=revision,
                real_size='2', state='collected', diffs=[dict(new_path='demo.txt', diff='+Reviewed patch')])}
        return rows[path], None

def offline(values, probe):
    cls = main.GitHub if hasattr(main, 'GitHub') else main.GitLab
    provider = cls(dict(repository='org/demo', project='7', issues=False), http=HTTP())
    provider.scans = lambda: {}
    return provider

fetch = wire.fetch_result
def record(provider, request):
    result = fetch(provider, request)
    if (state/'hold').exists():
        expected = 'Reviewed patch' if 'thread_id' in request else 'Live message 472'
        assert expected in result['body']
    with (state/'input.jsonl').open('a') as log:
        print(json.dumps(request), file=log)
    while (state/'hold').exists():
        time.sleep(0.01)
    return result
wire.fetch_result = record
wire.run(offline)")

(defun niwa-cutover-test--start (workspace forge)
  "Run FORGE with an isolated manifest and no credential hooks in WORKSPACE."
  (let* ((package (file-name-concat niwa-cutover-test--packages forge))
         (root (file-name-concat (niwa-workspace-root workspace) forge))
         (manifest "niwa-connector.json")
         (data (with-temp-buffer
                 (insert-file-contents (file-name-concat package manifest))
                 (json-parse-buffer)))
         (niwa-connector-environment-functions nil))
    (make-directory root t)
    (copy-file (file-name-concat package "settings.json") (file-name-concat root "settings.json"))
    (puthash "command" (vector "python3" "-IB" "offline.py" (file-name-concat package "connector")) data)
    (with-temp-file (file-name-concat root manifest) (insert (json-serialize data)))
    (with-temp-file (file-name-concat root "offline.py") (insert niwa-cutover-test--offline))
    (let ((instance (niwa-connector-start workspace forge (niwa-connector-read-package root)
                                          (make-hash-table :test #'equal))))
      (niwa-recording-test--wait (lambda () (niwa-connector--instance-configuration instance)))
      (let ((config (niwa-connector--instance-configuration instance)))
        (ert-info ((format "%s configured: %S" forge config))
          (dolist (flag '("ok" "can_read" "can_fetch" "can_review"))
            (should (eq t (gethash flag config))))))
      instance)))

(defun niwa-cutover-test--seed (workspace forge surface event owner)
  "Seed a stored EVENT for OWNER and a peer on FORGE's SURFACE in WORKSPACE."
  (dolist (own '(t nil))
    (niwa-workspace-inbox--tx
     workspace forge (concat surface (if own ":2" ":3")) nil
     (lambda (thread)
       (setf (plist-get thread :owner) (list :session (if own owner "other")))
       (plist-put thread :events
                  (list (list :event-id (if own event (string-replace ":2:" ":3:" event))
                              :epoch 1 :phase 'claimed :kind "opened" :surface surface
                              :title (if own "Stored receipt" "Peer receipt"))))))))

(defun niwa-cutover-test--read (path &optional denied)
  "Read PATH expecting success unless DENIED."
  (let (outcome)
    (niwa-pipeline-run-tool-outcome (niwa-tool-ensure "Read") (lambda (value) (setq outcome value))
                                    (list :file_path path))
    (niwa-test--await 5 "Read not settled" outcome)
    (ert-info ((format "%s: %S" path outcome))
      (should (eq (if denied 'error 'success) (plist-get outcome :status)))
      (plist-get outcome :result))))

(defun niwa-cutover-test--targets (instance)
  "Return the exact ordered fetch targets received by INSTANCE."
  (cl-loop for row in (niwa-recording-test--input instance)
           collect (list (plist-get row :event_id) (plist-get row :thread_id))))

(niwa-deftest niwa-inbox-cutover-views
  (:doc "Only declared, owned views fetch; mismatched revisions never deliver patches" :quiet t)
  (niwa-coordination-test--with-workspace
    (niwa-recording-test--with-processes
      (with-current-buffer (niwa--chat-buffer "Responsible" t workspace)
        (niwa--ensure-chat-preset (current-buffer))
        (pcase-dolist (`(,forge ,surface ,id) niwa-cutover-test--forges)
          (let* ((instance (niwa-cutover-test--start workspace forge))
                 (prefix (concat "workspace://inbox/" forge "/"))
                 (event (concat prefix "events/" (url-hexify-string id)))
                 (thread (concat prefix "threads/" surface "%3A2"))
                 (body (concat event "/body")) (review (concat thread "/review")))
            (niwa-cutover-test--seed workspace forge surface id (niwa-session-session-id niwa--session))
            (niwa-workspace-inbox-restore-session-tools niwa--session)
            (let ((receipt (niwa-cutover-test--read event)) (binding (niwa-cutover-test--read thread)))
              (should (string-search body receipt))
              (should (string-search review binding))
              (dolist (record (list receipt binding))
                (should (string-search "Stored receipt" record))
                (should-not (string-match-p "Live message 472\\|Reviewed patch\\|Peer receipt" record))))
            (dolist (path (list (concat event "/review") (concat thread "/body")
                                (string-replace "%3A2%3A" "%3A3%3A" body)
                                (string-replace "%3A2/" "%3A3/" review)))
              (should (string-search "unavailable" (niwa-cutover-test--read path t))))
            (should-not (niwa-recording-test--input instance))
            (let ((text (niwa-cutover-test--read body)))
              (should (string-search "Live message 472" text))
              (should-not (string-search "Reviewed patch" text)))
            (let ((text (niwa-cutover-test--read review)))
              (should-not (string-search "Live message 472" text))
              (should (string-search (concat "base " (make-string 40 ?a)) text))
              (should (string-search (concat "head " (make-string 40 ?b)) text))
              (should (string-search "+Reviewed patch" text))
              (should (string-search "partial diff" text)))
            (with-temp-file (file-name-concat (niwa-connector--instance-state-dir instance) "moved"))
            (let ((failure (niwa-cutover-test--read review t)))
              (should (string-search "review unavailable" failure))
              (should-not (string-search "Reviewed patch" failure)))
            (should-not (string-search "Live message 472" (niwa-cutover-test--read event)))
            (should-not (string-search "Reviewed patch" (niwa-cutover-test--read thread)))
            (niwa-recording-test--stop instance)
            (let ((key (concat surface ":2")))
              (should (equal (list (list id nil) (list nil key) (list nil key))
                             (niwa-cutover-test--targets instance))))))))))

(niwa-deftest niwa-inbox-cutover-late
  (:doc "Cancel a computed review and revoke ownership before the body arrives" :quiet t)
  (niwa-coordination-test--with-workspace
    (niwa-recording-test--with-processes
      (with-current-buffer (niwa--chat-buffer "Responsible" t workspace)
        (niwa--ensure-chat-preset (current-buffer))
        (pcase-dolist (`(,forge ,surface ,id) niwa-cutover-test--forges)
          (let* ((instance (niwa-cutover-test--start workspace forge))
                 (hold (file-name-concat (niwa-connector--instance-state-dir instance) "hold"))
                 (prefix (concat "workspace://inbox/" forge "/"))
                 (body (concat prefix "events/" (url-hexify-string id) "/body"))
                 (review (concat prefix "threads/" surface "%3A2/review"))
                 (key (concat surface ":2")) results)
            (niwa-cutover-test--seed workspace forge surface id (niwa-session-session-id niwa--session))
            (niwa-workspace-inbox-restore-session-tools niwa--session)
            (cl-labels ((pending (path n)
                          (with-temp-file hold)
                          (let ((cancel (niwa-pipeline-run-tool-outcome
                                         (niwa-tool-ensure "Read") (lambda (value) (push value results))
                                         (list :file_path path))))
                            (niwa-recording-test--wait
                             (lambda () (length= (niwa-cutover-test--targets instance) n)))
                            cancel)))
              (funcall (pending review 1))
              (delete-file hold)
              (niwa-test--await 5 "Missing cancellation" results)
              (should (eq 'cancelled (plist-get (car results) :reason)))
              ;; Drain the late review through the serial wire loop before holding another reply.
              (should (string-search "Live message 472" (niwa-cutover-test--read body)))
              (pending body 3)
              (should (length= results 1))
              (niwa-workspace-inbox--tx workspace forge key 1
                                        (lambda (row) (plist-put row :owner '(:session "other"))))
              (delete-file hold)
              (niwa-test--await 5 "Missing denial" (length= results 2))
              (should (eq 'error (plist-get (car results) :status)))
              (should (string-search "Record unavailable" (plist-get (car results) :result)))
              (should-not (string-match-p "Live message 472\\|Reviewed patch" (prin1-to-string results)))
              (dolist (path (list body review))
                (should (string-search "Record unavailable" (niwa-cutover-test--read path t))))
              (niwa-recording-test--stop instance)
              (should (equal (list (list nil key) (list id nil) (list id nil)) (niwa-cutover-test--targets instance)))
              (should (length= results 2)))))))))

(provide 'test-niwa-inbox-cutover)
;;; test-niwa-inbox-cutover.el ends here
