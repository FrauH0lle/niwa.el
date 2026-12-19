;;; test-niwa-view-disclosure-settle.el --- Fold state across turn completion -*- lexical-binding: t -*-

;;; Commentary:

;; A row the reader toggles while a response streams, including on the
;; send-time echo of the prompt, keeps that state when the response
;; finishes and the view re-renders.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-view)
(require 'niwa-view-disclosure)
(require 'niwa-view-redraw)
(require 'niwa-view-render)
(require 'niwa-view-stream)

(defun niwa-view-disclosure-settle-test--collapsed-at (needle)
  "Return the fold state of the row whose line holds NEEDLE, or `missing'."
  (save-excursion
    (goto-char (point-min))
    (if (search-forward needle (niwa-view-transcript-tail) t)
        (and (get-text-property (line-beginning-position) 'niwa-view-collapsed)
             t)
      'missing)))

(defun niwa-view-disclosure-settle-test--run (data-buf view-buf chunks needle)
  "Stream CHUNKS into DATA-BUF, toggle NEEDLE's row in VIEW-BUF, finish.
CHUNKS is a list of (TEXT . GPTEL-PROPERTY).  Return the row's fold
state after toggling, after the terminal render, after a full redraw and
after a batched redraw."
  (niwa-view-test--insert-data data-buf "go\n" nil)
  ;; A live request makes completion append its request summary.
  (with-current-buffer data-buf
    (setq-local niwa--current-request
                (niwa-request--create :started-at (current-time))))
  (let ((turn-start (with-current-buffer data-buf (copy-marker (point-max))))
        states)
    (pcase-dolist (`(,text . ,prop) chunks)
      (niwa-view-test--insert-data data-buf text prop))
    (with-current-buffer view-buf
      (niwa-view--full-rerender)
      (setq niwa-view--data-turn-start turn-start)
      (save-excursion
        (goto-char (point-min))
        (search-forward "Assistant")
        (niwa-view-stream-set-in-flight-turn-start (match-beginning 0)))
      (niwa-view-render-live-update data-buf)
      (goto-char (point-min))
      (search-forward needle (niwa-view-transcript-tail))
      (beginning-of-line)
      (niwa-view-toggle-section)
      (push (niwa-view-disclosure-settle-test--collapsed-at needle) states))
    ;; The stream continues below the toggled row, then finishes.  As in
    ;; gptel and ACP, completion receives only the last response's bounds.
    (let ((response-start (with-current-buffer data-buf (point-max))))
      (niwa-view-test--insert-data data-buf "Finished.\n" 'response)
      (with-current-buffer view-buf
        (niwa-view-render-live-update data-buf))
      (with-current-buffer data-buf
        (niwa-view-stream-render-response response-start (point-max))))
    (with-current-buffer view-buf
      (push (niwa-view-disclosure-settle-test--collapsed-at needle) states)
      (niwa-view--full-rerender)
      (push (niwa-view-disclosure-settle-test--collapsed-at needle) states)
      ;; The scheduled redraw projects history in callbacks.
      (niwa-view-render-batched-full)
      (with-timeout (5 (error "Batched redraw did not finish"))
        (while niwa-view-render--batch (sit-for 0.01)))
      (push (niwa-view-disclosure-settle-test--collapsed-at needle) states))
    (nreverse states)))

(niwa-deftest niwa-view-render-settle ()
  ,test
  (test)
  :doc "a row toggled while the response streams keeps its state after it finishes"
  (pcase-dolist
      (`(,chunks ,needle ,expected)
       `(;; A single tool call, collapsed by default.
         ((("Working.\n" . response)
           ("(:name \"read\" :args (:file_path \"/tmp/f.el\"))\n\ncontent\n"
            . (tool . "call_1")))
          "f.el" nil)
         ;; A group of tool calls, collapsed by default.
         ((("Working.\n" . response)
           ("(:name \"read\" :args (:file_path \"/tmp/f0.el\"))\n\nc0\n"
            . (tool . "call_0"))
           ("(:name \"read\" :args (:file_path \"/tmp/f1.el\"))\n\nc1\n"
            . (tool . "call_1"))
           ("(:name \"read\" :args (:file_path \"/tmp/f2.el\"))\n\nc2\n"
            . (tool . "call_2"))
           ("(:name \"read\" :args (:file_path \"/tmp/f3.el\"))\n\nc3\n"
            . (tool . "call_3")))
          "read 4 files" nil)
         ;; Thinking, expanded by default.
         ((("deep thoughts here\nmore thoughts\n" . ignore)
           ("Visible.\n" . response))
          "Thinking" t)
         ;; A system reminder.
         ((("Working.\n" . response)
           ("<system-reminder>\nCRITICAL: verify only.\nReport findings.\n</system-reminder>\n"
            . ignore))
          "System reminder" :toggled)
         ;; Response prose, expanded by default.
         ((("First line of reply.\nSecond line.\nThird line.\n" . response))
          "First line of reply" t)
         ;; A hook audit, collapsed by default.
         ((("Working.\n" . response)
           (,(niwa--format-hook-audit-record
              (list :type 'tool-context :event "PreToolUse"
                    :handlers (list (list :source 'project-file
                                          :description "Project handler"
                                          :contexts (list "Authored context")))))
            . niwa-hook-audit))
          "PreToolUse hook added context" nil)
         ;; A context edit, collapsed by default.
         ((("Working.\n" . response)
           (,(niwa--format-hook-audit-record
              (list :type 'working-context-edit :status 'applied
                    :removed 2 :kept 3 :condensed 1 :notes 1
                    :before-tokens 9000 :after-tokens 4000))
            . niwa-hook-audit))
          "context edited" nil)))
    (niwa-view-test--with-buffers
      (let ((states (niwa-view-disclosure-settle-test--run
                     data-buf view-buf chunks needle)))
        (unless (eq expected :toggled)
          (should (eq expected (car states))))
        (should (equal (list needle (car states) (car states) (car states))
                       (cons needle (cdr states)))))))

  :doc "a row expanded inside an expanded group stays open after the turn finishes"
  (niwa-view-test--with-buffers
    (let ((reads (cl-loop for i below 4 collect
                          (cons (format "(:name \"read\" :args (:file_path \"/tmp/f%d.el\"))\n\nbody %d\n" i i)
                                (cons 'tool (format "call_%d" i))))))
      (should (equal '(nil nil nil nil)
                     (niwa-view-disclosure-settle-test--run
                      data-buf view-buf (cons '("Working.\n" . response) reads)
                      "read 4 files")))
      (with-current-buffer view-buf
        (goto-char (point-min))
        (search-forward "f1.el")
        (niwa-view-toggle-section)
        (should (string-search "body 1" (buffer-string)))
        (niwa-view--full-rerender)
        (should (string-search "body 1" (buffer-string))))))

  :doc "a running group the reader opened stays open once its calls and turn finish"
  (niwa-view-test--with-buffers
    (niwa-view-test--insert-data data-buf "go\n" nil)
    (let ((turn-start (with-current-buffer data-buf (copy-marker (point-max))))
          (args (cl-loop for i below 4 collect
                         (list :file_path (format "/tmp/f%d.el" i)))))
      (niwa-view-test--insert-data data-buf "Working.\n" 'response)
      (with-current-buffer view-buf
        (niwa-view--full-rerender)
        (setq niwa-view--data-turn-start turn-start)
        (save-excursion
          (goto-char (point-min))
          (search-forward "Assistant")
          (niwa-view-stream-set-in-flight-turn-start (match-beginning 0)))
        (setq niwa-view--pending-tool-calls
              (mapcar (lambda (a)
                        (list (niwa-view--pending-tool-claim-key
                               (list :name "read" :args a))
                              "read" (plist-get a :file_path)))
                      args))
        (niwa-view-render-live-update data-buf)
        (goto-char (point-min))
        (search-forward "running")
        (beginning-of-line)
        (should (get-text-property (point) 'niwa-view-collapsed))
        (niwa-view-toggle-section)
        (should (string-search "f2.el" (buffer-string))))
      (dotimes (i 4)
        (niwa-view-test--insert-data
         data-buf
         (format "(:name \"read\" :args %S)\n\nbody %d\n" (nth i args) i)
         (cons 'tool (format "call_%d" i))))
      (with-current-buffer view-buf
        (setq niwa-view--pending-tool-calls nil)
        (niwa-view-render-live-update data-buf)
        (should (eq nil (niwa-view-disclosure-settle-test--collapsed-at
                         "read 4 files"))))
      (let ((response-start (with-current-buffer data-buf (point-max))))
        (niwa-view-test--insert-data data-buf "Finished.\n" 'response)
        (with-current-buffer data-buf
          (niwa-view-stream-render-response response-start (point-max))))
      (with-current-buffer view-buf
        (should (eq nil (niwa-view-disclosure-settle-test--collapsed-at
                         "read 4 files")))
        (niwa-view--full-rerender)
        (should (eq nil (niwa-view-disclosure-settle-test--collapsed-at
                         "read 4 files")))))))

(niwa-deftest niwa-view--insert-user-message/fold-state
  (:doc "folds opened on the send-time echo stay open once the turn finishes and redraws")
  (niwa-view-test--with-buffers
    (let* ((prompt (mapconcat (lambda (i) (format "prompt line %d" i))
                              (number-sequence 1 20) "\n"))
           (context (concat "<hook-context>\n<hook-event name=\"SessionStart\">\n"
                            "Remember the rules.\n</hook-event>\n</hook-context>"))
           user-source turn-start)
      ;; As the composer does: the transcript first, then the echo.
      (with-current-buffer data-buf
        (goto-char (point-max))
        (let ((body-start (niwa--insert-user-turn (concat prompt "\n\n" context))))
          (setq user-source (niwa-view-disclosure-source-range
                             data-buf body-start (point))))
        (setq turn-start (copy-marker (point))))
      (with-current-buffer view-buf
        (niwa-view-stream-begin-turn
         (niwa-view--insert-user-message prompt nil context nil nil nil nil
                                         user-source)
         turn-start)
        (dolist (needle '("prompt line 1" "hook context added"))
          (goto-char (point-min))
          (search-forward needle (niwa-view-transcript-tail))
          (niwa-view-toggle-section))
        (should (equal '(echo t t)
                       (list 'echo
                             (and (string-search "prompt line 20" (buffer-string)) t)
                             (and (string-search "Remember the rules." (buffer-string)) t)))))
      (let ((response-start (with-current-buffer data-buf (point-max))))
        (niwa-view-test--insert-data data-buf "Done.\n" 'response)
        (with-current-buffer data-buf
          (niwa-view-stream-render-response response-start (point-max))))
      (with-current-buffer view-buf
        (dotimes (pass 2)
          (should (equal (list pass t t)
                         (list pass
                               (and (string-search "prompt line 20" (buffer-string)) t)
                               (and (string-search "Remember the rules." (buffer-string)) t))))
          (niwa-view--full-rerender))))))

(provide 'test-niwa-view-disclosure-settle)
;;; test-niwa-view-disclosure-settle.el ends here
