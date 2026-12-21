;;; test-niwa-view-composer-graphical.el --- Native docked composer tests -*- lexical-binding: t -*-

;;; Commentary:

;; Show a real chat view and edit through Emacs's command loop, on a
;; graphical frame or on the terminal-check pseudo-terminal.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'gptel)
(require 'niwa-chat)
(require 'niwa-tool-ui)
(require 'niwa-hooks)
(require 'niwa-pending-inputs)
(require 'niwa-schedule)
(require 'niwa-skills-core)
(require 'niwa-view)
(require 'niwa-view-composer)
(require 'niwa-view-interaction)
(require 'niwa-view-native)
(require 'niwa-view-redraw)
(require 'niwa-view-render)
(require 'niwa-workspace-schedule)

(declare-function niwa-view-native--stats "ext:niwa-view-native" ())
(require 'niwa-view-composer-test-helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "niwa-view-composer-test-helpers"))

(defun niwa-view-composer-graphical--header (window)
  "Return the rendered header format for WINDOW."
  (format-mode-line (buffer-local-value 'header-line-format (window-buffer window))
                    'header-line window))

(ert-deftest niwa-view-composer-graphical/standing-jobs-hint ()
  "A committed job appears without disturbing the draft or viewport."
  :tags '(niwa-docked-composer)
  (let* ((niwa-view-composer-graphical--allow-batch t)
         (now (float-time (encode-time 0 0 10 22 11 2026)))
         (niwa-schedule-clock (lambda () now))
         (niwa-schedule--workspaces nil) (niwa-schedule--timer nil)
         (system-time-locale "C")
         (niwa-preset--registry '((niwa-standard))))
    (niwa-view-composer-graphical--with-chat
      (let* ((dock (selected-window)) (transcript (niwa-view-transcript-window dock))
             (draft "> first\nsecond line")
             (start (window-start transcript)))
        (goto-char (point-max))
        (insert draft)
        (backward-char 4)
        (let ((caret (point))
              (id (plist-get
                   (niwa-workspace-schedule-create
                    workspace (niwa-workspace-schedule-propose
                               '(:name "Triage" :when "in 15m" :prompt "Review"
                                 :preset niwa-standard :policy (:model-provider "test:model" :reasoning-effort nil))))
                   :id)))
          (unwind-protect
              (progn
                (should (string-search "◷ 10:15" (niwa-view-test--rail-text view-buf)))
                (should (eq dock (selected-window)))
                (should (= start (window-start transcript)))
                (should (= caret (point)))
                (should (equal draft (niwa-view-composer-draft-text view-buf t)))
                (goto-char (point-min))
                (let ((hit (text-property-search-forward 'display "◷ 10:15" t)))
                  (goto-char (prop-match-beginning (should hit)))
                  (if noninteractive (call-interactively (key-binding (kbd "RET")))
                    (niwa-view-composer-graphical--keys "M-<" 'beginning-of-buffer)
                    (niwa-view-composer-graphical--keys "RET" 'niwa-schedules-list-open))
                  (should (derived-mode-p 'niwa-schedules-list-mode))
                  (should (eq workspace (niwa-cockpit-context-workspace)))
                  (call-interactively (key-binding (kbd "q"))))
                (let ((wake (niwa-schedule-create session data-buf "0 7 * * *" "Follow up")))
                  (should (string-search "◷ 10:15 +1" (niwa-view-test--rail-text view-buf)))
                  (niwa-workspace-schedule-set-paused workspace id t)
                  (should (string-search "◷ 23 Nov 07:00" (niwa-view-test--rail-text view-buf)))
                  (when (display-graphic-p)
                    (goto-char (point-min))
                    (let* ((hit (text-property-search-forward 'display "◷ 23 Nov 07:00" t))
                           (pos (posn-at-point (prop-match-beginning (should hit)) dock)))
                      (goto-char caret)
                      (niwa-view-composer-graphical--events
                       (list (list 'mouse-1 pos)) 'niwa-view--click-schedule-hint)
                      (should (derived-mode-p 'niwa-schedules-list-mode))
                      (should (eq workspace (niwa-cockpit-context-workspace)))
                      (call-interactively (key-binding (kbd "q"))))
                    (niwa-view-stream-show-progress view-buf "Checking the patch")
                    (niwa-schedule-change session data-buf (plist-get wake :id) "in 5m")
                    (save-window-excursion
                      (niwa-view-composer-graphical--keys "C-u 2 0 C-x 3" 'split-window-right)
                      (should-not (string-search "◷" (niwa-view-test--rail-text view-buf))))
                    (niwa-view-composer-graphical--keys "C-u 3 2 C-x 3" 'split-window-right)
                    (should (string-search "Checking the patch" (niwa-view-test--rail-text view-buf)))
                    (should-not (string-search "◷" (niwa-view-test--rail-text view-buf))))
                  (niwa-schedule-cancel session data-buf (plist-get wake :id))
                  (should-not (string-search "◷" (niwa-view-test--rail-text view-buf)))))
            (niwa-workspace-schedule-delete workspace id)))))))

(ert-deftest niwa-view-composer-graphical/pair-navigation ()
  "Pair keys leave the draft caret alone and page the paired transcript."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let* ((dock (selected-window))
           (transcript (niwa-view-transcript-window dock)))
      (niwa-view-test--insert-data
       data-buf (mapconcat (lambda (n) (format "Response line %d." n))
                           (number-sequence 1 180) "\n") 'response)
      (with-current-buffer view-buf (niwa-view--full-rerender))
      (niwa-view-transcript-show-end transcript)
      (redisplay t)
      (niwa-view-composer-graphical--type "Keep this draft")
      (let ((caret (point)) (bottom (window-start transcript)))
        (niwa-view-composer-graphical--keys "C-M-S-v" 'scroll-other-window-down)
        (should (< (window-start transcript) bottom))
        (let ((earlier (window-start transcript)))
          (niwa-view-composer-graphical--keys "C-M-v" 'scroll-other-window)
          (should (> (window-start transcript) earlier)))
        (should (eq (selected-window) dock))
        (should (= (point) caret))
        (niwa-view-composer-graphical--keys "C-c C-SPC" 'niwa-view-pair-toggle-focus)
        (should (eq (selected-window) transcript))
        (niwa-view-composer-graphical--keys "C-c C-SPC" 'niwa-view-pair-toggle-focus)
        (should (eq (selected-window) dock))
        (should (= (point) caret))))))

(ert-deftest niwa-view-composer-graphical/draft-height ()
  "A short draft grows, caps with its caret visible, and shrinks again."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let* ((dock (selected-window))
           (transcript (niwa-view-transcript-window dock))
           (pair-height (+ (window-pixel-height dock) (window-pixel-height transcript)))
           (line (frame-char-height))
           (start (niwa-view-composer-draft-start)))
      (niwa-view-composer-graphical--type "First line")
      (niwa-view-composer-graphical--settle)
      (let ((short (window-pixel-height dock)))
        (should (<= (window-body-height dock t) (* 2 line)))
        (niwa-view-composer-graphical--keys "RET" 'newline)
        (niwa-view-composer-graphical--type "Second line")
        (should (= (window-pixel-height dock) (+ short line)))
        (insert (make-string (* 2 pair-height) ?\n) "Last line")
        (niwa-view-composer-graphical--keys "C-e" (key-binding (kbd "C-e")))
        (should (<= (window-pixel-height dock)
                    (/ (+ (window-pixel-height dock) (window-pixel-height transcript)) 3)))
        (should (> (window-pixel-height dock) (+ short line)))
        (should (> (window-start dock) start))
        (should (pos-visible-in-window-p (point) dock))
        (should (string-search (format "↑ %d more" (- (line-number-at-pos (window-start dock)) 2))
                               (niwa-view-composer-graphical--header dock)))
        (niwa-view-composer-graphical--keys "M-<" 'beginning-of-buffer)
        (should-not (string-search " more" (niwa-view-composer-graphical--header dock)))
        (delete-region start (point-max))
        (goto-char start)
        (niwa-view-composer-graphical--type "Short again")
        (should (= (window-pixel-height dock) short))
        (should (= (window-start dock) (point-min)))))))

(ert-deftest niwa-view-composer-graphical/hidden-count-follows-edits-above ()
  "Typing below the hidden lines reuses their count; edits above update it."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let ((dock (selected-window))
          (counts 0))
      (insert (mapconcat (lambda (n) (format "Draft line %d" n))
                         (number-sequence 1 200) "\n"))
      (niwa-view-composer-graphical--settle)
      (let ((label (lambda ()
                     (format "↑ %d more"
                             (- (line-number-at-pos (window-start dock)) 2))))
            (counter (lambda (&rest _) (cl-incf counts))))
        (should (> (window-start dock) (niwa-view-composer-draft-start)))
        (should (string-search (funcall label) (niwa-view-composer-graphical--header dock)))
        (advice-add 'count-screen-lines :before counter)
        (unwind-protect
            (let ((start (window-start dock)))
              (niwa-view-composer-graphical--type "abc")
              (should (= (window-start dock) start))
              (should (zerop counts)))
          (advice-remove 'count-screen-lines counter))
        ;; Keep the window start's position but add a hidden line above it.
        (let ((start (window-start dock))
              (before (funcall label)))
          (save-excursion
            (goto-char (niwa-view-composer-draft-start))
            (delete-char 1)
            (insert "\n"))
          (niwa-view-composer-graphical--settle)
          (should (= (window-start dock) start))
          (should-not (equal before (funcall label)))
          (should (string-search (funcall label)
                                 (niwa-view-composer-graphical--header dock))))))))

(ert-deftest niwa-view-composer-graphical/wrap-in-narrow-split ()
  "Native splitting wraps a single logical line and grows the dock."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let ((dock (selected-window)))
      (insert (string-join (make-list 8 "abcde") " "))
      (niwa-view-composer-graphical--settle)
      (let ((height (window-pixel-height dock)))
        (niwa-view-composer-graphical--keys "C-u 3 2 C-x 3" 'split-window-right)
        (should (< (window-total-width dock) 50))
        (should (= (window-hscroll dock) 0))
        (should (> (window-pixel-height dock) height))
        (should (pos-visible-in-window-p (point-max) dock))))))

(ert-deftest niwa-view-composer-graphical/reopen-dock-at-draft-height ()
  "Restoring a dock for a long draft does not start at a placeholder height."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let* ((dock (selected-window))
           (transcript (niwa-view-transcript-window dock))
           (pair-height (+ (window-pixel-height dock) (window-pixel-height transcript))))
      (insert (mapconcat (lambda (_) "wrapped draft ") (number-sequence 1 500)))
      (select-window transcript)
      (let ((ignore-window-parameters t)) (delete-window dock))
      (let* ((reopened (niwa-view-composer-display transcript))
             (height (window-pixel-height reopened)))
        (should (= height (/ pair-height 3)))
        (should (eq (selected-window) transcript))
        (niwa-view-composer-graphical--settle)
        (should (= (window-pixel-height reopened) height))))))

(ert-deftest niwa-view-composer-graphical/dock-chrome ()
  "The rule is above the rail and the pair's mode line is below the draft."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let* ((dock (selected-window))
           (transcript (niwa-view-transcript-window dock))
           (width (window-pixel-width dock)))
      (should (zerop (window-mode-line-height transcript)))
      (should (> (window-mode-line-height dock) 0))
      (should (> (window-header-line-height dock) 0))
      (when (facep 'header-line-active)
        (with-current-buffer (window-buffer dock)
          (should (memq 'niwa-composer-rule
                        (alist-get 'header-line-active face-remapping-alist)))))
      (dolist (x (list 0 (- width (frame-char-width))))
        (should (eq (posn-area (posn-at-x-y x 0 dock)) 'header-line)))
      (should (eq (posn-area (posn-at-x-y 1 (1- (window-pixel-height dock)) dock))
                  'mode-line))
      (if (display-graphic-p)
          (let* ((x (- (nth 2 (window-inside-pixel-edges dock))
                       (car (window-pixel-edges dock))))
                 (y (window-header-line-height dock))
                 (header (posn-at-x-y x 1 dock t))
                 (object (posn-string header)))
            (should (eq (posn-area (posn-at-x-y x y dock t)) 'right-fringe))
            (should object)
            (should (eq (get-text-property (cdr object) 'face (car object)) 'fringe))
            (should (zerop (car (posn-object-x-y header))))
            (should (= (car (posn-object-width-height header)) (nth 1 (window-fringes dock)))))
        ;; A caret above the end adds Back to bottom even on a single page.
        (set-window-point transcript (with-current-buffer view-buf (point-max)))
        (redisplay t)
        (should (equal (niwa-view-composer-graphical--header dock)
                       (make-string (window-total-width dock) ?─)))))))

(ert-deftest niwa-view-composer-graphical/back-to-bottom ()
  "The native button appears off the end and jumps without selecting the transcript."
  (niwa-view-composer-graphical--with-chat
    (let* ((dock (selected-window))
           (transcript (niwa-view-transcript-window dock)))
      (niwa-view-test--insert-data
       data-buf (mapconcat (lambda (n) (format "Earlier line %d." n))
                           (number-sequence 1 180) "\n") 'response)
      (with-current-buffer view-buf (niwa-view--full-rerender))
      (niwa-view-transcript-show-end transcript)
      (niwa-view-composer-graphical--type "Unsent draft")
      (let ((caret (point)))
        (should (niwa-view-transcript-end-visible-p transcript))
        (should-not (string-search "Back to bottom" (niwa-view-composer-graphical--header dock)))
        (niwa-view-composer-graphical--keys "C-M-S-v" 'scroll-other-window-down)
        (should-not (niwa-view-transcript-end-visible-p transcript))
        (should (string-search "Back to bottom" (niwa-view-composer-graphical--header dock)))
        (let ((pos (cl-loop for x downfrom (1- (window-pixel-width dock)) to 0
                            for pos = (posn-at-x-y x 1 dock)
                            for (string . index) = (posn-string pos)
                            when (and string (get-text-property index 'local-map string))
                            return pos)))
          (should pos)
          (niwa-view-composer-graphical--events
           (list (list 'mouse-1 pos)) 'niwa-composer-back-to-bottom))
        (should (niwa-view-transcript-end-visible-p transcript))
        (should-not (string-search "Back to bottom" (niwa-view-composer-graphical--header dock)))
        (should (eq (selected-window) dock))
        (should (= (point) caret))
        ;; With the end in view, a caret placed above it reads, not follows:
        ;; the button offers the way back.
        (set-window-point transcript
                          (with-current-buffer view-buf
                            (save-excursion (goto-char (point-max))
                                            (search-backward "Earlier line 178."))))
        (niwa-view-composer-graphical--settle)
        (should (niwa-view-transcript-end-visible-p transcript))
        (should (string-search "Back to bottom" (niwa-view-composer-graphical--header dock)))
        (niwa-composer-back-to-bottom (list 'mouse-1 (posn-at-point (point) dock)))
        (niwa-view-composer-graphical--settle)
        (should (= (window-point transcript) (with-current-buffer view-buf (point-max))))
        (should-not (string-search "Back to bottom" (niwa-view-composer-graphical--header dock)))))))

(defun niwa-view-composer-graphical--back-to-bottom-then-stream
    (data-buf view-buf scroll parts &optional before)
  "In DATA-BUF's chat VIEW-BUF, scroll with SCROLL keys, click, stream PARTS.
Call BEFORE on the transcript before the click.  Each part is
\(TEXT GPTEL-PROPS) or a function of the data buffer.  The transcript
end stays visible after the turn starts and after each part."
  (let* ((dock (selected-window))
         (transcript (niwa-view-transcript-window dock)))
    (niwa-view-test--insert-data
     data-buf (mapconcat (lambda (n) (format "Earlier line %d." n))
                         (number-sequence 1 180) "\n")
     'response)
    (niwa-view-test--insert-data
     data-buf "\n(:name \"read\" :args (:file_path \"old.el\"))\n\nOld detail\n"
     '(tool . "b2b-old"))
    (niwa-view-test--insert-data data-buf "Last old line.\n" 'response)
    (with-current-buffer view-buf (niwa-view--full-rerender))
    (niwa-view-transcript-show-end transcript)
    (niwa-view-composer-graphical--settle)
    ;; Leave the transcript caret on the last page's tool row.
    (set-window-point transcript (with-current-buffer view-buf
                                   (save-excursion
                                     (goto-char (point-max))
                                     (search-backward "read: old.el")
                                     (line-beginning-position))))
    (niwa-view-composer-graphical--keys scroll 'scroll-other-window-down)
    (should-not (niwa-view-transcript-end-visible-p transcript))
    (when before (funcall before transcript))
    (let ((pos (cl-loop for x downfrom (1- (window-pixel-width dock)) to 0
                        for pos = (posn-at-x-y x 1 dock)
                        for (string . index) = (posn-string pos)
                        when (and string (get-text-property index 'local-map string))
                        return pos)))
      (should pos)
      (niwa-view-composer-graphical--events
       (list (list 'mouse-1 pos)) 'niwa-composer-back-to-bottom))
    (should (niwa-view-transcript-end-visible-p transcript))
    (with-current-buffer view-buf
      (niwa-view--begin-external-turn
       "Next prompt" (with-current-buffer data-buf (point-max-marker))))
    (niwa-view-composer-graphical--settle)
    (should (niwa-view-transcript-end-visible-p transcript))
    (dolist (part parts)
      (if (functionp part) (funcall part data-buf)
        (niwa-view-test--insert-data data-buf (car part) (cadr part))
        (with-current-buffer view-buf
          (niwa-view--schedule-render 'incremental data-buf 0)))
      (niwa-view-composer-graphical--settle)
      (should (niwa-view-transcript-end-visible-p transcript)))))

(defconst niwa-view-composer-graphical--new-turn
  `(("Streaming response begins.\n" response)
    ("(:name \"grep\" :args (:pattern \"x\"))\n\nGrep detail\n" (tool . "b2b-1"))
    (,(mapconcat (lambda (n) (format "New line %d." n)) (number-sequence 1 30) "\n")
     response)
    ("\n(:name \"read\" :args (:file_path \"new.el\"))\n\nRead detail\n" (tool . "b2b-2"))
    ("Final words.\n" response))
  "A streamed assistant turn mixing text and tool rows.")

(ert-deftest niwa-view-composer-graphical/back-to-bottom-follows-new-turn ()
  "A turn streamed after a page scroll and the button keeps the end visible."
  (niwa-view-composer-graphical--with-chat
    (niwa-view-composer-graphical--back-to-bottom-then-stream
     data-buf view-buf "C-M-S-v" niwa-view-composer-graphical--new-turn)))

(ert-deftest niwa-view-composer-graphical/back-to-bottom-follows-from-tool-caret ()
  "A short scroll keeps the caret on a last-page tool row; output still follows."
  (niwa-view-composer-graphical--with-chat
    (niwa-view-composer-graphical--back-to-bottom-then-stream
     data-buf view-buf "C-u 3 C-M-S-v" niwa-view-composer-graphical--new-turn
     (lambda (transcript)
       (should (eq 'tool-summary (get-text-property (window-point transcript) 'niwa-view-type
                                                    (window-buffer transcript))))))))

(ert-deftest niwa-view-composer-graphical/new-turn-follows-mid-page-caret ()
  "A new turn follows a window showing the end whatever its caret."
  (niwa-view-composer-graphical--with-chat
    (let ((transcript (niwa-view-transcript-window (selected-window))))
      (niwa-view-test--insert-data
       data-buf (mapconcat (lambda (n) (format "Earlier line %d." n))
                           (number-sequence 1 180) "\n")
       'response)
      (with-current-buffer view-buf (niwa-view--full-rerender))
      (niwa-view-transcript-show-end transcript)
      (niwa-view-composer-graphical--settle)
      (set-window-point transcript (with-current-buffer view-buf
                                     (save-excursion
                                       (goto-char (point-max))
                                       (search-backward "Earlier line 178.")
                                       (point))))
      (niwa-view-composer-graphical--settle)
      (should (niwa-view-transcript-end-visible-p transcript))
      (should (pos-visible-in-window-p (window-point transcript) transcript))
      (should (< (window-point transcript) (with-current-buffer view-buf (point-max))))
      (with-current-buffer view-buf
        (niwa-view--begin-external-turn
         "Next prompt" (with-current-buffer data-buf (point-max-marker))))
      (niwa-view-composer-graphical--settle)
      (should (niwa-view-transcript-end-visible-p transcript)))))

(ert-deftest niwa-view-composer-graphical/back-to-bottom-follows-tool-row-update ()
  "A tool row refreshed in place after the button keeps the end visible."
  (niwa-view-composer-graphical--with-chat
    (niwa-view-composer-graphical--back-to-bottom-then-stream
     data-buf view-buf "C-M-S-v"
     `(("Streaming response begins.\n" response)
       ("(:name \"read\" :args (:file_path \"grow.el\"))\n\nShort\n" (tool . "b2b-grow"))
       ,(lambda (data)
          (niwa-view-test--insert-data
           data (mapconcat (lambda (n) (format "Result %d" n)) (number-sequence 1 30) "\n")
           '(tool . "b2b-grow"))
          (with-current-buffer view-buf
            (niwa-view--refresh-tool-row data "b2b-grow")))
       ("\nAfter the tool.\n" response)))))

(niwa-deftest niwa-view-composer-graphical/tool-progress-follows-only-at-end
  (:doc "An expanded tool grows without a new turn while another window reads history."
   :tags (niwa-docked-composer) :quiet t)
  (niwa-view-composer-graphical--with-chat
    (require 'niwa-tool-exec-registration)
    (let ((draft "> quoted\nsecond line")
          (dock (selected-window)))
      (niwa-tool-exec--register)
      (niwa-view-test--insert-data
       data-buf (mapconcat (lambda (n) (format "Earlier line %d.\n" n))
                           (number-sequence 1 180) "") 'response)
      (niwa-view-test--insert-data
       data-buf "(:name \"bash\" :args (:command \"make\"))\n\nStarting build\n"
       '(tool . "build"))
      (with-current-buffer view-buf
        (niwa-view--full-rerender)
        (goto-char (point-min))
        (search-forward "bash: make")
        (niwa-view-toggle-section)
        (should (search-forward "Starting build" nil t)))
      (insert draft)
      (backward-char 4)
      (niwa-view-composer-graphical--keys "C-x 3" 'split-window-right)
      (let* ((live (niwa-view-transcript-window dock))
             (reader (car (remq live (get-buffer-window-list view-buf)))))
        (with-current-buffer view-buf
          (goto-char (point-min))
          (search-forward "Earlier line 30.")
          (set-window-start reader (line-beginning-position))
          (set-window-point reader (search-forward "Earlier line 35.")))
        ;; Only a caret at the end follows; one placed above it reads.
        (niwa-view-transcript-show-end live)
        (set-window-point live (with-current-buffer view-buf (point-max)))
        (niwa-view-composer-graphical--settle)
        (should (niwa-view-transcript-end-visible-p live))
        (should-not (niwa-view-transcript-end-visible-p reader))
        (let ((live-start (window-start live))
              (start (window-start reader)) (reader-point (window-point reader))
              (draft-start (window-start dock)) (draft-point (point)))
          (should (niwa-tool-render-data-update
                   data-buf "build"
                   (list :state 'running :execution-output
                         (mapconcat (lambda (n) (format "Building %d" n))
                                    (number-sequence 1 12) "\n"))))
          (with-current-buffer view-buf
            (should (niwa-view--refresh-tool-row data-buf "build")))
          (niwa-view-composer-graphical--settle)
          (with-current-buffer view-buf
            (save-excursion
              (goto-char (point-max))
              (should (search-backward "Building 12" nil t))))
          (should (niwa-view-transcript-end-visible-p live))
          (should (> (window-start live) live-start))
          (should (= (window-point live) (with-current-buffer view-buf (point-max))))
          (should (= (window-start reader) start))
          (should (= (window-point reader) reader-point))
          (should (eq (selected-window) dock))
          (should (= (window-start dock) draft-start))
          (should (= (point) draft-point))
          (should (equal draft (niwa-view-composer-graphical--draft view-buf))))))))

(ert-deftest niwa-view-composer-graphical/header-reuses-unchanged-transcript ()
  "A dock header does not walk unchanged transcript rows on every format."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let* ((dock (selected-window))
           (transcript (niwa-view-transcript-window dock))
           (queries 0)
           (observe (lambda (original &optional position window partial)
                      (when (and (eq window transcript) (integerp position)
                                 (= position (with-current-buffer view-buf (point-max))))
                        (cl-incf queries))
                      (funcall original position window partial))))
      (niwa-view-test--insert-data
       data-buf (mapconcat (lambda (n) (format "Earlier line %d." n))
                           (number-sequence 1 180) "\n") 'response)
      (with-current-buffer view-buf (niwa-view--full-rerender))
      (niwa-view-transcript-show-end transcript)
      (niwa-view-composer-graphical--settle)
      (unwind-protect
          (progn
            (advice-add 'pos-visible-in-window-p :around observe)
            (dotimes (_ 3)
              (should-not (string-search "Back to bottom"
                                         (niwa-view-composer-graphical--header dock))))
            (should (<= queries 1))
            (set-window-start transcript (with-current-buffer view-buf (point-min)))
            (niwa-view-composer-graphical--settle)
            (should (string-search "Back to bottom"
                                   (niwa-view-composer-graphical--header dock))))
        (advice-remove 'pos-visible-in-window-p observe)))))

(ert-deftest niwa-view-composer-graphical/rail-at-top ()
  "Activity appears on the composer's first line without editing either buffer."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let ((niwa-view-spinner-animate nil)
          (view-text (with-current-buffer view-buf (buffer-string))))
      (niwa-view-composer-graphical--type "unsent draft")
      (let ((draft-start (niwa-view-composer-draft-start))
            (draft-point (point)))
        (niwa-view-stream-show-progress view-buf "Checking the patch")
        (redisplay t)
        (should (pos-visible-in-window-p (point-min)))
        (should (string-search "Checking the patch" (niwa-view-test--rail-text)))
        (should (equal view-text (with-current-buffer view-buf (buffer-string))))
        (should (= draft-start (niwa-view-composer-draft-start)))
        (should (= draft-point (point)))))))

(ert-deftest niwa-view-composer-graphical/pixel-short-dock-keeps-rail ()
  "A dock left a pixel short of its fitted draft keeps the rail in view."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let ((dock (selected-window)))
      (niwa-view-composer-graphical--type "unsent draft")
      (niwa-view-composer-graphical--settle)
      (should (= (window-start dock) (point-min)))
      ;; Line-granular resizes elsewhere in the frame leave such a remainder.
      (let ((window-resize-pixelwise t) (window-min-height 1))
        (window-preserve-size dock nil nil)
        (window-resize dock -1 nil nil t))
      (redisplay t)
      (should (< (window-body-height dock t)
                 (cdr (window-text-pixel-size dock (point-min) (point-max)))))
      ;; A terminal loses a whole row until the deferred fit restores it.
      (unless (display-graphic-p)
        (should (pos-visible-in-window-p (point) dock))
        (niwa-view-composer-graphical--settle))
      (should (= (window-start dock) (point-min))))))

(ert-deftest niwa-view-composer-graphical/taller-header-refits-dock ()
  "A taller header line at the same window height refits the dock."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let ((dock (selected-window))
          (initial header-line-format))
      (niwa-view-composer-graphical--type "unsent draft")
      ;; A terminal header can only grow from zero rows to one.
      (unless (display-graphic-p) (setq-local header-line-format nil))
      (niwa-view-composer-graphical--settle)
      (let ((text (cdr (window-text-pixel-size dock (point-min) (point-max))))
            (header (window-header-line-height dock)))
        ;; Like a header glyph drawn from a taller fallback font.
        (setq-local header-line-format
                    (list initial
                          (propertize " " 'display '(space :width 1 :height 1.5))))
        (niwa-view-composer-graphical--settle)
        (should (> (window-header-line-height dock) header))
        (should (>= (window-body-height dock t) text))
        (should (= (window-start dock) (point-min)))))))

(defun niwa-view-composer-graphical--header-hit (window text)
  "Return a native position for the header control showing TEXT in WINDOW."
  (cl-loop with y = (1+ (window-tab-line-height window))
           for x below (window-pixel-width window)
           for pos = (posn-at-x-y x y window)
           for (string . index) = (posn-string pos)
           when (and (eq (posn-area pos) 'header-line) string (string-search text string)
                     (get-text-property index 'local-map string))
           return pos))

(ert-deftest niwa-view-composer-graphical/pinned-prompt-with-dock-selected ()
  "The pinned prompt stays clickable and follows the paired reader's start."
  (skip-unless (display-graphic-p))
  (niwa-view-composer-graphical--with-chat
    (let* ((dock (selected-window))
           (transcript (niwa-view-transcript-window dock))
           (prompt "Governing prompt.")
           (draft "> end of draft")
           start)
      (niwa-view-test--insert-data data-buf (concat prompt "\n") nil)
      (niwa-view-test--insert-data
       data-buf (apply #'concat (make-list 75 "Assistant text below the prompt.\n")) 'response)
      (with-current-buffer view-buf
        (niwa-view--full-rerender)
        (goto-char (point-min))
        (search-forward "Assistant text below the prompt.")
        (forward-line 4)
        (setq start (point)))
      (set-window-point transcript start)
      (set-window-start transcript start t)
      (insert draft)
      (niwa-view-composer-graphical--settle)
      (should (eq dock (selected-window)))
      (should (niwa-view-composer-graphical--header-hit transcript prompt))
      (should (= (point) (point-max)))
      (should (= (window-start transcript) start))
      (should (equal draft (niwa-view-composer-graphical--draft view-buf)))
      (niwa-view-composer-graphical--keys "C-x 3" 'split-window-right)
      (let* ((other (car (remq transcript (get-buffer-window-list view-buf))))
             (other-dock (niwa-view-composer-window other))
             (top (with-current-buffer view-buf (point-min))))
        (should other-dock)
        (set-window-point other top)
        (set-window-start other top t)
        (select-window other-dock)
        (niwa-view-composer-graphical--settle)
        (should-not (niwa-view-composer-graphical--header-hit other prompt))
        (should (niwa-view-composer-graphical--header-hit transcript prompt))))))

(ert-deftest niwa-view-composer-graphical/pending-count-with-rail-offscreen ()
  "An arriving card has a clickable count even when the draft hides the rail."
  (niwa-view-composer-graphical--with-chat
    (let* ((dock (selected-window))
           (transcript (niwa-view-transcript-window dock))
           (draft (concat "> unfinished prompt\n"
                          (make-string (frame-height) ?\n) "Last line")))
      (insert draft)
      (niwa-view-composer-graphical--keys "M->" 'end-of-buffer)
      (let ((caret (point)) (start (window-start dock)))
        (should-not (pos-visible-in-window-p (point-min) dock))
        (should (pos-visible-in-window-p caret dock))
        (with-current-buffer view-buf
          (niwa-view--interaction-register
           '(:kind ask :id test-question :count 1 :body "A pending question.\n")))
        (redisplay)
        (should (eq dock (selected-window)))
        (should (= caret (point)))
        (should (= start (window-start dock)))
        (should (equal draft (niwa-view-composer-graphical--draft view-buf)))
        (should (niwa-view-composer-graphical--header-hit dock "1 question"))
        (when (display-graphic-p)
          (let* ((header (niwa-composer--top-line))
                 (rule (list :overline (face-foreground 'niwa-composer-rule nil t)))
                 (pending (get-text-property (string-search "1 question" header) 'face header))
                 (more (get-text-property (string-search " more" header) 'face header)))
            ;; The glyph carries the colour; the count is bold, since
            ;; `warning' text is 2.3:1 on the stock light theme.
            (should (member 'warning
                            (get-text-property (string-search "⚠" header)
                                               'face header)))
            (should (member 'bold pending))
            (should-not (member 'warning pending))
            (should (member 'shadow more))
            (should (member rule pending))
            (should (member rule more))))
        (niwa-view-composer-graphical--keys "M-<" 'beginning-of-buffer)
        (should (pos-visible-in-window-p (point-min) dock))
        (should (string-search "1 question" (niwa-view-test--rail-text)))
        (should-not (niwa-view-composer-graphical--header-hit dock "1 question"))
        (niwa-view-composer-graphical--keys "M->" 'end-of-buffer)
        (let ((pos (niwa-view-composer-graphical--header-hit dock "1 question")))
          (should pos)
          (niwa-view-composer-graphical--events
           (list (list 'mouse-1 pos)) 'niwa-view--click-rail-attention))
        (should (eq transcript (selected-window)))
        (should (eq 'test-question (get-text-property (point) 'niwa-view-interaction-id)))
        (niwa-view-composer-graphical--keys "C-c C-SPC" 'niwa-view-pair-toggle-focus)
        (with-current-buffer view-buf
          (niwa-view--interaction-unregister 'test-question))
        (redisplay)
        (should (eq dock (selected-window)))
        (should (= caret (point)))
        (should-not (niwa-view-composer-graphical--header-hit dock "1 question"))))))

(ert-deftest niwa-view-composer-graphical/rail-power-policy ()
  "The activity animates under full power and holds under a zero battery cap."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let ((niwa-view-spinner-style 'ascii)
          (niwa-view-spinner-animate t)
          (niwa-view-spinner-power-policy 'save)
          (niwa-view-spinner-battery-framerate 0)
          (niwa-view-native-enabled nil)
          (chat-frame (selected-frame))
          (native-focus (symbol-function 'frame-focus-state))
          (activity "Checking power policy"))
      ;; The private compositor presents the frame without granting it seat focus.
      (cl-letf (((symbol-function 'frame-focus-state)
                 (lambda (&optional frame)
                   (or (and (display-graphic-p chat-frame)
                            (eq (or frame (selected-frame)) chat-frame))
                       (funcall native-focus frame)))))
        (cl-labels ((sample ()
                      (let* ((rail (niwa-view-test--rail-text))
                             (end (string-search activity rail)))
                        (should end)
                        (substring rail 0 end))))
          (niwa-view-stream-show-progress view-buf activity)
          (redisplay t)
          (let ((resting (sample)))
            (sit-for 0.4)
            (should (equal resting (sample)))
            (let ((niwa-view-spinner-power-policy 'full)
                  (deadline (+ (float-time) 2)))
              (niwa-view-stream-show-progress view-buf activity)
              (while (and (equal resting (sample)) (< (float-time) deadline))
                (sit-for 0.04))
              (should-not (equal resting (sample))))))))))

(ert-deftest niwa-view-composer-graphical/rail-frame-does-not-dirty-transcript-chrome ()
  "Portable rail animation does not force the transcript's mode line to update."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let ((niwa-view-spinner-style 'ascii)
          (niwa-view-spinner-animate t)
          (niwa-view-spinner-power-policy 'full)
          (niwa-view-native-enabled nil)
          (chat-frame (selected-frame))
          (native-focus (symbol-function 'frame-focus-state))
          (updates 0))
      (cl-letf (((symbol-function 'frame-focus-state)
                 (lambda (&optional frame)
                   (or (and (display-graphic-p chat-frame)
                            (eq (or frame (selected-frame)) chat-frame))
                       (funcall native-focus frame)))))
        (niwa-view-stream-show-progress view-buf "Checking animation")
        (redisplay t)
        (let* ((deadline (+ (float-time) 2))
               (before (niwa-view-test--rail-text))
               (column (string-search "Checking animation" before))
               (observe (lambda (&rest _)
                          (when (eq (current-buffer) view-buf) (cl-incf updates)))))
          (should column)
          (unwind-protect
              (progn
                (advice-add 'set-buffer-modified-p :before observe)
                (while (and (eq t (compare-strings before 0 column
                                                  (niwa-view-test--rail-text) 0 column))
                            (< (float-time) deadline))
                  (sit-for 0.01))
                (should-not (eq t (compare-strings before 0 column
                                                   (niwa-view-test--rail-text) 0 column)))
                (should (zerop updates)))
            (advice-remove 'set-buffer-modified-p observe)))))))

(ert-deftest niwa-view-composer-graphical/rail-presents-native-frames ()
  "A Wayland surface fits the activity cell between the badge and elapsed time."
  (niwa-view-composer-graphical--with-chat
    (when (niwa-view-native-available-p (selected-frame))
      (let* ((chat-frame (selected-frame))
             (native-focus (symbol-function 'frame-focus-state))
             (niwa-view-spinner-style 'shimmer)
             (niwa-view-spinner-power-policy 'full)
             (niwa-view-spinner-animate t)
             (before (niwa-view-native--stats)))
        (cl-letf (((symbol-function 'frame-focus-state)
                   (lambda (&optional frame)
                     (or (eq (or frame (selected-frame)) chat-frame)
                         (funcall native-focus frame)))))
          (niwa-view-stream-show-progress view-buf "Working on the benchmark request")
          (redisplay t)
          (let ((deadline (+ (float-time) 2)))
            (while (and (<= (aref (niwa-view-native--stats) 1) (1+ (aref before 1)))
                        (< (float-time) deadline))
              (sit-for 0.02)))
          (should (= (aref (niwa-view-native--stats) 0) (1+ (aref before 0))))
          (should (> (aref (niwa-view-native--stats) 1) (1+ (aref before 1))))
          (let ((dock (selected-window)))
            (dolist (window (list dock (niwa-view-transcript-window dock)))
              (select-window window)
              (redisplay t)
              (with-current-buffer (window-buffer dock)
                (let ((deadline (+ (float-time) 2)))
                  (while (and (not niwa-view-native--entries) (< (float-time) deadline))
                    (sit-for 0.02)))
                ;; Check the surface actually placed before redisplay, not
                ;; a fresh measurement after Emacs has settled the header.
                (let ((geometry (cadr (nth 3 (car niwa-view-native--entries)))))
                  (should (= (aref geometry 1)
                             (cadr (window-inside-pixel-edges dock)))))))))))))

(ert-deftest niwa-view-composer-graphical/rail-visits-card ()
  "A question announces itself in the dock without moving the transcript."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let* ((composer (selected-window))
           (transcript (get-buffer-window view-buf (selected-frame)))
           (niwa-view-spinner-animate nil)
           answered)
      (with-current-buffer view-buf
        (let ((inhibit-read-only t))
          (goto-char (point-min))
          (insert (make-string 75 ?\n)))
        (set-window-point transcript (point-min))
        (set-window-start transcript (point-min)))
      (redisplay t)
      (should (< (window-end transcript) (with-current-buffer view-buf (point-max))))
      (niwa-view-composer-graphical--type "unsent draft")
      (backward-char 5)
      (let ((offset (- (point) (niwa-view-composer-draft-start)))
            (start (window-start transcript)))
        (with-current-buffer data-buf
          (niwa-tool-ask-ui-show
           (lambda (answer) (setq answered answer))
           [(:question "Use the dock?" :options ["Yes" "No"])]))
        (redisplay t)
        (should (eq composer (selected-window)))
        (should (= start (window-start transcript)))
        (should (string-search "1 question" (niwa-view-test--rail-text)))
        (niwa-view-composer-graphical--keys "C-c C-j" 'niwa-view-jump-to-interaction)
        (should (eq transcript (selected-window)))
        (should (get-text-property (point) 'niwa-prompt-focus))
        (niwa-view-composer-graphical--keys "RET" (key-binding (kbd "RET")))
        (niwa-view-composer-graphical--keys "C-c C-c" (key-binding (kbd "C-c C-c")))
        (should (string-match-p "A1: Yes" answered))
        (should (eq composer (selected-window)))
        (should (= offset (- (point) (niwa-view-composer-draft-start))))
        (should (equal "unsent draft" (niwa-view-composer-graphical--draft view-buf)))
        (should-not (string-search "1 question" (niwa-view-test--rail-text)))))))

(ert-deftest niwa-view-composer-graphical/transcript-chrome-width ()
  "A narrow dock does not shrink the transcript's status chrome."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let* ((composer (selected-window))
           (transcript (get-buffer-window view-buf (selected-frame)))
           (width (window-body-width transcript)))
      (set-window-margins composer (/ width 4) (/ width 4))
      (redisplay t)
      (should (< (window-body-width composer) width))
      (with-current-buffer view-buf
        (should (= width (niwa-view-zone-width)))))))

(ert-deftest niwa-view-composer-graphical/docked-typing ()
  "Show selects an ordinary composer split and typing stays out of the transcript."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let* ((composer (niwa-view-composer-buffer view-buf))
           (window (selected-window))
           (transcript (get-buffer-window view-buf (selected-frame)))
           (view-text (with-current-buffer view-buf (buffer-string))))
      (should (buffer-live-p composer))
      (should-not (eq composer view-buf))
      (should (eq (window-buffer window) composer))
      (should (eq (window-in-direction 'below transcript) window))
      (should (= (window-pixel-left window) (window-pixel-left transcript)))
      (should (= (window-pixel-width window) (window-pixel-width transcript)))
      (should-not (window-parameter window 'window-side))
      (should (string-search "An earlier response." view-text))
      (should-not (niwa-pending-inputs--event-wake-refusal session data-buf view-buf))
      (niwa-view-composer-graphical--type "> unsent draft")
      (niwa-view-composer-graphical--keys "RET" 'newline)
      (niwa-view-composer-graphical--type "second line")
      (should (eq (selected-window) window))
      (should (equal "> unsent draft\nsecond line"
                     (niwa-view-composer-graphical--draft view-buf)))
      (should-not (niwa-pending-inputs--event-wake-refusal session data-buf view-buf))
      (should (equal view-text (with-current-buffer view-buf (buffer-string)))))))

(defun niwa-view-composer-graphical--faces-match (from to)
  "Check the draft's faces from FROM to TO against whole-draft fontification."
  (let* ((start (niwa-view-composer-draft-start))
         (reference (niwa-view--fontify-as
                     (buffer-substring-no-properties start (point-max))
                     'markdown-mode)))
    (cl-loop for pos from from below to
             do (should (equal (list pos (get-text-property pos 'font-lock-face))
                               (list pos (get-text-property (- pos start) 'font-lock-face
                                                            reference)))))))

(defun niwa-view-composer-graphical--check-faces ()
  "Redisplay, then show and check the whole draft."
  (niwa-view-composer-graphical--settle)
  (jit-lock-fontify-now (niwa-view-composer-draft-start) (point-max))
  (niwa-view-composer-graphical--faces-match (niwa-view-composer-draft-start) (point-max)))

(defun niwa-view-composer-graphical--goto (text)
  "Move to the start of TEXT in the draft."
  (goto-char (niwa-view-composer-draft-start))
  (search-forward text)
  (goto-char (match-beginning 0)))

(defun niwa-view-composer-graphical--fixture (text)
  "Replace the draft with TEXT and check its faces."
  (delete-region (niwa-view-composer-draft-start) (point-max))
  (goto-char (point-max))
  (insert text)
  (niwa-view-composer-graphical--check-faces))

(defun niwa-view-composer-graphical--emphasis-p (text)
  "Return non-nil when the text just after the first TEXT is emphasized."
  (save-excursion
    (niwa-view-composer-graphical--goto text)
    (memq 'markdown-ts-emphasis
          (ensure-list (get-text-property (+ (point) (length text)) 'font-lock-face)))))

(ert-deftest niwa-view-composer-graphical/faces-match-whole-draft ()
  "Edits restyle other lines as fontifying the whole draft would."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (skip-unless (niwa-view--markdown-fontify-mode))
    ;; A Setext underline restyles the line above it; undo restores it.
    (niwa-view-composer-graphical--fixture "Heading candidate\nsecond line\n\nAfter *x*.")
    (should-not (get-text-property (1+ (niwa-view-composer-draft-start)) 'font-lock-face))
    (niwa-view-composer-graphical--goto "second line")
    (end-of-line)
    (niwa-view-composer-graphical--keys "RET" 'newline)
    ;; Queued events add no automatic undo boundaries, so mark the underline
    ;; as its own change group; a motion command keeps insertion from
    ;; amalgamating across the first boundary.
    (niwa-view-composer-graphical--keys "C-b" 'backward-char)
    (niwa-view-composer-graphical--keys "C-f" 'forward-char)
    (undo-boundary)
    (niwa-view-composer-graphical--type "===")
    (undo-boundary)
    (niwa-view-composer-graphical--check-faces)
    (should (get-text-property (1+ (niwa-view-composer-draft-start)) 'font-lock-face))
    (niwa-view-composer-graphical--keys "C-/" 'undo)
    (should (string-search "second line\n\n\nAfter" (niwa-view-composer-draft-text view-buf t)))
    (niwa-view-composer-graphical--check-faces)
    (should-not (get-text-property (1+ (niwa-view-composer-draft-start)) 'font-lock-face))
    ;; A heading split off a paragraph's end unpairs emphasis above it.
    (niwa-view-composer-graphical--fixture "First *line\nmiddle\nend* line\n\nAfter *x*.")
    (should (niwa-view-composer-graphical--emphasis-p "First *"))
    (niwa-view-composer-graphical--goto "end*")
    (niwa-view-composer-graphical--type "# ")
    (niwa-view-composer-graphical--check-faces)
    (should-not (niwa-view-composer-graphical--emphasis-p "First *"))
    ;; Removing an opener ends emphasis on the next line.
    (niwa-view-composer-graphical--fixture "First *line\nsecond* line\n\nAfter *x*.")
    (should (niwa-view-composer-graphical--emphasis-p "line\nsec"))
    (niwa-view-composer-graphical--goto "*line")
    (delete-char 1)
    (niwa-view-composer-graphical--check-faces)
    (should-not (niwa-view-composer-graphical--emphasis-p "line\nsec"))
    ;; A fence opened far above and closed far below restyles later blocks.
    (niwa-view-composer-graphical--fixture
     (mapconcat (lambda (n) (format "Filler %d with *emphasis*." n))
                (number-sequence 1 60) "\n\n"))
    (should (niwa-view-composer-graphical--emphasis-p "Filler 55 with *"))
    (goto-char (niwa-view-composer-draft-start))
    (insert "```\n")
    (niwa-view-composer-graphical--check-faces)
    (should-not (niwa-view-composer-graphical--emphasis-p "Filler 55 with *"))
    (niwa-view-composer-graphical--goto "Filler 50")
    (insert "```\n")
    (niwa-view-composer-graphical--check-faces)
    (should (niwa-view-composer-graphical--emphasis-p "Filler 55 with *"))
    ;; Fences inside a quote and a list item restyle their later lines.
    (niwa-view-composer-graphical--fixture "> quoted *a*\n> more *b*\n\nAfter *c*.")
    (should (niwa-view-composer-graphical--emphasis-p "> more *"))
    (niwa-view-composer-graphical--goto "> quoted")
    (end-of-line)
    (insert "\n> ```")
    (niwa-view-composer-graphical--check-faces)
    (should-not (niwa-view-composer-graphical--emphasis-p "> more *"))
    (niwa-view-composer-graphical--fixture "- item *one*\n\n  more *two*\n\nAfter *c*.")
    (should (niwa-view-composer-graphical--emphasis-p "more *"))
    (niwa-view-composer-graphical--goto "- item")
    (end-of-line)
    (insert "\n  ```")
    (niwa-view-composer-graphical--check-faces)
    (should-not (niwa-view-composer-graphical--emphasis-p "more *"))
    ;; A large yank.
    (niwa-view-composer-graphical--fixture "Intro *x*.\n\n")
    (kill-new (mapconcat (lambda (n) (format "Yanked *%d* with `code`\n\n```\nin *fence*\n```" n))
                         (number-sequence 1 40) "\n\n"))
    (goto-char (point-max))
    ;; `yank' names itself as the command for a following `yank-pop'.
    (niwa-view-composer-graphical--keys "C-y" 'yank)
    (niwa-view-composer-graphical--check-faces)))

(ert-deftest niwa-view-composer-graphical/keystroke-fontifies-its-block ()
  "Typing in a long draft fontifies the edited block, not the whole draft."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (skip-unless (niwa-view--markdown-fontify-mode))
    (insert (mapconcat (lambda (n) (format "Paragraph %d with *emphasis*." n))
                       (number-sequence 1 600) "\n\n"))
    (niwa-view-composer-graphical--settle)
    (let* ((fontified 0)
           (count (lambda (&optional beg end)
                    (when (eq (current-buffer) niwa-view--markdown-fontify-buffer)
                      (cl-incf fontified (- (or end (point-max)) (or beg (point-min))))))))
      (advice-add 'font-lock-ensure :before count)
      (unwind-protect (niwa-view-composer-graphical--type "x")
        (advice-remove 'font-lock-ensure count))
      ;; The draft holds about 20,000 characters.
      (should (< 0 fontified 500)))))

(ert-deftest niwa-view-composer-graphical/caret-stays-in-draft ()
  "Motion above the draft stops at its start, so typing and selection edit it."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let ((start (niwa-view-composer-draft-start)))
      (niwa-view-composer-graphical--type "abc")
      (niwa-view-composer-graphical--keys "C-p" 'previous-line)
      (should (= (point) start))
      (niwa-view-composer-graphical--type "x")
      (niwa-view-composer-graphical--keys "<up>" 'previous-line)
      (niwa-view-composer-graphical--type "y")
      (niwa-view-composer-graphical--keys "M-<" 'beginning-of-buffer)
      (niwa-view-composer-graphical--type "z")
      (should (equal "zyxabc" (niwa-view-composer-graphical--draft view-buf)))
      (niwa-view-composer-graphical--keys "C-x h" 'mark-whole-buffer)
      (niwa-view-composer-graphical--keys "DEL" 'delete-backward-char)
      (should (equal "" (niwa-view-composer-graphical--draft view-buf)))
      (should (= (point) start))
      ;; Clicking the rail's pending count visits the card and keeps the caret.
      (niwa-view-composer-graphical--type "unsent draft")
      (backward-char 5)
      (let ((caret (point))
            (transcript (niwa-view-transcript-window))
            (dock (selected-window)))
        (with-current-buffer data-buf
          (niwa-tool-ask-ui-show #'ignore [(:question "Use the dock?" :options ["Yes" "No"])]))
        (redisplay t)
        (let ((pos (cl-loop with y = (+ (window-header-line-height dock)
                                         (window-tab-line-height dock))
                            for x below (window-pixel-width dock)
                            for pos = (posn-at-x-y x y dock)
                            for (string . index) = (posn-string pos)
                            when (and string (get-text-property index 'keymap string))
                            return pos)))
          (should pos)
          (niwa-view-composer-graphical--events
           (list (list 'down-mouse-1 pos) (list 'mouse-1 pos))
           'niwa-view--click-rail-attention))
        (should (eq transcript (selected-window)))
        (should (get-text-property (point) 'niwa-prompt-focus))
        (niwa-view-composer-graphical--keys "C-c C-SPC" 'niwa-view-pair-toggle-focus)
        (should (eq dock (selected-window)))
        (should (= caret (point)))))))

(ert-deftest niwa-view-composer-graphical/yank-keeps-draft-reachable ()
  "Yanked prompt text stays reachable for the caret."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let ((start (niwa-view-composer-draft-start)))
      (kill-new (propertize "copied" 'cursor-intangible t))
      (niwa-view-composer-graphical--keys "C-y" 'yank)
      (should (equal "copied" (niwa-view-composer-graphical--draft view-buf)))
      (niwa-view-composer-graphical--keys "C-b" 'backward-char)
      (should (= (point) (+ start 5))))))

(ert-deftest niwa-view-composer-graphical/send-and-history ()
  "Send folds the echo and clears input; history restores an unfinished draft."
  :tags '(niwa-docked-composer)
  (niwa-test--with-captured-diagnostics nil
    (niwa-view-composer-graphical--with-chat
      (let ((niwa-view-user-input-collapse-line-threshold 1)
            (submitted "Submitted once\nA folded line")
            requests)
        (cl-letf (((symbol-function 'gptel-send)
                   (lambda (&rest _) (push (current-buffer) requests))))
          (niwa-view-composer-graphical--type "Submitted once")
          (niwa-view-composer-graphical--keys "RET" 'newline)
          (niwa-view-composer-graphical--type "A folded line")
          (niwa-view-composer-graphical--keys "C-c RET" 'niwa-view-send))
        (should (equal requests (list data-buf)))
        (should (equal "" (niwa-view-composer-graphical--draft view-buf)))
        (with-current-buffer data-buf
          (should (string-search submitted (buffer-string))))
        (with-current-buffer view-buf
          (should (string-search "Submitted once (+1 line)" (buffer-string)))
          (should-not (string-search "A folded line" (buffer-string))))
        (niwa-view-composer-graphical--type "Keep this unfinished draft")
        (niwa-view-composer-graphical--keys "M-p" 'niwa-view-history-previous)
        (should (equal submitted (niwa-view-composer-graphical--draft view-buf)))
        (niwa-view-composer-graphical--keys "M-n" 'niwa-view-history-next)
        (should (equal "Keep this unfinished draft"
                       (niwa-view-composer-graphical--draft view-buf)))))))

(ert-deftest niwa-view-composer-graphical/send-keeps-transcript-still ()
  "Sending a tall draft fits the composer before the echo is placed.
The space the draft leaves takes the echo, so the text above stays put."
  :tags '(niwa-docked-composer)
  (niwa-test--with-captured-diagnostics nil
    (niwa-view-composer-graphical--with-chat
      (let* ((niwa-view-user-input-collapse-line-threshold 1)
             (dock (selected-window))
             (transcript (niwa-view-transcript-window dock))
             (reference nil))
        (niwa-view-test--insert-data
         data-buf (mapconcat (lambda (n) (format "Earlier line %d." n))
                             (number-sequence 1 180) "\n")
         'response)
        (with-current-buffer view-buf (niwa-view--full-rerender))
        (niwa-view-transcript-show-end transcript)
        (niwa-view-composer-graphical--settle)
        (setq reference (with-current-buffer view-buf
                          (save-excursion (goto-char (point-max))
                                          (search-backward "Earlier line 180."))))
        (cl-letf (((symbol-function 'gptel-send) #'ignore))
          (niwa-view-composer-graphical--type "A tall draft")
          (dotimes (n 10)
            (niwa-view-composer-graphical--keys "RET" 'newline)
            (niwa-view-composer-graphical--type (format "Draft line %d" n)))
          (niwa-view-composer-graphical--settle)
          (should (niwa-view-transcript-end-visible-p transcript))
          (let ((before (cadr (pos-visible-in-window-p reference transcript t))))
            (should before)
            (niwa-view-composer-graphical--keys "C-c RET" 'niwa-view-send)
            (niwa-view-composer-graphical--settle)
            (should (equal "" (niwa-view-composer-graphical--draft view-buf)))
            (should (niwa-view-transcript-end-visible-p transcript))
            (should (equal before
                           (cadr (pos-visible-in-window-p reference transcript t))))))))))

(ert-deftest niwa-view-composer-graphical/completion ()
  "Native completion extends mention, skill and slash tokens in the composer."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let ((suggest-key-bindings nil)
          (skill (file-name-concat root ".niwa/skills/graphical-skill/SKILL.md")))
      (make-directory (file-name-directory skill) t)
      (with-temp-file skill
        (insert "---\nname: graphical-skill\ndescription: A completion fixture.\n---\n\nReview the fixture.\n"))
      (niwa-skills-install session data-buf)
      (dolist (pair '(("@fi" . "@file:") ("$graphical-sk" . "$graphical-skill")
                      ("/hel" . "/help")))
        (niwa-view-composer-replace "" view-buf)
        (niwa-view-composer-graphical--type (car pair))
        (niwa-view-composer-graphical--events
         (append (kbd "M-x") "completion-at-point" (listify-key-sequence (kbd "RET")))
         'completion-at-point)
        (should (equal (cdr pair)
                       (string-trim-right
                        (niwa-view-composer-graphical--draft view-buf))))))))

(ert-deftest niwa-view-composer-graphical/async-send-keeps-new-input ()
  "An accepted prompt leaves edits made while UserPromptSubmit is pending."
  (niwa-test--with-captured-diagnostics nil
    (niwa-view-composer-graphical--with-chat
      (let* (;; User command hooks run from the rule source directory.
             (user-emacs-directory root)
             (release (file-name-concat root "release-hook"))
             (niwa-hook-rules
              `((UserPromptSubmit
                 ((:matcher "*"
                   :hooks ((:type command :timeout 10 :fail-closed t
                            :command ,(format "while [ ! -e %s ]; do sleep .02; done; printf '{}'"
                                              (shell-quote-argument release)))))))))
             (window (selected-window))
             requests)
        (cl-letf (((symbol-function 'gptel-send)
                   (lambda (&rest _) (push (current-buffer) requests))))
          (unwind-protect
              (progn
                (niwa-view-composer-graphical--type "First draft")
                (niwa-view-composer-graphical--keys "C-c RET" 'niwa-view-send)
                (should-not requests)
                (niwa-view-composer-graphical--keys "C-c C-u" 'niwa-view-history-clear-input)
                (niwa-view-composer-graphical--type "> later draft")
                (niwa-view-composer-graphical--keys "RET" 'newline)
                (niwa-view-composer-graphical--type "second line")
                (let ((caret (point)))
                  (write-region "" nil release nil 'silent)
                  (let ((deadline (+ (float-time) 5)))
                    (while (and (not requests) (< (float-time) deadline))
                      (accept-process-output nil 0.02)))
                  (ert-info ((format "Hook log: %S; diagnostics: %s"
                                     (niwa-session-hook-log session)
                                     niwa-test--captured))
                    (should (equal requests (list data-buf)))
                    (should (eq (plist-get (car (last (niwa-session-hook-log session)))
                                           :status)
                                'ok)))
                  (should (equal "> later draft\nsecond line"
                                 (niwa-view-composer-graphical--draft view-buf)))
                  (should (eq window (selected-window)))
                  (should (= caret (point)))
                  (with-current-buffer data-buf
                    (should (string-search "First draft" (buffer-string)))
                    (should-not (string-search "later draft" (buffer-string))))))
            (unless requests
              (with-current-buffer view-buf
                (niwa-view--cancel-pending-submission))
              (write-region "" nil release nil 'silent))))))))

(ert-deftest niwa-view-composer-graphical/paged-readers ()
  "Loading a distant page leaves the reader and dock where they were."
  :tags '(niwa-docked-composer)
  (niwa-view-composer-graphical--with-chat
    (let* ((dock (selected-window)) (reader (niwa-view-transcript-window dock))
           (niwa-view-render-page-bytes 2048) (isearch-forward nil))
      (dotimes (i 80)
        (niwa-view-test--insert-data data-buf (format "Prompt %d\n" i) nil)
        (niwa-view-test--insert-data data-buf (format "Answer %02d %s\n" i (make-string 400 ?x)) 'response))
      (insert "> draft\nsecond line")
      (let ((caret (point)))
        (with-current-buffer view-buf
          (niwa-view--full-rerender)
          (should-not (string-search "Answer 30" (buffer-string)))
          (let ((other (split-window reader nil 'below)))
            (set-window-point other (point-max))
            (goto-char (point-max))
            (should (funcall (isearch-search-fun) "Answer 30" nil t))
            (set-window-start reader (line-beginning-position) t)
            (set-window-point reader (+ (point) 3))
            (redisplay t)
            (let ((y (niwa-view--position-screen-y (window-point reader) reader))
                  (vscroll (window-vscroll reader t)))
              (niwa-view--resume-on-window-resize reader)
              (niwa-view-composer-graphical--settle)
              (should (equal y (niwa-view--position-screen-y (window-point reader) reader)))
              (should (= vscroll (window-vscroll reader t)))
              (should (equal "Prompt 30" (cdr (niwa-view--pinned-prompt reader))))
              (should-not (string-search "Answer 50" (buffer-string)))
              (should (string-search "Answer 79" (buffer-string))))))
        (should (eq dock (selected-window)))
        (should (= caret (point)))
        (should (equal "> draft\nsecond line" (niwa-view-composer-graphical--draft view-buf)))))))

(provide 'test-niwa-view-composer-graphical)
;;; test-niwa-view-composer-graphical.el ends here
