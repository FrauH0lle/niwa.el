;;; test-niwa-view-redisplay-purity.el --- Header and mode lines never measure -*- lexical-binding: t -*-

;;; Commentary:

;; Header-line, tab-line and mode-line `:eval' code runs while Emacs draws
;; those rows, so it may only read values computed before redisplay.
;; `pos-visible-in-window-p' and `posn-at-point' format the window's mode,
;; tab and header lines (`pos_visible_p' in xdisp.c), and so does
;; `window-text-pixel-size' given MODE-LINES; called from a header, they
;; rebuild the row being drawn and can leave it blank.  `redisplay' and
;; `force-mode-line-update' re-enter or re-flag the redisplay in progress.
;; `vertical-motion', `window-end' with UPDATE, `posn-at-x-y' and
;; `string-pixel-width' only move an iterator over the window's text or
;; read the current matrix, so they stay allowed.
;;
;; One case finds every producer statically and follows the niwa functions
;; it calls; the other formats each producer in a real docked chat with the
;; unsafe primitives forbidden.

;;; Code:

(require 'niwa-view-composer-test-helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-view-composer-test-helpers"))
(require 'niwa-instruction-registry)
(require 'niwa-note-frame)
(require 'niwa-notes)
(require 'niwa-utilities)
(require 'niwa-view-agent)
(require 'niwa-view-animation)
(require 'niwa-view-composer)
(require 'niwa-view-pair)
(require 'niwa-view-viewport)

(defconst test-niwa-redisplay-purity--root
  (file-name-directory
   (directory-file-name
    (file-name-directory
     (or buffer-file-name load-file-name byte-compile-current-file))))
  "Repository root whose libraries are scanned.")

(defconst test-niwa-redisplay-purity--unsafe
  '( pos-visible-in-window-p posn-at-point window-text-pixel-size
     redisplay force-mode-line-update)
  "Primitives a header, tab or mode line must not call while formatted.")

(defconst test-niwa-redisplay-purity--not-formatted
  '((niwa-cockpit-surface-header-line
     . "Each surface header needs that list's items and context; the static
case follows every surface's :header function instead."))
  "Producers the formatting case cannot build generically, with reasons.")

(defun test-niwa-redisplay-purity--walk (form function)
  "Call FUNCTION on every cons in FORM, including vector elements.
A non-nil return from FUNCTION skips that cons's elements."
  (cond ((consp form)
         (unless (funcall function form)
           (while (consp form)
             (test-niwa-redisplay-purity--walk (car form) function)
             (setq form (cdr form)))
           (test-niwa-redisplay-purity--walk form function)))
        ((and (vectorp form) (not (stringp form)))
         (mapc (lambda (element)
                 (test-niwa-redisplay-purity--walk element function))
               form))))

(defun test-niwa-redisplay-purity--command-p (form)
  "Return non-nil when FORM is a lambda or body that is a command.
A command in a header runs on a click, not while the header is formatted."
  (let ((body (if (eq (car-safe form) 'lambda) (cddr form) form)))
    (when (stringp (car-safe body)) (setq body (cdr body)))
    (when (eq (car-safe (car-safe body)) 'declare) (setq body (cdr body)))
    (eq (car-safe (car-safe body)) 'interactive)))

(defvar test-niwa-redisplay-purity--scan-cache nil
  "The (DEFINITIONS . PRODUCERS) result of the first scan in this process.")

(defun test-niwa-redisplay-purity--scan ()
  "Return the cached `test-niwa-redisplay-purity--scan-1' result."
  (or test-niwa-redisplay-purity--scan-cache
      (setq test-niwa-redisplay-purity--scan-cache
            (test-niwa-redisplay-purity--scan-1))))

