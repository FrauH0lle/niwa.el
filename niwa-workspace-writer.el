;;; niwa-workspace-writer.el --- One live Emacs may write a workspace's Outbox -*- lexical-binding: t -*-

;;; Commentary:

;; Two Emacs processes sharing one workspace store must not both deliver a
;; send.  Checking authority just before the effect cannot prevent that: a host
;; paused right after its last check resumes and sends.  So ownership is a
;; claim that outlives every check and is only ever transferred from a host
;; *proven dead*:
;;
;;   Old host (alive, paused)         New host
;;   passes its final check
;;   SIGSTOP                          sees the claim names a live process: hold
;;   SIGCONT, sends once              (never a deadline: expiry does not fence)
;;
;; A claim is an immutable file `gen-N.eld' published whole by hard link, so
;; creating generation N+1 either succeeds for exactly one contender or fails;
;; nothing is ever unlinked or rewritten.  The highest generation holds the
;; claim.  Its holder is identified by Linux boot id, PID namespace, uid, PID
;; and process start time.  The claim passes to a new host only when
;; `/proc/PID' shows that exact process is gone or the PID now belongs to a
;; process with another start time.  Anything else -- another boot or PID
;; namespace, another user, an unreadable or malformed claim, a remote store --
;; is ambiguous and holds: a held host leaves its sends `staged' and reports
;; why.  There is deliberately no override: an owner's say-so cannot tell a
;; gone host from a paused one.  A host whose own identity is incomplete holds
;; before creating any claim, so it cannot lock itself out.
;;
;; Supported: every host that may deliver shares one kernel, one PID namespace
;; and one local filesystem.  A claim is held for the life of its Emacs, so a
;; second Emacs stays held until the first exits; after a
;; reboot, or if the claim names another boot, PID namespace or user, a
;; hand-edited store or an unreadable file, every host stays held.  Niwa gives
;; no recovery step: only independent proof that the old effect executor is
;; disabled could justify clearing the claim, and that is outside this module.
;; A host killed mid-send leaves that send `unknown' (see the Outbox); a child
;; process it started may still finish the effect, which is why the Outbox
;; never resends an unknown send.

;;; Code:

