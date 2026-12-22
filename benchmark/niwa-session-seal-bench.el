;;; niwa-session-seal-bench.el --- Sealed transcript measurements -*- lexical-binding: t; -*-

;;; Commentary:

;; One run of one variant over a synthetic multibyte transcript, for
;; benchmark/seal_bench.py's disposable batch process.  Reuses the seal
;; tests' session and request helpers, loaded at run time.

;;; Code:

(require 'memory-report)
(require 'niwa-session-seal)

(declare-function test-niwa-session-persistence--make-materialized-session
                  "niwa-session-test-support" ())
(declare-function test-niwa-session-persistence--cleanup "niwa-session-test-support" (tempdir))
(declare-function test-niwa-seal-request--wire "niwa-session-seal-test-support" ())
(declare-function test-niwa-seal-request--select "niwa-session-seal-test-support" (items))
(declare-function gptel-make-openai "ext:gptel-openai" (name &rest args))
(declare-function niwa-session-artifacts-save "niwa-session-artifacts"
                  (session buffer &optional settled force token))
(declare-function niwa-session-publication-read "niwa-session-publication"
                  (session-dir &optional head names))
(defvar gptel-backend)
(defvar gptel-model)
(defvar gptel-mode)
(defvar niwa-compaction)
(defvar niwa--session)

(defconst niwa-session-seal-bench--file-ops
  '(write-region insert-file-contents rename-file delete-file delete-directory copy-file
    add-name-to-file make-directory-internal make-directory directory-files
    directory-files-and-attributes file-attributes file-exists-p file-directory-p
    file-regular-p file-readable-p file-writable-p file-modes set-file-modes set-file-times
    verify-visited-file-modtime set-visited-file-modtime lock-file unlock-file)
  "File operations counted as a stand-in for what a remote handler would serve.")

(defvar niwa-session-seal-bench--ops 0
  "Count of `niwa-session-seal-bench--file-ops' calls seen.")

(defun niwa-session-seal-bench--handler (operation &rest args)
  "Count OPERATION and run it on ARGS with this handler inhibited."
  (when (memq operation niwa-session-seal-bench--file-ops)
    (cl-incf niwa-session-seal-bench--ops))
  (let ((inhibit-file-name-handlers
         (cons #'niwa-session-seal-bench--handler
               (and (eq inhibit-file-name-operation operation) inhibit-file-name-handlers)))
        (inhibit-file-name-operation operation))
    (apply operation args)))

(defun niwa-session-seal-bench--files (directory)
  "Return DIRECTORY's files as ((INODE MTIME SIZE) . PATH); hard links repeat keys."
  (cl-loop for path in (directory-files-recursively directory "")
           for attributes = (file-attributes path)
           when (and attributes (not (file-attribute-type attributes)))
           collect (cons (list (file-attribute-inode-number attributes)
                               (file-attribute-modification-time attributes)
                               (file-attribute-size attributes))
                         path)))

(defun niwa-session-seal-bench--transcript-p (name)
  "Return non-nil if NAME is a transcript's logical or working file name."
  (string-match-p "\\.\\(chat\\|sealed\\)\\.org\\'" name))

(defun niwa-session-seal-bench--written (directory before after)
  "Return bytes written under DIRECTORY between listings BEFORE and AFTER, by kind.
Published copies have generated names, so the publication names their kind."
  (let ((published
         (cl-loop for (name . item) in (plist-get (niwa-session-publication-read directory) :artifacts)
                  when (niwa-session-seal-bench--transcript-p name)
                  collect (expand-file-name (plist-get item :published) directory)))
        (old (make-hash-table :test #'equal)) (transcript 0) (total 0))
    (pcase-dolist (`(,key . ,_) before) (puthash key t old))
    (pcase-dolist (`(,key . ,path) after)
      (unless (gethash key old)
        (puthash key t old)
        (cl-incf total (nth 2 key))
        (when (or (niwa-session-seal-bench--transcript-p path) (member path published))
          (cl-incf transcript (nth 2 key)))))
    (list :transcript transcript :total total)))

(defun niwa-session-seal-bench--measure (directory counting function)
  "Call FUNCTION and return (VALUE . FIGURES).
With COUNTING, FIGURES are the bytes written under DIRECTORY, file
operations and allocations; otherwise only the duration in milliseconds."
  (if (not counting)
      (let* ((start (float-time))
             (value (funcall function)))
        (list value :ms (* 1000 (- (float-time) start))))
    (let* ((before (niwa-session-seal-bench--files directory))
           (ops niwa-session-seal-bench--ops)
           (allocated (memory-use-counts))
           (value (funcall function)))
      (setq allocated (cl-mapcar #'- (memory-use-counts) allocated)
            ops (- niwa-session-seal-bench--ops ops))
      (cons value
            (append (niwa-session-seal-bench--written
                     directory before (niwa-session-seal-bench--files directory))
                    (list :file-ops ops :allocated (vconcat allocated)))))))

(defun niwa-session-seal-bench--status (field)
  "Return /proc/self/status FIELD in bytes, or 0 where there is none."
  (if (not (file-readable-p "/proc/self/status")) 0
    (with-temp-buffer
      (insert-file-contents "/proc/self/status")
      (if (re-search-forward (concat "^" field ":[ \t]+\\([0-9]+\\) kB") nil t)
          (* 1024 (string-to-number (match-string 1)))
        0))))

(defun niwa-session-seal-bench--residency ()
  "Collect garbage and return the process's resident figures."
  (let ((heap (cl-loop for (_ size used) in (garbage-collect) sum (* size used))))
    (list :post-gc-heap heap
          :buffer-text (cl-loop for buffer in (buffer-list)
                                sum (with-current-buffer buffer
                                      (save-restriction
                                        (widen)
                                        (+ (gap-size) (1- (position-bytes (point-max)))))))
          :rss (niwa-session-seal-bench--status "VmRSS")
          :peak-rss (niwa-session-seal-bench--status "VmHWM"))))

(defun niwa-session-seal-bench--caches ()
  "Return the decoded part cache and frame cache sizes."
  (let ((frame niwa-selection-sealed))
    (unless (<= (niwa-session-seal-cache-bytes) niwa-session-seal--cache-bytes)
      (error "Decoded part cache exceeds its bound"))
    (list :part-cache (niwa-session-seal-cache-bytes)
          :frame-prefix (if frame (memory-report-object-size (niwa-sealed-frame-prefix frame)) 0)
          :frame-verified (if frame (memory-report-object-size (niwa-sealed-frame-verified frame)) 0)
          :frame-parts (if frame (memory-report-object-size (niwa-sealed-frame-parts frame)) 0))))

(defun niwa-session-seal-bench--check-compiled (compiled)
  "Return the niwa library count; signal unless all are .elc files under COMPILED."
  (let ((count 0))
    (pcase-dolist (`(,file . ,_) load-history)
      (when (and file (string-prefix-p "niwa" (file-name-nondirectory file))
                 (not (string-match-p "/test/" file)))
        (unless (and (string-suffix-p ".elc" file) (file-in-directory-p file compiled))
          (error "Not the compiled build: %s" file))
        (cl-incf count)))
    (unless (string-suffix-p ".elc" (or (symbol-file 'niwa-session-seal-turn 'defun) ""))
      (error "Sealing is not running from compiled code"))
    count))

(defun niwa-session-seal-bench--turn (index bytes)
  "Append synthetic multibyte turn INDEX with a response of about BYTES."
  (let ((line (format "Antwort %d — ä語 naïve café 日本語のテキスト über alles.\n" index)))
    (goto-char (point-max))
    (insert (format "Frage %d — ü日本\n" index)
            (propertize (mapconcat #'identity
                                   (make-list (max 1 (/ bytes (string-bytes line))) line) "")
                        'gptel 'response))))

(defun niwa-session-seal-bench--checkpoint (directory counting)
  "Send the current transcript twice and return its figures.
With COUNTING, include sealed reads, disk, metadata and residency under
DIRECTORY instead of request timings."
  (let* ((reads niwa-session-seal-reads)
         (first (niwa-session-seal-bench--measure directory counting #'test-niwa-seal-request--wire))
         (first-reads (- niwa-session-seal-reads reads))
         (_ (setq reads niwa-session-seal-reads))
         (again (niwa-session-seal-bench--measure directory counting #'test-niwa-seal-request--wire))
         (steady-reads (- niwa-session-seal-reads reads))
         (wire (car first)))
    (unless (equal wire (car again)) (error "A repeated send changed the request"))
    (append
     (list :request-bytes (string-bytes wire)
           :request-sha256 (secure-hash 'sha256 wire)
           :tail-bytes (1- (position-bytes (point-max)))
           :parts (length (niwa-selection-sealed-parts)))
     (if (not counting)
         (list :first-request-ms (plist-get (cdr first) :ms)
               :request-ms (plist-get (cdr again) :ms))
       (let ((publication (niwa-session-publication-read directory)))
         (cl-flet ((size (path) (file-attribute-size (file-attributes path))))
           (append
            (list :first-reads first-reads :steady-reads steady-reads
                  :request-allocated (plist-get (cdr again) :allocated)
                  :disk-bytes (cl-loop for (key . _) in (cl-remove-duplicates
                                                         (niwa-session-seal-bench--files directory)
                                                         :key #'car :test #'equal)
                                       sum (nth 2 key))
                  :manifest-bytes (size (expand-file-name (plist-get publication :head) directory))
                  :sidecar-bytes (size (plist-get publication :sidecar))
                  :index-bytes (cl-loop for (name . item) in (plist-get publication :artifacts)
                                        when (string-suffix-p ".index.eld" name)
                                        sum (size (plist-get item :published))))
            ;; Cache sizes first: the residency figures collect garbage.
            (niwa-session-seal-bench--caches)
            (niwa-session-seal-bench--residency))))))))

(defun niwa-session-seal-bench--run (session buffer sizes every counting)
  "Grow SESSION's BUFFER by one turn per entry of SIZES and measure it.
Take a checkpoint after each EVERY turns and after the last.  With COUNTING,
record counts and sizes instead of timings.  Return (CHECKPOINTS . SEALS)."
  (let ((directory (niwa-session-save-path session))
        (turn 0) checkpoints seals saves)
    (with-current-buffer buffer
      (dolist (size sizes)
        (cl-incf turn)
        (niwa-session-seal-bench--turn turn size)
        ;; The same four sources stay selected however long the history is.
        (test-niwa-seal-request--select
         (delete-dups (list 1 2 (1- (* 2 turn)) (* 2 turn))))
        ;; The checkpoint, then the seal a settled save runs after it.
        (push (cdr (niwa-session-seal-bench--measure
                    directory counting
                    (lambda ()
                      (let ((niwa-session-seal-threshold most-positive-fixnum))
                        (niwa-session-artifacts-save session buffer t)))))
              saves)
        (let* ((tail (1- (position-bytes (point-max))))
               (seal (niwa-session-seal-bench--measure
                      directory counting
                      (lambda () (niwa-session-seal-turn session buffer)))))
          (when (car seal)
            (push (append (list :turn turn :tail-before tail
                                :tail-after (1- (position-bytes (point-max))))
                          (cdr seal))
                  seals)))
        (when (or (zerop (% turn every)) (= turn (length sizes)))
          (push (append (list :turn turn :saves (vconcat (nreverse saves)))
                        (niwa-session-seal-bench--checkpoint directory counting))
                checkpoints)
          (setq saves nil))))
    (cons (nreverse checkpoints) (nreverse seals))))

(defun niwa-session-seal-bench (compiled test-directory variant counting sizes every output)
  "Run VARIANT over turns of SIZES response bytes and write JSON to OUTPUT.
VARIANT is \"sealed\" or \"control\".  COMPILED holds the build under test and
TEST-DIRECTORY the shared helpers.  EVERY and COUNTING are as for
`niwa-session-seal-bench--run'."
  (add-to-list 'load-path test-directory t)
  (require 'niwa-session-test-support)
  (require 'niwa-session-seal-test-support)
  (unless (= niwa-session-seal-threshold (* 2 1024 1024))
    (error "The sealed variant expects the real 2 MiB threshold"))
  (pcase-let* ((niwa-session-seal-threshold (if (equal variant "sealed")
                                                niwa-session-seal-threshold
                                              most-positive-fixnum))
               (`(,session . ,tempdir) (test-niwa-session-persistence--make-materialized-session))
               (buffer (get-buffer "*test-data-buf*"))
               (file-name-handler-alist
                (if counting
                    (cons (cons (concat "\\`" (regexp-quote tempdir))
                                #'niwa-session-seal-bench--handler)
                          file-name-handler-alist)
                  file-name-handler-alist)))
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (setq-local niwa--session session niwa-compaction t gptel-mode t
                        gptel-backend (gptel-make-openai "bench" :key "unused")
                        gptel-model 'fixture)
            (delete-region (niwa-session-artifacts-content-start buffer) (point-max))
            (niwa-session-set-root-buffer session buffer))
          (let* ((result (niwa-session-seal-bench--run session buffer sizes every counting))
                 (libraries (niwa-session-seal-bench--check-compiled compiled)))
            (with-temp-file output
              (insert (json-serialize
                       (list :variant variant :emacs emacs-version :compiled-libraries libraries
                             :skipped (with-current-buffer buffer
                                        (or (car niwa-session-seal--skipped) 0))
                             :checkpoints (vconcat (car result))
                             :seals (vconcat (cdr result))))))))
      (test-niwa-session-persistence--cleanup tempdir))))

(provide 'niwa-session-seal-bench)
;;; niwa-session-seal-bench.el ends here
