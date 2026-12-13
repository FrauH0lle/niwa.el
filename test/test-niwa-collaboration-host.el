;;; test-niwa-collaboration-host.el --- Host entry and workspace lifecycle -*- lexical-binding: t; -*-

;;; Commentary:

;; Use real directories, invitation records and lobbies.  Only the sockets
;; are replaced; the browser test covers the actual packaged relay.

;;; Code:

(require 'helpers (file-name-concat (file-name-directory (or buffer-file-name load-file-name
                                                            byte-compile-current-file)) "helpers"))
(require 'niwa-cockpit)
(require 'niwa-collaboration-host)
(require 'niwa-collaboration-invitation)
(require 'niwa-collaboration-transport)
(require 'niwa-menu)
(require 'niwa-system)
(require 'niwa-workspace)

(defmacro niwa-host-test--with-host (&rest body)
  "Run BODY in a disposable host with a captured list of sent frames."
  (declare (indent 0))
  `(let* ((niwa-user-dir (make-temp-file "niwa-host-" t))
          (niwa-collaboration-host-directory (file-name-concat niwa-user-dir "projects"))
          (niwa-collaboration-relay-url "ws://localhost:12345")
          (niwa-collaboration-host--room nil)
          (niwa-collaboration-host--settings nil)
          (niwa-collaboration-invitation--cache nil)
          (niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
          (niwa-workspace--registry (make-hash-table :test #'equal))
          (kill-emacs-hook nil)
          frames)
     (make-directory niwa-collaboration-host-directory)
     (cl-letf (((symbol-function 'niwa-collaboration--transport-open)
                (lambda (_url _key &rest callbacks) callbacks))
               ((symbol-function 'niwa-collaboration--transport-send)
                (lambda (_transport peer frame) (push (cons peer frame) frames) t)))
       (unwind-protect
           (let ((host (niwa-collaboration-host-start))) ,@body)
         (niwa-collaboration-host--close)
         (niwa-collaboration-lobby--stop-all)
         (delete-directory niwa-user-dir t)))))

(ert-deftest niwa-host/private-creation-publication-and-restore ()
  (niwa-host-test--with-host
    (let* ((lobby (niwa-collaboration-host-create "Personal"))
           (ws (plist-get lobby :workspace))
           (id (niwa-collaboration--workspace-key lobby)))
      (should (niwa-collaboration-host-managed-p ws))
      (should (eq ws (niwa-collaboration-host--resolve id)))
      (should-not (niwa-collaboration-host-published-p ws))
      (should (equal [] (niwa-collaboration-host--rows nil)))
      (should (= 1 (length (niwa-collaboration-host--rows t))))
      (dolist (name '(".." "../Other" "~" "/tmp" "a/b" "Personal" "" nil))
        (should-error (niwa-collaboration-host-create name) :type 'user-error))
      (niwa-collaboration-host--action (list :action "rename" :id id :name "My notes"))
      (niwa-collaboration-host--action (list :action "share" :id id))
      (niwa-collaboration-host--close)
      (setq niwa-collaboration-host--settings nil)
      (niwa-collaboration-host-restore)
      (should (equal (plist-get host :link-owner)
                     (plist-get niwa-collaboration-host--room :link-owner)))
      (should (equal "My notes" (plist-get (aref (niwa-collaboration-host--rows nil) 0) :name)))
      (niwa-collaboration-lobby--stop lobby 'user-stop)
      (let ((default-directory (niwa-workspace-root ws)))
        (niwa-collaboration-lobby-rotate)
        (let ((new (niwa-collaboration-lobby-start default-directory)))
          (should-not (equal (plist-get new :room-id) (plist-get lobby :room-id)))
          (should (equal "My notes" (plist-get (niwa-collaboration-lobby--frame new nil) :project)))
          (should (niwa-collaboration-host-managed-p ws))
          (should (niwa-collaboration-host-published-p ws))))
      (niwa-collaboration-host--action (list :action "unshare" :id id))
      (should (equal [] (niwa-collaboration-host--rows nil)))
      (should (file-directory-p (niwa-workspace-root ws)))
      (niwa-collaboration-host-stop)
      (niwa-collaboration-host-restore)
      (should-not niwa-collaboration-host--room)
      (should (niwa-collaboration-host-enabled-p))
      (should-not (niwa-collaboration-host-authority-p lobby '(:owner t))))))

(ert-deftest niwa-host/delete-requires-exact-generation-and-managed-directory ()
  (niwa-host-test--with-host
    (let* ((lobby (niwa-collaboration-host-create "Research"))
           (root (plist-get lobby :directory))
           (frame (list :action "delete" :confirm t :name "Research"
                        :generation (plist-get lobby :room-id)
                        :id (niwa-collaboration--workspace-key lobby))))
      (dolist (wrong '((:confirm :json-false) (:name "Other") (:generation "stale")))
        (should-error (niwa-collaboration-host--action (append wrong frame)) :type 'user-error))
      (should (file-directory-p root))
      (niwa-collaboration-host--action frame)
      (should-not (file-exists-p root))
      (make-directory root)
      (let ((desktop (niwa-collaboration-lobby-start root)))
        (should-not (niwa-collaboration-host-managed-p (plist-get desktop :workspace)))
        (should-error (niwa-collaboration-host--action
                       (plist-put frame :generation (plist-get desktop :room-id))) :type 'user-error)
        (should (file-directory-p root))))))

(ert-deftest niwa-host/hello-and-guest-dispatch ()
  (niwa-host-test--with-host
    (let ((hello (list :t "hello" :proto niwa-collaboration--protocol-version
                       :writeToken (niwa-collaboration--base64url (plist-get host :write-token))
                       :ownerToken (niwa-collaboration--base64url (plist-get host :owner-token)))))
      (niwa-collaboration-host--dispatch host 1 hello)
      (dolist (kind '("host" "account" "model-defaults"))
        (should (seq-some (lambda (item) (equal (plist-get (cdr item) :t) kind)) frames)))
      (niwa-collaboration-host--dispatch host 2 (list :t "hello" :proto niwa-collaboration--protocol-version))
      (should-not (niwa-collaboration--guest host 2))
      (let* ((grant (niwa-collaboration-invitation-create :scope 'host :tier 'full :label "Guest"))
             (guest (list :invitation (car grant) :writable t)))
        (puthash 3 guest (plist-get host :guests))
        (setq frames nil)
        (dolist (kind '("board-list" "account-action" "invitation-action" "model-defaults-action"))
          (niwa-collaboration-host--dispatch host 3 (list :t kind :reqId 10)))
        (should-not frames)
        (niwa-collaboration-host--dispatch host 3 '(:t "workspace-action" :reqId 11
                                                      :action "create" :name "Other"))
        (should (eq :json-false (plist-get (cdar frames) :ok)))
        (should-not (file-exists-p (file-name-concat niwa-collaboration-host-directory "Other")))
        (niwa-collaboration-host--dispatch host 3 '(:t "host-refresh"))
        (should-not (plist-member (cdar frames) :invitations))
        (niwa-collaboration-host--depart host)
        (should-not (niwa-collaboration--guest host 1))
        (should (niwa-collaboration--guest host 3))))))

(ert-deftest niwa-host/owner-creates-workspace-and-refusals-change-nothing ()
  (niwa-host-test--with-host
    (let ((names (lambda () (directory-files niwa-collaboration-host-directory nil "\\`[^.]")))
          (hello (list :t "hello" :proto niwa-collaboration--protocol-version
                       :writeToken (niwa-collaboration--base64url (plist-get host :write-token))
                       :ownerToken (niwa-collaboration--base64url (plist-get host :owner-token)))))
      (niwa-collaboration-host--dispatch host 1 hello)
      ;; A refused name from the owner creates nothing; a chat's text is never a request.
      (dolist (name '("../Escape" "" "a/b"))
        (niwa-collaboration-host--dispatch
         host 1 (list :t "workspace-action" :reqId 5 :action "create" :name name))
        (should (eq :json-false (plist-get (cdar frames) :ok)))
        (should-not (funcall names)))
      (niwa-collaboration-host--dispatch
       host 1 '(:t "workspace-action" :reqId 6 :action "create" :name "Field"))
      (should (eq t (plist-get (cdr (seq-find (lambda (item) (eql 6 (plist-get (cdr item) :reqId)))
                                              frames))
                               :ok)))
      (should (equal '("Field") (funcall names)))
      ;; The new, empty workspace takes ordinary instruction editing at its root.
      (let* ((root (file-name-as-directory
                    (file-name-concat niwa-collaboration-host-directory "Field")))
             (ws (niwa-workspace-for-directory root)))
        (should-not (directory-files root nil "\\`[^.]"))
        (should-not (niwa-system-workspace-config-files ws))
        (write-region "Use pytest.\n" nil (file-name-concat root "AGENTS.md"))
        (should (equal (list (file-name-concat root "AGENTS.md"))
                       (niwa-system-workspace-config-files ws)))))))

(ert-deftest niwa-host/share-menu-flow-invites-publishes-copies-revokes-and-stops ()
  (niwa-host-test--with-host
    (let* ((lobby (niwa-collaboration-host-create "Personal"))
           (ws (plist-get lobby :workspace))
           (root (niwa-workspace-root ws))
           (answers nil) (label "Kai"))
      ;; The Share menu's suffix command, with the menu's context pointed at WS.
      (cl-letf (((symbol-function 'niwa-menu--context) #'ignore)
                ((symbol-function 'niwa-cockpit-context-workspace) (lambda (_) ws))
                ((symbol-function 'completing-read) (lambda (&rest _) (pop answers)))
                ((symbol-function 'read-string) (lambda (&rest _) label))
                ((symbol-function 'yes-or-no-p) #'always)
                ((symbol-function 'message) #'ignore))
        (let ((run (lambda (&rest picks) (setq answers picks) (niwa-menu--manage-invitations)))
              (choice (lambda (record)
                        (format "%s · %s · %s (%s)" (plist-get record :scope) (plist-get record :label)
                                (plist-get record :tier) (substring (plist-get record :id) 0 6)))))
          ;; Invite to the workspace and to the host; each copies its link.
          (funcall run "Invite to workspace" "view")
          (let ((direct (car (niwa-collaboration-invitation-records 'workspace root))))
            (should (equal (niwa-collaboration-invitation-link (plist-get direct :id)) (car kill-ring)))
            (funcall run "Invite to host" "full")
            (should (= 1 (length (niwa-collaboration-invitation-records 'host))))
            ;; Publish, then unshare: the direct invitation stays.
            (funcall run "Share with host guests")
            (should (niwa-collaboration-host-published-p ws))
            (funcall run "Unshare")
            (should-not (niwa-collaboration-host-published-p ws))
            (should (niwa-collaboration-invitation--find (plist-get direct :id)))
            ;; Copy shows the link again; Revoke ends only that invitation.
            (funcall run (funcall choice direct) "Copy")
            (should (equal (niwa-collaboration-invitation-link (plist-get direct :id)) (car kill-ring)))
            (funcall run (funcall choice direct) "Revoke")
            (should-not (niwa-collaboration-invitation--find (plist-get direct :id)))
            (should (= 1 (length (niwa-collaboration-invitation-records 'host))))))
        (niwa-collaboration-host-stop)
        (should-not niwa-collaboration-host--room)
        (should (file-directory-p root))))))

(provide 'test-niwa-collaboration-host)
;;; test-niwa-collaboration-host.el ends here