(eval-when-compile (require 'cl-lib))
(require 'subr-x)
(require 'niwa-workspace)
(require 'niwa-utilities)

(define-error 'niwa-workspace-writer-held
  "Another Niwa host owns this workspace's sends")

(defvar niwa-workspace-writer--before-claim-hook nil
  "Run between judging the holder dead and publishing the next generation.
A test seam for a contender that wins that window.")

(defun niwa-workspace-writer--dir (workspace)
  "Return WORKSPACE's claim directory."
  (file-name-concat (niwa-workspace-state-dir workspace) "state" "outbox-writer"))

(defun niwa-workspace-writer--file-string (file)
  "Return FILE's trimmed contents."
  (with-temp-buffer (insert-file-contents file) (string-trim (buffer-string))))

(defun niwa-workspace-writer--identity (pid)
  "Return the identity of live process PID, or nil when it is gone.
Boot id, PID namespace and uid are this Emacs's own: the claim check
compares them separately.  Signal when `/proc' cannot answer."
  (let ((stat (condition-case err
                  (niwa-workspace-writer--file-string (format "/proc/%d/stat" pid))
                (file-missing nil)
                ;; ESRCH while the process exits: it is gone.
                (file-error (if (member "No such process" (cdr err))
                                nil
                              (signal (car err) (cdr err)))))))
    (when stat
      ;; The command name may hold spaces and parentheses: fields follow the last ")".
      (let* ((close (or (string-match-p ")[^)]*\\'" stat)
                        (signal 'file-error (list "Malformed /proc stat" stat))))
             (fields (split-string (substring stat (+ close 2)) " "))
             (state (car fields)))
        (unless (nth 19 fields) (signal 'file-error (list "Malformed /proc stat" stat)))
        (unless (member state '("Z" "X"))
          (list :boot-id (niwa-workspace-writer--file-string
                          "/proc/sys/kernel/random/boot_id")
                :pid-ns (file-symlink-p "/proc/self/ns/pid")
                :uid (user-uid) :pid pid
                :starttime (string-to-number (nth 19 fields))))))))

(defun niwa-workspace-writer--self ()
  "Return this Emacs's identity."
  (niwa-workspace-writer--identity (emacs-pid)))

(defun niwa-workspace-writer--holder-state (claim self)
  "Classify CLAIM's holder against SELF: `self', `alive', `dead' or `ambiguous'."
  (let ((pid (plist-get claim :pid)) (start (plist-get claim :starttime)))
    (cond
     ((not (and (natnump pid) (natnump start)
                (stringp (plist-get claim :boot-id)) (plist-get claim :pid-ns)
                (integerp (plist-get claim :uid))))
      'ambiguous)
     ;; Another boot, namespace or user is never proof of death.
     ((not (and (equal (plist-get claim :boot-id) (plist-get self :boot-id))
                (equal (plist-get claim :pid-ns) (plist-get self :pid-ns))
                (equal (plist-get claim :uid) (plist-get self :uid))))
      'ambiguous)
     ((and (= pid (plist-get self :pid)) (= start (plist-get self :starttime))) 'self)
     (t (condition-case nil
            (let ((id (niwa-workspace-writer--identity pid)))
              (if (and id (= start (plist-get id :starttime))) 'alive 'dead))
          (file-error 'ambiguous))))))

(defun niwa-workspace-writer--latest (dir)
  "Return (GENERATION . CLAIM) of the highest claim in DIR, or nil.
CLAIM is nil when that file cannot be read."
  (when-let* ((names (directory-files dir nil "\\`gen-[0-9]+\\.eld\\'"))
              (name (car (last (sort names #'string<)))))
    (cons (string-to-number (substring name 4 -4))
          (niwa--read-data-file (file-name-concat dir name)))))

(defun niwa-workspace-writer--publish (workspace generation identity)
  "Create claim GENERATION for IDENTITY in WORKSPACE; return nil if it exists.
The file appears complete or not at all."
  (let* ((dir (niwa-workspace-writer--dir workspace))
         (tmp (make-temp-name (file-name-concat dir ".claim-")))
         (target (file-name-concat dir (format "gen-%010d.eld" generation))))
    (make-directory dir t)
    (unwind-protect
        (progn
          (niwa--write-private-data-file tmp (append (list :generation generation) identity))
          (condition-case nil (progn (add-name-to-file tmp target) t)
            (file-already-exists nil)))
      (when (file-exists-p tmp) (delete-file tmp)))))

(defun niwa-workspace-writer--hold (format-string &rest args)
  "Signal `niwa-workspace-writer-held' with FORMAT-STRING formatted with ARGS."
  (signal 'niwa-workspace-writer-held
          (list (concat (apply #'format format-string args)
                        "  This Emacs sends and records nothing meanwhile."))))

(defun niwa-workspace-writer--claim (workspace)
  "Return this Emacs's claim generation for WORKSPACE, claiming it if proven free."
  (let ((dir (niwa-workspace-writer--dir workspace)))
    (when (file-remote-p dir)
      (niwa-workspace-writer--hold "The store %s is remote, so no host can be proven dead." dir))
    (let ((self (niwa-workspace-writer--self)))
      ;; An identity that cannot match itself next time must never be published.
      (unless (and self (stringp (plist-get self :boot-id)) (stringp (plist-get self :pid-ns))
                   (integerp (plist-get self :uid)) (natnump (plist-get self :pid))
                   (natnump (plist-get self :starttime)))
        (niwa-workspace-writer--hold
         "Delivery needs Linux /proc to identify this Emacs completely, and it did not."))
      (cl-loop
       repeat 3
       do (let* ((latest (and (file-directory-p dir) (niwa-workspace-writer--latest dir)))
                 (state (if latest
                            (niwa-workspace-writer--holder-state (cdr latest) self)
                          'none)))
            (pcase state
              ('self (cl-return (car latest)))
              ((or 'none 'dead)
               (run-hooks 'niwa-workspace-writer--before-claim-hook)
               (let ((next (1+ (or (car latest) 0))))
                 (when (niwa-workspace-writer--publish workspace next self)
                   (cl-return next))))
              ('alive (niwa-workspace-writer--hold
                       "Another Niwa host (process %d) owns this workspace's sends."
                       (plist-get (cdr latest) :pid)))
              (_ (niwa-workspace-writer--hold
                  "Cannot prove the host owning this workspace's sends is gone."))))
       finally do (niwa-workspace-writer--hold
                   "Another host claimed this workspace's sends at the same moment.")))))

(defun niwa-workspace-writer-require (workspace)
  "Return this Emacs's claim generation for WORKSPACE, claiming it if proven free.
Re-reads the claim files on every call and trusts nothing remembered.
Signal `niwa-workspace-writer-held' unless this Emacs holds the highest
generation or that generation's holder is proven dead.  An unreadable
`/proc' or unwritable claim directory also holds, with the file error named."
  (condition-case err (niwa-workspace-writer--claim workspace)
    (niwa-workspace-writer-held (signal (car err) (cdr err)))
    (file-error (niwa-workspace-writer--hold "Cannot read or write the claim files: %s."
                                        (error-message-string err)))))

(provide 'niwa-workspace-writer)
;;; niwa-workspace-writer.el ends here
