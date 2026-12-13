;;; test-niwa-collaboration-publication.el --- Browser review of draft pull requests -*- lexical-binding: t -*-

;;; Commentary:
;; Exact review for any owner link; approval and rejection only for an owner
;; derived from live host authority, over a real publication store.

;;; Code:

(require 'niwa-collaboration-publication)
(require 'niwa-collaboration-owner)
(require 'niwa-collaboration-lobby)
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

(niwa-deftest niwa-collaboration-publication/exact-review-and-host-gated-approval
  (:quiet t)
  (niwa-collab-pub-test--with-lobby
    (let ((id (plist-get record :id)) (hash (plist-get record :request-hash)))
      ;; A direct owner reads the exact facts but cannot decide.
      (handle 2 :t "publication-view" :id id)
      (let ((frame (last "publication")))
        (should (eq :json-false (plist-get frame :canDecide)))
        (should (equal hash (plist-get (plist-get frame :view) :hash)))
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
