;;; niwa-continuation-calibration.el --- Replay continuation estimates -*- lexical-binding: t -*-

;;; Commentary:

;; Offline comparison for docs/compaction.md.  Only recorded estimates and
;; counts are available, not the request bodies needed for exact replay.

;;; Code:

(require 'cl-lib)
(require 'seq)

(defun niwa-calibration--input (usage)
  "Return positive measured input for complete USAGE, or nil."
  (when (eq (plist-get usage :usage-status) 'complete)
    (let ((total (+ (plist-get usage :input-tokens) (plist-get usage :cached-tokens))))
      (and (> total 0) total))))

(defun niwa-calibration--results (tools request)
  "Estimate TOOLS for REQUEST when receipts and finishes match."
  (let (received finished (chars 0))
    (dolist (tool tools)
      (when (equal request (plist-get tool :request-id))
        (let ((id (or (plist-get tool :tool-use-id) (plist-get tool :tool-name))))
          (if (eq (plist-get tool :event) 'tool-received)
              (push id received)
            (push id finished)
            (setq chars (and chars (plist-get tool :result-chars)
                             (+ chars (plist-get tool :result-chars))))))))
    (and chars received (not (memq nil received)) (not (memq nil finished))
         (equal (sort received #'string<) (sort finished #'string<))
         (/ chars 4))))

(defun niwa-calibration--match (previous gate start finish)
  "Match PREVIOUS usage and GATE to a successful root START and FINISH."
  (let ((id (plist-get gate :request-id))
        (baseline (plist-get gate :provider-context-usage)))
    (and id (not (plist-get gate :admitted))
         (equal id (plist-get gate :baseline-request-id))
         (eq (plist-get start :stage) 'start)
         (plist-get start :call-id)
         (equal (plist-get start :call-id) (plist-get finish :call-id))
         (cl-every (lambda (call)
                     (and (equal id (plist-get call :request-id))
                          (equal (plist-get gate :target-model) (plist-get call :model))
                          (equal (plist-get start :backend) (plist-get call :backend))))
                   (list previous start finish))
         (cl-every (lambda (call)
                     (and (eq (plist-get call :stage) 'finish)
                          (eq (plist-get call :outcome) 'success)
                          (niwa-calibration--input call)))
                   (list previous finish))
         (equal (niwa-calibration--input previous) (niwa-calibration--input baseline))
         (equal (plist-get previous :output-tokens) (plist-get baseline :output-tokens)))))

(defun niwa-calibration--session (file)
  "Return matched error rows from FILE, excluding overlapping root turns."
  (let (events tools active ambiguous rows last-finish)
    (with-temp-buffer
      (insert-file-contents file)
      ;; Filter event kinds before reading large logs, never printed IDs:
      ;; the reader resolves shared strings written as #1=... and #1#.
      (let ((read-circle t))
        (while (re-search-forward
                (rx ":event " (or "provider-call" "compaction-threshold-evaluated"
                                  "tool-received" "tool-finished") " ") nil t)
          (beginning-of-line)
          (let* ((e (read (current-buffer))) (id (plist-get e :request-id)))
            (pcase (plist-get e :event)
              ('provider-call
               (when (eq (plist-get e :workload) 'root)
                 (if (eq (plist-get e :stage) 'start)
                     (progn (when (member id active) (push id ambiguous))
                            (push id active))
                   (setq active (remove id active)))
                 (push e events)
                 (setq tools nil)))
              ('compaction-threshold-evaluated
               (push (plist-put e :tools tools) events)
               (setq tools nil))
              (_ (when (and id (not (plist-get e :parent-tool-use-id)))
                   (push e tools)))))
          (forward-line))))
    (cl-loop for (prev gate start finish) on (nreverse events)
             when (and (eq (plist-get gate :event) 'compaction-threshold-evaluated)
                       (not (member (plist-get gate :request-id) ambiguous))
                       (niwa-calibration--match prev gate start finish))
             do (let* ((full (plist-get gate :estimate))
                       (error (- full (niwa-calibration--input finish)))
                       (last-error (and (eq prev last-finish) (cadar rows)))
                       (results (niwa-calibration--results (plist-get gate :tools)
                                                          (plist-get gate :request-id))))
                  ;; Growth error is the difference of consecutive full errors.
                  (setq last-finish finish)
                  (push (list (list (plist-get finish :backend) (plist-get finish :model))
                              error (and last-error results (- error last-error))
                              (and last-error results
                                   (- (+ (niwa-calibration--input prev)
                                         (plist-get prev :output-tokens) results)
                                      (niwa-calibration--input finish)))) rows)))
    rows))

(defun niwa-calibration--stats (values)
  "Format rounded mean and nearest-rank p95 of VALUES."
  (let ((n (length values)))
    (format "%d / %d" (round (apply #'+ values) n)
            (nth (1- (ceiling (* 95 n) 100)) (seq-sort #'< values)))))

(defun niwa-continuation-calibration (directory)
  "Print paired continuation errors for direct session logs in DIRECTORY."
  (let* ((files (file-expand-wildcards (file-name-concat directory "20*" "telemetry-log.eld")))
         (sessions (mapcar #'niwa-calibration--session files))
         (rows (apply #'append sessions))
         (paired (seq-filter #'caddr rows)))
    (unless paired (error "No paired continuation estimates"))
    (princ (format "%d logs; %d matched in %d sessions; %d paired in %d sessions; worst full deficit %d\n"
                   (length files) (length rows) (cl-count-if #'identity sessions)
                   (length paired) (cl-count-if (lambda (s) (seq-some #'caddr s)) sessions)
                   (max 0 (- (apply #'min (mapcar #'cadr rows))))))
    (princ "| Engine / model | Paired calls | Estimate | Signed error | Absolute error | Under: count / tokens |\n")
    (princ "| --- | ---: | --- | ---: | ---: | ---: |\n")
    (pcase-dolist (`((,backend ,model) . ,group) (seq-group-by #'car paired))
      (cl-loop for method in '(Full Growth Results) for i from 1
               for errors = (mapcar (lambda (row) (nth i row)) group)
               do (princ (format "| %s %s | %d | %s | %s | %s | %d / %d |\n"
                                 backend model (length group) method
                                 (niwa-calibration--stats errors)
                                 (niwa-calibration--stats (mapcar #'abs errors))
                                 (cl-count-if #'cl-minusp errors)
                                 (max 0 (- (apply #'min errors)))))))))

(provide 'niwa-continuation-calibration)
;;; niwa-continuation-calibration.el ends here
