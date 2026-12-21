;;; niwa-session-replay.el --- Local published session replay -*- lexical-binding: t; -*-

;;; Commentary:

;; Only for scripts/session_replay.py's disposable offline process.

;;; Code:

(require 'memory-report)
(require 'niwa)
(require 'niwa-chat)
(require 'niwa-native)
(require 'niwa-present)
(require 'niwa-transcript)
(require 'niwa-presets)
(require 'niwa-tools)
(require 'niwa-session-persistence)
(require 'niwa-session-artifacts)
(require 'niwa-session-publication)
(require 'niwa-view)
(require 'niwa-view-composer)
(require 'niwa-view-disclosure)
(require 'niwa-view-prepare)
(require 'niwa-view-redraw)
(require 'niwa-view-render)

(defun niwa-session-replay-probe ()
  "Request distinct frames in the private compositor."
  (switch-to-buffer (get-buffer-create " *probe*"))
  (dotimes (_ 48) (insert "x") (redisplay t) (sit-for 0.04)))

(defun niwa-session-replay--verify (publication)
  "Verify the actual bytes of every member of PUBLICATION."
  (dolist (entry (plist-get publication :artifacts) t)
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally (plist-get (cdr entry) :published))
      (unless (equal (secure-hash 'sha256 (current-buffer))
                     (plist-get (cdr entry) :sha256))
        (error "Artifact digest mismatch: %s" (car entry))))))

(defun niwa-session-replay--children (publication)
  "Return the child transcript inventory with digests in PUBLICATION."
  (cl-loop for (name . item) in (plist-get publication :artifacts)
           when (and (string-prefix-p "agents/" name) (string-suffix-p ".chat.org" name))
           collect (cons name (plist-get item :sha256))))

(defun niwa-session-replay--pending (view)
  "Count outstanding projection work in VIEW."
  (with-current-buffer view
    (+ (length niwa-view-prepare--jobs)
       (if niwa-view-render--batch 1 0)
       (if niwa-view-render--page-timer 1 0)
       (if niwa-view--pending-render-kind 1 0))))

(defun niwa-session-replay--drain (view)
  "Wait for VIEW's real projection queues, failing on a stalled view."
  (let ((deadline (+ 120 (float-time))))
    (while (> (niwa-session-replay--pending view) 0)
      (niwa-view--resume-render-if-attended view)
      (when (> (float-time) deadline) (error "Projection did not drain"))
      (sit-for 0.01)
      (redisplay t))))

(defvar niwa-session-replay--edge-misses 0
  "Number of sampled scrolls displaying a gap before its page was ready.")

(defun niwa-session-replay--scroll (lines)
  "Scroll LINES and check for visible page edges after redisplay."
  (scroll-up lines)
  (redisplay t)
  (when (text-property-not-all (window-start) (window-end nil t) 'niwa-view-page-gap nil)
    (cl-incf niwa-session-replay--edge-misses)))

(defun niwa-session-replay--residency (view)
  "Measure VIEW's resident text and cache graphs after the restore GC.
Object estimates include reachable shared objects; do not sum them with
whole-heap residency.  The replay has no active selection to pin."
  (with-current-buffer view
    (when mark-active (error "Unexpected pinned selection"))
    (list :readers (length (get-buffer-window-list view nil t))
          :view-bytes (+ (gap-size) (1- (position-bytes (point-max)))
                         (memory-report-object-size (list (object-intervals view) (overlay-lists))))
          :cache-bytes (memory-report-object-size
                        (list niwa-view--response-fontify-cache niwa-view--tool-rendering-cache))
          :transformed-response-bytes
          (cl-loop for run in (plist-get niwa-view-render--pages :transforms)
                   when (plist-get run :clean) sum (string-bytes (plist-get run :clean)))
          :decorated-response-bytes
          (vconcat (cl-loop for run in (plist-get niwa-view-render--pages :transforms)
                            for text = (plist-get run :text)
                            when text collect (string-bytes text)))
          :response-map-bytes
          (vconcat (cl-loop for run in (plist-get niwa-view-render--pages :transforms)
                            when (plist-get run :text)
                            collect (if-let* ((map (plist-get run :map)))
                                        (memory-report-object-size map) 0)))
          :indexed-body-bytes (plist-get (niwa-view-render-body-size) :bytes)
          :body-map-bytes
          (if niwa-view-render--bodies
              (cl-loop for entry being the hash-values of niwa-view-render--bodies
                       when (plist-get entry :map) sum (memory-report-object-size (plist-get entry :map))) 0)
          :decorated-body-bytes
          (if niwa-view-render--bodies
              (cl-loop for entry being the hash-values of niwa-view-render--bodies
                       when (plist-get entry :display) sum (string-bytes (plist-get entry :display))) 0)
          :index-bytes (memory-report-object-size (plist-get niwa-view-render--pages :ranges))
          :page-count (length (plist-get niwa-view-render--pages :ranges))
          :gaps (niwa-view-render-gap-count)
          :pinned-bytes 0)))

(defun niwa-session-replay--expand (view)
  "Expand a real tool row in VIEW and verify the resulting disclosure."
  (with-selected-window (get-buffer-window view)
    (let ((row (text-property-search-backward 'niwa-view-type 'tool-summary t)))
      (unless row
        (goto-char (point-max))
        (setq row (text-property-search-backward 'niwa-view-type 'tool-summary t)))
      (unless row (error "No visible tool row"))
      (goto-char (prop-match-beginning row))
      (unless (get-text-property (point) 'niwa-view-collapsed) (error "Already expanded"))
      (let ((key (get-text-property (point) 'niwa-view-source-key))
            (start (point))
            (end (cdr (niwa-view-disclosure-section-bounds))))
        (niwa-view-toggle-section)
        (niwa-session-replay--drain view)
        (goto-char start)
        (unless (and key (equal key (get-text-property start 'niwa-view-source-key))
                     (eq 'tool-summary (get-text-property start 'niwa-view-type))
                     (not (get-text-property start 'niwa-view-collapsed))
                     (> (cdr (niwa-view-disclosure-section-bounds)) end))
          (error "Missed disclosure")))
      (recenter)
      (let ((start (float-time)))
        (niwa-session-replay--scroll 2)
        (niwa-session-replay--scroll -2)
        (niwa-session-replay--ms start)))))

(defun niwa-session-replay--check-sidecar (expected actual)
  "Reject any changed, lost or added field between EXPECTED and ACTUAL."
  (let ((changed (cl-loop for key in (delete-dups (append (map-keys expected) (map-keys actual)))
                          unless (and (plist-member expected key) (plist-member actual key)
                                      (equal (plist-get expected key) (plist-get actual key)))
                          collect key)))
    (when changed (error "Restored sidecar drift: %S" changed))))

(defun niwa-session-replay--metadata (data expected)
  "Check DATA against EXPECTED and return a digest without disclosing metadata."
  (let ((actual (niwa-session-artifacts-build-sidecar (buffer-local-value 'niwa--session data) data)))
    (niwa-session-replay--check-sidecar expected actual)
    (secure-hash 'sha256 (prin1-to-string actual))))

(defun niwa-session-replay--history (data)
  "Digest DATA's text and ordered role/tool runs relative to the body."
  (with-current-buffer data
    (save-excursion
      (goto-char (point-min))
      (when (looking-at-p ":PROPERTIES:") (re-search-forward "^:END:$"))
      (let ((start (point)) runs)
        (while (< (point) (point-max))
          (push (cons (- (point) start) (get-text-property (point) 'gptel)) runs)
          (goto-char (next-single-property-change (point) 'gptel nil (point-max))))
        (secure-hash 'sha256 (concat (secure-hash 'sha256 data start (point-max))
                                     (prin1-to-string (nreverse runs))))))))

(defun niwa-session-replay--published-history (dir publication sidecar &optional arrival)
  "Digest PUBLICATION and SIDECAR in DIR with the expected ARRIVAL if requested."
  (let* ((name (file-name-nondirectory
                (niwa-session-artifacts-segment-path dir (plist-get sidecar :current-segment))))
         (artifact (cdr (assoc name (plist-get publication :artifacts)))))
    (with-temp-buffer
      (let ((coding-system-for-read 'utf-8-unix))
        (insert-file-contents (plist-get artifact :published)))
      (delay-mode-hooks (org-mode))
      (when-let* ((bounds (org-entry-get (point-min) "GPTEL_BOUNDS")))
        (gptel--restore-props (read bounds)))
      (when arrival
        (goto-char (point-max))
        (insert "\n" (propertize
                      (concat "#+begin_tool (Read :file_path \"fixture\")\n"
                              "(:name \"Read\" :args (:file_path \"fixture\"))\n\n"
                              (mapconcat #'identity (make-list 1024 (make-string 63 ?x)) "\n") "\n"
                              "#+end_tool\n")
                      'gptel '(tool . "replay-arrival"))))
      (niwa-transcript-normalize-properties)
      (niwa-session-replay--history (current-buffer)))))

(defun niwa-session-replay--read-children (session children)
  "Count active and archived CHILDREN read through SESSION."
  (let ((read-count 0) (archives 0))
    (pcase-dolist (`(,name . ,_) children)
      (let ((buffer (niwa-session-artifacts-read-transcript-segment session (list :logical name))))
        (unwind-protect
            (with-current-buffer buffer
              (unless (and buffer-read-only (> (buffer-size) 0)
                           (equal buffer-file-name (expand-file-name name (niwa-session-save-path session))))
                (error "Missing child history: %s" name))
              (cl-incf read-count)
              (cl-incf archives
                       (cl-count-if (lambda (segment) (plist-get segment :logical))
                                    (niwa-session-artifacts-transcript-segments session buffer t))))
          (kill-buffer buffer))))
    (cons (- read-count archives) archives)))

(defun niwa-session-replay--relocate (sidecar root)
  "Remap SIDECAR into disposable ROOT and create the working directory."
  (let ((old (file-name-as-directory (plist-get (plist-get sidecar :workspace) :target-native-root)))
        (cwd (file-name-as-directory (plist-get sidecar :working-directory))))
    (unless (string-prefix-p old cwd) (error "Nonlocal working directory"))
    (let ((mapped (file-name-as-directory (expand-file-name (substring cwd (length old)) root))))
      (unless (string-prefix-p root mapped) (error "Working directory escapes replay"))
      (make-directory mapped t)
      (setf (plist-get sidecar :working-directory) mapped
            (plist-get (plist-get sidecar :workspace) :target-native-root) root))))

(defun niwa-session-replay--native ()
  "Load the prepared native module and return its digest before timing."
  (let ((path (getenv "NIWA_REPLAY_NATIVE")))
    (unless (and path (file-in-directory-p path (expand-file-name "native/" niwa-user-dir))
                 (not niwa-native--load-state))
      (error "Expected private native build"))
    (cl-letf (((symbol-function 'niwa-native--build) (lambda () path)))
      (unless (niwa-native-load) (error "Native load failed: %s" niwa-native--load-state)))
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally path)
      (secure-hash 'sha256 (current-buffer)))))

(defun niwa-session-replay--paint (view start)
  "Wait for a redisplay showing transcript source in VIEW, timed from START."
  (with-selected-window (get-buffer-window view)
    (redisplay t)
    (while (not (text-property-not-all (window-start) (window-end nil t) 'niwa-view-source nil))
      (when (> (- (float-time) start) 120) (error "No visible transcript"))
      (niwa-view--resume-render-if-attended view)
      (sit-for 0.01)
      (redisplay t))
    (niwa-session-replay--ms start)))

(defun niwa-session-replay--ms (start)
  "Return milliseconds since START."
  (* 1000 (- (float-time) start)))

(defun niwa-session-replay (dir output page-bytes)
  "Replay DIR to OUTPUT using PAGE-BYTES, or zero to disable paging."
  (let* ((niwa-view-render-page-bytes (if (zerop page-bytes) most-positive-fixnum page-bytes))
         (niwa-session-replay--edge-misses 0)
         (reject (lambda (&rest _) (throw 'replay-stop "Unexpected interactive prompt")))
         (minibuffer-setup-hook (list reject)))
    (when-let* ((reason
                 (catch 'replay-stop
                   (cl-letf (((symbol-function 'read-directory-name) reject)
                             ((symbol-function 'read-from-minibuffer) reject)
                             ((symbol-function 'yes-or-no-p) reject)
                             ((symbol-function 'y-or-n-p) reject)
                             ((symbol-function 'niwa-native--build)
                              (lambda () (throw 'replay-stop "Unexpected native build"))))
                     (niwa-session-replay--run dir output)
                     nil))))
      (error "%s" reason))))

(defun niwa-session-replay--run (dir output)
  "Replay copied session DIR once and write measurements to OUTPUT."
  (unless (and (file-in-directory-p dir default-directory)
               (string-match-p "/\\.scratch/" (file-truename default-directory)))
    (error "Expected private replay root: %s %s" default-directory dir))
  (niwa-tools-register)
  (niwa--define-presets)
  (let* ((default-directory (file-truename default-directory))
         (gptel (symbol-file 'gptel-request 'defun))
         (publication (niwa-session-publication-read dir))
         (manifest (with-temp-buffer
                     (set-buffer-multibyte nil)
                     (insert-file-contents-literally (expand-file-name (plist-get publication :head) dir))
                     (secure-hash 'sha256 (current-buffer))))
         (children (niwa-session-replay--children publication))
         (sidecar (niwa-session-persistence-load-sidecar (plist-get publication :sidecar)))
         (workspace (niwa-workspace-get-or-create 'project default-directory default-directory (plist-get (plist-get sidecar :workspace) :name)))
         (gptel-display-buffer-action '(display-buffer-same-window (body-function . select-window)))
         (niwa-user-dir (expand-file-name "user/"))
         (root default-directory)
         (native (niwa-session-replay--native))
         (published-history (niwa-session-replay--published-history dir publication sidecar)))
    (niwa-session-replay--relocate sidecar root)
    (with-temp-file ".niwa/workspace-id"
      (insert (plist-get (plist-get sidecar :workspace) :workspace-id) "\n"))
    (niwa-session-replay--verify publication)
    (cl-letf (((symbol-function 'niwa-schedule-restore-session) #'ignore)
              ((symbol-function 'niwa--run-session-start-hooks) #'ignore)
              ((symbol-function 'niwa--run-session-end-hooks) #'ignore)
              ((symbol-function 'gptel-request) (lambda (&rest _) (error "Unexpected send"))))
      (garbage-collect)
      (let* ((before (memory-use-counts))
             (start (float-time))
             (data (niwa-session-persistence-restore dir nil nil workspace))
             (session (buffer-local-value 'niwa--session data))
             (view (buffer-local-value 'niwa--view-buffer data))
             (restore (niwa-session-replay--ms start))
             (window (niwa--display-chat-buffer data))
             (composer (niwa-view-composer-buffer view))
             initial reads paint scroll drain allocation resident residency samples history metadata saved save-ms draft)
        (unless (and window composer) (error "No composer"))
        (setq paint (niwa-session-replay--paint view start))
        (niwa-session-replay--drain view)
        (setq drain (niwa-session-replay--ms start)
              allocation (cl-mapcar #'- (memory-use-counts) before)
              resident (cl-loop for (_ size used) in (garbage-collect) sum (* size used))
              residency (niwa-session-replay--residency view))
        (when (not (equal (plist-get publication :head)
                          (plist-get (niwa-session-publication-read dir) :head)))
          (error "Initial restore published a repair"))
        (setq initial (niwa-session-replay--history data))
        (unless (equal initial published-history) (error "Initial history changed"))
        (niwa-session-replay--metadata data sidecar)
        (setq reads (niwa-session-replay--read-children session children))
        (setq scroll (niwa-session-replay--expand view))
        (select-window (get-buffer-window composer))
        (goto-char (point-max))
        (dolist (key '(?a ?b ?c))
          (let ((queued (float-time)))
            (when unread-command-events (error "Unexpected input"))
            (setq unread-command-events (list key))
            (when (eq key ?b)
              (with-current-buffer data
                (goto-char (point-max))
                (insert "\n")
                (let ((begin (point)))
                  (insert "#+begin_tool (Read :file_path \"fixture\")\n"
                          "(:name \"Read\" :args (:file_path \"fixture\"))\n\n"
                          (apply #'concat (make-list 1024 (concat (make-string 63 ?x) "\n")))
                          "#+end_tool\n")
                  (put-text-property begin (point) 'gptel '(tool . "replay-arrival"))))
              (with-current-buffer view (niwa-view--full-rerender)))
            (let ((event (read-event nil nil 1)))
              (unless (eq event key) (error "Lost queued key"))
              (execute-kbd-macro (vector event)))
            (redisplay t)
            (push (niwa-session-replay--ms queued) samples))
          (when (eq key ?a) (sit-for 0.05)))
        (niwa-session-replay--drain view)
        (setq draft (niwa-view-composer-draft-text view t)
              history (niwa-session-replay--history data))
        (unless (equal history (niwa-session-replay--published-history dir publication sidecar t))
          (error "History changed during replay"))
        (let ((save-start (float-time)))
          (niwa-session-artifacts-save session data t)
          (setq save-ms (niwa-session-replay--ms save-start)))
        (setq saved (niwa-session-publication-read dir))
        (niwa-session-replay--verify saved)
        (when (equal (plist-get saved :head) (plist-get publication :head))
          (error "Arrival not published"))
        ;; The arrival save owns a new timestamp and prompt index.
        (let ((published (niwa-session-persistence-load-sidecar (plist-get saved :sidecar))))
          (dolist (key '(:updated-at :prompt-index))
            (setf (plist-get sidecar key) (plist-get published key)))
          (niwa-session-replay--check-sidecar sidecar published)
          (setq metadata (niwa-session-replay--metadata data published)))
        (niwa-chat-discard-buffers data t)
        (let* ((default-directory root)
               (closed (niwa-session-publication-read dir))
               (expected (niwa-session-persistence-load-sidecar (plist-get closed :sidecar)))
               (again (niwa-session-persistence-restore dir nil nil workspace))
               (reopened-view (buffer-local-value 'niwa--view-buffer again))
               (_display (niwa--display-chat-buffer again))
               (_drain (niwa-session-replay--drain reopened-view))
               (current (niwa-session-publication-read dir))
               (generation (file-name-directory (plist-get saved :sidecar))))
          (niwa-session-replay--verify current)
          (niwa-session-replay--check-sidecar sidecar expected)
          (unless (and children
                       (not (cl-set-exclusive-or children (niwa-session-replay--children current)
                                                 :test #'equal)))
            (error "Child transcripts changed"))
          (when (buffer-live-p data) (error "Reused live buffer"))
          (with-temp-file output
            (insert
             (json-serialize
              (append residency
                      (list :page-bytes (if (= niwa-view-render-page-bytes most-positive-fixnum)
                                            0 niwa-view-render-page-bytes)
                    :edge-misses niwa-session-replay--edge-misses
                    :library (symbol-file 'niwa-session-persistence-restore 'defun)
                    :emacs emacs-version :font (frame-parameter nil 'font)
                    :renderer (symbol-file 'niwa-view--tool-summary-line 'defun)
                    :redraw (symbol-file 'niwa-view--full-rerender 'defun)
                    :gptel gptel :presenter (if (niwa-present-active-p) "native" "none")
                    :native-sha256 native :manifest-sha256 manifest
                    :published-history published-history :initial-history initial
                    :transcripts (car reads) :archive-reads (cdr reads)
                    :agents (length (niwa-session-agent-registry session)) :children (length children)
                    :archives (cdr reads)
                    :hashes t :expanded 1 :keys (length samples) :draft draft
                    :history history :reopened (niwa-session-replay--history again)
                    :metadata metadata :restored (niwa-session-replay--metadata again expected)
                    :control (if (equal (plist-get closed :head) (plist-get current :head)) t :false)
                    :pending (niwa-session-replay--pending reopened-view)
                    :scroll-ms scroll :restore-ms restore :redisplay-ms paint :drain-ms drain
                    :samples-ms (vconcat (nreverse samples)) :save-ms save-ms
                    :saved (cl-loop for path in (directory-files generation t "^[^.]")
                                    sum (file-attribute-size (file-attributes path)))
                    :allocated-counts (vconcat allocation) :post-gc-bytes resident))))))))))

(provide 'niwa-session-replay)
;;; niwa-session-replay.el ends here
