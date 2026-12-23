;;; niwa-meter-pricing.el --- API-equivalent context meter costs -*- lexical-binding: t -*-

;;; Commentary:
;; Chat setup hydrates the local rate table.  Usage accounting only consults
;; memory, including when a refresh is pending or the model is unknown.

;;; Code:

(require 'gptel-request)
(require 'json)
(require 'niwa-utilities)

;; `gptel-openai-oauth'
(declare-function gptel-openai-oauth-p "ext:gptel-openai-oauth" (cl-x) t)

;; `niwa-auth'
(autoload 'niwa-auth--http "niwa-auth")

(defcustom niwa-context-meter-pricing-max-age-days 1
  "Age in days after which opening a metered chat refreshes the model catalog."
  :type 'natnum
  :group 'niwa)

(defvar-local niwa-context-meter-pricing nil
  "Pinned (BACKEND MODEL COST) rows replacing automatic meter pricing.
Use the gptel backend object and model symbol, or `claude-code' and
an exact SDK model ID string.  COST is a models.dev cost plist in USD
per million tokens.  Unlisted routes remain unpriced.")

(defvar niwa-meter-pricing--table nil
  "Cost plists keyed by (PROVIDER . MODEL) strings.")
(defvar niwa-meter-pricing--refreshing nil)

(defconst niwa-meter-pricing--providers '("openai" "anthropic"))

(defun niwa-meter-pricing--file ()
  "Return the machine-local price cache path."
  (file-name-concat niwa-user-dir "meter-pricing.eld"))

(defun niwa-meter-pricing--rates (object)
  "Extract rates from OBJECT, returning `incomplete' for missing input or output."
  (when (hash-table-p object)
    (cl-loop with missing
             for key in '(:input :output :cache_read :cache_write)
             for rate = (gethash (substring (symbol-name key) 1) object)
             if (and (numberp rate) (<= 0 rate) (< rate 1.0e+INF))
             append (list key rate) into rates
             else if (memq key '(:input :output))
             do (if rate (cl-return nil) (setq missing t))
             finally return (if missing 'incomplete rates))))

(defun niwa-meter-pricing--cost (object)
  "Return prices from OBJECT, `incomplete' if partial, or nil if unsupported."
  (when-let* ((rates (niwa-meter-pricing--rates object)))
    (if-let* ((tiers (gethash "tiers" object)))
        (when-let* (((vectorp tiers)) ((= 1 (length tiers)))
                    (higher (aref tiers 0))
                    (prices (niwa-meter-pricing--rates higher))
                    (tier (gethash "tier" higher)) ((hash-table-p tier))
                    ((equal (gethash "type" tier) "context"))
                    (size (gethash "size" tier)) ((natnump size)) ((> size 0)))
          (if (or (eq rates 'incomplete) (eq prices 'incomplete))
              'incomplete
            (plist-put rates :tiers (vector (plist-put prices :tier (list :type "context" :size size))))))
      rates)))

(defun niwa-meter-pricing--complete-p (table)
  "Return non-nil if TABLE has prices from every supported provider."
  (and (hash-table-p table)
       (cl-every (lambda (provider)
                   (cl-loop for key being the hash-keys of table
                            thereis (equal (car-safe key) provider)))
                 niwa-meter-pricing--providers)))

(defun niwa-meter-pricing--parse (&optional file)
  "Read the catalog at point, consulting FILE for missing rates on cold start."
  (let ((catalog (json-parse-buffer)) (table (make-hash-table :test #'equal)) incomplete-keys)
    (dolist (provider niwa-meter-pricing--providers)
      (when-let* ((entry (gethash provider catalog)) ((hash-table-p entry))
                  (models (gethash "models" entry)) ((hash-table-p models)))
        (maphash (lambda (id model)
                   (when-let* (((not (string-blank-p id))) ((hash-table-p model))
                               (cost (if-let* ((object (gethash "cost" model)))
                                         (niwa-meter-pricing--cost object)
                                       'incomplete))
                               (key (cons provider id)))
                     (if (eq cost 'incomplete)
                         (push key incomplete-keys)
                       (when-let* ((limit (gethash "limit" model)) ((hash-table-p limit))
                                   (window (gethash "context" limit))
                                   ((natnump window)) ((> window 0)))
                         (setq cost (append cost (list :window window))))
                       (puthash key cost table))))
                 models)))
    ;; Cached prices must not count toward fresh provider coverage.
    (when (niwa-meter-pricing--complete-p table)
      (when-let* (incomplete-keys
                  (previous (or niwa-meter-pricing--table (and file (niwa--read-data-file file))))
                  ((niwa-meter-pricing--complete-p previous)))
        (dolist (key incomplete-keys)
          (when-let* ((old (gethash key previous)))
            (puthash key old table))))
      table)))

(defun niwa-meter-pricing--refresh ()
  "Refresh model rates and windows asynchronously from models.dev."
  (unless niwa-meter-pricing--refreshing
    (let ((file (niwa-meter-pricing--file))
          (default-directory user-emacs-directory))
      (setq niwa-meter-pricing--refreshing t)
      (niwa-auth--http
       "https://models.dev/api.json" nil nil
       (lambda (table status)
         (setq niwa-meter-pricing--refreshing nil)
         (if (and (eq status 200) table
                  (condition-case nil
                      (progn (niwa--write-private-data-file file table) t)
                    (file-error nil)))
             (setq niwa-meter-pricing--table table)
           (niwa--warn-once 'global 'meter-pricing
                            "Cannot refresh API rates; opening another chat retries")))
       nil (lambda () (niwa-meter-pricing--parse file))))))

(defun niwa-meter-pricing--load ()
  "Return the model table, reading a complete cache file of any age once."
  (or niwa-meter-pricing--table
      (let ((table (niwa--read-data-file (niwa-meter-pricing--file))))
        (when (niwa-meter-pricing--complete-p table)
          (setq niwa-meter-pricing--table table)))))

(defun niwa-meter-pricing-prepare (&optional cache-only)
  "Load cached rates and refresh old ones in the background unless CACHE-ONLY.
Old rates stay in use until the refresh succeeds."
  (unless (or niwa-context-meter-pricing niwa-meter-pricing--refreshing)
    (let ((attrs (file-attributes (niwa-meter-pricing--file))))
      (unless (or (and (niwa-meter-pricing--load) attrs
                       (< (- (float-time) (float-time (file-attribute-modification-time attrs)))
                          (* 86400 niwa-context-meter-pricing-max-age-days)))
                  cache-only)
        (niwa-meter-pricing--refresh)))))

(defun niwa-meter-pricing-window (id)
  "Return the catalog context window in tokens of Anthropic model ID, or nil."
  (when-let* ((table (niwa-meter-pricing--load)))
    (plist-get (gethash (cons "anthropic" id) table) :window)))

(defun niwa-meter-pricing-rates (backend model)
  "Return pinned or cached token rates for BACKEND and MODEL, or nil."
  (if niwa-context-meter-pricing
      (nth 2 (cl-find-if (lambda (row) (and (eq (car row) backend) (equal (cadr row) model)))
                         niwa-context-meter-pricing))
    (when (and niwa-meter-pricing--table model)
      (let ((provider
             (cond ((eq backend 'claude-code) "anthropic")
                   ((and (fboundp 'gptel-openai-oauth-p) (gptel-openai-oauth-p backend)) "openai")
                   ((gptel-backend-p backend)
                    (pcase (gptel-backend-host backend)
                      ("api.openai.com" "openai")
                      ("api.anthropic.com" "anthropic"))))))
        (when provider
          (gethash (cons provider (gptel--model-name model)) niwa-meter-pricing--table))))))

(defun niwa-context-meter-cost (usage cost)
  "Price normalized USAGE at COST in USD, or nil if unknown.
COST is a models.dev cost plist, optionally with one context tier.
Cache writes are already included in gptel's :input, reads are not."
  (when-let* ((input (plist-get usage :input))
              (cached (plist-get usage :cached))
              (written (or (plist-get usage :cache) 0))
              (output (plist-get usage :output))
              ((and (cl-every #'natnump (list input cached written output))
                    (<= written input))))
    (when-let* ((tiers (plist-get cost :tiers)))
      (let* ((higher (and (sequencep tiers) (= 1 (length tiers)) (seq-first tiers)))
             (tier (plist-get higher :tier))
             (limit (plist-get tier :size)))
        (setq cost (and (equal (plist-get tier :type) "context")
                        (natnump limit) (> limit 0)
                        (if (> (+ input cached) limit) higher cost)))))
    (cl-loop for count in (list (- input written) cached written output)
             for key in '(:input :cache_read :cache_write :output)
             for rate = (plist-get cost key)
             when (and (> count 0) (not (and (numberp rate) (<= 0 rate) (< rate 1.0e+INF))))
             return nil
             when (> count 0) sum (* count rate) into total
             finally return (and cost (/ total 1e6)))))

(provide 'niwa-meter-pricing)
;;; niwa-meter-pricing.el ends here
