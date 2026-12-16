;;; test-niwa-collaboration-publication.el --- Browser review of draft pull requests -*- lexical-binding: t -*-

;;; Commentary:
;; Exact review for any owner link; approval and rejection only for an owner
;; derived from live host authority, over a real publication store.

;;; Code:

(require 'niwa-collaboration-publication)
(require 'niwa-collaboration-owner)
(require 'niwa-collaboration-lobby)
(require 'niwa-collaboration-invitation)
(require 'niwa-workspace-inbox)
(require 'niwa-workspace-inbox-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-workspace-inbox-test-support"))
(require 'niwa-publication-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-publication-test-support"))
(require 'helpers
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "helpers"))

(defmacro niwa-collab-pub-test--with-lobby (&rest body)
  "Run BODY with `record', `adapter', `handle' and `last' over a staged request.
Peer 1 is a derived owner (invitation inv-1, valid while `derived' is non-nil),
peer 2 a direct owner and peer 3 a writable guest."
  (declare (indent 0))
  `(niwa-inbox-test--with-workspace
     (niwa-pub-test--with-checkout dir
       (let* ((adapter (make-niwa-pub-test-adapter :workspace workspace :mode 'sent))
              (guests (make-hash-table :test #'eql))
              (lobby (list :workspace workspace :guests guests :transport 'fake))
              (niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
              (derived t) sent record)
         (puthash (niwa-workspace-root workspace) lobby niwa-collaboration-lobby--lobbies)
         (puthash 1 (list :owner t :invitation "inv-1") guests)
         (puthash 2 (list :owner t) guests)
         (puthash 3 (list :writable t) guests)
         (niwa-workspace-inbox--bind workspace connection "issue:1" "sess-1")
         (niwa-workspace-outbox-register-adapter workspace connection adapter)
         (setq record (niwa-publication-stage
                       workspace connection "sess-1" "issue:1" dir
                       (list :branch "niwa/feature" :title "Add version" :body "Adds VERSION."
                             :tests "unittest OK")))
         (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                    (lambda (_transport peer frame) (push (cons peer frame) sent) t))
                   ((symbol-function 'niwa-collaboration-invitation-derived-owner-p)
                    (lambda (_lobby guest) (and derived (plist-get guest :invitation) t)))
                   ((symbol-function 'niwa-collaboration-invitation-valid-p) (lambda (&rest _) t)))
           (cl-labels ((handle (peer &rest frame)
                         (niwa-collaboration-publication-handle lobby peer frame))
                       (last (type) (cdr (cl-find type sent :key (lambda (s) (plist-get (cdr s) :t))
                                                  :test #'equal)))
                       (status () (plist-get (niwa-publication-find workspace (plist-get record :id)) :status)))
             ,@body))))))

(defmacro niwa-collab-pub-test--with-reply-lobby (&rest body)
  "Run BODY with `send', `adapter', `handle', `last' and `posts' over a reply draft.
The peers are those of `niwa-collab-pub-test--with-lobby'.  The connection
allows reviewed replies only, so the staged reply is a draft."
  (declare (indent 0))
  `(niwa-inbox-test--with-workspace
     (let* ((adapter (niwa-recording-test--start workspace connection))
            (guests (make-hash-table :test #'eql))
            (lobby (list :workspace workspace :guests guests :transport 'fake))
            (niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
            (derived t) sent send)
       (puthash (niwa-workspace-root workspace) lobby niwa-collaboration-lobby--lobbies)
       (puthash 1 (list :owner t :invitation "inv-1") guests)
       (puthash 2 (list :owner t) guests)
       (niwa-workspace-inbox-write-settings
        workspace connection (niwa-recording-test--settings connection 'reviewed))
       (niwa-workspace-inbox--bind workspace connection "issue:1" "sess-1")
       (setq send (niwa-workspace-outbox-stage workspace connection "ev-1" "Fixed in the draft PR."
                                               "sess-1" "issue:1"))
       (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                  (lambda (_transport peer frame) (push (cons peer frame) sent) t))
                 ((symbol-function 'niwa-collaboration-invitation-derived-owner-p)
                  (lambda (_lobby guest) (and derived (plist-get guest :invitation) t))))
         (cl-labels ((handle (peer &rest frame)
                       (niwa-collaboration-publication-handle lobby peer frame))
                     (last (type) (cdr (cl-find type sent :key (lambda (s) (plist-get (cdr s) :t))
                                                :test #'equal)))
                     (status () (plist-get (niwa-workspace-outbox-find-send workspace (plist-get send :id)) :status))
                     (posts () (mapcar (lambda (post) (plist-get post :text)) (niwa-recording-test--posts adapter)))
                     (hash () (niwa-workspace-outbox-review-hash
                               (niwa-workspace-outbox-find-send workspace (plist-get send :id)))))
           ,@body)))))

(niwa-deftest niwa-collaboration-publication/reply-draft-is-reviewed-exactly-and-posts-once
  (:quiet t)
  (niwa-collab-pub-test--with-reply-lobby
    (let ((id (plist-get send :id)) (hash (hash)))
      (should (eq 'draft-only (status)))
      ;; Any owner link reads the exact text, destination and public warning; it is not a pull request.
      (handle 2 :t "publication-view" :id id)
      (let ((frame (last "publication")))
        (should (eq :json-false (plist-get frame :canDecide)))
        (should (equal "reply" (plist-get (plist-get frame :view) :kind)))
        (should (equal "Fixed in the draft PR." (plist-get (plist-get frame :view) :text)))
        (should (equal (list connection "issue:1")
                       (list (plist-get (plist-get frame :view) :connection) (plist-get (plist-get frame :view) :threadId))))
        (should (string-match-p "\\`Approving posts the text below as a comment on this thread\\."
                                (plist-get (plist-get frame :view) :disclosure)))
        (should (string-search "ev-1" (plist-get (plist-get frame :view) :disclosure)))
        (should-not (string-match-p "live Lisp" (plist-get (plist-get frame :view) :disclosure)))
        (should (equal hash (plist-get (plist-get frame :view) :hash))))
      (let ((items (plist-get (last "publication-list") :items)))
        (setq sent nil)
        (niwa-collaboration-publication-broadcast workspace)
        (should (seq-find (lambda (item) (and (equal id (plist-get item :id)) (equal "reply" (plist-get item :kind))
                                              (eq t (plist-get item :open))))
                          (plist-get (last "publication-list") :items)))
        (ignore items))
      ;; A direct owner, a revoked host owner and a stale view send nothing.
      (handle 2 :t "publication-approve" :id id :hash hash :reqId 1)
      (should (eq :json-false (plist-get (last "publication-decision") :ok)))
      (setq derived nil)
      (handle 1 :t "publication-approve" :id id :hash hash :reqId 2)
      (should (eq :json-false (plist-get (last "publication-decision") :ok)))
      (setq derived t)
      (handle 1 :t "publication-approve" :id id :hash "stale" :reqId 3)
      (should (eq :json-false (plist-get (last "publication-decision") :ok)))
      ;; Changed text or a changed target makes the shown hash stale.
      (niwa-workspace-outbox--update workspace id (lambda (s) (plist-put s :text "Something else.")))
      (handle 1 :t "publication-approve" :id id :hash hash :reqId 4)
      (should (string-search "changed" (plist-get (last "publication-decision") :message)))
      (niwa-workspace-outbox--update workspace id (lambda (s) (plist-put s :text "Fixed in the draft PR.")))
      (niwa-workspace-outbox--update workspace id (lambda (s) (plist-put s :thread-id "issue:9")))
      (handle 1 :t "publication-approve" :id id :hash hash :reqId 5)
      (should (string-search "changed" (plist-get (last "publication-decision") :message)))
      (niwa-workspace-outbox--update workspace id (lambda (s) (plist-put s :thread-id "issue:1")))
      (should (eq 'draft-only (status)))
      (should-not (posts))
      ;; The host owner approves the exact hash: one post.  A second click posts nothing.
      (handle 1 :t "publication-approve" :id id :hash hash :reqId 6)
      (should (eq t (plist-get (last "publication-decision") :ok)))
      (niwa-test--await 5 "Reply was not posted" (equal '("Fixed in the draft PR.") (posts)))
      (handle 1 :t "publication-approve" :id id :hash hash :reqId 7)
      (should (eq :json-false (plist-get (last "publication-decision") :ok)))
      (should (string-search "no longer a draft" (plist-get (last "publication-decision") :message)))
      (accept-process-output nil 0.2)
      (should (= 1 (length (posts))))
      ;; Approving a reply never touches the publisher.
      (should-not (niwa-publication-list workspace)))))

(niwa-deftest niwa-collaboration-publication/reply-double-click-while-sending-posts-once
  (:quiet t)
  (niwa-collab-pub-test--with-reply-lobby
    (let ((id (plist-get send :id)) (hash (hash)))
      ;; The first approval has started its send and the connector has not answered yet.
      (niwa-workspace-outbox--update workspace id (lambda (s) (plist-put s :status 'sending)))
      (handle 1 :t "publication-approve" :id id :hash hash :reqId 1)
      (should (eq :json-false (plist-get (last "publication-decision") :ok)))
      (should (string-search "no longer a draft" (plist-get (last "publication-decision") :message)))
      (handle 1 :t "publication-reject" :id id :reqId 2)
      (should (eq :json-false (plist-get (last "publication-decision") :ok)))
      (accept-process-output nil 0.2)
      (should (eq 'sending (status)))
      (should-not (posts)))))

(niwa-deftest niwa-collaboration-publication/reply-and-pending-pr-are-decided-independently
  (:quiet t)
  (niwa-collab-pub-test--with-reply-lobby
    (niwa-pub-test--with-checkout dir
      (cl-letf (((symbol-function 'niwa-collaboration-invitation-valid-p) (lambda (&rest _) t)))
      (let* ((pub (make-niwa-pub-test-adapter :workspace workspace :mode 'sent))
             (pr-connection "pub-01")
             pr)
        (niwa-workspace-inbox-commit-settings workspace pr-connection '(:source ("recording")))
        (niwa-workspace-inbox--bind workspace pr-connection "issue:2" "sess-2")
        (niwa-workspace-outbox-register-adapter workspace pr-connection pub)
        (setq pr (niwa-publication-stage workspace pr-connection "sess-2" "issue:2" dir
                                         (list :branch "niwa/feature" :title "Add version"
                                               :body "Adds VERSION." :tests "unittest OK")))
        (let ((reply-id (plist-get send :id)) (pr-id (plist-get pr :id))
              (reply-hash (hash)) (pr-hash (plist-get (niwa-publication-view workspace (plist-get pr :id)) :hash)))
          (should-not (equal reply-hash pr-hash))
          ;; Each hash decides only its own kind: neither crosses over.
          (handle 1 :t "publication-approve" :id reply-id :hash pr-hash :reqId 1)
          (should (eq :json-false (plist-get (last "publication-decision") :ok)))
          (handle 1 :t "publication-approve" :id pr-id :hash reply-hash :reqId 2)
          (should (eq :json-false (plist-get (last "publication-decision") :ok)))
          (should-not (or (posts) (niwa-pub-test-adapter-calls pub)))
          ;; Approving the reply leaves the pending pull request untouched.
          (handle 1 :t "publication-approve" :id reply-id :hash reply-hash :reqId 3)
          (niwa-test--await 5 "Reply was not posted" (equal '("Fixed in the draft PR.") (posts)))
          (should (eq 'pending (plist-get (niwa-publication-find workspace pr-id) :status)))
          (should-not (niwa-pub-test-adapter-calls pub))
          ;; The pull request still needs its own approval.
          (handle 1 :t "publication-approve" :id pr-id :hash pr-hash :reqId 4)
          (should (eq t (plist-get (last "publication-decision") :ok)))
          (should (= 1 (length (niwa-pub-test-adapter-calls pub))))
          (should (= 1 (length (posts))))))))))

(niwa-deftest niwa-collaboration-publication/reply-rejection-posts-nothing
  (:quiet t)
  (niwa-collab-pub-test--with-reply-lobby
    (let ((id (plist-get send :id)) (hash (hash)))
      (handle 2 :t "publication-reject" :id id :reqId 1)
      (should (eq 'draft-only (status)))
      (handle 1 :t "publication-reject" :id id :reqId 2)
      (should (eq t (plist-get (last "publication-decision") :ok)))
      (should (eq 'revoked (status)))
      (handle 1 :t "publication-approve" :id id :hash hash :reqId 3)
      (should (eq :json-false (plist-get (last "publication-decision") :ok)))
      (should-not (posts)))))

(niwa-deftest niwa-collaboration-publication/reply-to-a-released-thread-posts-nothing
  (:quiet t)
  ;; The thread was released from its task after the owner opened the review.
  (niwa-collab-pub-test--with-reply-lobby
    (let ((id (plist-get send :id)) (hash (hash)))
      (niwa-workspace-inbox-release workspace connection "issue:1")
      (handle 1 :t "publication-approve" :id id :hash hash :reqId 1)
      (should (eq :json-false (plist-get (last "publication-decision") :ok)))
      (should (string-search "policy" (plist-get (last "publication-decision") :message)))
      (should (eq 'draft-only (status)))
      (accept-process-output nil 0.2)
      (should-not (posts)))))

(niwa-deftest niwa-collaboration-publication/exact-review-and-host-gated-approval
  (:quiet t)
  (niwa-collab-pub-test--with-lobby
    (let ((id (plist-get record :id)) (hash (plist-get record :request-hash)))
      ;; A direct owner reads the exact facts but cannot decide.
      (handle 2 :t "publication-view" :id id)
      (let ((frame (last "publication")))
        (should (eq :json-false (plist-get frame :canDecide)))
        (should (equal hash (plist-get (plist-get frame :view) :hash)))
        (should (equal "pr" (plist-get (plist-get frame :view) :kind)))
        (should (string-search "+VERSION = 1" (plist-get (plist-get frame :view) :diff)))
        (should (equal (plist-get record :head-sha) (plist-get (plist-get frame :view) :headSha))))
      ;; A non-owner is ignored.
      (setq sent nil)
      (handle 3 :t "publication-view" :id id)
      (should-not sent)
      (handle 2 :t "publication-approve" :id id :hash hash :reqId 1)
      (should (eq :json-false (plist-get (last "publication-decision") :ok)))
      (should (eq 'pending (status)))
      ;; Revoking the host authority is seen on the very next frame.
      (setq derived nil)
      (handle 1 :t "publication-approve" :id id :hash hash :reqId 2)
      (should (eq :json-false (plist-get (last "publication-decision") :ok)))
      (setq derived t)
      ;; A changed hash cannot approve.
      (handle 1 :t "publication-approve" :id id :hash "stale" :reqId 3)
      (should (eq :json-false (plist-get (last "publication-decision") :ok)))
      (should (eq 'pending (status)))
      (should-not (niwa-pub-test-adapter-calls adapter))
      ;; The derived owner approves the exact hash and the draft is opened once.
      (handle 1 :t "publication-approve" :id id :hash hash :reqId 4)
      (should (eq t (plist-get (last "publication-decision") :ok)))
      (should (eq 'published (status)))
      (should (= 1 (length (niwa-pub-test-adapter-calls adapter))))
      (should (equal '(:invitation "inv-1") (plist-get (niwa-publication-find workspace id) :approver))))))

(niwa-deftest niwa-collaboration-publication/reject-sends-nothing
  (:quiet t)
  (niwa-collab-pub-test--with-lobby
    (let ((id (plist-get record :id)))
      (handle 2 :t "publication-reject" :id id :reqId 1)
      (should (eq 'pending (status)))
      (handle 1 :t "publication-reject" :id id :reqId 2)
      (should (eq t (plist-get (last "publication-decision") :ok)))
      (should (eq 'rejected (status)))
      (should-not (niwa-pub-test-adapter-calls adapter))
      ;; The list tells every owner link it is no longer open.
      (should (eq :json-false (plist-get (aref (plist-get (last "publication-list") :items) 0) :open))))))

(niwa-deftest niwa-collaboration-publication/store-changes-reach-owner-links
  (:quiet t)
  (niwa-collab-pub-test--with-lobby
    ;; A decision made elsewhere (Emacs) refreshes every owner link, never a guest.
    (niwa-publication-reject workspace (plist-get record :id))
    (should (equal '(1 2) (sort (cl-loop for (peer . frame) in sent
                                         when (equal "publication-list" (plist-get frame :t)) collect peer)
                                #'<)))))

(provide 'test-niwa-collaboration-publication)
;;; test-niwa-collaboration-publication.el ends here
