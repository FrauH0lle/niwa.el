;;; niwa-model-resource.el --- Configured model catalog -*- lexical-binding: t -*-

;;; Commentary:
;; Read the registered catalog, never the launch resolver: it can substitute
;; a fallback or accept an undiscovered Claude model ID.

;;; Code:

(require 'gptel)
(require 'niwa-models)
(require 'niwa-resource)
(require 'niwa-structs)

(declare-function niwa-auth-observation "niwa-auth" (backend))
(declare-function niwa-readiness-observation "niwa-readiness" (session backend model))
(declare-function niwa-tools-resource-entries "niwa-tools" (context &optional selected))
(declare-function niwa-tools--owner-buffer "niwa-tools" (owner))
(declare-function niwa-coordination-delegate-denial "niwa-coordination" (session))
(declare-function niwa-launch-allowed-providers "niwa-launch-policy" ())
(defvar niwa-launch-menu)

(defun niwa-model-resource--address (backend &optional model)
  "Return the catalog link for BACKEND and optional MODEL, or nil if invalid."
  (when (and (niwa-resource-opaque-component-p backend)
             (or (null model) (niwa-resource-opaque-component-p model)))
    (concat "niwa://models/" (niwa-resource-encode-component backend) "/"
            (when model (niwa-resource-encode-component model)))))

(defun niwa-model-resource--restrictions (data)
  "Capture launch tool and menu restrictions once for DATA's caller."
  (when-let* ((session (plist-get data :session))
              (context (plist-get data :context))
              (owner (or (plist-get context :invocation) session))
              ((require 'niwa-tools))
              (buffer (or (plist-get context :buffer) (niwa-tools--owner-buffer owner)))
              ((buffer-live-p buffer)))
    (let ((tools (mapcar #'car (niwa-tools-resource-entries context))))
      (list tools
            (when (and (eq owner session) (member "Delegate" tools)
                       (not (niwa-coordination-delegate-denial session)))
              (require 'niwa-launch-policy)
              (or niwa-launch-menu (list (cons nil (niwa-launch-allowed-providers)))))))))

(defun niwa-model-resource--launch (selector restrictions)
  "Describe only known RESTRICTIONS on launching SELECTOR."
  (if (not restrictions) "unknown"
    (pcase-let ((`(,tools ,menu) restrictions))
      (string-join
       (list (if (member "Agent" tools) "Agent listed" "Agent restricted")
             (if (member "Schedule" tools) "Schedule listed" "Schedule restricted")
             (cond ((null menu) "Delegate restricted")
                   ((cl-some (lambda (entry) (member selector (cdr entry))) menu)
                    "Delegate menu: listed (destination preset must match)")
                   (t "Delegate menu: excluded"))) "; "))))

(defun niwa-model-resource--summary (backend model session restrictions)
  "Describe MODEL on BACKEND with SESSION's readiness and RESTRICTIONS."
  ;; Launch selectors split at the first colon; resource names need not.
  (let ((selector (unless (string-search ":" (gptel-backend-name backend))
                    (niwa-model--provider-label (list :backend backend :model model))))
        (efforts (niwa-model-supported-efforts model))
        (window (niwa-model-context-window model))
        (mimes (and (gptel--model-capable-p 'media model)
                    (gptel--model-mimes model))))
    (format (concat "Selector: %s | Efforts: %s | Context: %s | Inputs: text, %s | Readiness: %s"
                    " | Launch: %s (not permission or quota)")
            (or selector (format "unavailable | Backend: %s | Model: %s"
                                 (gptel-backend-name backend) (gptel--model-name model)))
            (if efforts (mapconcat #'symbol-name efforts ", ") "unknown")
            (if window (format "%d tokens" window) "unknown")
            (if mimes (string-join mimes ", ") "media unknown")
            (or (and (featurep 'niwa-readiness)
                     (niwa-readiness-observation session backend model))
                (and (featurep 'niwa-auth) (niwa-auth-observation backend))
                "unknown")
            (cond ((not selector) "backend name contains a colon")
                  ((not session) "no session")
                  (t (niwa-model-resource--launch selector restrictions))))))

(defun niwa-model-resource-entries (name)
  "Return (ADDRESS NAME) rows for backend NAME, or all backends if nil."
  (if name
      (when-let* ((backend (cdr (assoc name gptel--known-backends))))
        (cl-loop for model in (gptel-backend-models backend)
                 for id = (gptel--model-name model)
                 for address = (niwa-model-resource--address name id)
                 when address collect (list address id)))
    (cl-loop for (key . _) in gptel--known-backends
             for address = (niwa-model-resource--address key)
             when address collect (list address key))))

(defun niwa-model-resource--search (backends selected data)
  "Map summaries for BACKENDS or SELECTED model to Read links for DATA."
  (let ((index 0) documents maps
        (session (plist-get data :session))
        (restrictions (niwa-model-resource--restrictions data)))
    (pcase-dolist (`(,key . ,backend) backends)
      (dolist (model (if selected (list selected) (gptel-backend-models backend)))
        (when-let* ((address (niwa-model-resource--address key (gptel--model-name model)))
                    (summary (niwa-model-resource--summary backend model session restrictions))
                    ;; Opaque logical names need not be usable as local filenames.
                    (file (format "model/%d" (cl-incf index))))
          (push (cons file summary) documents)
          (push (cons file (niwa-resource-text-document address summary)) maps))))
    (list :resource-search-documents (nreverse documents)
          :resource-search-maps (nreverse maps)
          :resource-search-visible-p
          (lambda () (equal restrictions (niwa-model-resource--restrictions data))))))

(defun niwa-model-resource-execute (data options)
  "Return the current catalog entry for prepared DATA with OPTIONS."
  (let* ((parts (plist-get data :components))
         (name (cadr parts))
         (id (caddr parts))
         (backend (cdr (assoc name gptel--known-backends)))
         (model (and backend id (cl-find id (gptel-backend-models backend)
                                         :key #'gptel--model-name :test #'equal))))
    (cond
     ((and name (not backend))
      (signal 'niwa-resource-unavailable '("Backend not registered; Read niwa://models/")))
     ((and id (not model))
      (signal 'niwa-resource-unavailable '("Model not registered; Read niwa://models/")))
     ((eq (plist-get data :operation) 'grep)
      (when (or (plist-get options :glob) (plist-get options :type))
        (signal 'niwa-resource-error '("Model summaries have no file filters; narrow :path or use Glob")))
      (niwa-model-resource--search (if name (list (cons name backend)) gptel--known-backends)
                                   model data))
     ((eq (plist-get data :operation) 'glob)
      (niwa-model-resource-entries name))
     (model (niwa-model-resource--summary backend model (plist-get data :session)
                                          (niwa-model-resource--restrictions data)))
     (t
      (if-let* ((entries (niwa-model-resource-entries name)))
          (mapconcat #'car entries "\n")
        (if name "No registered models" "No registered backends"))))))

(provide 'niwa-model-resource)
;;; niwa-model-resource.el ends here
