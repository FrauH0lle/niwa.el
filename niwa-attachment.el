;;; niwa-attachment.el --- Submitted conversation media -*- lexical-binding: t -*-

;;; Commentary:
;; Admission supplies intent.  Only an outbound representation can supply
;; evidence.  A completed exchange owns that evidence, not the backing file.

;;; Code:

(require 'cl-lib)
(require 'niwa-pin)
(require 'niwa-structs)

(autoload 'niwa-prompt-index-new-id "niwa-prompt-index")
(autoload 'niwa-resource-text-document "niwa-resource")
(autoload 'niwa-workspace-state-dir "niwa-workspace")
(autoload 'niwa-tool-fs-read-slurp-file-contents "niwa-tool-fs-read")
(autoload 'niwa-tool-fs-read-media-mime-type "niwa-tool-fs-read")
(defvar niwa-tool-fs-read-media-max-bytes)

(defconst niwa-attachment--leaf-regexp
  "\\`\\(?:guest\\|clipboard\\)-[0-9]\\{8\\}-[0-9]\\{6\\}\\(?:-[0-9]+\\)?\\.[a-z0-9]\\{1,12\\}\\'")

(defun niwa-attachment--path (session leaf)
  "Resolve generated LEAF only in SESSION's existing media directory."
  (when (string-match-p niwa-attachment--leaf-regexp leaf)
    (let* ((state (niwa-workspace-state-dir (niwa-session-workspace session)))
           (dir (file-name-concat state "state" "media"))
           (path (file-name-concat dir leaf)))
      (and (not (file-symlink-p dir)) (not (file-symlink-p path))
           (file-in-directory-p path state) (file-regular-p path) path))))

(defun niwa-attachment--bytes (path)
  "Read bounded literal bytes at PATH, refusing replacement links."
  (require 'niwa-tool-fs-read)
  (niwa-pin-with-file path
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally (niwa-pin-open-path path) nil 0 (1+ niwa-tool-fs-read-media-max-bytes))
      (when (<= (buffer-size) niwa-tool-fs-read-media-max-bytes) (buffer-string)))))

(defun niwa-attachment-intent (path name paste &optional bytes)
  "Identify an explicit upload or PASTE of NAME retained at PATH with BYTES."
  (when (and (stringp name) (<= 1 (length name) 255)
             (not (string-match-p "[/\\\\[:cntrl:]\u2028\u2029]" name))
             (not (member name '("." ".."))))
    (when-let* ((raw (or bytes (niwa-attachment--bytes path))))
      (list (if paste 'paste 'upload)
            (base64-encode-string (encode-coding-string name 'utf-8-unix) t)
            (secure-hash 'sha256 raw)))))

(defun niwa-attachment-expand (handler info)
  "Expand an explicit submission in INFO through HANDLER using admitted bytes."
  (let* ((binding (plist-get info :binding))
         (submission (plist-get binding :submission))
         (path (plist-get binding :path)))
    (if-let* ((raw (ignore-errors
                     (when (equal path (niwa-attachment--path (plist-get info :session) (file-name-nondirectory path)))
                       (niwa-attachment--bytes path))))
              ((equal (secure-hash 'sha256 raw) (nth 2 submission))))
        (let* ((coding-system-for-write 'no-conversion)
               (file (make-temp-file "niwa-submission-" nil (file-name-extension path t) raw)))
          (unwind-protect
              (funcall handler (append (list :submitted-file file :submitted-bytes raw) info))
            (delete-file file)))
      (list :placeholder "[Attachment unavailable: missing or changed.]"
            :warning "Attachment unavailable: missing or changed."))))

(defun niwa-attachment-candidate (session binding result)
  "Prepare transient proof for SESSION's explicit BINDING and expansion RESULT."
  (when-let* ((submission (plist-get binding :submission))
              (path (plist-get binding :path))
              (leaf (file-name-nondirectory path)))
    (let* ((text (plist-get result :submitted-text))
           (media (plist-get result :media-contexts))
           (pages (and media (not (equal (caar media) path))))
           (mime (cond (pages "application/pdf") (media (cadar media)) (t "text/plain")))
           (bytes (if text (encode-coding-string text 'utf-8-unix) (nth 2 (car media)))))
      (when (or text media)
        (list (list :id (niwa-prompt-index-new-id session)
                    :owner (niwa-session-session-id session) :submission submission
                    ;; Plain basenames would themselves pin files in workspace cleanup.
                    :leaf (base64-encode-string leaf t) :mime mime
                    :size (if pages (cl-loop for part in media sum (length (nth 2 part))) (length bytes))
                    :sha256 (unless pages (secure-hash 'sha256 bytes)) :converted pages)
              (plist-get result (if text :reminder :placeholder))
              (cl-loop for (_ type content) in media
                       collect (cons type (base64-encode-string content t))))))))

(defun niwa-attachment-prompts (data)
  "Return the provider prompt sequence in DATA without copying history."
  (or (plist-get data :messages) (plist-get data :contents) (plist-get data :input)))

(defun niwa-attachment-bind (info candidates)
  "Bind CANDIDATES to the just-injected media prompt in INFO.
Text travels separately in the reminder message at the end of WAIT."
  (let ((slot (1- (length (niwa-attachment-prompts (plist-get info :data))))))
    (dolist (candidate candidates)
      (when (nth 2 candidate) (setcdr (nthcdr 2 candidate) (list slot))))))

(defun niwa-attachment-rebase (info before after)
  "Follow INFO's submitted prompt and candidates from BEFORE to AFTER.
Only the same prompt object can retain its slot; never match by content."
  (let ((old (niwa-attachment-prompts before)) (new (niwa-attachment-prompts after)))
    (cl-flet ((move (slot)
                (or (and (<= 0 slot) (< slot (length old))
                         (cl-position (elt old slot) new :test #'eq))
                    -1)))
      (when-let* ((submission (plist-get info :niwa-media-submission)))
        (plist-put submission :slot (move (plist-get submission :slot))))
      (dolist (candidate (plist-get info :niwa-attachments))
        (when-let* ((slot (nth 3 candidate)))
          (setf (nth 3 candidate) (move slot)))))))

(defun niwa-attachment--wire (body native)
  "Collect user text and typed media from one outbound BODY, NATIVE for ACP."
  (let (text media)
    (if (stringp body) (push body text)
      (seq-doseq (part body)
        (if native
            (pcase (alist-get 'type part)
              ("text" (push (alist-get 'text part) text))
              ("image" (push (cons (alist-get 'mimeType part) (alist-get 'data part)) media)))
          (let ((source (plist-get part :source))
                (image (plist-get part :image))
                (inline (plist-get part :inline_data))
                (url (plist-get part :image_url)))
            (cond
             ((plist-get part :text) (push (plist-get part :text) text))
             ((and source (equal (plist-get source :type) "base64")
                   (equal (plist-get part :type)
                          (if (equal (plist-get source :media_type) "application/pdf") "document" "image")))
              (push (cons (plist-get source :media_type) (plist-get source :data)) media))
             (image (push (cons (concat "image/" (plist-get image :format))
                                (plist-get (plist-get image :source) :bytes)) media))
             (inline (push (cons (plist-get inline :mime_type) (plist-get inline :data)) media))
             (url
              (unless (stringp url) (setq url (plist-get url :url)))
              (when (and (stringp url) (string-match "\\`data:\\(image/[^;]+\\);base64," url))
                (push (cons (match-string 1 url) (substring url (match-end 0))) media))))))))
    (cons text media)))

(defun niwa-attachment-delivered (request candidates data &optional attempt)
  "Keep only CANDIDATES in REQUEST's outbound DATA.
For gptel require the same message as in the admitted ATTEMPT.  Otherwise
an ordinary, identical media part can stand in for an omitted submission.
ACP passes its acknowledged content directly, without ATTEMPT."
  (when (and candidates (niwa-request-p request) (niwa-request-exchange-id request))
    (let ((native (not attempt)) (expected (niwa-attachment-prompts attempt))
          (messages (and attempt (niwa-attachment-prompts data))) used)
      (pcase-dolist (`(,record ,needle ,parts . ,slot) candidates)
        (when-let* ((i (or (car slot) (1- (length messages))))
                    (message (if native data (and (<= 0 i) (< i (length messages)) (elt messages i))))
                    ((or native (and (equal (plist-get message :role) "user")
                                     (= (length messages) (length expected))
                                     (equal message (elt expected i)))))
                    (body (if native message (or (plist-get message :content) (plist-get message :parts))))
                    (wire (or (alist-get i used) (setf (alist-get i used) (niwa-attachment--wire body native))))
                    ((seq-some (lambda (text) (string-search needle text)) (car wire)))
                    ((cl-every (lambda (part)
                                 (when-let* ((match (member part (cdr wire))))
                                   (setcdr wire (delq (car match) (cdr wire))) t)) parts)))
          (cl-pushnew (plist-put record :exchange-id (niwa-request-exchange-id request))
                      (niwa-request-attachments request) :test #'equal))))))

(defun niwa-attachment--text (session record)
  "Return only the bounded text delivered for RECORD in SESSION."
  (ignore-errors
    (when-let* ((path (niwa-attachment--path session (base64-decode-string (plist-get record :leaf))))
                (raw (niwa-attachment--bytes path))
                ((equal (secure-hash 'sha256 raw) (nth 2 (plist-get record :submission))))
                (text (niwa-pin-with-file path (niwa-tool-fs-read-slurp-file-contents path nil nil :submission)))
                (bytes (encode-coding-string text 'utf-8-unix))
                ((equal (length bytes) (plist-get record :size)))
                ((equal (secure-hash 'sha256 bytes) (plist-get record :sha256))))
      (replace-regexp-in-string "^ *[0-9]+\t" "" text))))

(defun niwa-attachment-identities (data)
  "Index unambiguous attachment and exchange identities in observed DATA."
  (let ((unique (make-hash-table :test #'equal)))
    (dolist (entry (plist-get data :prompt-index) unique)
      (dolist (prompt (cdr entry))
        (dolist (item (cons prompt (plist-get prompt :attachments)))
          (let ((id (plist-get item (if (eq item prompt) :exchange-id :id))))
            (puthash id (if (gethash id unique) :duplicate item) unique)))))))

(defun niwa-attachment--name (record)
  "Return the display name only for a consistent attachment RECORD."
  (ignore-errors
    (pcase-let* ((case-fold-search nil)
                 (`(,kind ,encoded ,digest) (plist-get record :submission))
                 (leaf (base64-decode-string (plist-get record :leaf)))
                 (mime (plist-get record :mime))
                 (hash (plist-get record :sha256))
                 (name (decode-coding-string (base64-decode-string encoded) 'utf-8-unix)))
      (and (memq kind '(upload paste))
           (string-match-p niwa-attachment--leaf-regexp leaf)
           (equal mime (or (niwa-tool-fs-read-media-mime-type leaf) "text/plain"))
           (string-match-p "\\`[0-9a-f]\\{64\\}\\'" digest)
           (if (plist-get record :converted)
               (and (eq t (plist-get record :converted)) (equal mime "application/pdf") (null hash))
             (and (string-match-p "\\`[0-9a-f]\\{64\\}\\'" hash)
                  (or (equal mime "text/plain") (equal digest hash))))
           (equal encoded (cadr (niwa-attachment-intent nil name (eq kind 'paste) ""))) name))))

(defun niwa-attachment-rows (session prompt unique)
  "Return links and metadata for SESSION's verified PROMPT with UNIQUE IDs."
  (let* ((case-fold-search nil)
         (sid (niwa-session-session-id session))
         (base (concat "sessions://" sid "/"))
         (exchange (plist-get prompt :exchange-id))
         (turn (concat base "history/turns/" exchange)))
    (cl-loop for record in (plist-get prompt :attachments)
             for id = (plist-get record :id)
             for submission = (plist-get record :submission)
             for name = (niwa-attachment--name record)
             when (and name (stringp id) (string-match-p "\\`[0-9a-f]\\{32\\}\\'" id)
                       (eq record (gethash id unique)) (eq prompt (gethash exchange unique))
                       (equal exchange (plist-get record :exchange-id)) (equal sid (plist-get record :owner))
                       (natnump (plist-get record :size)))
             collect
             (let ((link (concat base "attachments/" id)))
               (list link name (format "%s\t%s\t%s, %s, %d bytes\t%s"
                                       (propertize link 'niwa-history-link t) name (car submission) (plist-get record :mime)
                                       (plist-get record :size) (propertize turn 'niwa-history-link t)) record)))))

(defun niwa-attachment-document (session row &optional read)
  "Project ROW's metadata and verified delivered text for SESSION."
  (let* ((record (nth 3 row)) (header (concat (nth 2 row) "\n"))
         (unavailable (concat header "Attachment unavailable: missing or changed.")))
    (cond
     ((plist-get record :converted)
      (concat header "Converted to page images; original PDF unavailable. Delivered pages not retained."))
     ((equal (plist-get record :mime) "text/plain")
      (if-let* ((text (niwa-attachment--text session record))) (concat header text) unavailable))
     ((not read) header)
     (t
      (if-let* ((leaf (ignore-errors (base64-decode-string (plist-get record :leaf))))
                (path (ignore-errors (niwa-attachment--path session leaf)))
                (bytes (ignore-errors (niwa-attachment--bytes path)))
                ((equal (length bytes) (plist-get record :size)))
                ((equal (nth 2 (plist-get record :submission)) (plist-get record :sha256)))
                ((equal (secure-hash 'sha256 bytes) (plist-get record :sha256))))
          (list :bytes bytes :suffix (file-name-extension leaf t) :header header)
        unavailable)))))

(defun niwa-attachment-result (session rows id operation)
  "Present prepared ROWS for SESSION, ID and OPERATION."
  (let ((matches (if id (seq-filter (lambda (row) (equal id (plist-get (nth 3 row) :id))) rows) rows)))
    (when (and id (not (length= matches 1))) (error "Attachment unavailable"))
    (pcase operation
      ('glob (list :rows matches))
      ('grep
       (let (docs maps)
         (dolist (row matches)
           ;; Display names need not be valid or safe local filenames.
           (let* ((key (concat (plist-get (nth 3 row) :id) "/content.txt"))
                  (text (nth 4 row)))
             (push (cons key text) docs)
             (push (cons key (niwa-resource-text-document (car row) text)) maps)))
         (list :address (concat "sessions://" (niwa-session-session-id session) "/attachments/" id)
               :resource-search-documents docs :resource-search-maps maps)))
      ('read
       (if id
           (niwa-attachment-document session (car matches) t)
         (if rows (mapconcat #'caddr rows "\n") "No verified attachments"))))))

(provide 'niwa-attachment)
;;; niwa-attachment.el ends here
