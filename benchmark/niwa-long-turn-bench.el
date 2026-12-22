;;; niwa-long-turn-bench.el --- Child saves and attached views -*- lexical-binding: t; -*-

;;; Commentary:

;; Driven by long_turn_bench.py, one disposable process per variant.
;; Native tool results separated by responses form distinct closed batches.
;; A simulates one idle period per batch, timing the two synchronous calls
;; separately.  B measures commands on already rendered text, not redisplay.

;;; Code:

(require 'gptel)
(require 'niwa-agent-conversation)
(require 'niwa-session-artifacts)
(require 'niwa-view)
(require 'niwa-view-composer)
(require 'niwa-view-pair)
(require 'niwa-view-redraw)

;; `niwa-agent-conversation'
(declare-function niwa-agent-conversation--write-idle "niwa-agent-conversation" (inv))
(declare-function niwa-agent-conversation-task-anchor "niwa-agent-conversation" (inv))
(defvar niwa-agent-conversation--idle-run)

;; `niwa-journal-test-support'
(declare-function niwa-test-journal-capture--with-portable-session "niwa-journal-test-support" (fn))

;; `niwa-session-seal'
(declare-function niwa-session-seal-child "niwa-session-seal" (inv))
(declare-function niwa-session-seal-transcript-text "niwa-session-seal" (session &optional buffer))

;; `niwa-session-seal-test-support'
(declare-function test-niwa-session-seal-child--open "niwa-session-seal-test-support"
                  (session parent path turn buffer))

;; `niwa-structs'
(declare-function niwa-selection-sealed-parts "niwa-structs" (&optional buffer))

(defmacro niwa-long-turn-bench--ms (&rest body)
  "Time BODY in milliseconds."
  (declare (indent 0))
  `(let ((start (current-time)))
     ,@body
     (* 1000 (float-time (time-since start)))))

(defun niwa-long-turn-bench--batch (i)
  "Append response and 128 KiB read result I."
  (goto-char (point-max))
  (insert (propertize (format "Reading file %d.\n" i) 'gptel 'response)
          (propertize (format "#+begin_tool read\n(:name \"read\" :args (:path \"file%d\"))\n\n%s#+end_tool\n"
                              i (apply #'concat (make-list 2048 (concat (make-string 63 ?a) "\n"))))
                      'gptel (cons 'tool (format "read%d" i)))))

(defun niwa-long-turn-bench--save (inv)
  "Save INV or fail the run."
  (unless (niwa-agent-conversation-save inv) (error "Child save failed")))

(defun niwa-long-turn-bench--saves (session inv batches on)
  "Measure BATCHES saves of SESSION's INV with idle sealing ON or off."
  (let ((seal (symbol-function 'niwa-session-seal-child))
        saves tails seals part settled before)
    ;; Each interval starts a fresh idle period.  Split the callback at
    ;; entry to the seal so that save time never includes the seal pause.
    (cl-letf (((symbol-function 'niwa-session-seal-child)
               (lambda (child)
                 (push (* 1000 (float-time (time-since before))) saves)
                 (when on
                   (let ((ms (niwa-long-turn-bench--ms (setq part (funcall seal child)))))
                     (when part (push ms seals) part))))))
      (dotimes (i batches)
        (niwa-long-turn-bench--batch i)
        (let (niwa-agent-conversation--idle-run)
          (setq before (current-time))
          (niwa-agent-conversation--write-idle inv))
        (unless (and (= (length saves) (1+ i)) (not (buffer-modified-p)))
          (error "Idle save failed at batch %d" i))
        (push (/ (1- (position-bytes (point-max))) 1024.0) tails)))
    (goto-char (point-max))
    (insert (propertize "Finished.\n" 'gptel 'response))
    (niwa-long-turn-bench--save inv)
    (setf (niwa-agent-invocation-runtime-settled-p inv) t)
    (setq settled (niwa-long-turn-bench--ms (setq part (niwa-session-seal-child inv))))
    (let ((files (cl-count-if (lambda (item) (string-match-p "\\.\\(sealed\\.org\\|index\\.eld\\)\\'" (car item)))
                              (plist-get (niwa-session-publication session) :artifacts)))
          (text (niwa-session-seal-transcript-text session (current-buffer))))
      (unless (= files (* 2 (+ (length seals) (if part 1 0)))) (error "Missing seal files"))
      (list :saves (vconcat saves) :tails (vconcat tails) :seals (vconcat seals)
            :files files :settled settled :final-cut (and part t)
            :digest (with-temp-buffer
                      (insert text)
                      (delete-region (point-min) (niwa-session-artifacts-content-start (current-buffer)))
                      (let ((bounds (gptel--get-buffer-bounds)))
                        (unless (= batches (length (alist-get 'tool bounds)))
                          (error "Incomplete tool transcript"))
                        (insert (prin1-to-string bounds)))
                      (secure-hash 'sha256 (current-buffer)))))))

(defun niwa-long-turn-bench--render (data &optional agent)
  "Attach a real view to DATA, read-only for AGENT."
  (let ((view (generate-new-buffer " *bench-view*")))
    (niwa-view--setup view data (and agent '(:agent-transcript-p t)))
    (with-current-buffer view (niwa-view--full-rerender))
    view))

(defun niwa-long-turn-bench--sample (window parent dock steps)
  "Scroll WINDOW and type in PARENT's DOCK for STEPS commands each."
  (select-window window)
  (unless (eq niwa-view--agent-transcript-p (not (eq parent (current-buffer))))
    (error "Wrong transcript view"))
  (goto-char (point-max))
  (search-backward "Report line 0:")
  (beginning-of-line)
  (set-window-start window (point))
  (let ((begin (point)) scroll keys digest)
    (garbage-collect)
    (dotimes (_ steps)
      (let ((before (window-start)))
        ;; Batch scroll-up recenters on point without a redisplay cycle.
        (push (niwa-long-turn-bench--ms
                (vertical-motion 1 window)
                (set-window-start window (point))
                (run-hook-with-args 'window-scroll-functions window (point)))
              scroll)
        (unless (> (window-start) before) (error "Scroll did not advance"))))
    (unless (looking-at-p (format "Report line %d:" steps))
      (error "Unexpected scroll path"))
    (setq digest (secure-hash 'sha256 (current-buffer) begin
                              (save-excursion (goto-char (window-start))
                                              (forward-line (window-body-height)) (point))))
    (select-window dock)
    (goto-char (point-max))
    (niwa-view-composer-replace "" parent)
    (let ((last-command-event ?x) (this-command 'self-insert-command))
      (dotimes (_ steps)
        (push (niwa-long-turn-bench--ms
                (run-hooks 'pre-command-hook)
                (self-insert-command 1)
                (run-hooks 'post-command-hook)) keys)))
    (unless (equal (niwa-view-composer-draft-text parent t) (make-string steps ?x))
      (error "Missing draft input"))
    (list :scroll (vconcat scroll) :insert (vconcat keys) :digest digest)))

(defun niwa-long-turn-bench--report (data)
  "End DATA with enough numbered lines to cover the same scroll path."
  (with-current-buffer data
    (goto-char (point-max))
    (dotimes (i 160)
      (insert (propertize (format "Report line %d: checked item %d.\n" i i)
                          'gptel 'response)))))

(defun niwa-long-turn-bench--views (root child inv batches steps)
  "Measure STEPS commands over ROOT and CHILD with BATCHES tool results.
INV is the branch child's invocation; master has no sealed parts."
  (with-current-buffer root
    (dotimes (i (max 10 (/ batches 2)))
      (goto-char (point-max))
      (insert (format "Question %d\n" i)
              (propertize (apply #'concat (make-list 2048 "A line in a previous response.\n"))
                          'gptel 'response)))
    (niwa-long-turn-bench--report root)
    (niwa-session-artifacts-save niwa--session root t)
    (when (and inv (not (niwa-selection-sealed-parts))) (error "Root did not seal")))
  (dotimes (i batches)
    (niwa-long-turn-bench--batch i)
    (when (and inv (zerop (% (1+ i) 4)))
      (niwa-long-turn-bench--save inv)
      (niwa-session-seal-child inv)))
  (niwa-long-turn-bench--report child)
  (when (and inv (not (niwa-selection-sealed-parts))) (error "Child did not seal"))
  (let* ((parent (niwa-long-turn-bench--render root))
         (window (selected-window)))
    (set-window-buffer window parent)
    (let* ((dock (or (niwa-view-composer-display window) (error "No composer")))
           (root-run (niwa-long-turn-bench--sample window parent dock steps))
           (other (split-window window nil 'right)))
      (set-window-buffer other (niwa-long-turn-bench--render child t))
      (list :root root-run :child (niwa-long-turn-bench--sample other parent dock steps)))))

(defun niwa-long-turn-bench (tests variant batches steps output)
  "Use TESTS to run VARIANT with BATCHES and STEPS, writing JSON to OUTPUT."
  (unless (and (string-suffix-p ".elc" (symbol-file 'niwa-view--setup 'defun))
               (eq (eq variant 'master) (not (locate-library "niwa-session-seal"))))
    (error "Wrong benchmark build"))
  (add-to-list 'load-path tests t)
  (require 'niwa-journal-test-support)
  (unless (eq variant 'master) (require 'niwa-session-seal-test-support))
  (niwa-test-journal-capture--with-portable-session
   (lambda (session root)
     (niwa-session-set-root-buffer session root)
     (insert "Root conversation\n")
     (niwa-session-artifacts-save session root t)
     (let* ((child (generate-new-buffer " *long-child*"))
            (inv (unless (eq variant 'master)
                   (test-niwa-session-seal-child--open session root "/root/bench" 1 child))))
       (with-current-buffer child
         (unless inv (org-mode) (setq-local niwa--session session))
         (goto-char (point-max))
         (when inv (insert (niwa-agent-conversation-task-anchor inv)))
         (insert "Check the files.\n")
         (unwind-protect
             (let ((result (if (memq variant '(on off))
                               (niwa-long-turn-bench--saves session inv batches (eq variant 'on))
                             (niwa-long-turn-bench--views root child inv batches steps))))
               (with-temp-file output (insert (json-serialize result))))
           (set-buffer-modified-p nil)))))))

(provide 'niwa-long-turn-bench)
;;; niwa-long-turn-bench.el ends here