(defun test-niwa-redisplay-purity--scan-1 ()
  "Return (DEFINITIONS . PRODUCERS) for the repository's root libraries.
DEFINITIONS maps a function name to its bodies.  PRODUCERS maps a label
to the forms a header, tab or mode line evaluates: each `:eval' form and
each cockpit surface's :header function."
  (let ((definitions (make-hash-table :test #'eq))
        producers)
    (dolist (file (directory-files test-niwa-redisplay-purity--root t
                                   "\\`niwa.*\\.el\\'"))
      (with-temp-buffer
        (insert-file-contents file)
        (condition-case nil
            (while t
              (test-niwa-redisplay-purity--walk
               (read (current-buffer))
               (lambda (form)
                 (cond
                  ((and (memq (car form) '(defun cl-defun defsubst cl-defmethod))
                        (symbolp (cadr form))
                        (consp (cddr form)))
                   (push (cddr form) (gethash (cadr form) definitions)))
                  ((and (eq (car form) :eval) (consp (cdr form)))
                   (push (cons (format "%S" (cadr form)) (cdr form)) producers))
                  ((and (proper-list-p form) (memq :entry form))
                   (when-let* ((header (cadr (memq :header form))))
                     (push (cons (format "%s :header" (file-name-nondirectory file))
                                 (list (if (symbolp header) (list header) header)))
                           producers))))
                 ;; Keep walking into every form.
                 nil)))
          (end-of-file nil))))
    (cons definitions producers)))

