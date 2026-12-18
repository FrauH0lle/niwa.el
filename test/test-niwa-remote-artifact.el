;;; test-niwa-remote-artifact.el --- Remote artifact consumer tests -*- lexical-binding: t; -*-

;;; Commentary:

;; niwa as the consumer of an artifact link.  A fake origin stands in
;; for the remote-artifact package's bridge: it receives the requests the
;; remote adapter sends and answers as an artifact room does.  The tests
;; drive the attach and detach commands, the model's tools, `artifact://'
;; addresses and the Project artifacts listing, and check what reaches the
;; origin and what stays out of the local store.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-report-test-support
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-report-test-support"))
(require 'gptel-request)
(require 'niwa-artifact-backend)
(require 'niwa-resource-capf)
(require 'niwa-artifact-store)
(require 'niwa-artifacts-list)
(require 'niwa-cockpit)
(require 'niwa-collaboration)
(require 'niwa-collaboration-artifact)
(require 'niwa-collaboration-artifact-projection)
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-history)
(require 'niwa-history-test-helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-history-test-helpers"))
(require 'niwa-collaboration-lobby)
(require 'niwa-collaboration-transport)
(require 'niwa-patch-review)
(require 'niwa-pipeline)
(require 'niwa-remote-artifact)
(require 'niwa-shared-editing)
(require 'niwa-tools)
(require 'niwa-view)
(require 'niwa-view-markdown)
(require 'niwa-workspace)

(defconst niwa-remote-artifact-test--link
  "https://relay.example.org/#room-1.c2VjcmV0LXNlY3JldC1zZWNyZXQtc2VjcmV0LXNlY3JldC0x"
  "An artifact link as the user pastes it.")

(defconst niwa-remote-artifact-test--overview
  "artifact://snt-pipeline whiteboard \"SNT analysis pipeline\" revision 2\nd7b24fe8c3bd {\"id\":\"start\",\"type\":\"rectangle\",\"x\":0,\"y\":0}\n"
  "The board as the origin's read shows it.")

(defun niwa-remote-artifact-test--origin ()
  "Return a fake origin: a plist the fake bridge answers from.
`:requests' collects every request, newest first; `:reachable',
`:writable', `:title' and `:origin' shape the answers.  An HTML origin (`:kind'
\"html\") keeps its `:files' as an alist (FILE . TEXT) and names its
`:primary' one."
  (list :requests nil :reachable t :writable t :title "SNT analysis pipeline"
        :origin "snt-app on niwa-host" :kind "whiteboard" :files nil :primary nil))

(defun niwa-remote-artifact-test--hash (text)
  "Return the hash an origin gives the file content TEXT."
  (secure-hash 'sha256 (encode-coding-string text 'utf-8-unix)))

(defun niwa-remote-artifact-test--file-answer (origin body)
  "Return HTML ORIGIN's reply to the file request BODY, as an artifact room's."
  (let* ((files (plist-get origin :files))
         (primary (plist-get origin :primary))
         (file (or (plist-get body :file) primary))
         (current (cdr (assoc file files)))
         (fields (lambda (text)
                   (list :file file :hash (niwa-remote-artifact-test--hash text)
                         :bytes (string-bytes text)
                         (if (string-search "\0" text) :data :text)
                         (if (string-search "\0" text) (base64-encode-string text t) text))))
         (stale (lambda ()
                  (append (list :error (format "%s changed since it was read; redo the change on its current content" file)
                                :code "stale")
                          (if current (funcall fields current) (list :file file :hash nil))))))
    (pcase (plist-get body :action)
      ("read" (if current (list :result (funcall fields current))
                (list :error (format "No file %s in this artifact" file))))
      ("files" (list :result (list :primary primary
                                   :files (vconcat (mapcar (lambda (cell)
                                                             (list :file (car cell)
                                                                   :bytes (string-bytes (cdr cell))))
                                                           files)))))
      ((guard (not (plist-get origin :writable))) (list :error "This artifact link is view-only"))
      ("write-file"
       (if (not (equal (plist-get body :hash)
                       (and current (niwa-remote-artifact-test--hash current))))
           (funcall stale)
         (setf (alist-get file (plist-get origin :files) nil nil #'equal) (plist-get body :text))
         (list :result (list :file file :hash (niwa-remote-artifact-test--hash (plist-get body :text))
                             :bytes (string-bytes (plist-get body :text))
                             :created (if current :json-false t)))))
      ("delete-file"
       (cond
        ((equal file primary)
         (list :error (format "%s is the artifact's primary file; delete the artifact instead" file)))
        ((not (and current (equal (plist-get body :hash) (niwa-remote-artifact-test--hash current))))
         (funcall stale))
        (t (plist-put origin :files (assoc-delete-all file (copy-sequence files)))
           (list :result (list :file file :deleted t)))))
      ;; Every hash is checked before any file changes, as the origin does.
      ("write-files"
       (let* ((changes (append (plist-get body :changes) nil))
              (current-hash (lambda (change)
                              (when-let* ((text (cdr (assoc (plist-get change :file) files))))
                                (niwa-remote-artifact-test--hash text))))
              (refused (cl-find-if (lambda (change)
                                     (not (equal (plist-get change :hash)
                                                 (funcall current-hash change))))
                                   changes)))
         (cond
          ((cl-find-if (lambda (change) (and (plist-get change :delete)
                                             (equal (plist-get change :file) primary)))
                       changes)
           (list :error (format "%s is the artifact's primary file; delete the artifact instead"
                                primary)))
          (refused
           (niwa-remote-artifact-test--file-answer
            origin (list :action "write-file" :file (plist-get refused :file)
                         :hash (plist-get refused :hash))))
          (t
           (list :result
                 (list :files
                       (vconcat
                        (mapcar (lambda (change)
                                  (let ((name (plist-get change :file)))
                                    (if (plist-get change :delete)
                                        (progn (plist-put origin :files
                                                          (assoc-delete-all
                                                           name (copy-sequence (plist-get origin :files))))
                                               (list :file name :deleted t))
                                      (setf (alist-get name (plist-get origin :files) nil nil #'equal)
                                            (plist-get change :text))
                                      (list :file name
                                            :hash (niwa-remote-artifact-test--hash (plist-get change :text))))))
                                changes)))))))))))

(defun niwa-remote-artifact-test--answer (origin body)
  "Return ORIGIN's reply to request BODY, as an artifact room gives it."
  (let ((action (plist-get body :action)))
    (pcase action
      ((guard (equal "html" (plist-get origin :kind)))
       (niwa-remote-artifact-test--file-answer origin body))
      ("read" (list :result (append (list :text (if (plist-get body :history)
                                                    "contribution c1 revision 2 Host · title \"See artifact://snt-pipeline\""
                                                  niwa-remote-artifact-test--overview))
                                    (when (equal (plist-get body :search) "overview") '(:records [])))))
      ("view" (list :result (list :png "iVBORw0KGgo=" :mime "image/png")))
      ("library"
       (if (member (plist-get body :part) '("sheet" "item"))
           (list :result (list :png "iVBORw0KGgo=" :mime "image/png"))
         (list :result
               (list :text (concat "1 library item; refs are LIBRARY/ITEM-ID.\n"
                                   "Sheet: artifact://snt-pipeline/library/sheet.png (items 1-1)\n"
                                   "Library: artifact://snt-pipeline/library/Origin%20kit\n"
                                   "1. Origin kit/cube · \"artifact://snt-pipeline/library/cube\" · 1 element · 50×40\n"
                                   "  Preview: artifact://snt-pipeline/library/Origin%20kit/cube/view.png\n")))))
      ((or "patch" "rename" "background" "image" "insert" "revert")
       (cond
        ((not (plist-get origin :writable)) (list :error "This artifact link is view-only"))
        ((equal "stale" (plist-get (aref (or (plist-get body :changes) [nil]) 0) :hash))
         (list :error "Stale hash" :code "stale" :revision 3
               :targets ["d7b24fe8c3bd {\"id\":\"start\"}"]))
        (t (list :result
                 (list :text (concat "{\"id\":\"snt-pipeline\",\"kind\":\"whiteboard\","
                                     "\"revision\":3,\"address\":\"artifact://snt-pipeline\","
                                     "\"contribution\":\"c2\",\"changed\":[]}")
                       :png "iVBORw0KGgo=")))))
      (_ (list :error "An artifact link does not permit that")))))

(defun niwa-remote-artifact-test--bridge (origin)
  "Return a bridge transport answering from ORIGIN, asynchronously."
  (lambda (request callback)
    (plist-put origin :requests (cons request (plist-get origin :requests)))
    (run-at-time
     0 nil callback
     (if (not (plist-get origin :reachable))
         (list :error "Origin unavailable (revoked, deleted, or offline)")
       (append (list :welcome (list :id "snt-pipeline" :kind (plist-get origin :kind)
                                    :title (plist-get origin :title)
                                    :origin (plist-get origin :origin)
                                    :readOnly (if (plist-get origin :writable) :json-false t)))
               (when-let* ((body (plist-get request :body)))
                 (list :reply (niwa-remote-artifact-test--answer origin body))))))))

(defmacro niwa-remote-artifact-test--with-session (&rest body)
  "Run BODY in a live session buffer with the model's tools and a fake origin.
BODY sees WORKSPACE, SESSION, ORIGIN, DIRECTORY and the local functions
`run', `text' and `attach'.  `attach' attaches the fake origin's link
under its origin id."
  (declare (indent 0))
  `(let* ((directory (make-temp-file "niwa-remote-artifact-" t))
          (workspace (niwa-workspace--create :root directory))
          (session (niwa-session--create :save-path directory
                                            :workspace workspace :working-directory directory ))
          (buffer (generate-new-buffer " *remote-artifact-test*"))
          (origin (niwa-remote-artifact-test--origin))
          (niwa-user-dir (file-name-as-directory (file-name-concat directory "user")))
          (niwa-remote-artifact--transport (niwa-remote-artifact-test--bridge origin))
          (niwa-remote-artifact--records :unread)
          (niwa-remote-artifact--status (make-hash-table :test #'equal))
          (niwa-remote-artifact--workspaces (make-hash-table :test #'equal))
          (niwa-remote-artifact-display-name "tester@host")
          (niwa-artifact-backend--registry (make-hash-table :test #'equal))
          (niwa-artifact-backend--restored (make-hash-table :test #'equal))
          (niwa-shared-editing--runtimes (make-hash-table :test #'equal))
          (niwa-artifact-lease--held (make-hash-table :test #'equal))
          (niwa-tool--registry (copy-hash-table niwa-tool--registry)))
     (unwind-protect
         (with-current-buffer buffer
           (setq-local niwa--session session)
           (setf (niwa-session-root-buffer session) buffer)
           (niwa-tools-register)
           (cl-labels ((run (name args &optional status)
                         (let (reply)
                           (niwa-pipeline-run-tool-outcome
                            (niwa-tool-get name) (lambda (value) (setq reply value)) args)
                           (let ((deadline (+ (float-time) 10)))
                             (while (and (not reply) (< (float-time) deadline))
                               (accept-process-output nil 0.05)))
                           (unless (eq (or status 'success) (plist-get reply :status))
                             (ert-fail (list name args (plist-get reply :status)
                                             (plist-get reply :result))))
                           reply))
                       (text (reply)
                         (let ((result (plist-get reply :result)))
                           (if (stringp result) result (format "%S" result))))
                       (attach (&optional name)
                         (niwa-remote-artifact-attach
                          workspace niwa-remote-artifact-test--link name)))
             ,@body))
       (niwa-shared-editing-stop)
       (niwa-artifact-lease-release-all)
       (when (buffer-live-p buffer) (kill-buffer buffer))
       (delete-directory directory t))))

;; A stand-in bridge that answers every request late, naming the request.
(defconst niwa-remote-artifact-test--late-bridge
  "require('node:readline').createInterface({ input: process.stdin }).on('line', (line) => {
  const { id } = JSON.parse(line);
  setTimeout(() => process.stdout.write(JSON.stringify({ id, welcome:
    { id: 'late', kind: 'whiteboard', title: 'request ' + id, readOnly: false } }) + '\\n'), 700);
});"
  "Node source of a bridge whose welcome takes 0.7 seconds.")

(niwa-deftest niwa-remote-artifact-attach-abandoned
  (:doc "A wait ended by its limit or a quit abandons the request; a retry gets only its own answer"
   :quiet t)
  (niwa-remote-artifact-test--with-session
    (skip-unless (executable-find "node"))
    (let ((niwa-remote-artifact--transport #'niwa-remote-artifact--bridge-send)
          (niwa-remote-artifact--process nil)
          (niwa-remote-artifact--pending (make-hash-table :test #'eql))
          (niwa-remote-artifact--next-id 0)
          (niwa-remote-artifact-command
           (list (executable-find "node") "-e" niwa-remote-artifact-test--late-bridge))
          (inhibit-message t)
          shown)
      (unwind-protect
          (progn
            (cl-letf (((symbol-function 'message)
                       (lambda (format &rest args)
                         (when format (push (apply #'format-message format args) shown)))))
              ;; The limit: the wait is announced and its end says what is known.
              (let* ((niwa-remote-artifact--attach-wait 0.3)
                     (start (float-time))
                     (err (should-error (attach) :type 'user-error)))
                (should (< (- (float-time) start) 0.7))
                (should (string-search "did not answer within 0.3 seconds" (cadr err)))
                (should (string-search "Nothing was attached" (cadr err))))
              (should (cl-some (lambda (line) (string-search "C-g" line)) shown))
              (should-not (cl-some (lambda (line) (string-search "room-1" line)) shown)))
            (should (= 0 (hash-table-count niwa-remote-artifact--pending)))
            ;; A quit.
            (let ((niwa-remote-artifact--attach-wait 5))
              (run-at-time 0.1 nil (lambda () (setq quit-flag t)))
              (should (eq 'quit (condition-case nil (attach) (quit 'quit)))))
            (should (= 0 (hash-table-count niwa-remote-artifact--pending)))
            ;; Both welcomes arrive late and reach nobody.
            (let ((deadline (+ (float-time) 1)))
              (while (< (float-time) deadline) (accept-process-output nil 0.05)))
            (should-not (niwa-artifact-backend-registered-p workspace "late"))
            (should (= 0 (hash-table-count niwa-remote-artifact--status)))
            ;; The retry is the third request and gets the third answer.
            (should (equal "late" (attach)))
            (should (equal "request 3"
                           (plist-get (niwa-remote-artifact--entry workspace "late") :title)))
            (should (= 0 (hash-table-count niwa-remote-artifact--pending))))
        (niwa-remote-artifact-stop)))))

(niwa-deftest niwa-remote-artifact--bridge-send/interrupted
  (:doc "A send interrupted after its request was registered leaves no pending entry"
   :quiet t)
  (let ((niwa-remote-artifact--pending (make-hash-table :test #'eql))
        (niwa-remote-artifact--next-id 0)
        (request (list :link "http://relay/#room" :guestId "g" :name "n"))
        (answers nil))
    (dolist (condition '(quit error))
      (cl-letf (((symbol-function 'niwa-remote-artifact--bridge) #'ignore)
                ((symbol-function 'process-send-string)
                 (lambda (_process string)
                   ;; What ends an interrupted line goes through.
                   (unless (equal string "!\n")
                     (should (= 1 (hash-table-count niwa-remote-artifact--pending)))
                     (signal condition nil)))))
        (should (eq condition
                    (condition-case nil
                        (progn (niwa-remote-artifact--bridge-send
                                request (lambda (answer) (push answer answers)))
                               'error)
                      (quit 'quit))))
        (should (= 0 (hash-table-count niwa-remote-artifact--pending)))))
    ;; The failed write, unlike the quit, is answered as an error, once.
    (let ((deadline (+ (float-time) 1)))
      (while (and (not answers) (< (float-time) deadline))
        (accept-process-output nil 0.05)))
    (should (= 1 (length answers)))
    (should (plist-get (car answers) :error))))

(niwa-deftest niwa-remote-artifact--bridge-send/interrupted-midway
  (:doc "A send interrupted after part of it reached the bridge does not spoil the next request"
   :quiet t)
  (let ((niwa-remote-artifact--process nil)
        (niwa-remote-artifact--pending (make-hash-table :test #'eql))
        (niwa-remote-artifact--next-id 0)
        (niwa-remote-artifact-command nil)
        (send (symbol-function 'process-send-string))
        (chunks 0)
        (answers nil))
    (skip-unless (executable-find "node"))
    (unwind-protect
        (progn
          ;; The first 1 KiB chunk is written, the second is interrupted.
          (cl-letf (((symbol-function 'process-send-string)
                     (lambda (process string)
                       (if (and (not (equal string "!\n")) (= 2 (cl-incf chunks)))
                           (signal 'quit nil)
                         (funcall send process string)))))
            (should (eq 'quit
                        (condition-case nil
                            (niwa-remote-artifact--bridge-send
                             (list :link "not a link" :guestId "g" :name (make-string 3000 ?n))
                             (lambda (answer) (push (cons 'first answer) answers)))
                          (quit 'quit)))))
          (should (= 2 chunks))
          (should (= 0 (hash-table-count niwa-remote-artifact--pending)))
          ;; The retry is answered itself, by the same bridge.
          (let ((bridge niwa-remote-artifact--process))
            (niwa-remote-artifact--bridge-send
             (list :link "not a link" :guestId "g" :name "n")
             (lambda (answer) (push (cons 'retry answer) answers)))
            (let ((deadline (+ (float-time) 5)))
              (while (and (not answers) (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (should (equal '(retry) (mapcar #'car answers)))
            (should (= 2 (plist-get (cdar answers) :id)))
            (should (plist-get (cdar answers) :error))
            (should (eq bridge niwa-remote-artifact--process))
            (should (process-live-p bridge))))
      (niwa-remote-artifact-stop))))

(niwa-deftest niwa-remote-artifact--bridge-send/interrupted-before-newline
  (:doc "A send interrupted with only its newline unwritten is not run by the bridge"
   :quiet t)
  (let* ((niwa-remote-artifact--process nil)
         (niwa-remote-artifact--pending (make-hash-table :test #'eql))
         (niwa-remote-artifact--next-id 0)
         (niwa-remote-artifact-command nil)
         (send (symbol-function 'process-send-string))
         (clients nil)
         (answers nil)
         ;; Skipped before the relay opens, so a skip leaves no listener.
         (_ (skip-unless (executable-find "node")))
         ;; A relay that records who connects: the origin's side of an edit.
         (relay (make-network-process
                 :name "remote-artifact-test-relay" :server t :host "127.0.0.1"
                 :service t :family 'ipv4 :noquery t :filter #'ignore
                 :sentinel (lambda (process _event) (cl-pushnew process clients))))
         (edit (lambda (name)
                 (list :link (format "http://127.0.0.1:%d/#abcdefghijkl.%s"
                                     (process-contact relay :service)
                                     (base64url-encode-string (make-string 48 ?a) t))
                       :guestId "g" :name name
                       :body (list :action "patch" :changes []))))
         ;; Pad the request so a 1 KiB chunk ends at its closing brace.
         (size (length (niwa-shared-editing--json (cons :id (cons 1 (funcall edit ""))))))
         (request (funcall edit (make-string (- 2048 size) ?n)))
         (written 0))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'process-send-string)
                     (lambda (process string)
                       (if (equal string "\n")
                           (signal 'quit nil)
                         (cl-incf written (length string))
                         (funcall send process string)))))
            (should (eq 'quit
                        (condition-case nil
                            (niwa-remote-artifact--bridge-send
                             request (lambda (answer) (push (cons 'first answer) answers)))
                          (quit 'quit)))))
          ;; The whole object and what ended its line were written.
          (should (= (+ 2048 2) written))
          (let ((bridge niwa-remote-artifact--process))
            (niwa-remote-artifact--bridge-send
             (list :link "not a link" :guestId "g" :name "n")
             (lambda (answer) (push (cons 'retry answer) answers)))
            (let ((deadline (+ (float-time) 5)))
              (while (and (not answers) (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            ;; Time for an edit the bridge ran to reach the relay.
            (let ((deadline (+ (float-time) 0.5)))
              (while (< (float-time) deadline) (accept-process-output nil 0.05)))
            (should (equal '(retry) (mapcar #'car answers)))
            (should (= 2 (plist-get (cdar answers) :id)))
            (should-not clients)
            (should (eq bridge niwa-remote-artifact--process))
            (should (process-live-p bridge))))
      (niwa-remote-artifact-stop)
      (mapc #'delete-process (cons relay clients)))))

(niwa-deftest niwa-remote-artifact-attach-silent-origin
  (:doc "The shipped bridge diagnoses a silent origin within the wait and closes its connection"
   :quiet t)
  (niwa-remote-artifact-test--with-session
    (skip-unless (executable-find "node"))
    (let* ((niwa-remote-artifact--transport #'niwa-remote-artifact--bridge-send)
           (niwa-remote-artifact--process nil)
           (niwa-remote-artifact--pending (make-hash-table :test #'eql))
           (niwa-remote-artifact-command nil)
           (niwa-remote-artifact--attach-wait 2)
           (inhibit-message t)
           (clients nil)
           ;; A relay that accepts the connection and never says anything.
           (relay (make-network-process
                   :name "remote-artifact-test-relay" :server t :host "127.0.0.1"
                   :service t :family 'ipv4 :noquery t :filter #'ignore
                   :sentinel (lambda (process _event) (cl-pushnew process clients))))
           (link (format "http://127.0.0.1:%d/#abcdefghijkl.%s"
                         (process-contact relay :service)
                         (base64url-encode-string (make-string 48 ?a) t))))
      (unwind-protect
          (let* ((start (float-time))
                 (err (should-error (niwa-remote-artifact-attach workspace link)
                                    :type 'user-error)))
            ;; The bridge's own diagnosis, before the wait's limit.
            (should (string-search niwa-remote-artifact--unavailable (cadr err)))
            (should (< (- (float-time) start) 2))
            (should (= 0 (hash-table-count niwa-remote-artifact--pending)))
            ;; The bridge closed the connection it tried.
            (let ((deadline (+ (float-time) 2)))
              (while (and (cl-some #'process-live-p clients) (< (float-time) deadline))
                (accept-process-output nil 0.05)))
            (should clients)
            (should-not (cl-some #'process-live-p clients))
            (should (process-live-p niwa-remote-artifact--process)))
        (niwa-remote-artifact-stop)
        (mapc #'delete-process (cons relay clients))))))

(niwa-deftest niwa-remote-artifact-attach
  (:doc "Attaching registers the artifact under its origin id or a chosen name, outside the store"
   :quiet t)
  (niwa-remote-artifact-test--with-session
    ;; The command reads the link without echo and keeps it out of messages.
    (let ((inhibit-message t) shown)
      (cl-letf (((symbol-function 'read-passwd)
                 (lambda (&rest _) niwa-remote-artifact-test--link))
                ((symbol-function 'niwa-workspace) (lambda (&rest _) workspace))
                ((symbol-function 'message)
                 (lambda (format &rest args) (push (apply #'format-message format args) shown))))
        (should (equal "snt-pipeline" (call-interactively #'niwa-remote-artifact-attach))))
      (should (cl-some (lambda (line) (string-search "snt-pipeline" line)) shown))
      (should-not (cl-some (lambda (line) (string-search "room-1" line)) shown)))
    (should (niwa-artifact-backend-registered-p workspace "snt-pipeline"))
    ;; Only the welcome was asked for, under the configured display name.
    (let ((request (car (plist-get origin :requests))))
      (should (equal niwa-remote-artifact-test--link (plist-get request :link)))
      (should (equal "tester@host" (plist-get request :name)))
      (should-not (plist-get request :body)))
    ;; It is listed with the project's artifacts and attaches like one.
    (should (equal '(("snt-pipeline" "whiteboard" "SNT analysis pipeline"))
                   (mapcar (lambda (row) (list (plist-get row :id) (plist-get row :kind)
                                               (plist-get row :title)))
                           (niwa-artifact-backend-catalog workspace 'items))))
    (niwa-artifact-store-attach session "snt-pipeline")
    (should (equal '(1 . 1) (niwa-artifacts-list-count session)))
    ;; Nothing about it is in the local store; the per-user record is private.
    (should-not (niwa-artifact-store-ids workspace))
    (should-not (file-exists-p (file-name-concat directory ".niwa" "artifacts")))
    (let ((record (file-name-concat niwa-user-dir "remote-artifacts.eld")))
      (should (file-exists-p record))
      (should (= #o600 (file-modes record))))
    ;; Attaching the same link again keeps the one registration.
    (should (equal "snt-pipeline" (attach)))
    (should (= 1 (length (niwa-artifact-backend-catalog workspace 'ids))))
    ;; A chosen name is the alias; the origin id still reaches the origin.
    (should (equal "pipeline" (attach "pipeline")))
    (should (equal '("pipeline")
                   (mapcar (lambda (row) (plist-get row :id))
                           (niwa-artifact-backend-catalog workspace 'ids))))
    ;; A local artifact's id is refused as a name; another is asked for.
    (make-directory (file-name-concat directory ".niwa" "artifacts" "taken") t)
    (should-error (attach "taken") :type 'user-error)
    (should-error (attach "bad name") :type 'user-error)
    ;; An unreachable origin attaches nothing.
    (plist-put origin :reachable nil)
    (should (string-search "Origin unavailable"
                           (cadr (should-error (attach "other") :type 'user-error))))
    (should-not (niwa-artifact-backend-registered-p workspace "other"))
    ;; Detaching forgets it in the registry and in the record.
    (niwa-remote-artifact-detach workspace "pipeline")
    (should (equal '((:id "taken")) (niwa-artifact-backend-catalog workspace 'ids)))
    (should-not (niwa-remote-artifact--records-of workspace))
    (should (equal (list 'user-error
                        (format "niwa [%s]: No remote artifact pipeline is attached here"
                                (niwa-workspace-root workspace)))
                   (should-error (niwa-remote-artifact-detach workspace "pipeline")
                                 :type 'user-error)))))

(niwa-deftest niwa-remote-artifact--call
  (:doc "artifact:// read and grep and artifact-edit reach the origin under the alias, never the store"
   :quiet t)
  (niwa-remote-artifact-test--with-session
    (attach "pipeline")
    (cl-labels ((body () (plist-get (car (plist-get origin :requests)) :body))
                (name () (plist-get (car (plist-get origin :requests)) :name)))
      ;; Reads go to the origin's read and view, with the display name only.
      (should (string-search "d7b24fe8c3bd" (text (run "read" '(:file_path "artifact://pipeline")))))
      (should (equal '(:action "read") (body)))
      (should (equal "tester@host" (name)))
      (should (string-search "contribution c1"
                             (text (run "read" '(:file_path "artifact://pipeline/history")))))
      (should (equal '(:action "read" :history t) (body)))
      (let ((file (file-name-concat directory "board.png")))
        (run "artifact-save-image" (list :source "artifact://pipeline/view.png" :file_path file))
        (should (equal '(:action "view") (body)))
        (should (equal (base64-decode-string "iVBORw0KGgo=")
                       (with-temp-buffer
                         (set-buffer-multibyte nil)
                         (insert-file-contents-literally file)
                         (buffer-string)))))
      ;; grep searches the same lines and reports them at the alias.
      (let ((found (text (run "grep" '(:pattern "rectangle" :path "artifact://pipeline"
                                                :output_mode "content")))))
        (should (string-search "artifact://pipeline" found))
        (should (string-search "d7b24fe8c3bd" found)))
      (should (string-search "artifact://pipeline"
                             (text (run "grep" '(:pattern "rectangle" :path "artifact://")))))
      ;; An edit sends only artifact-edit's arguments, attributed to the agent.
      (let ((result (text (run "artifact-edit"
                               '(:artifact "artifact://pipeline" :action "patch"
                                     :changes [(:id "next" :after (:type "rectangle" :x 200))])))))
        (should (string-search "\"id\":\"pipeline\"" result))
        (should (string-search "\"address\":\"artifact://pipeline\"" result)))
      (should (equal '(:action "patch" :changes [(:id "next" :after (:type "rectangle" :x 200))])
                     (body)))
      (should (equal "tester@host /root" (name)))
      (should (member "pipeline" (niwa-session-attached-artifacts session)))
      (run "artifact-edit" '(:artifact "artifact://pipeline" :action "rename" :title "Pipeline"))
      (should (equal '(:action "rename" :title "Pipeline") (body)))
      (run "artifact-edit" '(:artifact "artifact://pipeline" :action "insert" :item "Builtin/box" :x 1 :y 2))
      (should (equal '(:action "insert" :item "Builtin/box" :x 1 :y 2) (body)))
      ;; A stale hash returns the current lines, as for a local item.
      (should (string-search "\"code\":\"stale\""
                             (text (run "artifact-edit" '(:artifact "artifact://pipeline" :action "patch"
                                                           :changes [(:id "start" :hash "stale")])
                                        'error))))
      ;; Discussions and deletion stay at the origin; versions are its own.
      (should (string-search "stay at its origin"
                             (text (run "read" '(:file_path "artifact://pipeline/discussions")
                                        'error))))
      (let ((sent (length (plist-get origin :requests))) failure)
        (should-not (niwa-artifact-backend-save-version workspace "pipeline" "session-1"))
        (niwa-artifact-backend-call workspace '(:action "delete" :id "pipeline" :actor "Host")
                                       (lambda (reply) (setq failure (plist-get reply :error))))
        (let ((deadline (+ (float-time) 5)))
          (while (and (not failure) (< (float-time) deadline))
            (accept-process-output nil 0.05)))
        (should (string-search "detach it here" failure))
        (should (= sent (length (plist-get origin :requests)))))
      ;; A view-only link and an unreachable origin give their errors.
      (plist-put origin :writable nil)
      (should (string-search "view-only"
                             (text (run "artifact-edit" '(:artifact "artifact://pipeline" :action "rename" :title "X")
                                        'error))))
      (plist-put origin :reachable nil)
      (should (string-search "Origin unavailable (revoked, deleted, or offline)"
                             (text (run "read" '(:file_path "artifact://pipeline") 'error))))
      ;; None of it touched the local store.
      (should-not (niwa-artifact-store-ids workspace))
      (should-not (file-exists-p (file-name-concat directory ".niwa" "artifacts"))))))

(niwa-deftest niwa-remote-artifact-requires-structured-result
  (:doc "An origin answering with its overview cannot serve as a record or index" :quiet t)
  (niwa-remote-artifact-test--with-session
    (attach "guest")
    (dolist (part '("elements/" "elements/box" "images/"))
      (run "read" (list :file_path (concat "artifact://guest/" part)) 'error))
    (run "grep" '(:path "artifact://guest/elements/" :pattern "rectangle") 'error)
    (run "glob" '(:path "artifact://guest/images/" :pattern "*") 'error)))

(niwa-deftest niwa-remote-artifact-cancel-structured
  (:doc "Cancellation discards a snapshot or source without further requests" :quiet t)
  (niwa-remote-artifact-test--with-session
    (attach "guest")
    (dolist (case '(("grep" (:path "artifact://guest/elements/" :pattern "text")
                     (:action "read" :part "elements" :search "elements")
                     (:text "listing" :records [(:element "one" :text "hash 0123456789ab\ntext")]))
                    ("artifact-edit" (:action "image" :source "artifact://guest/images/key" :artifact "artifact://guest")
                     (:action "view" :image "key") (:png "iVBORw0KGgo=" :mime "image/png"))))
      (let* (requests replies pending
             (niwa-remote-artifact--transport
              (lambda (request callback) (push (plist-get request :body) requests) (setq pending callback)))
             (cancel (niwa-pipeline-run-tool-outcome
                      (niwa-tool-get (car case)) (lambda (result) (push result replies)) (cadr case))))
        (niwa-test--await 5 "Snapshot requested" pending)
        (funcall cancel)
        (funcall pending (list :reply (list :result (nth 3 case))))
        (should (equal requests (list (nth 2 case))))
        (should (equal '(cancelled) (mapcar (lambda (r) (plist-get r :reason)) replies)))))))

(niwa-deftest niwa-remote-artifact-document-sources
  (:doc "Only the document's own src slots cross the bridge as origin addresses" :quiet t)
  (niwa-remote-artifact-test--with-session
    (plist-put origin :kind "document")
    (attach "private-name")
    (let* ((source "artifact://private-name/images/img-0123456789ab")
           (actual "artifact://snt-pipeline/images/img-0123456789ab")
           (attrs (list :src source :alt actual :imageEdit (list :src source)))
           (edit (list :artifact "artifact://private-name" :action "patch"
                       :changes (vector (list :id "block" :after (list :type "image" :attrs attrs))))))
      (run "artifact-edit" edit)
      (let* ((body (plist-get (car (plist-get origin :requests)) :body))
             (node (plist-get (aref (plist-get body :changes) 0) :after)))
        (should (equal (plist-get node :attrs) (list :src actual :alt actual :imageEdit (list :src actual))))
        (should-not (string-search "private-name" (prin1-to-string body))))
      (should (equal source (plist-get attrs :src)))
      ;; The same spelling as the origin is a different address in this workspace.
      (setf (plist-get attrs :src) actual)
      (let ((requests (plist-get origin :requests)))
        (run "artifact-edit" edit 'error)
        (should (eq requests (plist-get origin :requests)))))))

(niwa-deftest niwa-remote-artifact--call/cancellation
  (:doc "A cancelled or no longer authorized request discards the origin's reply"
   :quiet t)
  (niwa-remote-artifact-test--with-session
    (attach)
    (let* ((held nil)
           (niwa-remote-artifact--transport
            (lambda (_request callback) (setq held callback)))
           (answer (list :welcome (list :id "snt-pipeline" :kind "whiteboard" :title "T")
                         :reply (list :result (list :text "{\"id\":\"snt-pipeline\"}"))))
           (replies nil)
           (committed 0))
      (cl-labels ((call (&optional authorize)
                    (niwa-remote-artifact--call
                     workspace '(:action "rename" :id "snt-pipeline" :title "New")
                     (lambda (reply) (push reply replies))
                     authorize
                     (lambda (deliver) (cl-incf committed) (funcall deliver))))
                  (settle ()
                    (let ((deadline (+ (float-time) 5)))
                      (while (and (not replies) (< (float-time) deadline))
                        (accept-process-output nil 0.02)))
                    (pop replies)))
        ;; Cancelled while the edit is on its way: the reply is discarded.
        (funcall (call))
        (funcall held answer)
        (should (equal '(:error "Editing operation cancelled") (settle)))
        (should (zerop committed))
        ;; Authority that ended meanwhile discards it too.
        (let ((allowed t))
          (call (lambda () allowed))
          (setq allowed nil)
          (funcall held answer))
        (should (equal '(:error "Editing authority ended") (settle)))
        ;; A request not authorized at all is never sent.
        (setq held nil)
        (call #'ignore)
        (should (equal '(:error "Editing authority ended") (settle)))
        (should-not held)
        ;; Otherwise the reply is delivered through the commit.
        (call)
        (funcall held answer)
        (should (equal "snt-pipeline" (plist-get (plist-get (plist-get (settle) :result) :model)
                                                 :id)))
        (should (= 1 committed))))))

(niwa-deftest niwa-tool-editing-view/remote-library
  (:doc "A remote whiteboard's agents read its origin's libraries at artifact://ALIAS/library"
   :quiet t)
  (niwa-remote-artifact-test--with-session
    (attach "pipeline")
    (cl-letf (((symbol-function 'gptel--model-capable-p)
               (lambda (capability &optional _model) (eq capability 'media)))
              ((symbol-function 'gptel--model-mime-capable-p)
               (lambda (_mime &optional _model) t)))
      (cl-flet ((sent () (plist-get (car (plist-get origin :requests)) :body)))
        ;; The listing names the origin's items, at addresses of the alias.
        (let ((listing (text (run "read" '(:file_path "artifact://pipeline/library/")))))
          (should (string-search "Origin kit/cube" listing))
          (should (string-search "artifact://pipeline/library/sheet.png" listing))
          (should (string-search "Library: artifact://pipeline/library/Origin%20kit\n" listing))
          (should (string-search "artifact://pipeline/library/Origin%20kit/cube/view.png" listing))
          (should (string-search "artifact://snt-pipeline/library/cube" listing))
          (should-not (string-search "artifact://library" listing)))
        (should (equal '(:action "library" :part "list") (sent)))
        (run "read" '(:file_path "artifact://pipeline/library/Origin%20kit"))
        (should (equal '(:action "library" :part "list" :library "Origin kit") (sent)))
        (should (plist-get (run "read" '(:file_path "artifact://pipeline/library/Origin%20kit/sheet.png"))
                           :media))
        (should (equal '(:action "library" :part "sheet" :library "Origin kit") (sent)))
        ;; One item previews from the origin by its ref.
        (should (plist-get (run "read" '(:file_path "artifact://pipeline/library/Origin%20kit/cube/view.png"))
                           :media))
        (should (equal '(:action "library" :part "item" :library "Origin kit" :item "Origin kit/cube")
                       (sent)))
        ;; grep searches the origin's listing.
        (should (string-search "Origin kit/cube"
                               (text (run "grep" '(:pattern "cube" :path "artifact://pipeline/library/"
                                                            :output_mode "content")))))
        ;; A guessed global name never asks this origin.
        (let ((sent-before (length (plist-get origin :requests))))
          (run "read" '(:file_path "artifact://library") 'error)
          (should (= sent-before (length (plist-get origin :requests)))))))
    ;; An unknown id has no libraries of its own.
    (should (string-search "Artifact not found"
                           (text (run "read" '(:file_path "artifact://other/library") 'error))))))

(niwa-deftest niwa-remote-artifact-library-cancel
  (:quiet t :doc "Cancellation discards pending library listings and pictures")
  (niwa-remote-artifact-test--with-session
    (attach "guest")
    (dolist (call '(("glob" :path "artifact://guest/library/" :pattern "*")
                    ("grep" :path "artifact://guest/library/Origin" :pattern "cube")
                    ("read" :file_path "artifact://guest/library/Origin/cube/view.png")
                    ("read" :file_path "artifact://guest/library/sheet.png")
                    ("read" :file_path "artifact://guest/view.png")))
      (let* (pending replies
             (niwa-remote-artifact--transport (lambda (_request callback) (setq pending callback)))
             (cancel (niwa-pipeline-run-tool-outcome
                      (niwa-tool-get (car call)) (lambda (reply) (push reply replies)) (cdr call))))
        (niwa-test--await 5 "Request reached origin" pending)
        (funcall cancel)
        (funcall pending '(:reply (:result (:text "cube" :keys ["cube"] :png "YWJj"))))
        (should (equal '(cancelled) (mapcar (lambda (r) (plist-get r :reason)) replies)))
        (should-not (plist-get (car replies) :media))))))

(niwa-deftest niwa-remote-artifact-inspection
  (:doc "Reopened history keeps the caller alias, not a local namesake or rewritten prose" :quiet t)
  (niwa-remote-artifact-test--with-session
    (niwa-artifact-store-create-meta workspace "snt-pipeline" "index.html")
    (niwa-artifact-store-record-version workspace "snt-pipeline" nil "local-secret")
    (attach "private-name")
    (let* ((niwa-artifact-backend--registry (make-hash-table :test #'equal))
           (niwa-artifact-backend--restored (make-hash-table :test #'equal))
           (niwa-remote-artifact--records :unread)
           (root "artifact://private-name/")
           (history (concat root "history"))
           (link (string-trim (text (run "grep" (list :path history :pattern "c1")))))
           (sent (length (plist-get origin :requests))))
      (should (equal link history))
      (save-excursion
        (insert " " root)
        (let ((links (all-completions "" (nth 2 (niwa-resource-capf)))))
          (should (member history links))
          (dolist (part '("elements/" "images/" "view.png" "library/"))
            (should (member (concat root part) links)))
          (dolist (part '("versions/" "discussions/"))
            (should-not (member (concat root part) links)))))
      (should (string-search "See artifact://snt-pipeline" (text (run "read" (list :file_path link)))))
      (should (equal '(:action "read" :history t) (plist-get (car (plist-get origin :requests)) :body)))
      (run "glob" (list :path history :pattern "*") 'error)
      (dolist (part '("versions/" "versions/1" "discussions/" "discussions/general"))
        (let ((path (concat root part)))
          (dolist (reply (append (list (run "read" (list :file_path path) 'error)
                                       (run "grep" (list :pattern "secret" :path path) 'error))
                                 (when (string-suffix-p "/" part)
                                   (list (run "glob" (list :pattern "*" :path path) 'error)))))
            (should (string-search "Unsupported" (text reply)))
            (should-not (string-search "local-secret" (text reply))))))
      (should (= (1+ sent) (length (plist-get origin :requests)))))))

(niwa-deftest niwa-remote-artifact-registrations
  (:doc "Attached artifacts come back in a fresh Emacs; origin changes are announced"
   :quiet t)
  (niwa-remote-artifact-test--with-session
    (attach "pipeline")
    ;; A fresh Emacs reads the record on its first lookup of the workspace.
    (let ((niwa-artifact-backend--registry (make-hash-table :test #'equal))
          (niwa-artifact-backend--restored (make-hash-table :test #'equal))
          (niwa-remote-artifact--records :unread))
      (should (equal '((:id "pipeline")) (niwa-artifact-backend-catalog workspace 'ids)))
      (should (string-search "d7b24fe8c3bd" (text (run "read" '(:file_path "artifact://pipeline"))))))
    ;; A record entry clashing with a local artifact is not restored.
    (make-directory (file-name-concat directory ".niwa" "artifacts" "pipeline") t)
    (let ((niwa-artifact-backend--registry (make-hash-table :test #'equal))
          (niwa-artifact-backend--restored (make-hash-table :test #'equal)))
      (should-not (niwa-artifact-backend-registered-p workspace "pipeline")))
    (delete-directory (file-name-concat directory ".niwa") t)
    ;; The origin's change event renames it everywhere it is listed.
    (let* ((heard nil)
           (niwa-artifact-backend-change-hook
            (list (lambda (changed state _result)
                    (when (eq changed workspace) (push state heard))))))
      (niwa-remote-artifact--event
       (niwa-remote-artifact--ref niwa-remote-artifact-test--link)
       '(:event "changed" :id "snt-pipeline" :kind "whiteboard" :title "Renamed" :revision 7))
      (should (equal '((:id "pipeline" :kind "whiteboard" :title "Renamed" :revision 7)) heard))
      (should (equal '((:id "pipeline" :kind "whiteboard" :title "Renamed" :revision 7))
                     (niwa-artifact-backend-catalog workspace 'items)))
      ;; Browser listings carry it, so an open panel can offer a reload.
      (should (equal 7 (plist-get (cl-find "pipeline" (niwa-collaboration--store-rows
                                                       (list :session session))
                                           :key (lambda (row) (plist-get row :id))
                                           :test #'equal)
                                  :revision))))))

(niwa-deftest niwa-remote-artifact--catalog
  (:doc "Project artifacts marks remote artifacts with origin and reachability, and detaches them"
   :quiet t)
  (niwa-remote-artifact-test--with-session
    (attach "pipeline")
    (let ((view (generate-new-buffer " *remote-artifact-view*")))
      (unwind-protect
          (cl-labels ((cell (column)
                        (aref (cadr (assoc "pipeline" tabulated-list-entries)) column))
                      (settle ()
                        ;; The listing's check has landed once the status it
                        ;; seeded as reachable turns unreachable.
                        (let ((deadline (+ (float-time) 5))
                              (ref (niwa-remote-artifact--ref
                                    niwa-remote-artifact-test--link)))
                          (while (and (< (float-time) deadline)
                                      (not (eq 'no (plist-get
                                                    (gethash ref niwa-remote-artifact--status)
                                                    :reachable))))
                            (accept-process-output nil 0.02)))))
            (with-current-buffer
                (niwa-artifacts-list-open
                 (list :session session :view-buffer view :data-buffer buffer
                       :origin-buffer view :workspace workspace))
              (should (equal "SNT analysis pipeline" (cell 0)))
              (should (equal "whiteboard" (cell 1)))
              (should (equal "remote snt-app on niwa-host, reachable" (cell 6)))
              (niwa-cockpit-goto-id "pipeline")
              (let ((details (niwa-report-test-text
                              (niwa-artifacts-list--details
                               (niwa-cockpit-surface-selected) nil))))
                (should (string-match-p "Origin +snt-app on niwa-host" details))
                (should (string-match-p "Relay +relay.example.org" details))
                (should (string-match-p "Origin id +snt-pipeline" details))
                (should (string-match-p "Link +edit" details)))
              ;; A listing checks a link not checked lately, and shows the outcome.
              (plist-put origin :reachable nil)
              (puthash (niwa-remote-artifact--ref niwa-remote-artifact-test--link)
                       '(:reachable yes :checked 0) niwa-remote-artifact--status)
              (niwa-cockpit-surface-refresh "pipeline")
              (settle)
              (niwa-cockpit-surface-refresh "pipeline")
              (should (equal "remote snt-app on niwa-host, unavailable" (cell 6)))
              ;; What only a local artifact has is refused, not created.
              (niwa-cockpit-goto-id "pipeline")
              (dolist (command '(niwa-artifacts-list-open-browser
                                 niwa-artifacts-list-conversation
                                 niwa-artifacts-list-duplicate
                                 niwa-artifacts-list-versions
                                 niwa-artifacts-list-save-version))
                (should (string-search "lives at its origin"
                                       (cadr (should-error (funcall command)
                                                           :type 'user-error)))))
              (should-not (file-exists-p (file-name-concat directory ".niwa" "artifacts")))
              ;; Deleting it detaches it; the origin keeps it.
              (let ((sent (length (plist-get origin :requests))))
                (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
                  (niwa-artifacts-list-delete))
                (should (= sent (length (plist-get origin :requests)))))
              (should-not (assoc "pipeline" tabulated-list-entries))
              (should-not (niwa-remote-artifact--records-of workspace))))
        (when-let* ((cockpit (get-buffer niwa-artifacts-list-buffer-name)))
          (kill-buffer cockpit))
        (kill-buffer view)))))

(niwa-deftest niwa-remote-artifact-origin-privacy
  (:doc "Catalog uses relay host for an unnamed welcome, including after a named one"
   :quiet t)
  (niwa-remote-artifact-test--with-session
    (plist-put origin :origin nil)
    (attach "private")
    (should (equal "relay.example.org"
                   (plist-get (car (niwa-artifact-backend-catalog workspace 'full))
                              :origin)))
    (plist-put origin :origin "Shared studio")
    (attach "named")
    (plist-put origin :origin nil)
    (run "read" '(:file_path "artifact://named"))
    (should (equal "relay.example.org"
                   (plist-get (car (niwa-artifact-backend-catalog workspace 'full))
                              :origin)))))

(defconst niwa-remote-artifact-test--fake-room
  (file-name-concat (file-name-directory
                     (directory-file-name
                      (file-name-directory
                       (or buffer-file-name load-file-name byte-compile-current-file))))
                    "remote-artifact" "test" "fake-room.mjs")
  "The package's fake artifact room, which replays the shared frame fixtures.")

(niwa-deftest niwa-remote-artifact--bridge-send
  (:doc "The shipped package's bridge serves reads and edits from an artifact room"
   :quiet t)
  (niwa-remote-artifact-test--with-session
    (skip-unless (executable-find "node"))
    (let* ((script (file-name-concat directory "origin.mjs"))
           (niwa-remote-artifact--transport #'niwa-remote-artifact--bridge-send)
           (niwa-remote-artifact--process nil)
           (niwa-remote-artifact--pending (make-hash-table :test #'eql))
           (niwa-remote-artifact-command nil)
           (output "")
           (room nil))
      (with-temp-file script
        (insert (format "import { startFakeRoom } from %S;\n"
                        (concat "file://" niwa-remote-artifact-test--fake-room))
                "const room = await startFakeRoom();\n"
                "process.stdout.write(JSON.stringify({ link: room.link('edit') }) + '\\n');\n"
                "process.stdin.on('end', async () => { await room.close(); process.exit(0); });\n"
                "process.stdin.resume();\n"))
      (unwind-protect
          (let ((link nil))
            (setq room (make-process
                        :name "remote-artifact-test-origin" :buffer nil :noquery t
                        :connection-type 'pipe
                        :command (list (executable-find "node") script)
                        :filter (lambda (_process chunk) (setq output (concat output chunk)))))
            (let ((deadline (+ (float-time) 10)))
              (while (and (not (string-search "\n" output)) (< (float-time) deadline))
                (accept-process-output room 0.05)))
            (setq link (plist-get (json-parse-string output :object-type 'plist) :link))
            ;; Attaching reads the welcome through the bridge.
            (should (equal "snt-pipeline" (niwa-remote-artifact-attach workspace link)))
            (should (string-search "b926fb70efe3 {\"id\":\"box\""
                                   (text (run "read" '(:file_path "artifact://snt-pipeline")))))
            (should (string-search "d7b24fe8c3bd"
                                   (text (run "artifact-edit"
                                              '(:artifact "artifact://snt-pipeline" :action "patch"
                                                    :changes [(:id "next"
                                                                   :after (:type "rectangle" :x 200 :y 0
                                                                                 :width 120 :height 60))])))))
            ;; A stopped bridge starts again on the next request.
            (let ((first niwa-remote-artifact--process))
              (niwa-remote-artifact-stop)
              (should (string-search "b926fb70efe3"
                                     (text (run "read" '(:file_path "artifact://snt-pipeline")))))
              (should (process-live-p niwa-remote-artifact--process))
              (should-not (eq first niwa-remote-artifact--process)))
            ;; Once the origin is gone the artifact is unavailable.
            (process-send-eof room)
            (let ((deadline (+ (float-time) 10)))
              (while (and (process-live-p room) (< (float-time) deadline))
                (accept-process-output room 0.05)))
            (should (string-search "Origin unavailable (revoked, deleted, or offline)"
                                   (text (run "read" '(:file_path "artifact://snt-pipeline")
                                              'error)))))
        (niwa-remote-artifact-stop)
        (when (process-live-p room) (delete-process room))))))

(defmacro niwa-remote-artifact-test--with-html (&rest body)
  "Run BODY as `niwa-remote-artifact-test--with-session' does, with an HTML origin.
The origin's landing page is attached as \"landing\"; BODY also sees
the local functions `patch', running an apply-patch of its operation
lines, `file', the origin's current text of a file, and `sent', the
body of the last request that reached the origin."
  (declare (indent 0))
  `(niwa-remote-artifact-test--with-session
     (plist-put origin :kind "html")
     (plist-put origin :primary "index.html")
     (plist-put origin :files (list (cons "index.html" "<!doctype html>\n<h1>Hello</h1>\n")
                                    (cons "site.css" "h1 { color: red; }\n")))
     (attach "landing")
     (cl-labels ((patch (status &rest lines)
                   (run "apply-patch"
                        (list :patch (string-join (append '("*** Begin Patch") lines
                                                          '("*** End Patch"))
                                                  "\n"))
                        status))
                 (file (name) (cdr (assoc name (plist-get origin :files))))
                 (sent () (plist-get (car (plist-get origin :requests)) :body)))
       ,@body)))

(niwa-deftest niwa-remote-artifact-inspection-html
  (:doc "A registered HTML alias wins over local files even for unsupported inspection" :quiet t)
  (niwa-remote-artifact-test--with-html
    (niwa-artifact-store-create-meta workspace "landing" "index.html")
    (niwa-artifact-store-record-version workspace "landing" nil "local-secret")
    (let ((sent (length (plist-get origin :requests))))
      (dolist (part '("versions/" "versions/1" "discussions/" "discussions/general"))
        (let ((reply (text (run "read" (list :file_path (concat "artifact://landing/" part)) 'error))))
          (should (string-search "Unsupported" reply))
          (should-not (string-search "local-secret" reply))))
      (should (= sent (length (plist-get origin :requests)))))))

(niwa-deftest niwa-tool-patch-handler/remote-update
  (:doc "apply-patch updates a remote HTML file: hunks apply to the fetched content, sent with its hash"
   :quiet t)
  (niwa-remote-artifact-test--with-html
    (let ((read-hash (niwa-remote-artifact-test--hash (file "index.html"))))
      (should (string-search
               "Applied: artifact://landing/files/index.html"
               (text (patch 'success "*** Update File: artifact://landing/files/index.html"
                            "@@" "-<h1>Hello</h1>" "+<h1>Hi</h1>"))))
      (should (equal "<!doctype html>\n<h1>Hi</h1>\n" (file "index.html")))
      ;; The whole file went back with the hash it was read with, attributed
      ;; to the agent.
      (should (equal (list :action "write-files"
                           :changes (vector (list :file "index.html" :hash read-hash
                                                  :text "<!doctype html>\n<h1>Hi</h1>\n")))
                     (sent)))
      (should (equal "tester@host /root" (plist-get (car (plist-get origin :requests)) :name))))
    ;; Nothing reached the local store or the filesystem under the address.
    (should-not (niwa-artifact-store-ids workspace))
    (should-not (file-exists-p (file-name-concat directory ".niwa" "artifacts")))
    (should-not (file-exists-p (file-name-concat directory "artifact:")))))

(niwa-deftest niwa-tool-editing-view/remote-files
  (:doc "Read shows a remote HTML artifact's files and their content at artifact://ALIAS/files"
   :quiet t)
  (niwa-remote-artifact-test--with-html
    (should (equal "<!doctype html>\n<h1>Hello</h1>\n"
                   (string-trim-left
                    (replace-regexp-in-string
                     "^ *[0-9]+\t" ""
                     (text (run "read" '(:file_path "artifact://landing/files/index.html")))))))
    (should (equal '(:action "read" :file "index.html") (sent)))
    (let ((listing (text (run "read" '(:file_path "artifact://landing/files")))))
      (should (string-search "artifact://landing/files/index.html" listing))
      (should (string-search "artifact://landing/files/site.css" listing))
      (should (string-search "primary" listing)))
    (should (equal '(:action "files") (sent)))
    (should (string-search "No file missing.css"
                           (text (run "read" '(:file_path "artifact://landing/files/missing.css")
                                      'error))))))

(niwa-deftest niwa-resource-artifact-cancelled
  (:quiet t :doc "Cancellation while listing stops grep before fetching any file")
  (niwa-remote-artifact-test--with-html
    (let* (requests replies pending
           (niwa-remote-artifact--transport
            (lambda (request callback) (push (plist-get request :body) requests) (setq pending callback)))
           (cancel (niwa-pipeline-run-tool-outcome
                    (niwa-tool-get "grep") (lambda (result) (push result replies))
                    '(:path "artifact://landing/files" :pattern "Hello"))))
      (niwa-test--await 5 "Listing requested" pending)
      (funcall cancel)
      (funcall pending '(:reply (:result (:files [(:file "index.html")]))))
      (should (equal '((:action "files")) requests))
      (should (equal '(cancelled) (mapcar (lambda (r) (plist-get r :reason)) replies))))))

(niwa-deftest niwa-resource-artifact-detached
  (:quiet t :doc "A pending read cannot disclose bytes after losing its attachment")
  (niwa-remote-artifact-test--with-html
    (let* ((transport niwa-remote-artifact--transport)
           (niwa-remote-artifact--transport
            (lambda (request callback)
              (funcall transport request
                       (lambda (reply)
                         (niwa-remote-artifact-detach workspace "landing")
                         (funcall callback reply)))))
           (message (text (run "read" '(:file_path "artifact://landing/files/index.html") 'error))))
      (should-not (string-match-p "Hello\\|https://" message))
      (should-not (niwa-artifact-store-ids workspace)))))

(niwa-deftest niwa-resource-legacy-remote
  (:doc "a workspace peer reopens the alias against the current origin" :quiet t)
  (niwa-remote-artifact-test--with-html
    (let* ((address "artifact://landing/files/index.html")
           (args (list :file_path address))
           (listing (text (run "read" '(:file_path "artifact://landing/files"))))
           (original (text (run "read" args))))
      (should (string-search address listing))
      (should (equal "1\t<!doctype html>\n2\t<h1>Hello</h1>\n" original))
      (setcdr (assoc "index.html" (plist-get origin :files)) "<p>New revision</p>\n")
      (let ((niwa-artifact-backend--registry (make-hash-table :test #'equal))
            (niwa-artifact-backend--restored (make-hash-table :test #'equal))
            (niwa-remote-artifact--records :unread))
        (with-temp-buffer
          (setq-local niwa--session (niwa-session--create :workspace workspace
                                                         :working-directory directory))
          (niwa-session-set-root-buffer niwa--session (current-buffer))
          (should-not (niwa-session-attached-artifacts niwa--session))
          (should (equal "1\t<p>New revision</p>\n" (text (run "read" args))))
          (plist-put origin :reachable nil)
          (should (string-search "Origin unavailable" (text (run "read" args 'error))))
          (plist-put origin :reachable t)
          (let ((other (file-name-concat directory "other")))
            (make-directory other)
            (setq-local niwa--session (niwa-session--create
                                       :workspace (niwa-workspace--create :root other)
                                       :working-directory other))
            (niwa-session-set-root-buffer niwa--session (current-buffer))
            (should (string-search "Artifact not found" (text (run "read" args 'error))))))))))

(niwa-deftest niwa-resource-authored-discovery
  (:quiet t :doc "Discover shared and local files without probing; library is an ordinary artifact ID")
  (niwa-remote-artifact-test--with-html
    (niwa-artifact-store-create-meta workspace "library" "index.html")
    (patch 'error "*** Add File: artifact://library/files/*.css" "+bad")
    (patch 'success "*** Add File: artifact://library/files/%2A.txt" "+literal")
    (should (string-search "literal" (text (run "read" '(:file_path "artifact://library/files/%2A.txt")))))
    (with-temp-file (niwa-artifact-store-file-path workspace "library" "index.html") (insert "preview"))
    (with-temp-file (niwa-artifact-store-file-path workspace "library" "é %.css") (insert "needle\n"))
    (niwa-artifact-store-attach session "library")
    (let ((before (length (plist-get origin :requests)))
          (catalog (text (run "read" '(:file_path "artifact://")))))
      (should (string-match-p "artifact://library.*not shared.*· attached" catalog))
      (should (string-match-p "artifact://landing.*remote" catalog))
      (should-not (string-search "https://" catalog))
      (should (equal "artifact://landing" (string-trim (text (run "glob" '(:path "artifact://" :pattern "land*"))))))
      (should (= before (length (plist-get origin :requests)))))
    (with-temp-file (niwa-artifact-store-link-path workspace "library") (insert "fixture"))
    (should (string-match-p "artifact://library.*· shared" (text (run "read" '(:file_path "artifact://library")))))
    (let ((address (string-trim (text (run "glob" '(:path "artifact://library/files" :pattern "*.css"))))))
      (should (equal "artifact://library/files/%C3%A9%20%25.css" address))
      (should (string-search "needle" (text (run "read" (list :file_path address)))))
      (should (string-search "edle" (text (run "read" (list :file_path address :offset 1 :limit 1 :char_offset 2)))))
      (make-symbolic-link "index.html" (niwa-artifact-store-file-path workspace "library" "shortcut"))
      (run "read" '(:file_path "artifact://library/files/shortcut") 'error)
      (run "glob" '(:path "artifact://library/files/../" :pattern "*") 'error)
      (run "grep" '(:path "artifact://library/files/%2E%2E" :pattern "needle") 'error)
      (should (string-search address (text (run "grep" '(:path "artifact://library/files" :pattern "needle"))))))
    (should (string-search "artifact://landing/files/site.css"
                           (text (run "glob" '(:path "artifact://landing/files" :pattern "*.css")))))
    (let ((before (length (plist-get origin :requests))))
      (dolist (path '("artifact://" "artifact://landing"))
        (should (string-search "artifact://landing:1:"
                               (text (run "grep" (list :path path :pattern "remote" :output_mode "content")))))
        (should-not (string-search "/files/" (text (run "grep" (list :path path :pattern "Hello|needle"))))))
      (should (= before (length (plist-get origin :requests)))))
    (should (string-search "artifact://landing/files/index.html"
                           (text (run "grep" '(:path "artifact://landing/files" :pattern "Hello")))))))

(niwa-deftest niwa-tool-fs-search--shared/remote-files
  (:doc "grep searches a remote HTML artifact's files, one or all of them, by their read lines"
   :quiet t)
  (niwa-remote-artifact-test--with-html
    (plist-put origin :files (append (plist-get origin :files)
                                     (list (cons "assets/app.js" "const h1 = 'Hello';\n"))))
    ;; One file, its matches at the lines Read shows.
    (let ((found (text (run "grep" '(:pattern "Hello" :path "artifact://landing/files/index.html"
                                              :output_mode "content")))))
      (should (string-search "artifact://landing/files/index.html" found))
      (should (string-match ":2:<h1>Hello</h1>" found))
      (let ((citation (substring found 0 (+ 2 (match-beginning 0)))) opened)
        (should (equal "artifact://landing/files/index.html:2" citation))
        (unwind-protect
            (save-window-excursion
              (delete-other-windows)
              (niwa-view--visit-resource citation)
              (should-not (one-window-p))
              (setq opened (window-buffer (next-window)))
              (delete-window (next-window))
              (with-temp-buffer
                (switch-to-buffer (current-buffer))
                (insert "> draft\nstill typing")
                (let ((window (selected-window)) (start (window-start)) (pos (point)))
                  (niwa-test--await 5 "Filled the original preview"
                    (with-current-buffer opened (looking-at-p "<h1>Hello</h1>")))
                  (should (buffer-local-value 'buffer-read-only opened))
                  (should (one-window-p))
                  (should (eq window (selected-window)))
                  (should (= start (window-start)))
                  (should (= pos (point)))
                  (should (equal "> draft\nstill typing" (buffer-string))))))
          (when (buffer-live-p opened) (kill-buffer opened)))))
    ;; Every file of the artifact, or those under a directory.
    (let ((found (text (run "grep" '(:pattern "h1" :path "artifact://landing/files"
                                              :output_mode "files_with_matches")))))
      (should (string-search "artifact://landing/files/index.html" found))
      (should (string-search "artifact://landing/files/site.css" found))
      (should (string-search "artifact://landing/files/assets/app.js" found)))
    (let ((found (text (run "grep" '(:pattern "h1" :path "artifact://landing/files/assets"
                                              :output_mode "files_with_matches")))))
      (should (string-search "artifact://landing/files/assets/app.js" found))
      (should-not (string-search "index.html" found)))
    (should (string-search "No file artifact://landing/files/nope"
                           (text (run "grep" '(:pattern "h1" :path "artifact://landing/files/nope")
                                      'error))))))

(defun niwa-remote-artifact-test--edit-before-write (origin file edit &optional times)
  "Make ORIGIN's FILE change by EDIT just before each of its next TIMES writes.
EDIT maps the file's text to the text another writer leaves there."
  (let ((transport niwa-remote-artifact--transport)
        (left (or times 1)))
    (lambda (request callback)
      (let ((body (plist-get request :body)))
        (when (and (> left 0) (equal "write-files" (plist-get body :action))
                   (cl-find file (plist-get body :changes)
                            :key (lambda (change) (plist-get change :file)) :test #'equal))
          (cl-decf left)
          (setf (alist-get file (plist-get origin :files) nil nil #'equal)
                (funcall edit (alist-get file (plist-get origin :files) nil nil #'equal)))))
      (funcall transport request callback))))

(niwa-deftest niwa-tool-patch-handler/remote-conflict
  (:doc "A remote conflict fails like a hunk: nothing is written, the address is named"
   :quiet t)
  (niwa-remote-artifact-test--with-html
    ;; A hunk that does not match the fetched content fails as locally.
    (should (string-match-p
             "hunk 1 (patch line [0-9]+) does not match artifact://landing/files/index.html"
             (text (patch 'error "*** Update File: artifact://landing/files/index.html"
                          "@@" "-<h1>Bye</h1>" "+<h1>Hi</h1>"))))
    (should-not (equal "write-files" (plist-get (sent) :action)))
    ;; A change at the origin after the read: applied once more on the
    ;; current content, the hunks still match and land there.
    (let ((niwa-remote-artifact--transport
           (niwa-remote-artifact-test--edit-before-write
            origin "index.html" (lambda (text) (concat text "<p>Theirs</p>\n")))))
      (patch 'success "*** Update File: artifact://landing/files/index.html"
             "@@" "-<h1>Hello</h1>" "+<h1>Hi</h1>"))
    (should (equal "<!doctype html>\n<h1>Hi</h1>\n<p>Theirs</p>\n" (file "index.html")))
    ;; When the other writer removed what the hunk changes, it fails as a
    ;; hunk that does not match, and nothing is written.
    (let ((niwa-remote-artifact--transport
           (niwa-remote-artifact-test--edit-before-write
            origin "index.html" (lambda (_) "<!doctype html>\n<p>Rewritten</p>\n"))))
      (should (string-search "does not match artifact://landing/files/index.html"
                             (text (patch 'error "*** Update File: artifact://landing/files/index.html"
                                          "@@" "-<h1>Hi</h1>" "+<h1>Hey</h1>")))))
    (should (equal "<!doctype html>\n<p>Rewritten</p>\n" (file "index.html")))
    ;; A file that keeps changing is reported after the one retry.
    (let ((niwa-remote-artifact--transport
           (niwa-remote-artifact-test--edit-before-write
            origin "index.html" (lambda (text) (concat text "<!-- again -->\n")) 2)))
      (should (string-search "artifact://landing/files/index.html changed at its origin since it was read; nothing was applied"
                             (text (patch 'error "*** Update File: artifact://landing/files/index.html"
                                          "@@" "-<p>Rewritten</p>" "+<p>Mine</p>")))))
    (should-not (string-search "Mine" (file "index.html")))))

(niwa-deftest niwa-tool-patch-handler/remote-binary
  (:doc "A binary destination stops Add and Move before the origin sees a write" :quiet t)
  (niwa-remote-artifact-test--with-html
    (setf (alist-get "image.bin" (plist-get origin :files) nil nil #'equal) "a\0b")
    (dolist (lines '(("*** Add File: artifact://landing/files/image.bin" "+replacement")
                     ("*** Update File: artifact://landing/files/site.css"
                      "*** Move to: artifact://landing/files/image.bin")))
      (should (string-search "not text" (text (apply #'patch 'error lines))))
      (should (equal "read" (plist-get (sent) :action)))
      (should (equal "a\0b" (file "image.bin")))
      (should (equal "h1 { color: red; }\n" (file "site.css"))))))

(niwa-deftest niwa-tool-patch-handler/remote-assets
  (:doc "apply-patch creates, replaces, deletes and moves a remote HTML artifact's files in one write, all or nothing"
   :quiet t)
  (niwa-remote-artifact-test--with-html
    ;; A new file is written without a hash, so it is only ever created.
    (patch 'success "*** Add File: artifact://landing/files/assets/logo.svg"
           "+<svg xmlns=\"http://www.w3.org/2000/svg\"/>")
    (should (equal '(:action "write-files"
                             :changes [(:file "assets/logo.svg"
                                              :text "<svg xmlns=\"http://www.w3.org/2000/svg\"/>\n")])
                   (sent)))
    (should (equal "<svg xmlns=\"http://www.w3.org/2000/svg\"/>\n" (file "assets/logo.svg")))
    ;; An existing file found in the file list is read, then replaced whole
    ;; with the hash it was read with.
    (let ((hash (niwa-remote-artifact-test--hash (file "site.css"))))
      (should (string-search "Applied: artifact://landing/files/site.css (replaced existing file)"
                             (text (patch 'success "*** Add File: artifact://landing/files/site.css"
                                          "+p {}"))))
      (should (equal (list :action "write-files"
                           :changes (vector (list :file "site.css" :hash hash :text "p {}\n")))
                     (sent))))
    (should (equal "p {}\n" (file "site.css")))
    ;; A destination that changes, or appears, after it was read fails
    ;; closed: nothing is written and no second write is attempted.
    (dolist (target '("site.css" "fresh.css"))
      (let* ((writes 0)
             (count (let ((transport niwa-remote-artifact--transport))
                      (lambda (request callback)
                        (when (equal "write-files" (plist-get (plist-get request :body) :action))
                          (cl-incf writes))
                        (funcall transport request callback))))
             (niwa-remote-artifact--transport
              (let ((niwa-remote-artifact--transport count))
                (niwa-remote-artifact-test--edit-before-write
                 origin target (lambda (_) "theirs\n")))))
        (should (string-search (format "artifact://landing/files/%s changed at its origin" target)
                               (text (patch 'error (format "*** Add File: artifact://landing/files/%s" target)
                                            "+mine"))))
        (should (= 1 writes))
        (should (equal "theirs\n" (file target)))))
    (setf (alist-get "site.css" (plist-get origin :files) nil nil #'equal) "h1 { color: red; }\n")
    ;; A move is a deletion with the read hash and a creation, in one write.
    (let ((sent-before (length (plist-get origin :requests))))
      (patch 'success "*** Update File: artifact://landing/files/site.css"
             "*** Move to: artifact://landing/files/assets/site.css"
             "@@" "-h1 { color: red; }" "+h1 { color: blue; }")
      ;; One file list for the destination, one read and one write.
      (should (= (+ 3 sent-before) (length (plist-get origin :requests)))))
    (should-not (file "site.css"))
    (should (equal "h1 { color: blue; }\n" (file "assets/site.css")))
    ;; A deletion names the hash it was read with.
    (let ((hash (niwa-remote-artifact-test--hash (file "assets/logo.svg"))))
      (patch 'success "*** Delete File: artifact://landing/files/assets/logo.svg")
      (should (equal (list :action "write-files"
                           :changes (vector (list :file "assets/logo.svg" :hash hash :delete t)))
                     (sent))))
    (should-not (file "assets/logo.svg"))
    ;; The origin keeps its primary file.
    (should (string-search "primary file"
                           (text (patch 'error "*** Delete File: artifact://landing/files/index.html"))))
    (should (file "index.html"))
    ;; When one file is refused, no file is written.
    (let ((niwa-remote-artifact--transport
           (niwa-remote-artifact-test--edit-before-write
            origin "assets/site.css" (lambda (text) (concat text "p { margin: 0; }\n")) 2)))
      (should (string-search "assets/site.css changed at its origin"
                             (text (patch 'error
                                          "*** Update File: artifact://landing/files/index.html"
                                          "@@" "-<h1>Hello</h1>" "+<h1>Hi</h1>"
                                          "*** Update File: artifact://landing/files/assets/site.css"
                                          "@@" "-h1 { color: blue; }" "+h1 { color: green; }")))))
    (should (equal "<!doctype html>\n<h1>Hello</h1>\n" (file "index.html")))
    (should-not (string-search "green" (file "assets/site.css")))
    ;; An update refused as stale is retried, but not over an Add
    ;; destination that changed since it was first read.
    (let ((niwa-remote-artifact--transport
           (let ((niwa-remote-artifact--transport
                  (niwa-remote-artifact-test--edit-before-write
                   origin "index.html" (lambda (text) (concat text "<!-- theirs -->\n")))))
             (niwa-remote-artifact-test--edit-before-write
              origin "fresh.css" (lambda (_) "changed\n")))))
      (should (string-search "An Add or Move file changed at its origin"
                             (text (patch 'error
                                          "*** Update File: artifact://landing/files/index.html"
                                          "@@" "-<h1>Hello</h1>" "+<h1>Hi</h1>"
                                          "*** Add File: artifact://landing/files/fresh.css"
                                          "+mine")))))
    (should (equal "changed\n" (file "fresh.css")))
    (should (equal "<!doctype html>\n<h1>Hello</h1>\n<!-- theirs -->\n" (file "index.html")))
    (setf (alist-get "index.html" (plist-get origin :files) nil nil #'equal)
          "<!doctype html>\n<h1>Hello</h1>\n")
    ;; A concurrent edit of the Move source must not be moved on a retry.
    (let ((niwa-remote-artifact--transport
           (niwa-remote-artifact-test--edit-before-write origin "fresh.css" (lambda (_) "new edit\n"))))
      (should (string-search "fresh.css changed at its origin"
                             (text (patch 'error "*** Update File: artifact://landing/files/fresh.css"
                                          "*** Move to: artifact://landing/files/renamed.css"))))
      (should (equal "new edit\n" (file "fresh.css")))
      (should-not (file "renamed.css")))
    ;; A move may replace an existing destination, named by its read hash.
    (let ((hash (niwa-remote-artifact-test--hash (file "fresh.css"))))
      (setf (alist-get "theirs.css" (plist-get origin :files) nil nil #'equal) "old\n")
      (patch 'success "*** Update File: artifact://landing/files/theirs.css"
             "*** Move to: artifact://landing/files/fresh.css")
      (should (equal "old\n" (file "fresh.css")))
      (should-not (file "theirs.css"))
      (should (equal (list :file "fresh.css" :hash hash :text "old\n")
                     (aref (plist-get (sent) :changes) 1))))
    ;; One patch changes the files of one remote artifact, which its origin
    ;; writes at once.
    (niwa-remote-artifact-attach
     workspace "https://relay.example.org/#room-2.c2VjcmV0LXNlY3JldC1zZWNyZXQtc2VjcmV0LXNlY3JldC0y"
     "second")
    (should (string-search "one remote artifact"
                           (text (patch 'error
                                        "*** Update File: artifact://landing/files/index.html"
                                        "@@" "-<h1>Hello</h1>" "+<h1>Hi</h1>"
                                        "*** Add File: artifact://second/files/new.css"
                                        "+p {}"))))
    (should (equal "<!doctype html>\n<h1>Hello</h1>\n" (file "index.html")))
    ;; A view-only link refuses every write.
    (plist-put origin :writable nil)
    (should (string-search "view-only"
                           (text (patch 'error "*** Update File: artifact://landing/files/index.html"
                                        "@@" "-<h1>Hello</h1>" "+<h1>Hi</h1>"))))
    (plist-put origin :writable t)
    (plist-put origin :reachable nil)
    (let ((failure (text (patch 'error "*** Update File: artifact://landing/files/index.html"
                                "@@" "-<h1>Hello</h1>" "+<h1>Hi</h1>"))))
      (should (string-search "Origin unavailable" failure))
      (should-not (string-search "https://" failure))
      (should (equal "<!doctype html>\n<h1>Hello</h1>\n" (file "index.html"))))
    (should-not (niwa-artifact-store-ids workspace))))

(niwa-deftest niwa-tool-patch-handler/authored-files
  (:doc "Local files retain transaction, Plan and buffer checks; state and mixed writes are refused"
   :quiet t)
  (niwa-remote-artifact-test--with-html
    (niwa-artifact-store-create-meta workspace "local" "index.html")
    (niwa-artifact-store-create-meta workspace "board" "state.json" 'whiteboard)
    (let* ((path (niwa-artifact-store-file-path workspace "local" "index.html"))
           (address "artifact://local/files/index.html")
           (update (concat "*** Update File: " address))
           (state (niwa-artifact-store-file-path workspace "board" "state.json")))
      (with-temp-file path (insert "before\n"))
      (with-temp-file state (insert "private\n"))
      (patch 'success "*** Add File: artifact://local/files/extra.css" "+a {}"
             "*** Add File: ordinary.txt" "+local")
      (should (equal "a {}\n" (niwa-artifact-store-read-file workspace "local" "extra.css")))
      (should (file-exists-p (file-name-concat directory "ordinary.txt")))
      (should (string-search address (text (patch 'success update "@@" "-before" "+after"))))
      (should (equal "after\n" (niwa-artifact-store-read-file workspace "local" "index.html")))
      (patch 'error update "@@" "-before" "+stale")
      (let ((buffer (find-file-noselect path)))
        (unwind-protect
            (progn
              (with-current-buffer buffer (insert "draft"))
              (patch 'error update "@@" "-after" "+clobber"))
          (with-current-buffer buffer (set-buffer-modified-p nil) (kill-buffer))))
      (patch 'error update "@@" "-after" "+mixed" "*** Delete File: artifact://landing/files/site.css")
      (patch 'error "*** Update File: artifact://board/files/state.json" "@@" "-private" "+bad")
      (run "read" '(:file_path "artifact://board/files/state.json") 'error)
      (run "read" '(:file_path "shared://landing/files/site.css") 'error)
      (setf (niwa-session-plan-mode session) t)
      (patch 'error update "@@" "-after" "+plan")
      (should (equal "private\n" (niwa-artifact-store-read-file workspace "board" "state.json")))
      (should (file "site.css"))
      (should (equal "after\n" (niwa-artifact-store-read-file workspace "local" "index.html"))))))

(niwa-deftest niwa-tool-patch-handler/remote-permission
  (:doc "Plan and mixed patches do not reach the remote origin"
   :quiet t)
  (niwa-remote-artifact-test--with-html
    (let ((remote "*** Begin Patch\n*** Update File: artifact://landing/files/index.html\n@@\n-<h1>Hello</h1>\n+<h1>Hi</h1>\n*** End Patch"))
      (run "apply-patch" (list :patch remote))
      (should (equal "<!doctype html>\n<h1>Hi</h1>\n" (file "index.html")))
      ;; Plan mode refuses it like any change outside session working files,
      ;; before the patch reaches the origin.
      (setf (niwa-session-plan-mode session) t)
      (let ((sent (length (plist-get origin :requests))))
        (should (string-search "Plan patches must target session-owned work"
                               (text (run "apply-patch" (list :patch remote) 'error))))
        (should (= sent (length (plist-get origin :requests)))))
      (setf (niwa-session-plan-mode session) nil)
      ;; One patch cannot mix remote files with local ones.
      (should (string-search "cannot change other files"
                             (text (run "apply-patch"
                                        (list :patch (concat "*** Begin Patch\n"
                                                             "*** Add File: local.txt\n+x\n"
                                                             "*** Delete File: artifact://landing/files/site.css\n"
                                                             "*** End Patch"))
                                        'error))))
      (should-not (file-exists-p (file-name-concat directory "local.txt")))
      (should (file "site.css"))
      ;; A local HTML artifact is patched at its path, not this address.
      (should (string-search "artifact://"
                             (text (run "apply-patch"
                                        (list :patch (concat "*** Begin Patch\n"
                                                             "*** Add File: artifact://local/files/a.html\n+x\n"
                                                             "*** End Patch"))
                                        'error)))))))


(niwa-deftest niwa-collaboration--handle-artifact-get/remote
  (:doc "The browser viewer opens a remote HTML artifact and its projected apply-patch cards from the origin"
   :quiet t)
  (niwa-remote-artifact-test--with-html
    (let* ((guests (make-hash-table :test #'eql))
           (room (list :session session :guests guests :transport 'transport :records nil))
           (sent nil))
      (dotimes (peer 7)
        (puthash peer (list :name (format "viewer %d" peer) :writable nil :ready t) guests))
      (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                 (lambda (_transport peer frame) (push (cons peer frame) sent) t)))
        (cl-labels ((fetch (peer frame)
                      (setq sent nil)
                      (niwa-collaboration--handle-artifact-get room peer frame)
                      (let ((deadline (+ (float-time) 5)))
                        (while (and (not (cl-some (lambda (entry)
                                                    (or (plist-get (cdr entry) :error)
                                                        (eq t (plist-get (cdr entry) :final))))
                                                  sent))
                                    (< (float-time) deadline))
                          (accept-process-output nil 0.02)))
                      (let ((frames (mapcar #'cdr (reverse sent))))
                        (if (plist-get (car frames) :error)
                            (car frames)
                          (list :name (plist-get (car frames) :name)
                                :mime (plist-get (car frames) :mime)
                                :content (decode-coding-string
                                          (base64-decode-string
                                           (mapconcat (lambda (frame) (plist-get frame :data))
                                                      frames ""))
                                          'utf-8))))))
          ;; The store listing's remote row opens its primary file.
          (should (equal (list :name "landing/index.html" :mime "text/html"
                               :content "<!doctype html>\n<h1>Hello</h1>\n")
                         (fetch 0 '(:reqId 1 :id "artifact:landing"))))
          (should (equal '(:action "read") (sent)))
          ;; Its versions stay at the origin.
          (should (string-search "origin" (plist-get (fetch 1 '(:reqId 2 :id "artifact:landing"
                                                                :version 1))
                                                     :error)))
          ;; An apply-patch of one of its files projects a card the viewer opens.
          (let* ((render-data (plist-get (patch 'success "*** Update File: artifact://landing/files/site.css"
                                                "@@" "-h1 { color: red; }" "+h1 { color: blue; }")
                                         :render-data))
                 (niwa-artifact-backend--registry (make-hash-table :test #'equal))
                 (niwa-artifact-backend--restored (make-hash-table :test #'equal))
                 (niwa-remote-artifact--records :unread)
                 (saved (read (prin1-to-string render-data)))
                 (card (car (niwa-collaboration--artifact-fields saved))))
            (should-not (string-search "https://" (prin1-to-string saved)))
            (should (equal "landing/site.css" (plist-get card :artifact)))
            (should (equal "landing" (plist-get card :store)))
            (should (equal "SNT analysis pipeline · site.css" (plist-get card :title)))
            ;; Its size is that of the bytes the patch wrote, as on a local card.
            (should (equal 20 (plist-get card :size)))
            ;; Its revision is the origin's; none has been announced yet.
            (should (plist-member card :artifactRevision))
            (should-not (plist-get card :artifactRevision))
            (setf (plist-get room :records)
                  (list (append (list :id "tool-1" :kind "tool" :name "apply-patch") card)))
          (should (equal (list :name "landing/site.css" :mime "text/css"
                               :content "h1 { color: blue; }\n")
                         (fetch 2 '(:reqId 3 :id "tool-1"))))
          (should (equal '(:action "read" :file "site.css") (sent)))
          ;; Read the same card back from an immutable archived transcript.
          (pcase-let* ((owner (test-niwa-session-persistence--make-workspace directory))
                       (`(,chat . ,live) (test-niwa-history-search--source owner "browser" "")))
            (unwind-protect
                (with-current-buffer live
                  (insert "Site\n\n" (propertize "Updating." 'gptel 'response)
                          "\n\n#+begin_tool (apply-patch)\n"
                          (propertize (concat "(:name \"apply-patch\" :args (:patch \"patch\"))\n\nApplied."
                                              (niwa-tool-render-data-format saved "patch"))
                                      'gptel '(tool . "patch")) "\n#+end_tool\n\n")
                  (niwa-session-artifacts-rotate-segment chat live "Done")
                  (setq room (append (list :session chat :data-buffer live) room))
                  (let* ((archived (car (niwa-collaboration--history-artifacts room)))
                         (frame (list :reqId 6 :id (plist-get archived :id))))
                    (should (equal "landing/site.css" (plist-get archived :artifact)))
                    (should (equal "h1 { color: blue; }\n" (plist-get (fetch 5 frame) :content)))
                    (niwa-remote-artifact-detach workspace "landing")
                    (should (plist-get (fetch 3 '(:reqId 4 :id "artifact:landing")) :error))
                    (niwa-remote-artifact-attach workspace "https://relay.example.org/#other.dummy" "landing")
                    (setcdr (assoc "site.css" (plist-get origin :files)) "replacement")
                    (should (plist-get (fetch 6 frame) :error))
                    (should (plist-get (fetch 4 '(:reqId 5 :id "tool-1")) :error))
                    (should-not (niwa-collaboration--artifact-fields saved))))
              (test-niwa-session-persistence--release-and-kill live chat)
              (niwa-workspace-clear-registry)))))))))

(niwa-deftest niwa-view--visit-resource/registered
  (:doc "A shared link opens the alias in the viewing session without a catalog scan"
   :quiet t)
  (dolist (entry '(("html" . "artifact") ("whiteboard") ("document")))
    (niwa-remote-artifact-test--with-session
      (plist-put origin :kind (car entry))
      (attach "plan")
      (with-temp-buffer
        (setq-local niwa--data-buffer buffer niwa--session session)
        (insert "[Plan](artifact://plan)")
        (niwa-view--decorate-markdown-in-range (point-min) (point-max))
        (let (opened)
          (cl-letf (((symbol-function 'niwa-artifact-backend-catalog)
                     (lambda (&rest _) (ert-fail "Unexpected catalog scan")))
                    ((symbol-function 'niwa-browser-open-item)
                     (lambda (&rest args) (setq opened args))))
            (should-not (button-at (point-min)))
            (niwa-view--visit-resource "artifact://plan"))
          (should (equal (list buffer "plan" (cdr entry)) opened)))))))

(niwa-deftest niwa-artifacts-list-open-browser/remote-html
  (:doc "Remote HTML opens in the local session viewer, else the lobby's viewer"
   :quiet t)
  (niwa-remote-artifact-test--with-html
    (let ((view (generate-new-buffer " *remote-artifact-view*"))
          (niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
          opened)
      (unwind-protect
          (cl-letf (((symbol-function 'niwa-browser-open-item)
                     (lambda (&rest args) (push args opened)))
                    ((symbol-function 'browse-url) (lambda (url &rest _) (push url opened))))
            (with-current-buffer view
              (setq-local niwa--data-buffer buffer niwa--session session)
              (niwa-view--visit-resource "artifact://landing")
              (should (equal (list buffer "landing" "artifact") (pop opened))))
            (with-current-buffer
                (niwa-artifacts-list-open
                 (list :session session :view-buffer view :data-buffer buffer
                       :origin-buffer view :workspace workspace))
              (niwa-cockpit-goto-id "landing")
              (niwa-artifacts-list-open-browser)
              (should (equal (list (list buffer "landing" "artifact")) opened))
              ;; It is still not a local file to visit.
              (should-error (niwa-artifacts-list-open-file) :type 'user-error)
              (should (string-search "lives at its origin"
                                     (cadr (should-error (niwa-artifacts-list-visit)
                                                         :type 'user-error)))))
            (setq opened nil)
            ;; Without a session and without a lobby, it says how to view it.
            (with-current-buffer
                (niwa-artifacts-list-open (niwa-cockpit-workspace-context workspace view))
              (niwa-cockpit-goto-id "landing")
              (let ((message (cadr (should-error (niwa-artifacts-list-open-browser)
                                                 :type 'user-error))))
                (should (string-search "lobby" message))
                (should (string-search "session" message)))
              (should-not opened)
              ;; The workspace's running lobby serves it instead.
              (puthash (niwa-workspace-root workspace)
                       '(:link-full "https://relay.example.org/#lobby.full")
                       niwa-collaboration-lobby--lobbies)
              (niwa-artifacts-list-open-browser)
              (should (equal '("https://relay.example.org/#lobby.full?artifact=landing")
                             opened))))
        (when-let* ((cockpit (get-buffer niwa-artifacts-list-buffer-name)))
          (kill-buffer cockpit))
        (kill-buffer view)))))

(provide 'test-niwa-remote-artifact)
;;; test-niwa-remote-artifact.el ends here
