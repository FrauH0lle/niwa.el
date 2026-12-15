;;; test-niwa-collaboration-invitation.el --- Revocable invitation tests -*- lexical-binding: t; -*-

;;; Commentary:

;; Tests scoped invitations: the persisted store, attaching invitations to
;; rooms as sub-transports, revocation and its cascade, host authority,
;; and the invitation actions a lobby or the host room accepts.  Relay
;; connections are plists that record what is sent through them.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'cl-lib)
(require 'niwa-artifact-store)
(require 'niwa-collaboration)
(require 'niwa-collaboration-artifact)
(require 'niwa-collaboration-artifact-room)
(require 'niwa-collaboration-guest)
(require 'niwa-collaboration-invitation)
(require 'niwa-collaboration-lobby)
(require 'niwa-collaboration-transport)
(require 'niwa-pending-inputs)
(require 'niwa-structs)
(require 'niwa-workspace)

(defvar niwa-collaboration-invitation-test--sent nil
  "Frames sent through fake relay connections, newest first, as (URL PEER FRAME).")

(defvar niwa-collaboration-invitation-test--controls nil
  "Relay control events the rooms received, newest first, as (EVENT . PEER).")

(defun niwa-collaboration-invitation-test--workspace (root)
  "Return a workspace struct rooted at ROOT, outside the registry."
  (niwa-workspace--create
   :type 'project :id root :root root :name (file-name-nondirectory (directory-file-name root))
   :file-cache (niwa-file-cache--create
                :table (make-hash-table :test #'equal) :order nil :total-bytes 0)))

(defun niwa-collaboration-invitation-test--transport (url)
  "Return a fake open relay connection to URL whose controls are recorded."
  (niwa-collaboration--transport-open
   url (make-string 32 ?k)
   :on-control (lambda (event peer)
                 (push (cons event peer) niwa-collaboration-invitation-test--controls))))

(defun niwa-collaboration-invitation-test--room (url &rest keys)
  "Return a room plist with KEYS and a fake connection to URL."
  (append keys
          (list :transport (niwa-collaboration-invitation-test--transport url)
                :write-token (make-string 16 ?w) :owner-token (make-string 16 ?o)
                :link-view "host-view" :link-full "host-full" :link-owner "host-owner"
                :guests (make-hash-table :test #'eql)
                :push-guests (make-hash-table :test #'equal))))

(defun niwa-collaboration-invitation-test--sub-urls (room)
  "Return the invitation ids attached to ROOM, in attach order."
  (mapcar (lambda (entry) (plist-get (cdr entry) :invitation))
          (cdr (plist-get (plist-get room :transport) :subs))))

(defmacro niwa-collaboration-invitation-test--with-host (&rest body)
  "Run BODY on a fake host with lobbies for workspaces A and B.
Binds `ws-a', `ws-b', `lobby-a', `lobby-b' and `host-room'; `published'
lists the published roots and `enabled' says whether the host is enrolled."
  (declare (indent 0))
  `(let* ((niwa-user-dir (file-name-as-directory (make-temp-file "niwa-invite-user-" t)))
          (root-a (file-name-as-directory (make-temp-file "niwa-invite-a-" t)))
          (root-b (file-name-as-directory (make-temp-file "niwa-invite-b-" t)))
          (niwa-collaboration-invitation--cache nil)
          (niwa-collaboration-relay-url "wss://relay.example")
          (niwa-collaboration--rooms (make-hash-table :test #'eq))
          (niwa-collaboration-lobby--lobbies (make-hash-table :test #'equal))
          (niwa-collaboration-invitation-test--sent nil)
          (niwa-collaboration-invitation-test--controls nil)
          (published nil)
          (enabled t)
          (niwa-collaboration-host--room nil))
     (ignore published enabled)
     (cl-letf (((symbol-function 'niwa-collaboration--transport-open)
                (lambda (url key &rest callbacks)
                  (append (list :url url :key key :state 'open) callbacks)))
               ((symbol-function 'niwa-collaboration--transport-send-1)
                (lambda (transport peer frame)
                  (push (list (plist-get transport :url) peer frame)
                        niwa-collaboration-invitation-test--sent)
                  t))
               ((symbol-function 'niwa-collaboration-host-enabled-p) (lambda () enabled))
               ((symbol-function 'niwa-collaboration-host-published-p)
                (lambda (workspace) (member (niwa-workspace-root workspace) published)))
               ((symbol-function 'niwa-collaboration-host-refresh) #'ignore)
               ((symbol-function 'niwa-collaboration-lobby--broadcast-listing) #'ignore)
               ((symbol-function 'niwa-collaboration-lobby-start)
                (lambda (root) (gethash root niwa-collaboration-lobby--lobbies))))
       (let* ((ws-a (niwa-collaboration-invitation-test--workspace root-a))
              (ws-b (niwa-collaboration-invitation-test--workspace root-b))
              (lobby-a (niwa-collaboration-invitation-test--room "lobby-a" :workspace ws-a))
              (lobby-b (niwa-collaboration-invitation-test--room "lobby-b" :workspace ws-b))
              (host-room (niwa-collaboration-invitation-test--room "host" :host t)))
         (ignore host-room)
         (puthash root-a lobby-a niwa-collaboration-lobby--lobbies)
         (puthash root-b lobby-b niwa-collaboration-lobby--lobbies)
         (unwind-protect (progn ,@body)
           (dolist (dir (list niwa-user-dir root-a root-b))
             (delete-directory dir t)))))))

(defun niwa-collaboration-invitation-test--hello (room peer link)
  "Admit PEER into ROOM with the secrets LINK carries, as the viewer would."
  (let* ((secret (niwa-collaboration-invitation-test--secret link))
         (write (and (>= (length secret) 48) (substring secret 32 48)))
         (owner (and (= (length secret) 64) (substring secret 48 64))))
    (niwa-collaboration--admit-hello
     room peer
     (append (list :t "hello" :proto niwa-collaboration--protocol-version :name "guest")
             (when write (list :writeToken (niwa-collaboration--base64url write)))
             (when owner (list :ownerToken (niwa-collaboration--base64url owner)))))))

(defun niwa-collaboration-invitation-test--secret (link)
  "Return the decoded secret in LINK's fragment."
  (niwa-collaboration--base64url-decode
   (cadr (split-string (cadr (split-string link "#")) "\\."))))


;;
;;; Store

(niwa-deftest niwa-collaboration-invitation-create
  (:doc "stores before linking, attaches to its lobby, and survives a reload")
  (niwa-collaboration-invitation-test--with-host
    (pcase-let ((`(,id . ,link) (niwa-collaboration-invitation-create
                                 :scope 'workspace :root ws-a :tier 'full :label "Ann")))
      ;; A full link carries the key and write token, never the owner token.
      (should (string-prefix-p "https://relay.example/#" link))
      (should (= 48 (length (niwa-collaboration-invitation-test--secret link))))
      (should (equal (list id) (niwa-collaboration-invitation-test--sub-urls lobby-a)))
      (should-not (niwa-collaboration-invitation-test--sub-urls lobby-b))
      (should (equal #o600 (file-modes (niwa-collaboration-invitation--path))))
      ;; The stored record yields the same link in a fresh Emacs.
      (setq niwa-collaboration-invitation--cache nil)
      (should (equal link (niwa-collaboration-invitation-link id)))
      (should (equal link (niwa-collaboration-invitation-link id 'owner)))
      (should (equal (list id) (mapcar (lambda (row) (plist-get row :id))
                                       (niwa-collaboration-invitation-list
                                        :scope 'workspace :root root-a))))
      (let ((row (aref (niwa-collaboration-invitation-list) 0)))
        (should (equal "Ann" (plist-get row :label)))
        (should (equal "full" (plist-get row :tier)))
        (should-not (plist-member row :key)))
      ;; Its guest is admitted at the invitation's tier, through its own tokens.
      (let* ((peer (+ (ash 1 32) 4))
             (guest (niwa-collaboration-invitation-test--hello lobby-a peer link)))
        (should (plist-get guest :writable))
        (should-not (plist-get guest :owner))
        (should (equal id (plist-get guest :invitation))))
      ;; The lobby's own write token proves nothing on the invitation's room.
      (let ((guest (niwa-collaboration--admit-hello
                    lobby-a (+ (ash 1 32) 5)
                    (list :t "hello" :proto niwa-collaboration--protocol-version
                          :writeToken (niwa-collaboration--base64url (make-string 16 ?w))))))
        (should-not (plist-get guest :writable))))))

(niwa-deftest niwa-collaboration-invitation-revoke
  (:doc "ends derived access everywhere it reached and keeps independent invitations")
  (niwa-collaboration-invitation-test--with-host
    (setq published (list root-a))
    (setq niwa-collaboration-host--room host-room)
    (let* ((host-invite (car (niwa-collaboration-invitation-create
                              :scope 'host :tier 'owner :label "Co-admin")))
           (guest (list :name "Co" :writable t :owner t :invitation host-invite))
           (lobby-link (niwa-collaboration-invitation-open-workspace host-room guest ws-a))
           (derived (plist-get (car (seq-filter (lambda (r) (plist-get r :parent))
                                               (niwa-collaboration-invitation--load)))
                               :id))
           (lobby-peer (+ (ash 1 32) 2))
           (lobby-guest (niwa-collaboration-invitation-test--hello lobby-a lobby-peer lobby-link))
           (buffer (generate-new-buffer " *invite-session*"))
           (session (niwa-session--create :workspace ws-a))
           (queued (list :guest-role 'owner :guest-room "session" :guest-invitation derived))
           (session-room (niwa-collaboration-invitation-test--room
                          "session" :room-id "session" :session session)))
      (unwind-protect
          (progn
            (puthash buffer session-room niwa-collaboration--rooms)
            (should (equal (list host-invite) (niwa-collaboration-invitation-test--sub-urls host-room)))
            (should (equal derived (plist-get lobby-guest :invitation)))
            (should (plist-get lobby-guest :owner))
            ;; Its owner invites someone else to the workspace, independently.
            (let ((issued (car (niwa-collaboration-invitation-create
                                :scope 'workspace :root ws-a :tier 'view
                                :issuer derived))))
              ;; Opening a session hands it a link of its own to that room.
              (should (stringp (niwa-collaboration--guest-link session-room lobby-guest)))
              (should-not (equal "host-owner" (niwa-collaboration--guest-link session-room lobby-guest)))
              (should (equal (list derived) (niwa-collaboration-invitation-test--sub-urls session-room)))
              ;; Its relay peer joins the lobby's sub, so its departure is visible.
              (let ((sub (plist-get (cdr (assq 1 (plist-get (plist-get lobby-a :transport) :subs)))
                                    :transport)))
                (funcall (plist-get sub :on-control) 'peer-joined 2))
              (setq niwa-collaboration-invitation-test--sent nil
                    niwa-collaboration-invitation-test--controls nil)
              (should (niwa-pending-inputs--room-admitted-p queued session buffer))
              (should (niwa-collaboration-invitation-revoke host-invite))
              (should-not (niwa-pending-inputs--room-admitted-p queued session buffer))
              (should (niwa-pending-inputs--room-admitted-p
                       '(:guest-role owner :guest-room "session") session buffer))
              (should-not (niwa-collaboration-invitation--find host-invite))
              (should-not (niwa-collaboration-invitation--find derived))
              (should (niwa-collaboration-invitation--find issued))
              (should-not (niwa-collaboration-invitation-test--sub-urls host-room))
              (should-not (niwa-collaboration-invitation-test--sub-urls session-room))
              (should (equal (list issued) (niwa-collaboration-invitation-test--sub-urls lobby-a)))
              ;; Each closed room heard why, and the lobby lost the guest.
              (should (= 3 (cl-count '(:t "bye" :reason "revoked")
                                     niwa-collaboration-invitation-test--sent
                                     :key #'caddr :test #'equal)))
              (should (member (cons 'peer-left lobby-peer) niwa-collaboration-invitation-test--controls))
              ;; No primary connection was told anything.
              (should-not (cl-find-if (lambda (entry) (member (car entry) '("lobby-a" "host" "session")))
                                      niwa-collaboration-invitation-test--sent))
              (should-not (niwa-collaboration-invitation-revoke host-invite))))
        (kill-buffer buffer)))))


;;
;;; Authority

(niwa-deftest niwa-collaboration-host-authority-p
  (:doc "grants host administration to the host and its owner invitations, never upward")
  (niwa-collaboration-invitation-test--with-host
    (setq published (list root-a))
    (let* ((owner (list :writable t :owner t))
           (host-owner (car (niwa-collaboration-invitation-create :scope 'host :tier 'owner)))
           (host-full (car (niwa-collaboration-invitation-create :scope 'host :tier 'full)))
           (workspace-owner (car (niwa-collaboration-invitation-create
                                  :scope 'workspace :root ws-a :tier 'owner)))
           (from-host (plist-get (niwa-collaboration-invitation--derive "host" root-a 'owner) :id))
           (from-co-admin (plist-get (niwa-collaboration-invitation--derive
                                      (niwa-collaboration-invitation--find host-owner) root-b 'owner)
                                     :id))
           (as (lambda (id) (append owner (list :invitation id)))))
      (should (niwa-collaboration-host-authority-p host-room owner))
      (should-not (niwa-collaboration-host-authority-p host-room '(:writable t)))
      ;; An enrolled host never promotes a lobby's or session's own owner.
      (should-not (niwa-collaboration-host-authority-p lobby-a owner))
      (should (niwa-collaboration-host-authority-p host-room (funcall as host-owner)))
      (should-not (niwa-collaboration-host-authority-p host-room (funcall as host-full)))
      (should-not (niwa-collaboration-host-authority-p lobby-a (funcall as workspace-owner)))
      (should (niwa-collaboration-host-authority-p lobby-a (funcall as from-host)))
      (should (niwa-collaboration-host-authority-p lobby-b (funcall as from-co-admin)))
      (should (niwa-collaboration-invitation-derived-owner-p lobby-a (funcall as from-host)))
      (should-not (niwa-collaboration-invitation-derived-owner-p lobby-b (funcall as from-host)))
      (should-not (niwa-collaboration-invitation-derived-owner-p lobby-a (funcall as workspace-owner)))
      (should-not (niwa-collaboration-invitation-derived-owner-p lobby-a owner))
      ;; Revoking the co-admin removes what derived from it at once.
      (niwa-collaboration-invitation-revoke host-owner)
      (should-not (niwa-collaboration-host-authority-p lobby-b (funcall as from-co-admin)))
      ;; Without an enrolled host, owner links keep their authority; invitations never gain it.
      (setq enabled nil)
      (should (niwa-collaboration-host-authority-p lobby-a owner))
      (should-not (niwa-collaboration-host-authority-p lobby-a (funcall as workspace-owner)))
      (should (niwa-collaboration-invitation-valid-p workspace-owner 'owner root-a))
      (should-not (niwa-collaboration-invitation-valid-p workspace-owner 'owner root-b)))))

(niwa-deftest niwa-collaboration-invitation-room-link
  (:doc "reaches only rooms inside the invitation's scope, at most its tier")
  (niwa-collaboration-invitation-test--with-host
    (let* ((view (car (niwa-collaboration-invitation-create
                       :scope 'workspace :root ws-a :tier 'view)))
           (guest (list :writable t :owner t :invitation view)))
      ;; An owner guest of a view invitation is still handed a view link.
      (should (= 32 (length (niwa-collaboration-invitation-test--secret
                             (niwa-collaboration-invitation-room-link lobby-a guest)))))
      (should-error (niwa-collaboration-invitation-room-link lobby-b guest) :type 'user-error)
      (should-error (niwa-collaboration-invitation-room-link host-room guest) :type 'user-error)
      (should-error (niwa-collaboration-invitation-room-link
                     (niwa-collaboration-invitation-test--room "artifact" :workspace ws-a) guest)
                    :type 'user-error)
      (niwa-collaboration-invitation-revoke view)
      (should-error (niwa-collaboration-invitation-room-link lobby-a guest) :type 'user-error))))

(niwa-deftest niwa-collaboration--farewell
  (:doc "a workspace invitation cannot follow a move across roots or block a local owner")
  (niwa-collaboration-invitation-test--with-host
    (let* ((id (car (niwa-collaboration-invitation-create
                     :scope 'workspace :root ws-a :tier 'view)))
           (target (list :room-id "relay" :browser '(:link-owner "local-owner")
                         :session (niwa-session--create :workspace ws-b :name "next")))
           (room (niwa-collaboration-invitation-test--room "source" :successor target))
           (guests (plist-get room :guests)))
      (puthash 1 (list :invitation id) guests)
      (puthash 2 '(:local t :owner t) guests)
      (setq niwa-collaboration-invitation-test--sent nil)
      (niwa-collaboration--farewell room 'handoff)
      (let ((sent niwa-collaboration-invitation-test--sent))
        (should (equal '(:t "bye" :reason "handoff-failed")
                       (caddr (cl-find 1 sent :key #'cadr))))
        (should (equal '(:t "bye" :reason "handoff" :name "next" :link "local-owner")
                       (caddr (cl-find 2 sent :key #'cadr))))))))

(niwa-deftest niwa-collaboration-invitation-unshare
  (:doc "ends published access only; host-administration and direct access remain")
  (niwa-collaboration-invitation-test--with-host
    (setq published (list root-a))
    (setq niwa-collaboration-host--room host-room)
    (let* ((viewer (car (niwa-collaboration-invitation-create :scope 'host :tier 'full)))
           (co-admin (car (niwa-collaboration-invitation-create :scope 'host :tier 'owner)))
           (direct (car (niwa-collaboration-invitation-create :scope 'workspace :root ws-a :tier 'full)))
           (open (lambda (id tier)
                   (niwa-collaboration-invitation-open-workspace
                    host-room (list :writable t :owner (eq tier 'owner) :invitation id) ws-a)
                   (plist-get (seq-find (lambda (r) (equal id (plist-get r :parent)))
                                        (niwa-collaboration-invitation--load))
                              :id)))
           (from-viewer (funcall open viewer 'full))
           (from-co-admin (funcall open co-admin 'owner)))
      (niwa-collaboration-invitation-open-workspace host-room '(:writable t :owner t) ws-a)
      (setq published nil)
      ;; An unpublished workspace is closed to a host guest without administration.
      (should-error (niwa-collaboration-invitation-open-workspace
                     host-room (list :writable t :invitation viewer) ws-b)
                    :type 'user-error)
      (niwa-collaboration-invitation-unshare ws-a)
      (should-not (niwa-collaboration-invitation--find from-viewer))
      (should (niwa-collaboration-invitation--find from-co-admin))
      (should (niwa-collaboration-invitation--find direct))
      (should (seq-find (lambda (r) (equal "host" (plist-get r :parent)))
                        (niwa-collaboration-invitation--load)))
      (niwa-collaboration-invitation-forget-workspace ws-a)
      (should-not (niwa-collaboration-invitation-records 'workspace root-a))
      (should (niwa-collaboration-invitation--find viewer)))))

(niwa-deftest niwa-collaboration-invitation-handle-action
  (:doc "pins lobby invitations to the workspace and never reaches upward")
  (niwa-collaboration-invitation-test--with-host
    (setq niwa-collaboration-host--room host-room)
    (let* ((scoped (car (niwa-collaboration-invitation-create
                         :scope 'workspace :root ws-a :tier 'full)))
           (host-invite (car (niwa-collaboration-invitation-create :scope 'host :tier 'owner)))
           (act (lambda (room guest frame)
                  (puthash 9 guest (plist-get room :guests))
                  (setq niwa-collaboration-invitation-test--sent nil)
                  (niwa-collaboration-invitation-handle-action
                   room 9 (append (list :t "invitation-action" :reqId 1) frame))
                  (nth 2 (car niwa-collaboration-invitation-test--sent)))))
      ;; A full guest is no owner and manages nothing.
      (should (eq :json-false (plist-get (funcall act lobby-a (list :writable t :invitation scoped)
                                                  '(:action "create" :tier "view"))
                                         :ok)))
      (let* ((owner (list :writable t :owner t :invitation scoped))
             (reply (funcall act lobby-a owner
                             '(:action "create" :tier "full" :scope "host" :label "Kai"))))
        ;; The lobby pins the scope whatever the frame says.
        (should (eq t (plist-get reply :ok)))
        (should (stringp (plist-get reply :link)))
        (let ((record (niwa-collaboration-invitation--find (plist-get reply :id))))
          (should (eq 'workspace (plist-get record :scope)))
          (should (equal root-a (plist-get record :root)))
          (should (equal scoped (plist-get record :issuer))))
        ;; Host invitations and other workspaces' are out of a lobby's reach.
        (should (eq :json-false (plist-get (funcall act lobby-a owner
                                                    (list :action "revoke" :id host-invite))
                                           :ok)))
        (should (niwa-collaboration-invitation--find host-invite))
        (should (eq :json-false (plist-get (funcall act host-room owner
                                                    '(:action "create" :tier "view" :scope "host"))
                                           :ok))))
      ;; Nobody grants more than their own access.
      (let ((reply (funcall act lobby-a (list :writable t :owner nil :invitation scoped)
                            '(:action "create" :tier "owner"))))
        (should (eq :json-false (plist-get reply :ok))))
      ;; The host owner manages host invitations from the host room.
      (let ((reply (funcall act host-room '(:writable t :owner t)
                            (list :action "revoke" :id host-invite))))
        (should (eq t (plist-get reply :ok)))
        (should-not (niwa-collaboration-invitation--find host-invite))))))

(niwa-deftest niwa-collaboration-invitation-copy-and-replace
  (:doc "recopies for owners only and replaces by revoking then recreating at the same scope and tier")
  (niwa-collaboration-invitation-test--with-host
    (setq niwa-collaboration-host--room host-room)
    (let* ((old (car (niwa-collaboration-invitation-create
                      :scope 'host :tier 'full :label "Kai")))
           (other (car (niwa-collaboration-invitation-create :scope 'host :tier 'view)))
           (direct (car (niwa-collaboration-invitation-create
                         :scope 'workspace :root ws-a :tier 'view)))
           (act (lambda (room guest frame)
                  (puthash 9 guest (plist-get room :guests))
                  (setq niwa-collaboration-invitation-test--sent nil)
                  (niwa-collaboration-invitation-handle-action
                   room 9 (append (list :t "invitation-action" :reqId 1) frame))
                  (nth 2 (car niwa-collaboration-invitation-test--sent)))))
      ;; Only an owner gets a link back, and only to the peer that asked.
      (should (eq :json-false (plist-get (funcall act host-room '(:writable t)
                                                  (list :action "copy" :id old))
                                         :ok)))
      (should (eq :json-false (plist-get (funcall act lobby-a '(:writable t :owner t)
                                                  (list :action "copy" :id old))
                                         :ok)))
      ;; Another connected owner receives nothing.
      (puthash 8 '(:writable t :owner t) (plist-get host-room :guests))
      (let ((reply (funcall act host-room '(:writable t :owner t) (list :action "copy" :id old))))
        (should (equal (niwa-collaboration-invitation-link old) (plist-get reply :link)))
        (should (equal '(9) (delete-dups (mapcar #'cadr niwa-collaboration-invitation-test--sent)))))
      ;; An owner cannot replace the invitation it is connected through: its
      ;; transport would close before the new link arrived.
      (let* ((co (car (niwa-collaboration-invitation-create :scope 'host :tier 'owner :label "Co")))
             (reply (funcall act host-room (list :writable t :owner t :invitation co)
                             (list :action "replace" :id co))))
        (should (eq :json-false (plist-get reply :ok)))
        (should (string-match-p "another owner can replace" (plist-get reply :message)))
        (should (niwa-collaboration-invitation--find co))
        ;; The host owner's own link, another connection, can.
        (should (eq t (plist-get (funcall act host-room '(:writable t :owner t)
                                          (list :action "replace" :id co))
                                 :ok))))
      ;; A refused replacement changes nothing.
      (should (eq :json-false (plist-get (funcall act host-room '(:writable t)
                                                  (list :action "replace" :id old))
                                         :ok)))
      (should (niwa-collaboration-invitation--find old))
      (let* ((old-link (niwa-collaboration-invitation-link old))
             (reply (funcall act host-room '(:writable t :owner t)
                             (list :action "replace" :id old)))
             (new (niwa-collaboration-invitation--find (plist-get reply :id))))
        (should (eq t (plist-get reply :ok)))
        (should-not (equal old-link (plist-get reply :link)))
        (should-not (niwa-collaboration-invitation--find old))
        (should-not (member old (niwa-collaboration-invitation-test--sub-urls host-room)))
        (should (member (plist-get new :id) (niwa-collaboration-invitation-test--sub-urls host-room)))
        (should (equal '(host full "Kai") (list (plist-get new :scope) (plist-get new :tier)
                                                (plist-get new :label))))
        ;; Independent grants keep working.
        (should (niwa-collaboration-invitation--find other))
        (should (niwa-collaboration-invitation--find direct))))))


;;
;;; Grants to one session or one artifact

(defmacro niwa-collaboration-invitation-test--with-session (&rest body)
  "Run BODY with a shared session `room' and a `sibling' in workspace A.
`act' runs an invitation FRAME as GUEST of a room and returns the reply."
  (declare (indent 0))
  `(niwa-collaboration-invitation-test--with-host
     (let* ((session (niwa-session--create :workspace ws-a))
            (room (niwa-collaboration-invitation-test--room
                   "session" :room-id "sess-1" :session session))
            (sibling (niwa-collaboration-invitation-test--room
                      "sibling" :room-id "sess-2"
                      :session (niwa-session--create :workspace ws-a)))
            (act (lambda (room guest frame)
                   (puthash 9 guest (plist-get room :guests))
                   (setq niwa-collaboration-invitation-test--sent nil)
                   (niwa-collaboration-invitation-handle-action
                    room 9 (append (list :t "invitation-action" :reqId 1) frame))
                   (nth 2 (car niwa-collaboration-invitation-test--sent)))))
       (ignore sibling act)
       ;; Rooms are registered by their data buffer; a symbol stands in.
       (puthash 'session room niwa-collaboration--rooms)
       ,@body)))

(niwa-deftest niwa-collaboration-invitation-session-peers
  (:doc "lets a session owner invite and revoke peers of that session only, links to the asker alone")
  (niwa-collaboration-invitation-test--with-session
    (let* ((anna-id (car (niwa-collaboration-invitation-create
                          :scope 'session :room room :tier 'owner :label "Anna")))
           (anna-record (niwa-collaboration-invitation--find anna-id))
           (anna (list :writable t :owner t :invitation anna-id))
           (workspace-owner (car (niwa-collaboration-invitation-create
                                  :scope 'workspace :root ws-a :tier 'owner :label "Ws")))
           (reply (funcall act room anna '(:action "create" :scope "session"
                                            :tier "owner" :label "Peter")))
           (peter-id (plist-get reply :id))
           (peter (list :writable t :owner t :invitation peter-id)))
      ;; A direct grant has its own relay room, is bound to the share and is not derived.
      (should (equal "sess-1" (plist-get anna-record :target)))
      (should-not (plist-get anna-record :parent))
      (should (equal anna-id (plist-get (niwa-collaboration-invitation--find peter-id) :issuer)))
      (should-not (string-match-p "sess-1" (plist-get reply :link)))
      (should (equal (list anna-id peter-id)
                     (niwa-collaboration-invitation-test--sub-urls room)))
      ;; Session grants live in the cache only: the store holds the workspace grant alone.
      (should (equal (list workspace-owner)
                     (mapcar (lambda (record) (plist-get record :id))
                             (niwa--read-data-file (niwa-collaboration-invitation--path)))))
      ;; Listing carries no link, and only this session's grants.
      (let ((rows (plist-get (funcall act room peter '(:action "list" :scope "session"))
                             :invitations)))
        (should (equal (sort (list anna-id peter-id) #'string<)
                       (sort (mapcar (lambda (row) (plist-get row :id)) rows) #'string<)))
        (should-not (cl-some (lambda (row) (plist-member row :link)) rows)))
      ;; Peter cannot reach the workspace grant, nor create above his tier.
      (should (eq :json-false (plist-get (funcall act room peter
                                                  (list :action "revoke" :id workspace-owner))
                                         :ok)))
      (should (niwa-collaboration-invitation--find workspace-owner))
      ;; Self-replacement is refused; another owner may replace.
      (should (eq :json-false (plist-get (funcall act room peter
                                                  (list :action "replace" :id peter-id))
                                         :ok)))
      (let ((replaced (funcall act room anna (list :action "replace" :id peter-id))))
        (should (eq t (plist-get replaced :ok)))
        (should (equal '(session owner "Peter")
                       (let ((new (niwa-collaboration-invitation--find (plist-get replaced :id))))
                         (list (plist-get new :scope) (plist-get new :tier) (plist-get new :label)))))
        (setq peter-id (plist-get replaced :id)
              peter (list :writable t :owner t :invitation peter-id)))
      ;; Revoking Anna leaves Peter; Peter's revocation of Anna is a direct one.
      (should (eq t (plist-get (funcall act room peter (list :action "revoke" :id anna-id)) :ok)))
      (should-not (niwa-collaboration-invitation--find anna-id))
      (should (niwa-collaboration-invitation--find peter-id))
      ;; A view peer manages nothing; nothing else of the room leaks into the grants.
      (let ((view (car (niwa-collaboration-invitation-create
                        :scope 'session :room room :tier 'view :label "Vi"))))
        (should (eq :json-false
                    (plist-get (funcall act room (list :writable nil :invitation view)
                                        '(:action "create" :scope "session" :tier "view"))
                               :ok)))
        ;; Another session of the same workspace has none of them.
        (should-not (niwa-collaboration-invitation-share-list sibling))
        (should (eq :json-false
                    (plist-get (funcall act sibling peter '(:action "list" :scope "session"))
                               :ok)))))))

(niwa-deftest niwa-collaboration-invitation-session-bound
  (:doc "reaches no sibling, lobby, host or successor and ends with its share")
  (niwa-collaboration-invitation-test--with-session
    (let* ((id (car (niwa-collaboration-invitation-create
                     :scope 'session :room room :tier 'owner :label "Peter")))
           (link (niwa-collaboration-invitation-link id))
           (peter (niwa-collaboration-invitation-test--hello room (+ (ash 1 32) 3) link))
           (full-id (car (niwa-collaboration-invitation-create
                          :scope 'session :room room :tier 'full)))
           (full (niwa-collaboration-invitation-test--hello
                  room (+ (ash 2 32) 3) (niwa-collaboration-invitation-link full-id)))
           (plain (niwa-collaboration-invitation-test--hello
                   room 5 (concat "https://relay.example/#r."
                                  (niwa-collaboration--base64url
                                   (concat (make-string 32 ?k) (make-string 16 ?w)
                                           (make-string 16 ?o)))))))
      ;; Admitted at the grant's tier, owner only at owner.
      (should (plist-get peter :owner))
      (should (and (plist-get full :writable) (not (plist-get full :owner))))
      (should (niwa-collaboration--session-bound-p peter))
      (should-not (niwa-collaboration--session-bound-p plain))
      ;; Its own link works in its own room; every other room refuses it.
      (should (stringp (niwa-collaboration--guest-link room peter)))
      (dolist (other (list sibling lobby-a lobby-b host-room))
        (should-error (niwa-collaboration--guest-link other peter) :type 'user-error))
      ;; The lobby is neither announced nor linked to it; an unbound owner gets it.
      (should (eq :json-false (niwa-collaboration--lobby-field room peter)))
      (should (stringp (niwa-collaboration--lobby-field room (list :owner t :writable t))))
      ;; Leaving the room is refused before any handler runs.
      (puthash 3 peter (plist-get room :guests))
      (dolist (type '("open-session" "new-session" "fork"))
        (setq niwa-collaboration-invitation-test--sent nil)
        (niwa-collaboration--dispatch-frame room 3 (list :t type :reqId 7))
        (let ((frame (nth 2 (car niwa-collaboration-invitation-test--sent))))
          (should (equal (if (equal type "open-session") type "new-session") (plist-get frame :t)))
          (should (eq :json-false (plist-get frame :ok)))))
      (should-error (niwa-collaboration--store-action
                     room peter '(:action "sharing" :id "board" :operation "share")))
      (should-error (niwa-collaboration--store-action
                     room peter '(:action "conversation" :id "board")))
      ;; A handoff says goodbye plainly; an ordinary guest is told where the work went.
      (plist-put room :successor (list :link-owner "successor-owner"
                                       :session (niwa-session--create :workspace ws-a)))
      (puthash (+ (ash 1 32) 3) peter (plist-get room :guests))
      (puthash 5 plain (plist-get room :guests))
      (setq niwa-collaboration-invitation-test--sent nil)
      (niwa-collaboration--farewell room 'handoff)
      (let ((byes (mapcar #'caddr niwa-collaboration-invitation-test--sent)))
        (should (cl-find-if (lambda (frame) (equal "successor-owner" (plist-get frame :link))) byes))
        (should (cl-find-if (lambda (frame) (and (equal "bye" (plist-get frame :t))
                                                 (not (plist-member frame :link))))
                            byes)))
      ;; Ending the share ends the grants and closes their relay rooms.
      (setq niwa-collaboration-invitation-test--sent nil)
      (niwa-collaboration-invitation-session-ended room)
      (should-not (niwa-collaboration-invitation-records 'session))
      (should-not (niwa-collaboration-invitation-test--sub-urls room))
      (should (cl-find '(:t "bye" :reason "revoked") niwa-collaboration-invitation-test--sent
                       :key #'caddr :test #'equal)))))

(niwa-deftest niwa-collaboration-invitation-session-bound-store
  (:doc "keeps a one-session grant out of the workspace artifact store, and fails closed")
  (niwa-collaboration-invitation-test--with-session
    (let* ((id (car (niwa-collaboration-invitation-create
                     :scope 'session :room room :tier 'full :label "Peter")))
           (peter (niwa-collaboration-invitation-test--hello
                   room (+ (ash 1 32) 3) (niwa-collaboration-invitation-link id)))
           reached)
      (cl-letf (((symbol-function 'niwa-artifact-store-id-p) (lambda (_) t))
                ((symbol-function 'niwa-artifact-store-meta) (lambda (&rest _) '(:kind html)))
                ((symbol-function 'niwa-artifact-store-versions)
                 (lambda (&rest _) (push 'versions reached) nil))
                ((symbol-function 'niwa-collaboration--store-read) #'ignore)
                ((symbol-function 'niwa-artifact-store-delete)
                 (lambda (&rest _) (push 'delete reached))))
        (dolist (action '("versions" "delete" "duplicate" "restore" "attach" "create"
                          "conversation" "sharing"))
          (should-error (niwa-collaboration--store-action
                         room peter (list :action action :id "other-sessions-artifact"))
                        :type 'user-error))
        ;; The frames that reach the store by identity are refused too.
        (puthash 3 peter (plist-get room :guests))
        (setq niwa-collaboration-invitation-test--sent nil)
        (dolist (frame '((:t "store-list" :reqId 1)
                         (:t "artifact-get" :reqId 2 :id "artifact:other")
                         (:t "artifact-delete" :reqId 3 :id "artifact:other")))
          (niwa-collaboration--dispatch-frame room 3 frame))
        (should-not reached)
        (should-not (cl-find "store-artifacts" niwa-collaboration-invitation-test--sent
                             :key (lambda (sent) (plist-get (nth 2 sent) :t)) :test #'equal)))
      ;; The listing broadcast skips it, titles included; others still receive it.
      (let ((plain (list :writable t)))
        (puthash 5 plain (plist-get room :guests))
        (setq niwa-collaboration-invitation-test--sent nil)
        (niwa-collaboration--broadcast-unbound room '(:t "store-artifacts" :artifacts []))
        (should (equal '(5) (mapcar #'cadr niwa-collaboration-invitation-test--sent)))
        (clrhash (plist-get room :guests))
        (puthash 5 plain (plist-get room :guests))
        (setq niwa-collaboration-invitation-test--sent nil)
        (niwa-collaboration--broadcast-unbound room '(:t "store-artifacts" :artifacts []))
        ;; Without a bound guest it is the ordinary room-wide broadcast.
        (should (and niwa-collaboration-invitation-test--sent
                     (cl-every #'zerop (mapcar #'cadr niwa-collaboration-invitation-test--sent)))))
      ;; A guest whose grant is gone is bound too; one with none is a primary guest.
      (should (niwa-collaboration--session-bound-p (list :invitation "i-gone-already")))
      (should-not (niwa-collaboration--session-bound-p (list :owner t :writable t))))))

(niwa-deftest niwa-collaboration-invitation-session-bound-discussions
  (:doc "sends a one-session guest only discussions on cards of its own session")
  (niwa-collaboration-invitation-test--with-session
    (let* ((id (car (niwa-collaboration-invitation-create
                     :scope 'session :room room :tier 'full :label "Peter")))
           (peter (niwa-collaboration-invitation-test--hello
                   room (+ (ash 1 32) 3) (niwa-collaboration-invitation-link id)))
           (public [(:text "secret review note")])
           (discussed
            (lambda (item)
              (setq niwa-collaboration-invitation-test--sent nil)
              (niwa-collaboration-discussions--publish "ws" item public)
              (mapcar #'cadr (cl-remove-if-not
                              (lambda (sent)
                                (equal "discussions" (plist-get (nth 2 sent) :t)))
                              niwa-collaboration-invitation-test--sent)))))
      (puthash 3 peter (plist-get room :guests))
      (puthash 5 (list :writable t) (plist-get room :guests))
      (cl-letf (((symbol-function 'niwa-collaboration--workspace-rooms)
                 (lambda (_workspace) (list room)))
                ((symbol-function 'niwa-artifact-store-id-p) (lambda (_) t))
                ((symbol-function 'niwa-artifact-store-meta)
                 (lambda (&rest _) '(:kind html :file "index.html")))
                ((symbol-function 'niwa-artifact-store-primary-path)
                 (lambda (_w store _m) (concat "/tmp/" store "/index.html")))
                ((symbol-function 'file-exists-p) (lambda (_) t)))
        ;; Another artifact's discussions reach the primary guest alone.
        (should (equal '(5) (funcall discussed "artifact:other-sessions-artifact")))
        ;; A card published in the session brings its own along.
        (plist-put peter :agent-artifacts
                   (list (list :id "card-1" :artifact "mine/index.html")))
        (should (equal '(5) (funcall discussed "artifact:other-sessions-artifact")))
        (should (member 3 (funcall discussed "artifact:mine")))
        ;; A card of another file under the artifact does not qualify.
        (plist-put peter :agent-artifacts
                   (list (list :id "card-2" :artifact "mine/other.html")))
        (should (equal '(5) (funcall discussed "artifact:mine")))))))

(niwa-deftest niwa-collaboration-invitation-session-bound-card-discussion
  (:doc "lets a one-session guest discuss a card of its session, and nothing else")
  (niwa-collaboration-invitation-test--with-session
    (let* ((id (car (niwa-collaboration-invitation-create
                     :scope 'session :room room :tier 'full :label "Peter")))
           (peter (niwa-collaboration-invitation-test--hello
                   room (+ (ash 1 32) 3) (niwa-collaboration-invitation-link id)))
           (card (list :id "card-1" :artifact "mine/index.html" :store "mine")))
      (plist-put peter :agent-artifacts (list card))
      (cl-letf (((symbol-function 'niwa-collaboration--room-workspace) (lambda (_) "ws"))
                ((symbol-function 'niwa-artifact-store-id-p) (lambda (_) t))
                ((symbol-function 'niwa-artifact-store-meta)
                 (lambda (&rest _) '(:kind html :file "index.html")))
                ((symbol-function 'niwa-artifact-store-primary-path)
                 (lambda (_w store _m) (concat "/tmp/" store "/index.html")))
                ((symbol-function 'file-exists-p) (lambda (_) t)))
        (let ((item (niwa-collaboration-discussions--item room peter "card-1")))
          (should (equal "mine" (plist-get item :store))))
        ;; A store id, or a file other than the main one, stays refused.
        (should-error (niwa-collaboration-discussions--item room peter "artifact:mine"))
        (plist-put peter :agent-artifacts
                   (list (list :id "card-2" :artifact "mine/other.html" :store "mine")))
        (should-error (niwa-collaboration-discussions--item room peter "card-2"))))))

(niwa-deftest niwa-collaboration-invitation-issuer-label
  (:doc "names the issuer in each row, which outlives the issuer's revocation")
  (niwa-collaboration-invitation-test--with-session
    (let* ((anna-id (car (niwa-collaboration-invitation-create
                          :scope 'session :room room :tier 'owner :label "Anna")))
           (anna (list :writable t :owner t :invitation anna-id))
           (kai (plist-get (funcall act room anna '(:action "create" :scope "session"
                                                     :tier "view" :label "Kai"))
                           :id)))
      (let ((rows (niwa-collaboration-invitation-share-list room)))
        (should (equal "Anna" (plist-get (seq-find (lambda (row) (equal kai (plist-get row :id)))
                                                   rows)
                                         :issuerLabel)))
        (should-not (plist-member (seq-find (lambda (row) (equal anna-id (plist-get row :id)))
                                            rows)
                                  :issuerLabel)))
      (niwa-collaboration-invitation-revoke anna-id)
      (should (equal "Anna" (plist-get (car (niwa-collaboration-invitation-share-list room))
                                       :issuerLabel))))))

(niwa-deftest niwa-collaboration-invitation-session-queue
  (:doc "keeps queued input only while its exact live share and tier hold")
  (niwa-collaboration-invitation-test--with-session
    (let* ((id (car (niwa-collaboration-invitation-create
                     :scope 'session :room room :tier 'full :label "Kai")))
           (buffer (generate-new-buffer " *invite-queue*"))
           (entry (list :guest-role 'full :guest-room "sess-1" :guest-invitation id)))
      (unwind-protect
          (progn
            (puthash buffer room niwa-collaboration--rooms)
            (should (niwa-pending-inputs--room-admitted-p entry (plist-get room :session) buffer))
            ;; A weaker grant cannot carry owner input.
            (should-not (niwa-pending-inputs--room-admitted-p
                         (plist-put (copy-sequence entry) :guest-role 'owner)
                         (plist-get room :session) buffer))
            ;; A re-shared session has a new relay room: the old grant is not its.
            (plist-put room :room-id "sess-3")
            (should-not (niwa-pending-inputs--room-admitted-p
                         (plist-put (copy-sequence entry) :guest-room "sess-3")
                         (plist-get room :session) buffer))
            (plist-put room :room-id "sess-1")
            (niwa-collaboration-invitation-revoke id)
            (should-not (niwa-pending-inputs--room-admitted-p entry (plist-get room :session) buffer)))
        (kill-buffer buffer)))))

(niwa-deftest niwa-collaboration-invitation-artifact-grants
  (:doc "stores artifact grants without an owner token, caps them at edit, and spares them on rotate")
  (niwa-collaboration-invitation-test--with-host
    (cl-letf (((symbol-function 'niwa-artifact-store-meta) ; the artifact exists
               (lambda (&rest _) '(:kind whiteboard))))
    (let* ((niwa-collaboration-artifact-room--rooms (make-hash-table :test #'equal))
           (art (niwa-collaboration-invitation-test--room
                 "artifact-1" :room-kind 'artifact :workspace ws-a
                 :artifact "board" :room-id "art-1"))
           (view-id (car (niwa-collaboration-invitation-create
                          :scope 'artifact :room art :tier 'view :label "Ann")))
           (edit (niwa-collaboration-invitation-create
                  :scope 'artifact :room art :tier 'full :label "Eve"))
           (edit-id (car edit)))
      (should-error (niwa-collaboration-invitation-create
                     :scope 'artifact :room art :tier 'owner :label "Boss")
                    :type 'user-error)
      ;; View cannot edit; edit cannot own, even claiming a token.
      (let ((viewer (niwa-collaboration-invitation-test--hello
                     art (+ (ash 1 32) 4) (niwa-collaboration-invitation-link view-id)))
            (editor (niwa-collaboration--admit-hello
                     art (+ (ash 2 32) 4)
                     (list :t "hello" :proto niwa-collaboration--protocol-version
                           :writeToken (niwa-collaboration--base64url
                                        (substring (niwa-collaboration-invitation-test--secret
                                                    (cdr edit))
                                                   32 48))
                           :ownerToken (niwa-collaboration--base64url (make-string 16 ?o))))))
        (should-not (plist-get viewer :writable))
        (should (plist-get editor :writable))
        (should-not (plist-get editor :owner)))
      ;; Stored without an owner token, so a reload reproduces the same links.
      (let ((stored (niwa--read-data-file (niwa-collaboration-invitation--path))))
        (should (= 2 (length stored)))
        (should-not (cl-some (lambda (record) (plist-member record :owner-token)) stored)))
      (setq niwa-collaboration-invitation--cache nil)
      (should (equal (cdr edit) (niwa-collaboration-invitation-link edit-id)))
      ;; Neither workspace grants nor the rows of the host list include them.
      (should (zerop (length (niwa-collaboration-invitation-list))))
      ;; A rotated share keeps them, bound to its new relay room.
      (puthash (cons root-a "board") art niwa-collaboration-artifact-room--rooms)
      (let ((rotated (niwa-collaboration-invitation-test--room
                      "artifact-2" :room-kind 'artifact :workspace ws-a
                      :artifact "board" :room-id "art-2")))
        (puthash (cons root-a "board") rotated niwa-collaboration-artifact-room--rooms)
        (niwa-collaboration-invitation-attach-artifact rotated)
        (should-not (niwa-collaboration-invitation-test--sub-urls rotated))
        (should-error (niwa-collaboration--guest-link
                       rotated (list :invitation edit-id :writable t))
                      :type 'user-error)
        ;; Only grants of the share it replaces follow: one aimed elsewhere stays dormant.
        (niwa-collaboration-invitation-attach-artifact rotated "some-older-room")
        (should-not (niwa-collaboration-invitation-test--sub-urls rotated))
        (niwa-collaboration-invitation-attach-artifact rotated "art-1")
        (should (equal (sort (list view-id edit-id) #'string<)
                       (sort (copy-sequence (niwa-collaboration-invitation-test--sub-urls rotated))
                             #'string<)))
        (should (equal (cdr edit) (niwa-collaboration-invitation-link edit-id)))
        ;; Revoking or deleting the share ends them for good.
        (niwa-collaboration-invitation-forget-artifact ws-a "board")
        (should-not (niwa-collaboration-invitation-test--sub-urls rotated))
        (should-not (niwa--read-data-file (niwa-collaboration-invitation--path))))))))

(niwa-deftest niwa-collaboration-invitation-artifact-actions
  (:doc "lets an owner of a lobby manage the grants of a shared artifact, nobody else")
  (niwa-collaboration-invitation-test--with-host
    (let* ((niwa-collaboration-artifact-room--rooms (make-hash-table :test #'equal))
           (art (niwa-collaboration-invitation-test--room
                 "artifact-1" :room-kind 'artifact :workspace ws-a
                 :artifact "board" :room-id "art-1"))
           (owner (list :writable t :owner t))
           (act (lambda (room guest frame)
                  (puthash 9 guest (plist-get room :guests))
                  (setq niwa-collaboration-invitation-test--sent nil)
                  (niwa-collaboration-invitation-handle-action
                   room 9 (append (list :t "invitation-action" :reqId 1) frame))
                  (nth 2 (car niwa-collaboration-invitation-test--sent)))))
      (puthash (cons root-a "board") art niwa-collaboration-artifact-room--rooms)
      (cl-letf (((symbol-function 'niwa-collaboration-artifact-room--meta)
                 (lambda (_workspace _id) '(:kind whiteboard)))
                ((symbol-function 'niwa-collaboration-artifact-room--find)
                 (lambda (_root id) (and (equal id "board") art))))
        (let ((reply (funcall act lobby-a owner
                              '(:action "create" :scope "artifact" :artifact "board"
                                :tier "full" :label "Eve"))))
          (should (eq t (plist-get reply :ok)))
          (should (equal '(artifact full "board" "art-1")
                         (let ((record (niwa-collaboration-invitation--find (plist-get reply :id))))
                           (mapcar (lambda (key) (plist-get record key))
                                   '(:scope :tier :artifact :target)))))
          (should (equal (list (plist-get reply :id))
                         (niwa-collaboration-invitation-test--sub-urls art)))
          ;; The list names it without its link, to owners only.
          (should (= 1 (length (plist-get (funcall act lobby-a owner
                                                   '(:action "list" :scope "artifact" :artifact "board"))
                                          :invitations))))
          (should (eq :json-false (plist-get (funcall act lobby-a '(:writable t)
                                                      '(:action "list" :scope "artifact" :artifact "board"))
                                             :ok)))
          ;; No owner tier on an artifact, and no other artifact.
          (should (eq :json-false (plist-get (funcall act lobby-a owner
                                                      '(:action "create" :scope "artifact"
                                                        :artifact "board" :tier "owner"))
                                             :ok)))
          (should (eq :json-false (plist-get (funcall act lobby-a owner
                                                      '(:action "list" :scope "artifact"
                                                        :artifact "other"))
                                             :ok)))
          ;; The host room manages neither kind.
          (should (eq :json-false (plist-get (funcall act host-room owner
                                                      '(:action "list" :scope "artifact"
                                                        :artifact "board"))
                                             :ok)))
          (should (eq t (plist-get (funcall act lobby-a owner
                                            (list :action "revoke" :id (plist-get reply :id)))
                                   :ok)))
          (should-not (niwa-collaboration-invitation-test--sub-urls art)))))))

(provide 'test-niwa-collaboration-invitation)
;;; test-niwa-collaboration-invitation.el ends here
