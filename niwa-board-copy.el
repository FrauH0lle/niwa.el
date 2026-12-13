;;; niwa-board-copy.el --- Copy a whiteboard between workspaces -*- lexical-binding: t; -*-

;;; Commentary:

;; An explicit, host-owner-only copy of a whiteboard into another workspace of
;; this host.  The board is exported as a scene and imported as a new item, so
;; the copy has its content and images but none of the source's discussions,
;; contribution history or document lineage: an independent, editable item,
;; never a live link.  The browser sends `board-list' and
;; `board-copy' frames; the host layer admits only host owners to
;; `niwa-board-copy-handle', which resolves the opaque workspace ids.  A copy
;; may attach to a task of the destination workspace.

;;; Code:

(require 'cl-lib)
(require 'niwa-artifact-store)
(require 'niwa-shared-editing)

(declare-function niwa-collaboration--transport-send
                  "niwa-collaboration-transport" (transport peer frame))
(declare-function niwa-collaboration--request-id-p "niwa-collaboration-guest" (value))
(declare-function niwa-workspace-root "niwa-workspace" (workspace))

(defun niwa-board-copy-boards (workspace)
  "Return WORKSPACE's whiteboards as plists of :id and :title."
  (cl-loop for item in (niwa-shared-editing-list workspace)
           when (equal (plist-get item :kind) "whiteboard")
           collect (list :id (plist-get item :id) :title (plist-get item :title))))

(defun niwa-board-copy--free-id (workspace id)
  "Return ID, or the first of ID-copy, ID-copy-2... not yet in WORKSPACE."
  (let ((taken (niwa-artifact-store-ids workspace))
        (base (substring id 0 (min (length id) 70)))
        (candidate id)
        (n 0))
    (while (member candidate taken)
      (setq n (1+ n)
            candidate (if (= n 1) (concat base "-copy") (format "%s-copy-%d" base n))))
    candidate))

(defun niwa-board-copy (source id destination callback &optional session-id)
  "Copy SOURCE's whiteboard ID into DESTINATION; CALLBACK gets the outcome.
The outcome is (:id NEW-ID), or (:error MESSAGE); `:attach-error' joins an
id when attaching failed.  The copy is a clean new item.  With SESSION-ID,
a task of DESTINATION, the copy is attached to it.  Signal for the same
workspace, a missing board, and a SESSION-ID that is not a task of
DESTINATION, before anything is queued."
  (when (equal (niwa-workspace-root source) (niwa-workspace-root destination))
    (error "Choose a different workspace for the copy"))
  (unless (and (niwa-artifact-store-id-p id)
               (eq 'whiteboard (plist-get (niwa-artifact-store-meta source id) :kind)))
    (error "No such board: %s" id))
  (let* ((buffer (when session-id
                   (or (niwa-artifact-store-session-buffer destination session-id)
                       (error "No such task in the destination workspace"))))
         (title (plist-get (niwa-artifact-store-meta source id) :title))
         (new-id (niwa-board-copy--free-id destination id)))
    (niwa-shared-editing-call
     source (list :action "export" :id id :format "native")
     (lambda (exported)
       (if (plist-get exported :error)
           (funcall callback exported)
         (niwa-shared-editing-call
          destination
          (list :action "import" :id new-id :opId new-id :format "excalidraw"
                :title title :actor "Host"
                :data (plist-get (plist-get exported :result) :text))
          (lambda (imported)
            (if (plist-get imported :error)
                (funcall callback imported)
              (let ((reply (list :id new-id)))
                (niwa-shared-editing-save-version destination new-id)
                (when buffer
                  (condition-case err
                      (niwa-artifact-store-attach
                       (buffer-local-value 'niwa--session buffer) new-id buffer)
                    (error (setq reply (append reply (list :attach-error
                                                           (error-message-string err)))))))
                (funcall callback reply))))))))))

(defun niwa-board-copy--reply (room peer frame &rest keys)
  "Answer FRAME from PEER in ROOM with KEYS, echoing its type and request."
  (niwa-collaboration--transport-send
   (plist-get room :transport) peer
   (append (list :t (plist-get frame :t) :reqId (plist-get frame :reqId)) keys)))

(defun niwa-board-copy--run (room peer frame resolve)
  "Run board FRAME for PEER in ROOM, resolving workspace ids with RESOLVE."
  (pcase (plist-get frame :t)
    ("board-list"
     (niwa-board-copy--reply
      room peer frame :ok t
      :boards (vconcat (niwa-board-copy-boards
                        (funcall resolve (plist-get frame :workspace))))))
    ("board-copy"
     (unless (eq t (plist-get frame :confirm))
       (error "Confirm the destination audience first"))
     (let ((destination (funcall resolve (plist-get frame :to))))
       (niwa-board-copy
        (funcall resolve (plist-get frame :from)) (plist-get frame :id)
        destination
        (lambda (outcome)
          (if (plist-get outcome :error)
              (niwa-board-copy--reply room peer frame :ok :json-false
                                      :message (plist-get outcome :error))
            (niwa-board-copy--reply
             room peer frame :ok t :id (plist-get outcome :id)
             :workspace (plist-get frame :to)
             :attached (if (and (plist-get frame :session)
                                (not (plist-get outcome :attach-error)))
                           t :json-false))))
        (plist-get frame :session))))))

(defun niwa-board-copy-handle (room peer frame resolve)
  "Answer PEER's `board-list' or `board-copy' FRAME in ROOM.
RESOLVE maps a browser workspace id to a workspace or signals.  The caller
has already required a host owner.  A copy answers once it has settled."
  (when (niwa-collaboration--request-id-p (plist-get frame :reqId))
    (condition-case err
        (niwa-board-copy--run room peer frame resolve)
      (error (niwa-board-copy--reply room peer frame :ok :json-false
                                     :message (error-message-string err))))))

(provide 'niwa-board-copy)
;;; niwa-board-copy.el ends here
