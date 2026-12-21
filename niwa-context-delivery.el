;;; niwa-context-delivery.el --- Retained current-context observations -*- lexical-binding: t -*-

;;; Commentary:

;; Prefix fresh state on rebuild; append changes through the reminder
;; transaction.  Repository guidance and Goal procedures are retained separately.
;; The last trusted delivery is the acknowledgement: restore, rewind, and
;; compaction need no independent persisted state.

;;; Code:

(require 'cl-lib)
(require 'niwa-system)
(require 'niwa-transcript-audit)

;; `gptel-request'
(declare-function gptel-fsm-info "ext:gptel-request" (cl-x) t)

;; `niwa-agents'
(declare-function niwa-agent-context-components "niwa-agents" (cl-x) t)
(declare-function niwa-agent-invocation-agent "niwa-agents" (cl-x) t)

;; `niwa-history'
(autoload 'niwa-history--provider "niwa-history")
(autoload 'niwa-history-reminder-messages "niwa-history")
(autoload 'niwa-history--message-key "niwa-history")
(defvar gptel-cache)
(defvar niwa-system-unavailable-components)

(declare-function niwa-agent-invocation-path "niwa-agents" (cl-x) t)

;; `niwa-tool-fs-read'
(declare-function niwa-tool-fs-read-workspace-context "niwa-tool-fs-read" (scope owner &optional changed))
(autoload 'niwa-tool-fs-read-workspace-context "niwa-tool-fs-read")

;; `niwa-tools'
(defvar niwa-tools--current-engine)
(autoload 'niwa-tools-agent-choices "niwa-tools")

;; `niwa-utilities'
(defvar niwa--hook-audit-close)
(defvar niwa--hook-audit-open)

(defvar-local niwa-context-delivery--cache nil
  "Derived transcript deliveries: (SCANNED-END . RECORDS).
Records are newest first.")

(defvar-local niwa-context-delivery--edit-tick nil
  "Last character modification tick observed through normal edit hooks.")

(defun niwa-context-delivery--record-edit (&rest _)
  "Record a normal edit so hook-inhibited replacements can be detected."
  (setq niwa-context-delivery--edit-tick (buffer-chars-modified-tick)))

(defun niwa-context-delivery--invalidate (begin _end)
  "Discard derived observations when an edit at BEGIN touches scanned history."
  (when (and niwa-context-delivery--cache
             (or (not (equal niwa-context-delivery--edit-tick
                             (buffer-chars-modified-tick)))
                 (< begin (marker-position (car niwa-context-delivery--cache)))))
    (set-marker (car niwa-context-delivery--cache) nil)
    (setq niwa-context-delivery--cache nil)))

(defun niwa-context-delivery--records ()
  "Return this buffer's trusted injection records, newest first.
Scan appended history
incrementally.  Editing scanned history invalidates the cache; cold restore
and compaction reconstruct solely from retained records."
  (add-hook 'before-change-functions #'niwa-context-delivery--invalidate nil t)
  (add-hook 'after-change-functions #'niwa-context-delivery--record-edit nil t)
  (unless (equal niwa-context-delivery--edit-tick (buffer-chars-modified-tick))
    (when niwa-context-delivery--cache
      (set-marker (car niwa-context-delivery--cache) nil))
    (setq niwa-context-delivery--cache nil)
    (niwa-context-delivery--record-edit))
  (unless (and niwa-context-delivery--cache
               (marker-position (car niwa-context-delivery--cache))
               (<= (point-min) (car niwa-context-delivery--cache) (point-max)))
    (setq niwa-context-delivery--cache (list (copy-marker (point-min)))))
  (save-excursion
    (goto-char (car niwa-context-delivery--cache))
    (while (search-forward niwa--hook-audit-open nil t)
      (let ((start (match-beginning 0)) (payload (point)))
        (when (and (niwa-transcript-audit-trusted-range-p start payload)
                   (search-forward niwa--hook-audit-close nil t))
          (when-let* (((niwa-transcript-audit-trusted-range-p start (point)))
                      (record (niwa--read-hook-audit-record
                               (buffer-substring-no-properties payload (match-beginning 0))))
                      ((eq (plist-get record :type) 'injected-reminders)))
            (push record (cdr niwa-context-delivery--cache))))))
    (set-marker (car niwa-context-delivery--cache) (point-max)))
  (cdr niwa-context-delivery--cache))

(defvar-local niwa-context-delivery--bases nil
  "Admitted state by conversation, each a list of (SLOT MESSAGES RECORD PROOF).
The first entry is the prefix.  Never infer host ownership from prose.")

(defun niwa-context-delivery-owner (info)
  "Return the conversation key for INFO in the source buffer."
  (let* ((isolated (plist-get info :niwa-native-isolated))
         (shared (and (listp isolated) (or (plist-get isolated :shared) isolated)))
         (item (or (plist-get info :niwa-shared-item) (plist-get shared :itemId)))
         (child (or (plist-get info :niwa-agent-invocation)
                    (bound-and-true-p niwa--agent-invocation))))
    (cond (item (concat "shared:" item))
          (isolated (concat "question:" (or (plist-get shared :questionId) "")))
          (child (niwa-agent-invocation-path child))
          (t "/root"))))

(defun niwa-context-delivery-forget (owner)
  "Forget the admitted gptel prefix for OWNER after engine transfer."
  (setq niwa-context-delivery--bases (assoc-delete-all owner niwa-context-delivery--bases)))

(defun niwa-context-delivery-slot (messages)
  "Return the first dialogue slot in MESSAGES, after leading instructions."
  (cl-loop for message across messages
           while (member (plist-get message :role) '("system" "developer")) count t))

(defun niwa-context-delivery-base (owner)
  "Return OWNER's admitted state in this buffer."
  (alist-get owner niwa-context-delivery--bases nil nil #'equal))

(defun niwa-context-delivery-proof (backend model data &optional limit)
  "Identify BACKEND, MODEL and DATA through LIMIT, including instructions."
  (let* ((key (niwa-history--message-key data)) (messages (plist-get data key))
         (end (or limit (length messages))))
    (when (<= end (length messages))
      ;; An unsupported transport value disables reuse, not admission.
      (condition-case nil
          (list end (niwa-history--provider backend) model gptel-cache key
                (secure-hash 'sha256
                             (json-serialize (plist-put (copy-sequence data) key (seq-take messages end))
                                             :null-object :null :false-object :json-false)))
        (error nil)))))

(defun niwa-context-delivery-realized (info)
  "Return INFO's admitted chain while its receipts remain in this source."
  ;; A model switch retires future reuse, not ownership of in-flight bytes.
  (let* ((base (plist-get info :niwa-realized-state))
         (receipts (and base (niwa-context-delivery--records))))
    (and base (equal (niwa-context-delivery-owner info) (plist-get (nth 2 (car base)) :recipient))
         (cl-loop for entry in (reverse base)
                  always (when-let* ((tail (member (nth 2 entry) receipts)))
                           (setq receipts (cdr tail)) t))
         base)))

(defun niwa-context-delivery-admit (owner slot messages record &optional info)
  "Record OWNER's admitted MESSAGES at SLOT with RECORD and dispatch INFO."
  (let ((entries (unless (plist-get record :state-prefix)
                   (cl-remove-if (lambda (entry) (>= (car entry) slot))
                                 (niwa-context-delivery-base owner)))))
    (setf (alist-get owner niwa-context-delivery--bases nil 'remove #'equal)
          (when messages
            (append entries (list (list slot (copy-tree (vconcat messages) t) record)))))
    (when info
      (plist-put info :niwa-realized-state (niwa-context-delivery-base owner)))))

(defun niwa-context-delivery-seal (info)
  "Remember the complete admitted wire boundary for INFO, even without updates."
  (when-let* ((base (niwa-context-delivery-realized info)))
    ;; A retry may still hold the previous FSM's proof.
    (let* ((owner (niwa-context-delivery-owner info))
           (proof (niwa-context-delivery-proof (plist-get info :backend) (plist-get info :model)
                                               (plist-get info :data)))
           (last (append (seq-take (car (last base)) 3) (list proof)))
           (sealed (append (butlast base) (list last))))
      (plist-put info :niwa-realized-state sealed)
      (when (equal base (niwa-context-delivery-base owner))
        (setf (alist-get owner niwa-context-delivery--bases nil nil #'equal) sealed)))))

(defun niwa-context-delivery--matches (entry messages)
  "Return non-nil if ENTRY is still at its admitted position in MESSAGES."
  (pcase-let ((`(,slot ,parts . ,_) entry))
    (and (<= (+ slot (length parts)) (length messages))
         (equal parts (seq-subseq messages slot (+ slot (length parts)))))))

(defun niwa-context-delivery-state-p (item)
  "Return non-nil for a current-state ITEM from a trusted reminder record."
  (let ((type (plist-get item :type)))
    (or (memq type '(context-workspace-config context-goal-policy context-environment
                     context-active-goal context-tools context-agent-choices
                     context-skills context-memory context-journal context-resources
                     context-long-running-work))
        (eq (car-safe type) 'workspace-instructions))))

(defun niwa-context-delivery-path-less-p (a b)
  "Order instruction paths A and B broad to narrow, local overrides last."
  (let ((dir-a (file-name-directory a)) (dir-b (file-name-directory b)))
    (if (equal dir-a dir-b)
        (let ((local-a (equal (file-name-nondirectory a) "AGENTS.local.md"))
              (local-b (equal (file-name-nondirectory b) "AGENTS.local.md")))
          (if (eq local-a local-b) (string< a b) (not local-a)))
      (string< dir-a dir-b))))

(defun niwa-context-delivery-coalesce (entries)
  "Return ENTRIES with each state key once, then events in original order.
Selected sections precede path guidance, always from broad to narrow."
  (let (sections paths events)
    (dolist (entry (cl-remove-duplicates
                    entries :test (lambda (a b)
                                    (and (niwa-context-delivery-state-p a)
                                         (equal (plist-get a :type) (plist-get b :type))))))
      (cond ((not (niwa-context-delivery-state-p entry)) (push entry events))
            ((consp (plist-get entry :type)) (push entry paths))
            (t (push entry sections))))
    (append (nreverse sections)
            (sort paths :key (lambda (entry) (cdr (plist-get entry :type)))
                  :lessp #'niwa-context-delivery-path-less-p)
            (nreverse events))))

(defun niwa-context-delivery-without-state (messages base)
  "Remove only proven host state at BASE's admitted slots from MESSAGES."
  (dolist (entry (reverse base) messages)
    (when (niwa-context-delivery--matches entry messages)
      (let ((slot (car entry)))
        (setq messages (vconcat (seq-take messages slot)
                                (seq-drop messages (+ slot (length (cadr entry))))))))))

(defun niwa-context-delivery-state-messages (backend record)
  "Serialize RECORD's state separately on BACKEND."
  (let ((gptel-cache nil))
    (niwa-history-reminder-messages
     backend (cl-remove-if-not #'niwa-context-delivery-state-p (plist-get record :items)))))

(defconst niwa-context-delivery--empty-body "None currently available or active."
  "Body of an observation that has nothing to report.")

(defconst niwa-context-delivery--skip-first-empty
  '(context-workspace-config context-goal-policy context-active-goal
    context-memory context-journal context-resources context-agent-choices context-long-running-work)
  "Observation types not worth delivering while empty and never delivered.")

(defun niwa-context-delivery--format (name body &optional session)
  "Return the retained observation text for section NAME with BODY in SESSION."
  (let ((title (capitalize (replace-regexp-in-string "-" " " (symbol-name name)))))
    (if (memq name '(workspace-config goal-policy))
        (format "Current %s context (supersedes earlier %s observations):\n%s"
                name name body)
      (format "## %s\nThis updates only %s; all other previously supplied state remains applicable. This section replaces earlier %s state and remains valid until updated.\n\n%s%s"
              title title title
              (if (and (eq name 'memory) (not (equal body niwa-context-delivery--empty-body)))
                  (concat (niwa-system-memory-guidance session) "\n\n")
                "")
              (replace-regexp-in-string "\\`## [^\n]+\n+" "" body)))))

(defun niwa-context-delivery-unchanged-p (observation previous)
  "Return non-nil when OBSERVATION needs no delivery given PREVIOUS bodies.
An empty first delivery says nothing; \"None\" matters only to clear state
delivered earlier.  Emptiness means the complete empty rendering, so real
guidance that merely ends with the same sentence is still delivered."
  (or (equal (cdr observation) (alist-get (car observation) previous))
      (and (memq (car observation) niwa-context-delivery--skip-first-empty)
           (not (alist-get (car observation) previous))
           (equal (cdr observation)
                  (niwa-context-delivery--empty (car observation))))))

(defun niwa-context-delivery--title (type)
  "Return the section label for TYPE, including path scope."
  (if (consp type) (concat "Workspace instructions: " (cdr type))
    (capitalize (string-replace "-" " " (string-remove-prefix "context-" (symbol-name type))))))

(defun niwa-context-delivery--empty (type)
  "Return the canonical empty section for TYPE."
  (niwa-context-delivery--format
   (intern (string-remove-prefix "context-" (symbol-name type))) niwa-context-delivery--empty-body))

(defun niwa-context-delivery-entries (observations previous &optional full)
  "Select OBSERVATIONS changed from PREVIOUS, or all when FULL.
An unavailable source is not an authoritative empty observation."
  (cl-loop for observation in observations
           for (type . value) = observation
           for old = (alist-get type previous)
           when (or full (not (niwa-context-delivery-unchanged-p observation previous)))
           collect
           (cond
            ((eq (car-safe value) 'unknown)
             (list :type type :unknown t :body (cdr value)))
            ((and old (equal value (niwa-context-delivery--empty type)))
             (list :type type :cleared t
                   :body (format "## %s\nCleared. %s" (niwa-context-delivery--title type)
                                 niwa-context-delivery--empty-body)))
            (t (list :type type :body value)))))

(defun niwa-context-delivery--edits (before after)
  "Return ordered (START DELETE INSERT) line edits from BEFORE to AFTER.
Use unique common rows as anchors; a large unmatched region simply falls
back to a full section at the wire size check."
  (let ((positions (make-hash-table :test #'equal)) (start 0) (next 0) edits)
    (cl-loop for line across before for i from 0 do
             (puthash line (if (gethash line positions) 'multiple i) positions))
    (cl-loop for j from 0 to (length after)
             for i = (if (= j (length after)) (length before)
                       (gethash (aref after j) positions))
             when (and (integerp i) (>= i start)) do
             (while (and (< start i) (< next j) (equal (aref before start) (aref after next)))
               (cl-incf start) (cl-incf next))
             (unless (and (= start i) (= next j))
               (let ((end i) (limit j))
                 (while (and (< start end) (< next limit)
                             (equal (aref before (1- end)) (aref after (1- limit))))
                   (cl-decf end) (cl-decf limit))
                 (push (list start (- end start) (seq-subseq after next limit)) edits)))
             (setq start (1+ i) next (1+ j)))
    (nreverse edits)))

(defun niwa-context-delivery--note (type lines edits)
  "Render EDITS against LINES for TYPE, or nil for ambiguous scope."
  (let ((catalog (memq type '(context-skills context-agent-choices context-memory context-resources)))
        (at 0) scope notes)
    (catch 'ambiguous
      (pcase-dolist (`(,start ,count ,added) edits)
        (while (< at start)
          (let ((line (aref lines at)))
            (when (if (eq type 'context-agent-choices)
                      (member line '("Named roles:" "Tiers:"))
                    (string-prefix-p "### " line))
              (setq scope line)))
          (cl-incf at))
        (let ((removed (seq-subseq lines start (+ start count))))
          (when (and catalog
                     (or (and (memq type '(context-memory context-agent-choices)) (not scope))
                         (seq-some (lambda (line) (not (string-prefix-p "- " line)))
                                   (vconcat removed added))))
            (throw 'ambiguous nil))
          (when scope (push scope notes))
          (push (format "At line %d:" (1+ start)) notes)
          (when (and (not catalog) (> start 0))
            (push (concat "  " (aref lines (1- start))) notes))
          (seq-doseq (line removed) (push (concat "− " line) notes))
          (seq-doseq (line added) (push (concat "+ " line) notes))))
      (concat "## " (niwa-context-delivery--title type)
              "\nChanges only (− remove, + add); all else unchanged.\n"
              (string-join (nreverse notes) "\n")))))

(defun niwa-context-delivery--patch (type old value)
  "Return a sparse receipt for TYPE from OLD to VALUE if short enough."
  (let* ((before (vconcat (split-string old "\n")))
         (edits (niwa-context-delivery--edits before (vconcat (split-string value "\n"))))
         (note (and edits (niwa-context-delivery--note type before edits))))
    (when (and note (<= (* 2 (length note)) (length value)))
      (list :base (secure-hash 'sha256 old) :edits edits :body note))))

(defun niwa-context-delivery-updates (entries previous)
  "Render ENTRIES against PREVIOUS acknowledged values.  Keep events intact."
  (cl-loop for entry in entries for type = (plist-get entry :type)
           for old = (alist-get type previous nil nil #'equal)
           for value = (if (plist-get entry :cleared) (niwa-context-delivery--empty type)
                         (plist-get entry :body))
           if (or (not (niwa-context-delivery-state-p entry)) (plist-get entry :unknown)) collect entry
           else unless (equal old value)
           collect (let* ((patch (and (stringp old) (not (plist-get entry :cleared))
                                      (niwa-context-delivery--patch type old value)))
                          (item (copy-sequence entry)))
                     (when patch (cl-remf item :body))
                     (append item patch (list :result (secure-hash 'sha256 value))))))

(defun niwa-context-delivery--apply (entry old)
  "Recover ENTRY's value from OLD; never trust a severed or damaged patch."
  (let* ((type (plist-get entry :type)) (body (plist-get entry :body))
         (result (plist-get entry :result)) (edits (plist-get entry :edits))
         (value
          (cond
           ((plist-get entry :unknown) nil)
           ((plist-get entry :cleared) (niwa-context-delivery--empty type))
           ((or edits (plist-get entry :base))
            (when (and edits result (stringp old) (equal (plist-get entry :base) (secure-hash 'sha256 old)))
              (let ((lines (vconcat (split-string old "\n"))) (cursor 0) parts)
                (when (equal body (niwa-context-delivery--note type lines edits))
                  (pcase-dolist (`(,start ,delete ,insert) edits)
                    (push (seq-subseq lines cursor start) parts)
                    (push insert parts)
                    (setq cursor (+ start delete)))
                  (push (seq-drop lines cursor) parts)
                  (mapconcat #'identity (apply #'vconcat (nreverse parts)) "\n")))))
           (t body))))
    (cond ((plist-get entry :unknown) (cons 'unknown body))
          ((and (stringp value) (or (not result) (equal result (secure-hash 'sha256 value)))) value)
          (t 'unknown))))

(defun niwa-context-delivery-effective (entries previous)
  "Return PREVIOUS after applying acknowledged state ENTRIES in order."
  (let ((values (copy-alist previous)))
    (dolist (entry entries values)
      (when (niwa-context-delivery-state-p entry)
        (let ((type (plist-get entry :type)))
          (setf (alist-get type values nil nil #'equal)
                (condition-case nil
                    (niwa-context-delivery--apply entry (alist-get type values nil nil #'equal))
                  (error 'unknown))))))))

(defun niwa-context-delivery--previous (types &optional data owner)
  "Return latest trusted delivered bodies for TYPES in this buffer.
With DATA, require OWNER's live prefix and use only its retained state slots."
  (let* ((records (niwa-context-delivery--records))
         (base (niwa-context-delivery-base (or owner "/root")))
         (messages (and data (plist-get data (niwa-history--message-key data))))
         (selected (if data
                       (when (cl-every (lambda (entry)
                                         (and (niwa-context-delivery--matches entry messages)
                                              (member (nth 2 entry) records))) base)
                         (mapcar (lambda (entry) (nth 2 entry)) base))
                     (reverse records)))
         result)
    (dolist (record selected)
      (setq result (niwa-context-delivery-effective (plist-get record :items) result)))
    (if types (seq-filter (lambda (entry) (member (car entry) types)) result) result)))

(defun niwa-context-delivery-native (id)
  "Return latest trusted delivered bodies for native conversation ID.
Derive the alist solely from retained receipt records, in transcript order.
Records of other conversations, such as isolated turns, never count.
A nil ID starts without acknowledged observations."
  (when id
    (let (latest)
      (dolist (record (reverse (niwa-context-delivery--records)))
        (when (equal id (plist-get record :native))
          (setq latest (niwa-context-delivery-effective (plist-get record :items) latest))))
      latest)))

(defun niwa-context-delivery--message-text (message)
  "Return MESSAGE's plain user text, excluding tool results and other roles."
  (when (equal (plist-get message :role) "user")
    (let ((content (or (plist-get message :content) (plist-get message :parts))))
      (cond
       ((stringp content) content)
       ((and (vectorp content)
             (cl-every (lambda (part)
                         (and (stringp (plist-get part :text))
                              (member (plist-get part :type) '(nil "text" "input_text"))))
                       content))
        (mapconcat (lambda (part) (plist-get part :text)) content ""))))))

(defun niwa-context-delivery--observations (names context)
  "Render selected NAMES in CONTEXT as independently retained observations.
Each section replaces only its earlier state; omitted sections stay applicable."
  (mapcar
   (lambda (name)
     (let* ((niwa-system-unavailable-components nil)
            (value (if (eq name 'agent-choices)
                       (niwa-tools-agent-choices niwa-tools--current-engine)
                     (niwa-system--render-component
                      (alist-get name niwa-system--prompt-components) context)))
            (body (if (and value (not (string-blank-p value)))
                      value niwa-context-delivery--empty-body)))
       (cons (intern (format "context-%s" name))
             (if (memq name niwa-system-unavailable-components)
                 (cons 'unknown
                       (concat "## " (capitalize (string-replace "-" " " (symbol-name name)))
                               "\nKeep earlier guidance until a successful refresh.\n"
                               (when (eq name 'memory)
                                 (concat (niwa-system-memory-guidance (niwa-system-context-session context)) "\n"))
                               body))
               (niwa-context-delivery--format name body (niwa-system-context-session context))))))
   (cl-remove-if-not
    (lambda (name) (memq (if (eq name 'agent-choices) 'tools name) names))
    '(workspace-config goal-policy environment active-goal tools agent-choices
      skills memory journal resources long-running-work))))

(defun niwa-context-delivery-stage (fsm)
  "Stage changed context sections for FSM as retained messages.
Use the recipient's selected components; never give a worker the root Goal."
  (when-let* ((buffer (plist-get (gptel-fsm-info fsm) :buffer))
              ((buffer-live-p buffer)))
    (with-current-buffer buffer
      (when niwa--session
        (let* ((niwa-tools--current-engine fsm)
               (invocation (bound-and-true-p niwa--agent-invocation))
               (names (if invocation
                          (niwa-agent-context-components
                           (niwa-agent-invocation-agent invocation))
                        (niwa-system-context-components niwa--session)))
               (context (niwa-system--make-context
                         (niwa-session-workspace niwa--session)
                         (niwa-conversation-working-directory niwa--session)
                         niwa--session buffer))
               (observations (niwa-context-delivery--observations names context))
               (info (gptel-fsm-info fsm))
               (owner (niwa-context-delivery-owner info))
               (scope (if (plist-get info :niwa-shared-item)
                          (or (plist-get info :niwa-request) (bound-and-true-p niwa--current-request))
                        niwa--session))
               (previous (when (and (niwa-context-delivery-base owner)
                                    (not (plist-get info :niwa-refresh-context))
                                    (equal (niwa-context-delivery-realized info)
                                           (niwa-context-delivery-base owner)))
                           (niwa-context-delivery--previous nil (plist-get info :data) owner)))
               (paths (and owner scope (niwa-tool-fs-read-workspace-context scope owner previous))))
          ;; A retry replaces both the staged facts and their deferred path commits.
          (plist-put info :niwa-state-previous previous)
          (plist-put info :niwa-state-prefix (unless previous (current-time)))
          (plist-put info :niwa-state-commits (plist-get paths :commits))
          (plist-put info :niwa-reminder-entries
                     (append (cl-remove-if #'niwa-context-delivery-state-p
                                           (plist-get info :niwa-reminder-entries))
                             (niwa-context-delivery-entries observations previous)
                             (plist-get paths :entries))))))))

(provide 'niwa-context-delivery)
;;; niwa-context-delivery.el ends here