(defun test-niwa-redisplay-purity--unsafe-paths (definitions forms)
  "Return call paths from FORMS through DEFINITIONS to an unsafe primitive.
Only symbols in call position are followed, so the result over-approximates
what formatting runs: a branch never taken still counts.  Commands, named
or lambda, are click targets and are not followed."
  (let ((queue (list (cons forms nil)))
        (seen (make-hash-table :test #'eq))
        paths)
    (while queue
      (pcase-let ((`(,body . ,path) (pop queue)))
        (test-niwa-redisplay-purity--walk
         body
         (lambda (form)
           (let ((head (car form)))
             (cond ((and (eq head 'lambda)
                         (test-niwa-redisplay-purity--command-p form)))
                   ((memq head test-niwa-redisplay-purity--unsafe)
                    (push (reverse (cons head path)) paths)
                    nil)
                   ((and (symbolp head) (gethash head definitions)
                         (not (gethash head seen)))
                    (puthash head t seen)
                    (let ((bodies (gethash head definitions)))
                      ;; A definition's body follows its argument list.
                      (unless (cl-some (lambda (body)
                                         (test-niwa-redisplay-purity--command-p
                                          (cdr body)))
                                       bodies)
                        (setq queue (append queue
                                            (list (cons bodies (cons head path)))))))
                    nil)))))))
    (delete-dups paths)))

(defmacro test-niwa-redisplay-purity--forbidding (calls &rest body)
  "Run BODY with unsafe primitives recording themselves into CALLS.
Each also signals, as redisplay would see a failed `:eval'.  The MODE-LINES
argument decides whether `window-text-pixel-size' formats mode lines."
  (declare (indent 1))
  `(let ((original (symbol-function 'window-text-pixel-size)))
     (cl-letf (((symbol-function 'pos-visible-in-window-p)
                (lambda (&rest _) (push 'pos-visible-in-window-p ,calls)
                  (error "Measured from a mode line")))
               ((symbol-function 'posn-at-point)
                (lambda (&rest _) (push 'posn-at-point ,calls)
                  (error "Measured from a mode line")))
               ((symbol-function 'window-text-pixel-size)
                (lambda (&rest args)
                  (if (not (nth 5 args)) (apply original args)
                    (push 'window-text-pixel-size ,calls)
                    (error "Measured from a mode line"))))
               ((symbol-function 'redisplay)
                (lambda (&rest _) (push 'redisplay ,calls)
                  (error "Redisplayed from a mode line")))
               ((symbol-function 'force-mode-line-update)
                (lambda (&rest _) (push 'force-mode-line-update ,calls)
                  (error "Redisplayed from a mode line"))))
       ,@body)))

(defun test-niwa-redisplay-purity--note-before-redisplay ()
  "Run every window's `pre-redisplay-functions', as redisplay would."
  (dolist (window (window-list nil 'never))
    (with-current-buffer (window-buffer window)
      (run-hook-with-args 'pre-redisplay-functions window))))

(defun test-niwa-redisplay-purity--format (forms window buffer)
  "Return what the construct (:eval . FORMS) shows in WINDOW for BUFFER.
Batch `format-mode-line' returns an empty string without evaluating
anything, so batch Emacs evaluates FORMS as redisplay does: WINDOW
selected, BUFFER current, and a signal shows nothing."
  (with-selected-window window
    (with-current-buffer buffer
      (if noninteractive
          (condition-case nil
              (format "%s" (or (eval (macroexp-progn forms) t) ""))
            (error ""))
        (format-mode-line (cons :eval forms) nil window buffer)))))

(niwa-deftest test-niwa-redisplay-purity/producers
  (:doc "header, tab and mode lines read values computed before redisplay")
  ,test
  (test)

  :doc "no producer reaches an unsafe primitive through niwa functions"
  (pcase-let* ((`(,definitions . ,producers) (test-niwa-redisplay-purity--scan))
               (failures nil))
    ;; The scan must find the known producers, or it proves nothing.
    (should-not (cl-remove-if
                 (lambda (known)
                   (cl-find-if (lambda (producer)
                                 (string-search known (car producer)))
                               producers))
                 '("(niwa-view--sticky-prompt-line)"
                   "(niwa-composer--top-line)"
                   "niwa-artifacts-list.el :header")))
    (pcase-dolist (`(,label . ,forms) producers)
      (when-let* ((paths (test-niwa-redisplay-purity--unsafe-paths
                          definitions forms)))
        (push (cons label paths) failures)))
    (should-not failures))

  :doc "each producer formats without measuring in a docked chat"
  (pcase-let* ((`(,_ . ,producers) (test-niwa-redisplay-purity--scan))
               (niwa-view-composer-graphical--allow-batch t)
               (niwa--instruction-states (make-hash-table :test #'equal)))
    (niwa-view-composer-graphical--with-chat
      (let* ((dock (selected-window))
             (transcript (niwa-view-transcript-window dock))
             (composer (window-buffer dock))
             ;; Each producer's representative window and buffer.
             (places `((niwa-view--sticky-prompt-line ,transcript ,view-buf)
                       (niwa-view--status-strip ,transcript ,view-buf)
                       (niwa-view--agent-transcript-status-strip
                        ,transcript ,view-buf)
                       (niwa-note-frame--header ,transcript ,view-buf)
                       (niwa-notes-mode-line ,transcript ,data-buf)
                       (niwa-composer--top-line ,dock ,composer)))
             (formatted nil))
        (should transcript)
        ;; Reach the pinned prompt's archived branch, with a prompt below
        ;; the window start, and a note summary.
        (niwa-view-test--insert-data data-buf "A later prompt\n" nil)
        (niwa-view-test--insert-data data-buf "A later answer.\n" 'response)
        (with-current-buffer view-buf
          (niwa-view--full-rerender)
          (setq-local niwa-view--continuation-prompt-cache
                      '(nil nil nil nil
                            (:segment 1 :pos 1 :preview "Archived prompt"))))
        (set-window-start transcript (with-current-buffer view-buf (point-min)) t)
        (puthash (niwa--instruction-workspace-key workspace)
                 (list :instructions
                       (list (cons data-buf
                                   (list (list :properties
                                               '(niwa-note-state working))))))
                 niwa--instruction-states)
        ;; First as after a change no hook has noted yet, which is when a
        ;; measuring header would miss its cache; then as redisplay runs.
        ;; Pixel probes are taken on graphical frames only.
        (pcase-dolist (`(,pass . ,graphic) '((unnoted . t) (noted . t)
                                             (terminal . nil)))
          (cl-letf (((symbol-function 'display-graphic-p)
                     (lambda (&rest _) graphic)))
            (unless (eq pass 'unnoted)
              (test-niwa-redisplay-purity--note-before-redisplay))
            (pcase-dolist (`(,label . ,forms) producers)
              (when (string-prefix-p "(" label)
                (let* ((function (car (car forms)))
                       (function (if (eq function 'when) (car (car (last (car forms))))
                                   function))
                       (place (alist-get function places)))
                  (unless (assq function test-niwa-redisplay-purity--not-formatted)
                    ;; A new producer needs a place here or an exemption.
                    (should (equal (list function t)
                                   (list function (and place t))))
                    (let ((calls nil) (text nil))
                      (test-niwa-redisplay-purity--forbidding calls
                        (setq text (test-niwa-redisplay-purity--format
                                    forms (car place) (cadr place))))
                      (should (equal (list pass function nil)
                                     (list pass function calls)))
                      ;; An empty result means the producer was not
                      ;; exercised, or it failed.
                      (should (equal (list pass function t)
                                     (list pass function (> (length text) 0))))
                      (push function formatted))))))))
        ;; Every placed producer was found by the scan and formatted.
        (should (equal (sort (mapcar #'car places) #'string<)
                       (sort (delete-dups formatted) #'string<)))))))

(niwa-deftest niwa-composer-note-transcript-end
  (:doc "the dock's noted end answer is reused until an input changes")
  ,test
  (test)

  :doc "unchanged runs and animation frames reuse the answer; changes probe once"
  (let ((niwa-view-composer-graphical--allow-batch t)
        (probes 0)
        (original (symbol-function 'niwa-composer--measure-transcript-end))
        (empty nil))
    (niwa-view-composer-graphical--with-chat
      (let* ((transcript (niwa-view-transcript-window (selected-window)))
             (note (lambda (count)
                     ;; COUNT pre-redisplay runs; return the probes they took.
                     (let ((before probes))
                       (dotimes (_ count)
                         (with-current-buffer view-buf
                           (niwa-composer-note-transcript-end transcript)))
                       (- probes before))))
             (inhibit-read-only t))
        (should transcript)
        (niwa-view-test--insert-data
         data-buf (apply #'concat (make-list 40 "Another response line.\n"))
         'response)
        (with-current-buffer view-buf (niwa-view--full-rerender))
        (set-window-start transcript (with-current-buffer view-buf (point-min)) t)
        (cl-letf (((symbol-function 'niwa-composer--measure-transcript-end)
                   (lambda (window) (cl-incf probes) (funcall original window))))
          (should (= 1 (funcall note 1)))
          (should (= 0 (funcall note 10)))
          ;; The end is off screen, so overlays below the window cannot
          ;; change the answer and are not walked.
          (should-not (niwa-composer--transcript-end-visible-p transcript))
          (with-current-buffer view-buf
            (save-excursion
              (goto-char (point-min))
              (forward-line 35)
              (should-not (pos-visible-in-window-p (point) transcript))
              (overlay-put (make-overlay (+ (point) 2) (+ (point) 6)) 'face 'bold)))
          (should (= 0 (funcall note 1)))
          ;; Animation frames, including one at the window start where the
          ;; overlay walk begins, rewrite only a display property.
          (dotimes (frame 10)
            (with-current-buffer view-buf
              (niwa-view--put-decorative-display
               (point-min) (1+ (point-min)) (format "%d" frame)))
            (should (= 0 (funcall note 1))))
          (pcase-dolist
              (`(,label . ,change)
               `((scroll . ,(lambda ()
                              (set-window-start
                               transcript
                               (with-current-buffer view-buf
                                 (save-excursion (goto-char (point-min))
                                                 (forward-line 2) (point)))
                               t)))
                 (content . ,(lambda ()
                               (with-current-buffer view-buf
                                 (save-excursion (goto-char (point-max))
                                                 (insert "x")))))
                 (layout . ,(lambda ()
                              (with-current-buffer view-buf
                                (text-scale-increase 1))))
                 (overlay . ,(lambda ()
                               (with-current-buffer view-buf
                                 (let ((start (window-start transcript)))
                                   (overlay-put (make-overlay start (+ start 5))
                                                'invisible t)))))
                 (overlay-property
                  . ,(lambda ()
                       (with-current-buffer view-buf
                         (dolist (overlay (overlays-in (point-min) (point-max)))
                           (when (overlay-get overlay 'invisible)
                             (overlay-put overlay 'invisible nil))))))
                 (empty-overlay
                  . ,(lambda ()
                       (with-current-buffer view-buf
                         (let ((at (+ (window-start transcript) 12)))
                           (setq empty (make-overlay at at))
                           (overlay-put empty 'after-string "note")))))
                 ;; An equal but new string on the same zero-length overlay.
                 (empty-overlay-string
                  . ,(lambda ()
                       (overlay-put empty 'after-string (concat "no" "te"))))
                 ;; A second zero-length overlay at that same position moves
                 ;; no boundary, but its lines can push the end off screen.
                 (second-empty-overlay
                  . ,(lambda ()
                       (with-current-buffer view-buf
                         (let ((at (overlay-start empty)))
                           (overlay-put (make-overlay at at) 'after-string
                                        "\n\n\n\n\n\n")))))
                 ;; Likewise a second overlay over an existing overlay's range.
                 (duplicate-overlay
                  . ,(lambda ()
                       (with-current-buffer view-buf
                         (let ((start (window-start transcript)))
                           (overlay-put (make-overlay start (+ start 5))
                                        'before-string "\n\n\n")))))
                 (invisibility . ,(lambda ()
                                    (with-current-buffer view-buf
                                      (add-to-invisibility-spec
                                       'test-niwa-redisplay-purity))))))
            (funcall change)
            (should (equal (list label 1) (list label (funcall note 1))))
            (should (equal (list label 0) (list label (funcall note 5)))))))))

  :doc "a reused answer allocates only the on-screen overlay list once compiled"
  (let ((niwa-view-composer-graphical--allow-batch t))
    (niwa-view-composer-graphical--with-chat
      (let ((transcript (niwa-view-transcript-window (selected-window))))
        (should transcript)
        ;; On-screen overlays, one of them zero-length, fill the snapshot.
        (with-current-buffer view-buf
          (let ((start (window-start transcript)))
            (overlay-put (make-overlay start (+ start 5)) 'face 'bold)
            (overlay-put (make-overlay (+ start 3) (+ start 3)) 'after-string "·")))
        ;; Tests load sources, whose interpreter allocates on its own; the
        ;; package runs compiled.  Compile the reuse path for this case.
        (cl-letf* ((compile (lambda (function)
                              (byte-compile (symbol-function function))))
                   ((symbol-function 'niwa-composer-note-transcript-end)
                    (funcall compile 'niwa-composer-note-transcript-end))
                   ((symbol-function 'niwa-composer--transcript-end-noted-p)
                    (funcall compile 'niwa-composer--transcript-end-noted-p))
                   ((symbol-function 'niwa-composer--overlay-snapshot-holds-p)
                    (funcall compile 'niwa-composer--overlay-snapshot-holds-p))
                   ((symbol-function 'niwa--window-text-layout-matches-p)
                    (funcall compile 'niwa--window-text-layout-matches-p))
                   ((symbol-function 'niwa-view--content-tick)
                    (funcall compile 'niwa-view--content-tick))
                   ((symbol-function 'niwa-view-transcript-tail)
                    (funcall compile 'niwa-view-transcript-tail))
                   ((symbol-function 'niwa-view-transcript-tail-marker)
                    (funcall compile 'niwa-view-transcript-tail-marker))
                   (run (byte-compile
                         (lambda (window count)
                           (dotimes (_ count)
                             (niwa-composer-note-transcript-end window)))))
                   (cost (lambda (count)
                           (with-current-buffer view-buf
                             (let ((before (memory-use-counts)))
                               (funcall run transcript count)
                               (cl-mapcar #'- (memory-use-counts) before))))))
          (funcall run transcript 1)
          (let* ((snapshot (aref (window-parameter
                                  transcript 'niwa-composer-transcript-end)
                                 11))
                 (overlays (/ (length snapshot) niwa-composer--end-overlay-stride))
                 (base (funcall cost 0))
                 (reused (funcall cost 100)))
            (should (> overlays 1))
            ;; Beyond reading the counters, 100 reuses cost one cons per
            ;; listed overlay each and nothing else.
            (should (equal (cons (* 100 overlays) (cdr base))
                           (cons (- (car reused) (car base)) (cdr reused))))))))))

(provide 'test-niwa-view-redisplay-purity)
;;; test-niwa-view-redisplay-purity.el ends here
