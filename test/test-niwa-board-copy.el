;;; test-niwa-board-copy.el --- Cross-workspace board copy -*- lexical-binding: t; -*-

;;; Commentary:

;; A board copies into another workspace as an independent item, attaches to a
;; destination task, and the frame handler refuses unconfirmed or bad requests.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-session-test-support
         (file-name-concat (file-name-directory (or load-file-name buffer-file-name))
                           "niwa-session-test-support"))
(require 'niwa-board-copy)
(require 'niwa-artifact-backend)
(require 'niwa-artifact-store)
(require 'niwa-session-persistence)
(require 'niwa-collaboration-transport)
(require 'niwa-collaboration-guest)

(defmacro niwa-board-copy-test--with-workspaces (&rest body)
  "Run BODY with workspaces SOURCE and DEST in temporary roots."
  (declare (indent 0) (debug t))
  `(let* ((roots (list (file-name-as-directory (make-temp-file "niwa-bc-" t))
                       (file-name-as-directory (make-temp-file "niwa-bc-" t))))
          (source (niwa-workspace--create :type 'file :id "s" :root (car roots) :name "s"))
          (dest (niwa-workspace--create :type 'file :id "d" :root (cadr roots) :name "d"))
          (niwa-shared-editing--runtimes (make-hash-table :test #'equal))
          (niwa-artifact-lease--held (make-hash-table :test #'equal))
          (niwa-session-durability--client-id (make-string 64 ?a)))
     (unwind-protect (progn ,@body)
       (niwa-shared-editing-stop)
       (maphash (lambda (_directory held)
                  (when (timerp (plist-get held :timer))
                    (cancel-timer (plist-get held :timer))))
                niwa-artifact-lease--held)
       (mapc (lambda (root) (delete-directory root t)) roots))))

(defun niwa-board-copy-test--call (workspace args)
  "Run ARGS for WORKSPACE through the editing queue and return the reply."
  (let (reply)
    (niwa-shared-editing-call workspace args (lambda (value) (setq reply value)))
    (niwa-test--await 10 "editing reply" reply)
    reply))

(defun niwa-board-copy-test--board (workspace id kind)
  "Create item ID of KIND in WORKSPACE through the editing queue."
  (let (reply)
    (niwa-shared-editing-call
     workspace (list :action "create" :id id :kind kind :title "Plan"
                     :actor "Alice" :opId id)
     (lambda (value) (setq reply value)))
    (niwa-test--await 10 "creation settles" reply)
    (should-not (plist-get reply :error))))

(defun niwa-board-copy-test--copy (source id destination &optional session)
  "Copy ID from SOURCE to DESTINATION, optionally to SESSION; return the outcome."
  (let (outcome)
    (niwa-board-copy source id destination (lambda (value) (setq outcome value)) session)
    (niwa-test--await 10 "copy settles" outcome)
    outcome))

(defun niwa-board-copy-test--secret (workspace id)
  "Give WORKSPACE's board ID a drawn shape by Alice and a private discussion."
  (let ((reply (niwa-board-copy-test--call
                workspace `(:action "patch" :id ,id :actor "Alice" :opId "draw"
                            :changes [(:id "r1" :after (:type "rectangle" :x 0 :y 0
                                                            :width 40 :height 20))]))))
    (should-not (plist-get reply :error)))
  (niwa-shared-editing--commit
   workspace (plist-put (niwa-shared-editing--read workspace id) :discussions
                        [(:id "d1" :messages [(:id "m1" :text "secret plan")])])))

(niwa-deftest niwa-board-copy
  (:quiet t)
  ,test (test)
  :doc "copies a board into another workspace as an independent, free-named item"
  (niwa-board-copy-test--with-workspaces
    (niwa-board-copy-test--board source "board" "whiteboard")
    (niwa-board-copy-test--board source "notes" "document")
    (should (equal '((:id "board" :title "Plan")) (niwa-board-copy-boards source)))
    (should (equal "board" (plist-get (niwa-board-copy-test--copy source "board" dest) :id)))
    (should (equal "board-copy" (plist-get (niwa-board-copy-test--copy source "board" dest) :id)))
    (should (equal "board-copy-2" (plist-get (niwa-board-copy-test--copy source "board" dest) :id)))
    (should (equal "Plan" (plist-get (niwa-artifact-store-meta dest "board") :title)))
    (should (= 1 (length (niwa-artifact-store-versions dest "board"))))
    ;; Independent: deleting the original leaves the copy readable.
    (niwa-artifact-store--delete source "board")
    (should (equal "board" (plist-get (niwa-shared-editing--read dest "board") :id)))
    (should (null (niwa-artifact-store-meta source "board"))))

  :doc "carries the content but none of the source's discussions, authors or history"
  (niwa-board-copy-test--with-workspaces
    (niwa-board-copy-test--board source "board" "whiteboard")
    (niwa-board-copy-test--secret source "board")
    (let ((original (niwa-shared-editing--read source "board")))
      (should (string-match-p "secret plan" (format "%S" original)))
      (should (string-match-p "Alice" (format "%S" original))))
    (should (equal "board" (plist-get (niwa-board-copy-test--copy source "board" dest) :id)))
    (let* ((state (niwa-shared-editing--read dest "board"))
           (dump (format "%S" state)))
      (should-not (string-match-p "secret plan\\|Alice" dump))
      (should (zerop (length (plist-get state :discussions))))
      (should (equal "Plan" (plist-get state :title)))
      ;; The drawn shape came across.
      (should (string-match-p "r1" (plist-get (plist-get
                (niwa-board-copy-test--call dest '(:action "export" :id "board" :format "native"))
                :result) :text)))))

  :doc "refuses the same workspace, documents and missing boards without writing"
  (niwa-board-copy-test--with-workspaces
    (niwa-board-copy-test--board source "board" "whiteboard")
    (niwa-board-copy-test--board source "notes" "document")
    (should-error (niwa-board-copy source "board" source #'ignore))
    (should-error (niwa-board-copy source "notes" dest #'ignore))
    (should-error (niwa-board-copy source "missing" dest #'ignore))
    (should-error (niwa-board-copy source "../x" dest #'ignore))
    (should-not (niwa-artifact-store-ids dest)))

  :doc "attaches the copy to a destination task, and a missing task writes nothing"
  (niwa-board-copy-test--with-workspaces
    (niwa-board-copy-test--board source "board" "whiteboard")
    (let* ((session (niwa-session--create :name "task" :workspace dest))
           (data (generate-new-buffer " *board-task*"))
           written)
      (unwind-protect
          (cl-letf (((symbol-function 'niwa-session-persistence-write-sidecar-now)
                     (lambda (&rest args) (setq written args)))
                    ((symbol-function 'niwa-artifact-store-session-buffer)
                     (lambda (_workspace id) (when (equal id "t1") data))))
            (with-current-buffer data (setq-local niwa--session session))
            (should-error (niwa-board-copy source "board" dest #'ignore "gone"))
            (should-not (niwa-artifact-store-ids dest))
            (should (equal "board" (plist-get (niwa-board-copy-test--copy source "board" dest "t1")
                                              :id)))
            (should (equal '("board") (niwa-session-attached-artifacts session)))
            (should (eq session (car written))))
        (kill-buffer data)))))

(niwa-deftest niwa-board-copy-handle
  (:quiet t)
  ,test (test)
  :doc "answers list and confirmed copy frames, and refuses the rest"
  (niwa-board-copy-test--with-workspaces
    (niwa-board-copy-test--board source "board" "whiteboard")
    (let* (sent
           (resolve (lambda (id) (pcase id ("a" source) ("b" dest) (_ (error "Unknown workspace")))))
           (room '(:transport t)))
      (cl-letf (((symbol-function 'niwa-collaboration--transport-send)
                 (lambda (_transport peer frame) (push (cons peer frame) sent)))
                ((symbol-function 'niwa-collaboration--request-id-p) #'integerp))
        (niwa-board-copy-handle room 7 '(:t "board-list" :reqId 1 :workspace "a") resolve)
        (should (equal '(7 :t "board-list" :reqId 1 :ok t :boards [(:id "board" :title "Plan")])
                       (pop sent)))
        (niwa-board-copy-handle
         room 7 '(:t "board-copy" :reqId 2 :from "a" :id "board" :to "b") resolve)
        (should (eq :json-false (plist-get (cdr (pop sent)) :ok)))
        (should-not (niwa-artifact-store-ids dest))
        (niwa-board-copy-handle
         room 7 '(:t "board-copy" :reqId 3 :from "a" :id "board" :to "b" :confirm t) resolve)
        (niwa-test--await 10 "copy reply" sent)
        (should (equal '(7 :t "board-copy" :reqId 3 :ok t :id "board" :workspace "b"
                           :attached :json-false)
                       (pop sent)))
        (niwa-board-copy-handle
         room 7 '(:t "board-copy" :reqId 4 :from "a" :id "board" :to "x" :confirm t) resolve)
        (should (eq :json-false (plist-get (cdr (pop sent)) :ok)))
        (niwa-board-copy-handle room 7 '(:t "board-list" :reqId "bad") resolve)
        (should-not sent)))))

(provide 'test-niwa-board-copy)
;;; test-niwa-board-copy.el ends here
