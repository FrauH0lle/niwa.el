;;; niwa-collaboration-invitation.el --- Revocable invitations -*- lexical-binding: t; -*-

;;; Commentary:

;; Owns revocable invitations to the host lobby, to workspace lobbies, to
;; one live session and to one shared artifact, the access derived from
;; them, and the host authority they carry.
;;
;; Every link to a room carries that room's one sealed key, and the relay
;; cannot evict a peer, so a link once handed on cannot be withdrawn from
;; its room.  Each invitation therefore has relay rooms of its own,
;; attached to the rooms it reaches as sub-transports
;; (`niwa-collaboration--transport-add-sub').  Its guests share a room's
;; records and handlers but hold only the invitation's credentials, at
;; most its tier.  Revoking closes those sub-transports wherever they are
;; attached; direct links to the same rooms keep working.
;;
;; Records persist in `niwa-user-dir'/invitations.eld, readable only by
;; this user, before any link to them is returned.  A host or workspace
;; lobby attaches its records with their stored credentials, so their
;; links survive restarts.  A session room reached through such an
;; invitation gets fresh credentials per invitation the first time one of
;; its guests opens it, so revoking ends the sessions it reached as well.
;;
;; A direct grant to one session or one shared artifact is bound to the
;; relay room of that share (its `:target') and uses its own credentials.
;; Session grants live in the cache only and end with the share: its
;; stop, handoff or restart.  Artifact grants are stored, without an owner
;; token, and come back with the share; revoking or deleting the share
;; ends them, rotating its links spares them
;; (`niwa-collaboration-invitation-attach-artifact').  A grant never
;; reaches another room, and a session peer holding one manages only that
;; session's direct grants.
;;
;; A record's parent is the access it derives from, revoked with it: a
;; guest of the host lobby reaching a workspace gets a derived workspace
;; record of its parent, at most the parent's and the guest's tier.  The
;; parent "host" stands for the host lobby's own link.  The issuer only
;; records who created an invitation; an owner's invitation is
;; independent of the owner's own access and survives its revocation.
;;
;; Authority never flows upward.  An invitation reaches only its own
;; scope: a workspace record reaches that workspace's lobby and sessions,
;; and its owner manages only that workspace's direct invitations.  Host
;; administration -- provider sign-in, connections, every workspace --
;; belongs to the host lobby's owner, to host-scope owner invitations and
;; to the owner access derived from them; see
;; `niwa-collaboration-host-authority-p'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'niwa-collaboration)
(require 'niwa-utilities)
(require 'niwa-workspace)

;; `niwa-collaboration-guest'
(declare-function niwa-collaboration--guest-text "niwa-collaboration" (value))
(declare-function niwa-collaboration--request-id-p
                  "niwa-collaboration-guest" (value))
(declare-function niwa-collaboration--workspace-key
                  "niwa-collaboration-guest" (room))
(autoload 'niwa-collaboration--request-id-p "niwa-collaboration-guest")
(autoload 'niwa-collaboration--workspace-key "niwa-collaboration-guest")
(declare-function niwa-collaboration--room-workspace
                  "niwa-collaboration-guest" (room))
(autoload 'niwa-collaboration--room-workspace "niwa-collaboration-guest")

;; `niwa-collaboration-artifact-room'
(declare-function niwa-collaboration-artifact-room--find
                  "niwa-collaboration-artifact-room" (root id))
(declare-function niwa-collaboration-artifact-room--meta
                  "niwa-collaboration-artifact-room" (workspace id))

;; `niwa-collaboration-host'
(declare-function niwa-collaboration-host--resolve "niwa-collaboration-host" (id))
(declare-function niwa-collaboration-host-managed-p "niwa-collaboration-host" (workspace))
(declare-function niwa-collaboration-host-published-p "niwa-collaboration-host" (workspace))
(declare-function niwa-collaboration-host-refresh "niwa-collaboration-host" ())

;; `niwa-collaboration-lobby'
(declare-function niwa-collaboration-lobby--broadcast-listing
                  "niwa-collaboration-lobby" (lobby))
(declare-function niwa-collaboration-lobby--find "niwa-collaboration-lobby" (workspace))
(declare-function niwa-collaboration-lobby--persist-push
                  "niwa-collaboration-lobby" (lobby id endpoint))
(declare-function niwa-collaboration-lobby-start "niwa-collaboration-lobby" (directory))
(defvar niwa-collaboration-lobby--lobbies)
(autoload 'niwa-collaboration-lobby-start "niwa-collaboration-lobby")

;; `niwa-collaboration-transport'
(declare-function niwa-collaboration--sub-peer "niwa-collaboration-transport" (peer))
(declare-function niwa-collaboration--transport-add-sub
                  "niwa-collaboration-transport" (mux url key data))
(declare-function niwa-collaboration--transport-multiplex
                  "niwa-collaboration-transport" (transport))
(declare-function niwa-collaboration--transport-remove-sub
                  "niwa-collaboration-transport" (mux index &optional farewell))
(declare-function niwa-collaboration--transport-sub-index
                  "niwa-collaboration-transport" (transport property value))
(autoload 'niwa-collaboration--sub-peer "niwa-collaboration-transport")
(autoload 'niwa-collaboration--transport-add-sub "niwa-collaboration-transport")
(autoload 'niwa-collaboration--transport-multiplex "niwa-collaboration-transport")
(autoload 'niwa-collaboration--transport-remove-sub "niwa-collaboration-transport")
(autoload 'niwa-collaboration--transport-sub-index "niwa-collaboration-transport")


;;
;;; Records

(defconst niwa-collaboration-invitation--tiers '(view full owner)
  "Invitation tiers, weakest first.")

(defconst niwa-collaboration-invitation--direct-scopes '(session artifact)
  "Scopes of a grant to one live share, bound to its relay room.")

(defconst niwa-collaboration-invitation--max-label-chars 80
  "Longest label an invitation keeps.")

(defvar niwa-collaboration-invitation-changed-functions nil
  "Abnormal hook run with (RECORD EVENT) after the store changes.
EVENT is `created' or `revoked'.  RECORD carries raw credentials.")

(defvar niwa-collaboration-invitation--cache nil
  "The loaded store as (PATH . RECORDS); a different PATH reloads it.")

(defun niwa-collaboration-invitation--path ()
  "Return the file holding this host's invitations."
  (file-name-concat niwa-user-dir "invitations.eld"))

(defun niwa-collaboration-invitation--tier-p (tier)
  "Return non-nil when TIER is an invitation tier symbol."
  (memq tier niwa-collaboration-invitation--tiers))

(defun niwa-collaboration-invitation--rank (tier)
  "Return TIER's strength, 0 for the weakest."
  (or (cl-position tier niwa-collaboration-invitation--tiers) 0))

(defun niwa-collaboration-invitation--min-tier (a b)
  "Return the weaker of tiers A and B."
  (if (< (niwa-collaboration-invitation--rank a) (niwa-collaboration-invitation--rank b)) a b))

(defun niwa-collaboration-invitation--guest-tier (guest)
  "Return the tier GUEST was admitted at."
  (cond ((plist-get guest :owner) 'owner) ((plist-get guest :writable) 'full) (t 'view)))

(defun niwa-collaboration-invitation--decode (stored)
  "Return the record STORED on disk with raw credentials, or nil when invalid."
  (when-let* (((proper-list-p stored))
              (id (plist-get stored :id))
              ((and (stringp id) (string-match-p "\\`i-[A-Za-z0-9_-]\\{8,64\\}\\'" id)))
              (scope (plist-get stored :scope))
              ((memq scope (append '(host workspace)
                                   niwa-collaboration-invitation--direct-scopes)))
              ((niwa-collaboration-invitation--tier-p (plist-get stored :tier)))
              ((or (eq scope 'host) (stringp (plist-get stored :root))))
              ((or (not (memq scope niwa-collaboration-invitation--direct-scopes))
                   (stringp (plist-get stored :target))))
              ((or (not (eq scope 'artifact)) (stringp (plist-get stored :artifact))))
              (room-id (plist-get stored :room-id))
              ((and (stringp room-id) (string-match-p "\\`[A-Za-z0-9_-]\\{10,64\\}\\'" room-id)))
              (key (niwa-collaboration--base64url-decode (plist-get stored :key)))
              (write-token (niwa-collaboration--base64url-decode (plist-get stored :write-token)))
              ;; Boxed: an artifact grant has none, which must not end the binding.
              (owner-token (list (niwa-collaboration--base64url-decode
                                  (plist-get stored :owner-token))))
              ((and (= 32 (length key)) (= 16 (length write-token))
                    ;; An artifact has view and edit links, so no owner token.
                    (if (eq scope 'artifact)
                        (null (car owner-token))
                      (= 16 (length (car owner-token)))))))
    (append (list :key key :write-token write-token :owner-token (car owner-token))
            (cl-loop for (prop value) on stored by #'cddr
                     unless (memq prop '(:key :write-token :owner-token))
                     append (list prop value)))))

(defun niwa-collaboration-invitation--encode (record)
  "Return RECORD as stored on disk, credentials in base64url."
  (cl-loop for (prop value) on record by #'cddr
           unless (and (eq prop :owner-token) (null value))
           append (list prop (if (memq prop '(:key :write-token :owner-token))
                                 (niwa-collaboration--base64url value)
                               value))))

(defun niwa-collaboration-invitation--orphans-dropped (records)
  "Return RECORDS without those whose parent no longer exists."
  (let ((kept records) changed)
    (while (progn
             (setq changed nil)
             (setq kept (cl-remove-if
                         (lambda (record)
                           (let ((parent (plist-get record :parent)))
                             (when (and parent (not (equal parent "host"))
                                        (not (cl-find parent kept
                                                      :key (lambda (r) (plist-get r :id))
                                                      :test #'equal)))
                               (setq changed t))))
                         kept))
             changed))
    kept))

(declare-function niwa-artifact-store-meta "niwa-artifact-store" (workspace id))

(defun niwa-collaboration-invitation--vanished-dropped (records)
  "Return RECORDS without artifact grants whose artifact no longer exists.
A workspace that cannot be read now keeps its grants."
  (when (seq-some (lambda (record) (eq 'artifact (plist-get record :scope))) records)
    (require 'niwa-artifact-store))
  (seq-remove (lambda (record)
                (let ((root (plist-get record :root)))
                  (and (eq 'artifact (plist-get record :scope))
                       (file-directory-p root)
                       (not (ignore-errors
                              (niwa-artifact-store-meta
                               (niwa-collaboration-invitation--workspace root)
                               (plist-get record :artifact)))))))
              records))

(defun niwa-collaboration-invitation--load ()
  "Return every valid invitation record, read once per store path."
  (let ((path (niwa-collaboration-invitation--path)))
    (if (equal path (car niwa-collaboration-invitation--cache))
        (cdr niwa-collaboration-invitation--cache)
      (let* ((stored (niwa--read-data-file path))
             (decoded (delq nil (mapcar #'niwa-collaboration-invitation--decode
                                        (and (proper-list-p stored) stored))))
             (records (niwa-collaboration-invitation--vanished-dropped
                       (niwa-collaboration-invitation--orphans-dropped decoded))))
        (setq niwa-collaboration-invitation--cache (cons path records))
        (when (< (length records) (length decoded))
          (niwa-collaboration-invitation--save records))
        records))))

(defun niwa-collaboration-invitation--save (records)
  "Persist RECORDS as the whole store, readable only by this user.
Session grants stay in the cache: they end with their share."
  (let ((path (niwa-collaboration-invitation--path))
        (stored (seq-remove (lambda (record) (eq 'session (plist-get record :scope)))
                            records)))
    (if stored
        (niwa--write-private-data-file
         path (mapcar #'niwa-collaboration-invitation--encode stored))
      (when (file-exists-p path) (delete-file path)))
    (setq niwa-collaboration-invitation--cache (cons path records))))

(defun niwa-collaboration-invitation--find (id)
  "Return the record named ID, or nil."
  (and (stringp id)
       (cl-find id (niwa-collaboration-invitation--load)
                :key (lambda (record) (plist-get record :id)) :test #'equal)))

(defun niwa-collaboration-invitation-records (&optional scope root)
  "Return the records of SCOPE, of workspace ROOT when given.
Credentials are raw unibyte strings; never send them to a guest."
  (seq-filter (lambda (record)
                (and (or (null scope) (eq scope (plist-get record :scope)))
                     (or (null root) (equal root (plist-get record :root)))))
              (niwa-collaboration-invitation--load)))

(defun niwa-collaboration-invitation--fresh-credentials ()
  "Return a plist of new room credentials."
  (list :room-id (niwa-collaboration--base64url (niwa-collaboration--random-bytes 16))
        :key (niwa-collaboration--random-bytes 32)
        :write-token (niwa-collaboration--random-bytes 16)
        :owner-token (niwa-collaboration--random-bytes 16)))

(defun niwa-collaboration-invitation--label (value)
  "Return VALUE as a bounded single-line label."
  (let ((label (string-trim (replace-regexp-in-string
                             "[[:cntrl:]]+" " " (if (stringp value) value "")))))
    (truncate-string-to-width
     (if (string-empty-p label) "Invitation" label)
     niwa-collaboration-invitation--max-label-chars)))

(defun niwa-collaboration-invitation--links (credentials)
  "Return the view, full and owner links for CREDENTIALS."
  (niwa-collaboration--links
   (cdr (niwa-collaboration--relay-origins))
   (plist-get credentials :room-id) (plist-get credentials :key)
   (plist-get credentials :write-token) (plist-get credentials :owner-token)))

(defun niwa-collaboration-invitation--tier-link (links tier)
  "Return the link of LINKS at TIER."
  (plist-get links (pcase tier ('owner :link-owner) ('full :link-full) (_ :link-view))))

(defun niwa-collaboration-invitation-link (id &optional tier)
  "Return invitation ID's link at TIER, by default its own tier.
TIER above the invitation's own is capped, so a link copied again from
Emacs never grants more than the invitation."
  (let ((record (or (niwa-collaboration-invitation--find id)
                    (user-error "No such invitation"))))
    (niwa-collaboration-invitation--tier-link
     (niwa-collaboration-invitation--links record)
     (niwa-collaboration-invitation--min-tier
      (or tier (plist-get record :tier)) (plist-get record :tier)))))


;;
;;; Authority

(defun niwa-collaboration-invitation--host-admin-record-p (record)
  "Return non-nil when RECORD carries host administration.
That is a host-scope owner invitation, or owner access derived from the
host lobby's own link or from such an invitation."
  (and record (eq 'owner (plist-get record :tier))
       (or (eq 'host (plist-get record :scope))
           (let ((parent (plist-get record :parent)))
             (or (equal parent "host")
                 (when-let* ((host (niwa-collaboration-invitation--find parent)))
                   (and (eq 'host (plist-get host :scope))
                        (eq 'owner (plist-get host :tier)))))))))

(defun niwa-collaboration-invitation-host-admin-p (id)
  "Return non-nil while invitation ID carries host administration."
  (niwa-collaboration-invitation--host-admin-record-p
   (niwa-collaboration-invitation--find id)))

(defun niwa-collaboration-invitation--host-enabled-p ()
  "Return non-nil on a host enrolled for host-scoped administration."
  (and (fboundp 'niwa-collaboration-host-enabled-p)
       (niwa-collaboration-host-enabled-p)))

(defun niwa-collaboration-host-authority-p (room guest)
  "Return non-nil when GUEST of ROOM may administer this host.
Host administration changes what every workspace shares: provider
sign-in, connections and host-wide credentials.  It is read live, so a
revoked invitation loses it at once.  An owner who came through an
invitation has it only through `niwa-collaboration-invitation-host-admin-p'.
On a host enrolled for host administration, the host lobby's own owner
link has it, and owners of a workspace lobby or session room never do;
elsewhere, an owner link without an invitation keeps it as before."
  (and (plist-get guest :owner)
       (let ((id (plist-get guest :invitation)))
         (cond (id (niwa-collaboration-invitation-host-admin-p id))
               ((niwa-collaboration-invitation--host-enabled-p)
                (and (plist-get room :host) t))
               (t t)))))

(defun niwa-collaboration-invitation--room-root (room)
  "Return the workspace root ROOM belongs to, or nil for the host room."
  (unless (plist-get room :host)
    (when-let* ((workspace (or (plist-get room :workspace)
                               (and (plist-get room :session)
                                    (niwa-session-workspace (plist-get room :session))))))
      (niwa-workspace-root workspace))))

(defun niwa-collaboration-invitation-derived-owner-p (lobby guest)
  "Return non-nil when GUEST of LOBBY is an owner by host authority.
Its owner access must derive from the host lobby's owner or a host-scope
owner invitation, both still valid.  Direct workspace owners and owners
of workspace-only invitations are not."
  (when-let* (((plist-get guest :owner))
              (record (niwa-collaboration-invitation--find (plist-get guest :invitation)))
              ((equal (plist-get record :root) (niwa-collaboration-invitation--room-root lobby))))
    (and (plist-get record :parent)
         (niwa-collaboration-invitation--host-admin-record-p record))))

(defun niwa-collaboration-invitation--published-p (root)
  "Return non-nil when the workspace at ROOT is published through the host."
  (and (fboundp 'niwa-collaboration-host-published-p)
       (niwa-collaboration-host-published-p (niwa-collaboration-invitation--workspace root))))

(defun niwa-collaboration-invitation--admissible-p (record)
  "Return non-nil while RECORD may be attached and followed.
Access derived from a host invitation without host administration
follows the workspace's publication."
  (and record
       (or (not (plist-get record :parent))
           (niwa-collaboration-invitation--host-admin-record-p record)
           (niwa-collaboration-invitation--published-p (plist-get record :root)))))

(defun niwa-collaboration-invitation--direct-p (record)
  "Return non-nil when RECORD is a grant to one session or artifact."
  (memq (plist-get record :scope) niwa-collaboration-invitation--direct-scopes))

(defun niwa-collaboration-invitation--target-p (record room)
  "Return non-nil when direct RECORD was made for ROOM's current share.
A re-shared session or a rotated artifact has a new relay room, so an
older grant cannot reach it."
  (and (stringp (plist-get record :target))
       (equal (plist-get record :target) (plist-get room :room-id))
       (if (eq 'artifact (plist-get record :scope))
           (equal (plist-get record :artifact) (plist-get room :artifact))
         (and (plist-get room :session) t))))

(defun niwa-collaboration-invitation-session-bound-p (guest)
  "Return non-nil when GUEST holds a named grant to one session alone.
Such a guest never learns of, opens or creates another room."
  (when-let* ((id (plist-get guest :invitation)))
    ;; A grant that is gone binds too: it must not widen a guest's reach.
    (let ((record (niwa-collaboration-invitation--find id)))
      (or (null record) (eq 'session (plist-get record :scope))))))

(defun niwa-collaboration-invitation-valid-p (id &optional tier root room-id)
  "Return non-nil while invitation ID grants at least TIER, over workspace ROOT.
A grant to one share also needs ROOM-ID to be that share's relay room.
For checks made long after admission, such as approving a publication."
  (when-let* ((record (niwa-collaboration-invitation--find id)))
    (and (niwa-collaboration-invitation--admissible-p record)
         (>= (niwa-collaboration-invitation--rank (plist-get record :tier))
             (niwa-collaboration-invitation--rank (or tier 'view)))
         (or (not (niwa-collaboration-invitation--direct-p record))
             (equal room-id (plist-get record :target)))
         (or (null root) (eq 'host (plist-get record :scope))
             (equal root (plist-get record :root))))))


;;
;;; Attaching to rooms

(defun niwa-collaboration-invitation--workspace (root)
  "Return the workspace at ROOT, preferring its running lobby's."
  (or (when-let* (((boundp 'niwa-collaboration-lobby--lobbies))
                  (lobby (gethash root niwa-collaboration-lobby--lobbies)))
        (plist-get lobby :workspace))
      (niwa-workspace-for-directory root)))

(defun niwa-collaboration-invitation--attach (room record)
  "Return the data of RECORD's sub-transport on ROOM, opening it when needed.
A lobby or the host room uses RECORD's stored credentials; a session
room reached through another record gets fresh ones, which last as long
as the room.  A direct grant always uses its own."
  (let* ((id (plist-get record :id))
         (transport (or (plist-get room :transport) (error "The room is not connected")))
         (index (niwa-collaboration--transport-sub-index transport :invitation id)))
    (if index
        (cdr (assq index (plist-get transport :subs)))
      (let* ((credentials (if (and (plist-get room :session)
                                   (not (niwa-collaboration-invitation--direct-p record)))
                              (niwa-collaboration-invitation--fresh-credentials)
                            record))
             (mux (niwa-collaboration--transport-multiplex transport))
             (index (progn
                      (plist-put room :transport mux)
                      (niwa-collaboration--transport-add-sub
                       mux
                       (format "%s/r/%s?role=host" (car (niwa-collaboration--relay-origins))
                               (plist-get credentials :room-id))
                       (plist-get credentials :key)
                       (list :invitation id :tier (plist-get record :tier)
                             :write-token (plist-get credentials :write-token)
                             :owner-token (plist-get credentials :owner-token)
                             :links (niwa-collaboration-invitation--links credentials))))))
        (cdr (assq index (plist-get mux :subs)))))))

(defun niwa-collaboration-invitation--lobby-p (room)
  "Return non-nil when ROOM is a running workspace lobby."
  (and (plist-get room :workspace) (not (plist-get room :session))
       (fboundp 'niwa-collaboration-lobby--find)
       (eq room (niwa-collaboration-lobby--find (plist-get room :workspace)))))

(defun niwa-collaboration-invitation--derive (parent root tier)
  "Return the workspace record ROOT derives from PARENT at TIER, creating it.
PARENT is a host-scope record or \"host\" for the host lobby's own link.
TIER is capped at PARENT's.  Without host administration the workspace
must be published."
  (let* ((parent-id (if (stringp parent) parent (plist-get parent :id)))
         (tier (if (stringp parent) tier
                 (niwa-collaboration-invitation--min-tier tier (plist-get parent :tier))))
         (existing (seq-find (lambda (record)
                               (and (equal parent-id (plist-get record :parent))
                                    (equal root (plist-get record :root))
                                    (eq tier (plist-get record :tier))))
                             (niwa-collaboration-invitation--load)))
         (record (or existing
                     (append (list :id (concat "i-" (niwa-collaboration--base64url
                                                     (niwa-collaboration--random-bytes 9)))
                                   :label (if (stringp parent) "Host"
                                            (plist-get parent :label))
                                   :scope 'workspace :root root :tier tier
                                   :parent parent-id :issuer nil
                                   :created (truncate (float-time)))
                             (niwa-collaboration-invitation--fresh-credentials)))))
    (unless (niwa-collaboration-invitation--admissible-p record)
      (user-error "This workspace is not shared"))
    (unless existing
      (niwa-collaboration-invitation--save
       (append (niwa-collaboration-invitation--load) (list record))))
    record))

(defun niwa-collaboration-invitation--for-room (record room guest)
  "Return the record through which GUEST of RECORD may reach ROOM.
Signal `user-error' when ROOM lies outside RECORD's scope."
  (let ((root (niwa-collaboration-invitation--room-root room)))
    (cond
     ((not (niwa-collaboration-invitation--admissible-p record))
      (user-error "This workspace is not shared"))
     ;; The exact target first: a direct grant never falls back to its root.
     ((niwa-collaboration-invitation--direct-p record)
      (if (niwa-collaboration-invitation--target-p record room) record
        (user-error "This invitation opens only the %s it was made for"
                    (plist-get record :scope))))
     ((plist-get room :host)
      (if (eq 'host (plist-get record :scope)) record
        (user-error "This invitation does not reach the host")))
     ((not (or (plist-get room :session) (niwa-collaboration-invitation--lobby-p room)))
      (user-error "This invitation does not reach that room"))
     ((eq 'host (plist-get record :scope))
      (niwa-collaboration-invitation--derive
       record root (niwa-collaboration-invitation--guest-tier guest)))
     ((equal root (plist-get record :root)) record)
     (t (user-error "This invitation does not reach that workspace")))))

(defun niwa-collaboration-invitation-room-link (room guest)
  "Return GUEST's link to ROOM through the invitation GUEST came by.
The invitation's sub-transport is attached to ROOM when needed; the link
is at GUEST's tier.  Signal `user-error' when the invitation was revoked
or does not reach ROOM."
  (let* ((record (or (niwa-collaboration-invitation--find (plist-get guest :invitation))
                     (user-error "This invitation was revoked")))
         (record (niwa-collaboration-invitation--for-room record room guest))
         (sub (niwa-collaboration-invitation--attach room record)))
    (niwa-collaboration-invitation--tier-link
     (plist-get sub :links)
     (niwa-collaboration-invitation--min-tier
      (niwa-collaboration-invitation--guest-tier guest) (plist-get record :tier)))))

(defun niwa-collaboration-invitation-attach-lobby (lobby)
  "Attach every admissible invitation of LOBBY's workspace to it.
A lobby starting calls this, so invitation links work across restarts.
One invitation failing to attach does not keep the others out."
  (let ((root (niwa-workspace-root (plist-get lobby :workspace))))
    (dolist (record (niwa-collaboration-invitation-records 'workspace root))
      (when (niwa-collaboration-invitation--admissible-p record)
        (condition-case err
            (niwa-collaboration-invitation--attach lobby record)
          (error (niwa-diagnostic-warning
                  root 'niwa (format "Invitation %s not attached: %s"
                                     (plist-get record :label) (error-message-string err)))))))))

(defun niwa-collaboration-invitation-attach-host (room)
  "Attach every host-scope invitation to the host lobby ROOM."
  (dolist (record (niwa-collaboration-invitation-records 'host))
    (condition-case err
        (niwa-collaboration-invitation--attach room record)
      (error (niwa-diagnostic-warning
              'global 'niwa (format "Host invitation %s not attached: %s"
                                    (plist-get record :label) (error-message-string err)))))))

(defun niwa-collaboration-invitation--artifact-records (root id)
  "Return the artifact grants of the artifact ID in the workspace at ROOT."
  (seq-filter (lambda (record)
                (and (eq 'artifact (plist-get record :scope))
                     (equal root (plist-get record :root))
                     (equal id (plist-get record :artifact))))
              (niwa-collaboration-invitation--load)))

(defun niwa-collaboration-invitation-attach-artifact (room &optional from)
  "Attach the grants made for artifact ROOM's current share to it.
With FROM, the relay room id of the share ROOM replaces, first bind the
grants made for FROM to ROOM's relay room: a rotation that spares named
grants calls this.  A grant bound to any other generation stays dormant,
so a crash between resetting the share and cleaning up cannot revive it."
  (let* ((root (niwa-workspace-root (plist-get room :workspace)))
         (mine (niwa-collaboration-invitation--artifact-records
                root (plist-get room :artifact))))
    (when (and from mine)
      (niwa-collaboration-invitation--save
       (mapcar (lambda (record)
                 (if (and (memq record mine) (equal from (plist-get record :target)))
                     (plist-put (copy-sequence record) :target (plist-get room :room-id))
                   record))
               (niwa-collaboration-invitation--load)))
      (setq mine (niwa-collaboration-invitation--artifact-records
                  root (plist-get room :artifact))))
    (dolist (record mine)
      (when (niwa-collaboration-invitation--target-p record room)
        (condition-case err
            (niwa-collaboration-invitation--attach room record)
          (error (niwa-diagnostic-warning
                  root 'niwa (format "Invitation %s not attached: %s"
                                     (plist-get record :label)
                                     (error-message-string err)))))))))

(defun niwa-collaboration-invitation-forget-artifact (workspace id)
  "Revoke every named invitation to artifact ID of WORKSPACE.
Revoking or deleting its share ends them; rotating does not."
  (dolist (record (niwa-collaboration-invitation--artifact-records
                   (niwa-workspace-root workspace) id))
    (niwa-collaboration-invitation-revoke (plist-get record :id))))

(defun niwa-collaboration-invitation-session-ended (room)
  "Revoke the named invitations to the session share ROOM, which just ended.
A grant lasts as long as its share: not past a stop, handoff or re-share."
  (dolist (record (niwa-collaboration-invitation-records 'session))
    (when (equal (plist-get record :target) (plist-get room :room-id))
      (niwa-collaboration-invitation-revoke (plist-get record :id)))))

(defun niwa-collaboration-invitation--rooms ()
  "Return every live room an invitation can be attached to."
  ;; Session rooms, artifact rooms, lobbies and the host room.
  (append (niwa-collaboration--room-list)
          (hash-table-values niwa-collaboration-artifact-room--rooms)
          (when (boundp 'niwa-collaboration-lobby--lobbies)
            (let (lobbies)
              (maphash (lambda (_root lobby) (push lobby lobbies))
                       niwa-collaboration-lobby--lobbies)
              lobbies))
          (and niwa-collaboration-host--room (list niwa-collaboration-host--room))))

(defun niwa-collaboration-invitation--detach (room id)
  "Close invitation ID's sub-transport on ROOM, ending its guests there.
Their push subscriptions go too, so a revoked browser is not woken."
  (when-let* ((transport (plist-get room :transport))
              (index (niwa-collaboration--transport-sub-index transport :invitation id)))
    (let ((subscriptions (plist-get room :push-guests)))
      (maphash (lambda (peer guest)
                 (when-let* (((equal id (plist-get guest :invitation)))
                             (guest-id (plist-get guest :guest-id))
                             ((not (eql 0 (car (niwa-collaboration--sub-peer peer))))))
                   (when (and subscriptions (gethash guest-id subscriptions))
                     (when (niwa-collaboration-invitation--lobby-p room)
                       (ignore-errors
                         (niwa-collaboration-lobby--persist-push room guest-id nil)))
                     (remhash guest-id subscriptions))))
               (plist-get room :guests)))
    (niwa-collaboration--transport-remove-sub
     transport index (list :t "bye" :reason "revoked"))))


;;
;;; Creating and revoking

(defun niwa-collaboration-invitation--refresh (roots)
  "Tell the host lobby and the lobbies of ROOTS that invitations changed."
  (when (boundp 'niwa-collaboration-lobby--lobbies)
    (dolist (root (delete-dups (delq nil roots)))
      (when-let* ((lobby (gethash root niwa-collaboration-lobby--lobbies)))
        (ignore-errors (niwa-collaboration-lobby--broadcast-listing lobby)))))
  (when (fboundp 'niwa-collaboration-host-refresh)
    (ignore-errors (niwa-collaboration-host-refresh))))

(cl-defun niwa-collaboration-invitation-create (&key scope root tier label issuer issuer-label room)
  "Create an invitation and return (ID . LINK), LINK at its TIER.
SCOPE is `host', `workspace', `session' or `artifact'; a workspace
invitation needs ROOT, a workspace or its root directory.  A session or
artifact invitation needs ROOM, the live room of that share, and is
bound to its current relay room; an artifact has no `owner' tier.
TIER is `view', `full' or `owner'.
ISSUER is the inviting owner's own invitation id, or nil for the host;
the record keeps ISSUER-LABEL, by default that invitation's label, so the
grants of a peer who was since revoked can still be found.
The record is stored before its link is returned, and the room it
opens is attached at once: a workspace's lobby starts if needed."
  (unless (memq scope (append '(host workspace) niwa-collaboration-invitation--direct-scopes))
    (error "Invalid invitation scope: %S" scope))
  (unless (niwa-collaboration-invitation--tier-p tier) (error "Invalid invitation tier: %S" tier))
  (when (and (eq scope 'artifact) (eq tier 'owner))
    (user-error "An artifact has view and edit invitations, not owner"))
  (when (and (memq scope niwa-collaboration-invitation--direct-scopes) (null room))
    (error "A %s invitation needs its live share" scope))
  (let* ((root (cond ((eq scope 'host) nil)
                     (room (niwa-collaboration-invitation--room-root room))
                     ((niwa-workspace-p root) (niwa-workspace-root root))
                     ((stringp root) (niwa-workspace-root (niwa-workspace-for-directory root)))
                     (t (error "A workspace invitation needs its workspace"))))
         (record (append (list :id (concat "i-" (niwa-collaboration--base64url
                                                 (niwa-collaboration--random-bytes 9)))
                               :label (niwa-collaboration-invitation--label label)
                               :scope scope :root root :tier tier
                               :parent nil :issuer issuer
                               :issuer-label (and issuer
                                                  (or issuer-label
                                                      (plist-get (niwa-collaboration-invitation--find issuer)
                                                                 :label)))
                               :created (truncate (float-time)))
                         (when (memq scope niwa-collaboration-invitation--direct-scopes)
                           (list :target (plist-get room :room-id)
                                 :artifact (plist-get room :artifact)))
                         (let ((credentials (niwa-collaboration-invitation--fresh-credentials)))
                           (if (eq scope 'artifact) (plist-put credentials :owner-token nil)
                             credentials))))
         (link (niwa-collaboration-invitation--tier-link
                (niwa-collaboration-invitation--links record) tier)))
    (niwa-collaboration-invitation--save
     (append (niwa-collaboration-invitation--load) (list record)))
    (condition-case err
        (pcase scope
          ('host
           (when niwa-collaboration-host--room
             (niwa-collaboration-invitation--attach niwa-collaboration-host--room record)))
          ((or 'session 'artifact) (niwa-collaboration-invitation--attach room record))
          ;; A starting lobby attaches every stored invitation, this one included.
          (_ (let ((lobby (let ((inhibit-interaction t)) (niwa-collaboration-lobby-start root))))
               (niwa-collaboration-invitation--attach lobby record))))
      (error (niwa-diagnostic-warning
              (or root 'global) 'niwa
              (format "Invitation %s is stored but not reachable yet: %s"
                      (plist-get record :label) (error-message-string err)))))
    (run-hook-with-args 'niwa-collaboration-invitation-changed-functions record 'created)
    (niwa-collaboration-invitation--refresh (list root))
    (cons (plist-get record :id) link)))

(defun niwa-collaboration-invitation-revoke (id)
  "Revoke invitation ID and the access derived from it.
Return non-nil when it existed.
Every room it reached closes its sub-transport, telling its guests.
Invitations it issued are independent and remain."
  (let* ((records (niwa-collaboration-invitation--load))
         (doomed (when (niwa-collaboration-invitation--find id) (list id))))
    (when doomed
      (let ((more t))
        (while more
          (setq more nil)
          (dolist (record records)
            (when (and (member (plist-get record :parent) doomed)
                       (not (member (plist-get record :id) doomed)))
              (push (plist-get record :id) doomed)
              (setq more t)))))
      (let ((gone (seq-filter (lambda (record) (member (plist-get record :id) doomed)) records)))
        ;; Forget first: a guest reconnecting while rooms close finds nothing.
        (niwa-collaboration-invitation--save
         (seq-remove (lambda (record) (member (plist-get record :id) doomed)) records))
        (dolist (room (niwa-collaboration-invitation--rooms))
          (dolist (doomed-id doomed)
            (ignore-errors (niwa-collaboration-invitation--detach room doomed-id))))
        (dolist (record gone)
          (run-hook-with-args 'niwa-collaboration-invitation-changed-functions record 'revoked))
        (niwa-collaboration-invitation--refresh
         (mapcar (lambda (record) (plist-get record :root)) gone))
        t))))

(defun niwa-collaboration-invitation-unshare (workspace)
  "Revoke access to WORKSPACE that followed its publication.
Access derived from host administration and direct workspace
invitations remain."
  (let ((root (niwa-workspace-root workspace)))
    (dolist (record (niwa-collaboration-invitation-records 'workspace root))
      (when (and (plist-get record :parent)
                 (not (niwa-collaboration-invitation--host-admin-record-p record)))
        (niwa-collaboration-invitation-revoke (plist-get record :id))))))

(defun niwa-collaboration-invitation-forget-workspace (workspace)
  "Revoke every invitation to WORKSPACE, for its removal from the host.
That includes its direct grants to a session or an artifact."
  (dolist (record (niwa-collaboration-invitation-records
                   nil (niwa-workspace-root workspace)))
    (niwa-collaboration-invitation-revoke (plist-get record :id))))

(defun niwa-collaboration-invitation-open-workspace (host-room guest workspace)
  "Return GUEST of HOST-ROOM's link to WORKSPACE's lobby, at GUEST's tier.
Start the lobby when needed.  Signal `user-error' when GUEST may not
reach WORKSPACE: without host administration it must be published."
  (let* ((id (plist-get guest :invitation))
         (parent (if id (or (niwa-collaboration-invitation--find id)
                            (user-error "This invitation was revoked"))
                   "host"))
         (root (niwa-workspace-root workspace))
         (tier (niwa-collaboration-invitation--guest-tier guest)))
    (unless (or (niwa-collaboration-host-authority-p host-room guest)
                (niwa-collaboration-invitation--published-p root))
      (user-error "This workspace is not shared"))
    (let* ((record (niwa-collaboration-invitation--derive parent root tier))
           (lobby (let ((inhibit-interaction t)) (niwa-collaboration-lobby-start root)))
           (sub (niwa-collaboration-invitation--attach lobby record)))
      (niwa-collaboration-invitation--tier-link
       (plist-get sub :links)
       (niwa-collaboration-invitation--min-tier tier (plist-get record :tier))))))


;;
;;; Guest surfaces

(defun niwa-collaboration-invitation--row (record)
  "Return RECORD's browser row, which never carries a link."
  (append (list :id (plist-get record :id) :label (plist-get record :label)
                :scope (symbol-name (plist-get record :scope))
                :tier (symbol-name (plist-get record :tier)))
          (when-let* ((root (plist-get record :root)))
            (list :workspace (niwa-collaboration--workspace-key
                              (list :workspace (niwa-collaboration-invitation--workspace root)))))
          (when (plist-get record :issuer-label)
            (list :issuerLabel (plist-get record :issuer-label)))
          (when (plist-get record :created) (list :created (plist-get record :created)))))

(cl-defun niwa-collaboration-invitation-list (&key scope root)
  "Return the browser rows of issued invitations of SCOPE and ROOT, as a vector.
Derived access is not listed: it follows its parent.  Grants to one
session or artifact belong to that share and are listed there."
  (vconcat (mapcar #'niwa-collaboration-invitation--row
                   (seq-remove (lambda (record)
                                 (or (plist-get record :parent)
                                     (niwa-collaboration-invitation--direct-p record)))
                               (niwa-collaboration-invitation-records scope root)))))

(defun niwa-collaboration-invitation-share-list (room)
  "Return the rows of the named invitations to share ROOM, a session or artifact."
  (mapcar #'niwa-collaboration-invitation--row
          (seq-filter (lambda (record)
                        (and (niwa-collaboration-invitation--direct-p record)
                             (niwa-collaboration-invitation--target-p record room)))
                      (niwa-collaboration-invitation--load))))

(defun niwa-collaboration-invitation-sharing (lobby)
  "Return LOBBY's sharing snapshot for its owners: its direct invitations."
  (let ((workspace (plist-get lobby :workspace)))
    (list :id (niwa-collaboration--workspace-key lobby)
          :managed (if (and (fboundp 'niwa-collaboration-host-managed-p)
                            (niwa-collaboration-host-managed-p workspace))
                       t :json-false)
          :invitations (niwa-collaboration-invitation-list
                        :scope 'workspace :root (niwa-workspace-root workspace)))))

(defun niwa-collaboration-invitation-host-link (guest)
  "Return GUEST's way back to the host lobby, or `:json-false'.
Only access derived from the host lobby has one, at GUEST's tier."
  (or (when-let* ((record (niwa-collaboration-invitation--find (plist-get guest :invitation)))
                  (parent (plist-get record :parent))
                  (tier (niwa-collaboration-invitation--guest-tier guest)))
        (if (equal parent "host")
            (and niwa-collaboration-host--room
                 (niwa-collaboration-invitation--tier-link niwa-collaboration-host--room tier))
          (ignore-errors (niwa-collaboration-invitation-link parent tier))))
      :json-false))

(defun niwa-collaboration-invitation--parse-tier (value)
  "Return the tier symbol the browser string VALUE names, or nil."
  (cdr (assoc value '(("view" . view) ("full" . full) ("owner" . owner)))))

(defun niwa-collaboration-invitation--direct-share (room guest scope frame)
  "Return (SHARE . RECORDS) that GUEST of ROOM manages for SCOPE grants.
SHARE is the live session or artifact room, RECORDS its current grants.
Signal `user-error' unless GUEST is a live owner of that share's
management: a session peer manages its session, an owner of a workspace
or a session reached by workspace access manages the store's artifacts,
and a peer holding a grant to one session manages nothing else."
  (let ((id (plist-get guest :invitation)))
    (unless (and (plist-get guest :owner)
                 (or (null id)
                     (niwa-collaboration-invitation-valid-p
                      id 'owner nil (plist-get room :room-id))))
      (user-error "Only an owner link can manage invitations")))
  (if (eq scope 'session)
      (progn
        (unless (plist-get room :session)
          (user-error "Open the session to manage its invitations"))
        (cons room (seq-filter (lambda (record)
                                 (and (eq 'session (plist-get record :scope))
                                      (niwa-collaboration-invitation--target-p record room)))
                               (niwa-collaboration-invitation--load))))
    (when (niwa-collaboration-invitation-session-bound-p guest)
      (user-error "This invitation opens only this session"))
    (require 'niwa-collaboration-artifact-room)
    (let* ((workspace (niwa-collaboration--room-workspace room))
           (root (and workspace (niwa-workspace-root workspace)))
           (id (or (plist-get frame :artifact)
                   (plist-get (niwa-collaboration-invitation--find (plist-get frame :id))
                              :artifact))))
      (unless (and root (stringp id)) (user-error "No such artifact"))
      (niwa-collaboration-artifact-room--meta workspace id)
      (let ((share (or (niwa-collaboration-artifact-room--find root id)
                       (user-error "Share the artifact first"))))
        (cons share (seq-filter (lambda (record)
                                  (niwa-collaboration-invitation--target-p record share))
                                (niwa-collaboration-invitation--artifact-records root id)))))))

(defun niwa-collaboration-invitation--direct-action (room guest frame scope)
  "Apply GUEST's invitation FRAME in ROOM for a SCOPE grant; return reply fields.
A grant never exceeds GUEST's own tier.  The rows `list' returns carry no
link; `copy' and `replace' answer the asking peer alone."
  (pcase-let* ((`(,share . ,records)
                (niwa-collaboration-invitation--direct-share room guest scope frame))
               (action (plist-get frame :action))
               (record (seq-find (lambda (candidate)
                                   (equal (plist-get candidate :id) (plist-get frame :id)))
                                 records)))
    (pcase action
      ("list" (list :invitations
                    (vconcat (mapcar #'niwa-collaboration-invitation--row records))))
      ("create"
       (let ((tier (or (niwa-collaboration-invitation--parse-tier (plist-get frame :tier))
                       (user-error "Choose view, full or owner"))))
         (when (> (niwa-collaboration-invitation--rank tier)
                  (niwa-collaboration-invitation--rank
                   (niwa-collaboration-invitation--guest-tier guest)))
           (user-error "An invitation cannot grant more than your own access"))
         (pcase-let ((`(,id . ,link)
                      (niwa-collaboration-invitation-create
                       :scope scope :room share :tier tier
                       :label (niwa-collaboration--guest-text (plist-get frame :label))
                       :issuer (plist-get guest :invitation))))
           (list :id id :link link))))
      ((or "copy" "replace" "revoke")
       (unless record (user-error "No such invitation"))
       (pcase action
         ("copy" (list :link (niwa-collaboration-invitation-link (plist-get record :id))))
         ("replace"
          (when (equal (plist-get guest :invitation) (plist-get record :id))
            (user-error "You are connected through this invitation; another owner can replace it"))
          (niwa-collaboration-invitation-revoke (plist-get record :id))
          (pcase-let ((`(,id . ,link)
                       (niwa-collaboration-invitation-create
                        :scope scope :room share :tier (plist-get record :tier)
                        :label (plist-get record :label) :issuer (plist-get record :issuer)
                        :issuer-label (plist-get record :issuer-label))))
            (list :id id :link link)))
         (_ (niwa-collaboration-invitation-revoke (plist-get record :id)) nil)))
      (_ (user-error "Unknown invitation action")))))

(defun niwa-collaboration-invitation--direct-scope (frame)
  "Return the direct scope FRAME's invitation or request names, or nil."
  (or (when-let* ((record (niwa-collaboration-invitation--find (plist-get frame :id))))
        (car (memq (plist-get record :scope) niwa-collaboration-invitation--direct-scopes)))
      (cdr (assoc (plist-get frame :scope) '(("session" . session) ("artifact" . artifact))))))

(defun niwa-collaboration-invitation--action (room guest frame)
  "Apply GUEST's invitation FRAME in ROOM and return the reply fields.
Signal `user-error' with the refusal the guest is shown.
A grant to one session or artifact is managed in its own room by a live
owner; the host room and lobbies manage the rest."
  (if-let* ((scope (niwa-collaboration-invitation--direct-scope frame)))
      (niwa-collaboration-invitation--direct-action room guest frame scope)
    (niwa-collaboration-invitation--lobby-action room guest frame)))

(defun niwa-collaboration-invitation--lobby-action (room guest frame)
  "Apply GUEST's host or workspace invitation FRAME in ROOM; return reply fields.
Signal `user-error' with the refusal the guest is shown.
In the host room, host administration may create and revoke any
invitation.  In a workspace lobby, an owner creates direct invitations
to that workspace up to its own tier and revokes that workspace's
direct invitations, never host or derived access."
  (let* ((host (plist-get room :host))
         (lobby (and (not host) (niwa-collaboration-invitation--lobby-p room) room))
         (action (plist-get frame :action)))
    (cond
     ((and host (not (niwa-collaboration-host-authority-p room guest)))
      (user-error "Only a host owner can manage host invitations"))
     ((not (or host lobby))
      (user-error "Invitations are managed in a lobby"))
     ((not (plist-get guest :owner))
      (user-error "Only an owner link can manage invitations")))
    (pcase action
      ("create"
       (let* ((tier (or (niwa-collaboration-invitation--parse-tier (plist-get frame :tier))
                        (user-error "Choose view, full or owner")))
              (scope (if lobby 'workspace
                       (pcase (plist-get frame :scope)
                         ("host" 'host) ("workspace" 'workspace)
                         (_ (user-error "Choose the host or a workspace")))))
              (root (cond (lobby (plist-get lobby :workspace))
                          ((eq scope 'workspace)
                           (if (fboundp 'niwa-collaboration-host--resolve)
                               (niwa-collaboration-host--resolve (plist-get frame :workspace))
                             (user-error "No such workspace"))))))
         (when (> (niwa-collaboration-invitation--rank tier)
                  (niwa-collaboration-invitation--rank
                   (niwa-collaboration-invitation--guest-tier guest)))
           (user-error "An invitation cannot grant more than your own access"))
         (pcase-let ((`(,id . ,link)
                      (niwa-collaboration-invitation-create
                       :scope scope :root root :tier tier
                       :label (niwa-collaboration--guest-text (plist-get frame :label))
                       :issuer (plist-get guest :invitation))))
           (list :id id :link link))))
      ((or "revoke" "copy" "replace")
       (let ((record (niwa-collaboration-invitation--find (plist-get frame :id))))
         (unless (and record
                      (or host
                          (and (eq 'workspace (plist-get record :scope))
                               (not (plist-get record :parent))
                               (equal (plist-get record :root)
                                      (niwa-collaboration-invitation--room-root lobby)))))
           (user-error "No such invitation"))
         (pcase action
           ;; The reply goes to the requesting peer alone.
           ("copy" (list :link (niwa-collaboration-invitation-link (plist-get record :id))))
           ;; The old link dies first; the new one has the same scope and tier.
           ("replace"
            ;; Revoking closes the requester's own transport, so it could not
            ;; receive the new link.
            (when (equal (plist-get guest :invitation) (plist-get record :id))
              (user-error "You are connected through this invitation; another owner can replace it"))
            (niwa-collaboration-invitation-revoke (plist-get record :id))
            (pcase-let ((`(,id . ,link)
                         (niwa-collaboration-invitation-create
                          :scope (plist-get record :scope) :root (plist-get record :root)
                          :tier (plist-get record :tier) :label (plist-get record :label)
                          :issuer (plist-get record :issuer)
                          :issuer-label (plist-get record :issuer-label))))
              (list :id id :link link)))
           (_ (niwa-collaboration-invitation-revoke (plist-get record :id)) nil))))
      (_ (user-error "Unknown invitation action")))))

(defun niwa-collaboration-invitation-handle-action (room peer frame)
  "Answer PEER's `invitation-action' FRAME in the host room or a lobby ROOM."
  (when-let* ((guest (niwa-collaboration--guest room peer))
              (request-id (plist-get frame :reqId))
              ((niwa-collaboration--request-id-p request-id)))
    (let ((reply (condition-case err
                     (cons t (let ((inhibit-interaction t))
                               (niwa-collaboration-invitation--action room guest frame)))
                   (user-error (cons nil (error-message-string err)))
                   (error
                    (niwa-diagnostic-warning
                     (or (niwa-collaboration-invitation--room-root room) 'global) 'niwa
                     (format "Invitation action failed: %s" (error-message-string err)))
                    (cons nil "The invitation could not be changed")))))
      (niwa-collaboration--transport-send
       (plist-get room :transport) peer
       (append (list :t "invitation-action" :reqId request-id)
               (if (car reply) (cons :ok (cons t (cdr reply)))
                 (list :ok :json-false :message (cdr reply))))))))

(provide 'niwa-collaboration-invitation)
;;; niwa-collaboration-invitation.el ends here
