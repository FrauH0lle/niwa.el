;;; test-niwa-meter-pricing.el --- Automatic meter pricing -*- lexical-binding: t -*-

;;; Commentary:
;; Exercise the HTTP completion boundary and the on-disk cache without a network.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))
(require 'niwa-auth)
(require 'niwa-compact-estimation)
(require 'niwa-meter-pricing)

(defconst niwa-meter-pricing-test--catalog
  "{\"openai\":{\"models\":{
      \"gpt-5.4\":{\"name\":\"discard\",\"cost\":{\"input\":2,\"output\":8,\"cache_read\":1,
        \"input_audio\":123,\"tiers\":[{\"tier\":{\"type\":\"context\",\"size\":100},
                                 \"input\":4,\"output\":10,\"cache_read\":2}]}},
      \"bad\":{\"cost\":{\"input\":-1,\"output\":7}},
      \"unsupported\":{\"cost\":{\"input\":1,\"output\":2,\"tiers\":[{},{}]}}}},
    \"anthropic\":{\"models\":{\"claude-sonnet-4-6\":{\"cost\":{
      \"input\":3,\"cache_write\":3.75,\"cache_read\":0.3,\"output\":15},
      \"limit\":{\"context\":1000000}}}},
    \"other\":{\"models\":{\"gpt-5.4\":{\"cost\":{\"input\":0,\"output\":0}}}}}")

(defun niwa-meter-pricing-test--parse (parser &optional catalog)
  "Run PARSER on CATALOG or the example catalog."
  (with-temp-buffer
    (insert (or catalog niwa-meter-pricing-test--catalog))
    (goto-char (point-min))
    (funcall parser)))

(niwa-deftest niwa-meter-pricing-prepare ()
  (let* ((niwa-user-dir (make-temp-file "niwa-rates-" t))
         (niwa-context-meter-pricing-max-age-days 2)
         (niwa-meter-pricing--table nil) (niwa-meter-pricing--refreshing nil)
         (niwa--warn-once-table (make-hash-table :test #'equal))
         (file (niwa-meter-pricing--file)) (calls 0) callback parser)
    (unwind-protect
        (cl-letf (((symbol-function 'niwa-auth--http)
                   (lambda (url data _form done _headers parse)
                     (should (equal url "https://models.dev/api.json"))
                     (should-not data)
                     (cl-incf calls)
                     (setq callback done parser parse))))
          (niwa-meter-pricing-prepare t)
          (should (zerop calls))
          (niwa-meter-pricing-prepare)
          (niwa-meter-pricing-prepare)
          (should (= 1 calls))
          (should-not (file-exists-p file))
          (funcall callback (niwa-meter-pricing-test--parse parser) 200)
          (should (= 2 (hash-table-count niwa-meter-pricing--table)))
          (setq niwa-meter-pricing--table nil)
          (niwa-meter-pricing-prepare t)
          (should (= 1 calls))
          (should (equal '(:input 3 :output 15 :cache_read 0.3 :cache_write 3.75 :window 1000000)
                         (niwa-meter-pricing-rates 'claude-code "claude-sonnet-4-6")))
          (setq niwa-meter-pricing--table nil)
          (should (= 1000000 (niwa-meter-pricing-window "claude-sonnet-4-6")))
          (should-not (niwa-meter-pricing-window "claude-unlisted"))
          (cl-flet ((refresh (json)
                       (niwa-meter-pricing--refresh)
                       (funcall callback (niwa-meter-pricing-test--parse parser json) 200)))
            ,test))
      (delete-directory niwa-user-dir t)))
  (test)

  :doc "a partial refresh keeps the whole prior price only for listed incomplete models"
  (let* ((openai (gptel--make-openai-oauth))
         (old (niwa-meter-pricing-rates openai 'gpt-5.4))
         (catalog "{\"openai\":{\"models\":{
                     \"gpt-5.4\":{\"cost\":{\"input\":99}},
                     \"new\":{\"cost\":{\"output\":8}},
                     \"free\":{\"cost\":{\"input\":0,\"output\":0}}}},
                   \"anthropic\":{\"models\":{
                     \"claude-sonnet-4-6\":{\"cost\":{\"input\":4,\"output\":16}}}}}"))
    (refresh catalog)
    (should (equal old (niwa-meter-pricing-rates openai 'gpt-5.4)))
    (should (equal '(:input 4 :output 16)
                   (niwa-meter-pricing-rates 'claude-code "claude-sonnet-4-6")))
    (should-not (niwa-meter-pricing-rates openai 'new))
    (setq niwa-meter-pricing--table nil)
    (niwa-meter-pricing-prepare)
    (should (equal '(:input 0 :output 0) (niwa-meter-pricing-rates openai 'free)))
    (should (equal old (niwa-meter-pricing-rates openai 'gpt-5.4))))

  :doc "missing tier rates or omitted costs retain the prior price but unsupported tiers do not"
  (let* ((openai (gptel--make-openai-oauth))
         (old (niwa-meter-pricing-rates openai 'gpt-5.4))
         (catalog (json-parse-string niwa-meter-pricing-test--catalog))
         (models (gethash "models" (gethash "openai" catalog)))
         (cost (gethash "cost" (gethash "gpt-5.4" models))))
    (puthash "other" (json-parse-string "{\"cost\":{\"input\":2,\"output\":8}}") models)
    (remhash "input" (aref (gethash "tiers" cost) 0))
    (refresh (json-serialize catalog))
    (should (equal old (niwa-meter-pricing-rates openai 'gpt-5.4)))
    (remhash "cost" (gethash "gpt-5.4" models))
    (refresh (json-serialize catalog))
    (should (equal old (niwa-meter-pricing-rates openai 'gpt-5.4)))
    (puthash "gpt-5.4" (gethash "unsupported" models) models)
    (refresh (json-serialize catalog))
    (should-not (niwa-meter-pricing-rates openai 'gpt-5.4)))

  :doc "a cold refresh recovers only listed incomplete prices from the expired file"
  (let ((catalog "{\"openai\":{\"models\":{\"other\":{\"cost\":{\"input\":2,\"output\":8}}}},
                   \"anthropic\":{\"models\":{
                     \"claude-sonnet-4-6\":{\"cost\":{\"output\":99}},
                     \"other\":{\"cost\":{\"input\":1,\"output\":2}}}}}"))
    (set-file-times file (time-subtract nil (days-to-time 3)))
    (setq niwa-meter-pricing--table nil)
    (niwa-meter-pricing-prepare)
    (funcall callback (niwa-meter-pricing-test--parse parser catalog) 200)
    (should (equal '(:input 3 :output 15 :cache_read 0.3 :cache_write 3.75 :window 1000000)
                   (niwa-meter-pricing-rates 'claude-code "claude-sonnet-4-6")))
    (should-not (niwa-meter-pricing-rates (gptel--make-openai-oauth) 'gpt-5.4)))

  :doc "a stale file never triggers HTTP from usage accounting; chat setup refreshes it"
  (with-temp-buffer
    (set-file-times file (time-subtract nil (days-to-time 3)))
    (setq-local niwa-compaction t)
    (niwa-compact-estimation-record-token-baseline
     (gptel-make-fsm :info (list :buffer (current-buffer) :backend (gptel--make-openai-oauth)
                                 :model 'gpt-5.4 :tokens '(:input 80 :cached 21 :output 10))))
    (should (= 0.000462 (plist-get niwa-compact-estimation--usage-totals :usd)))
    (should (= 1 calls))
    (setq niwa-meter-pricing--table nil)
    (niwa-meter-pricing-prepare)
    (should (= 2 calls))
    ;; Old rates stay in use while the refresh runs, or if it fails.
    (should (niwa-meter-pricing-rates 'claude-code "claude-sonnet-4-6")))

  :doc "chat setup refreshes an incomplete cache without replacing active rates"
  (let ((old niwa-meter-pricing--table) (partial (niwa--read-data-file file)))
    (remhash '("openai" . "gpt-5.4") partial)
    (niwa--write-private-data-file file partial)
    (setq niwa-meter-pricing--table nil)
    (niwa-meter-pricing-prepare)
    (should (= 2 calls))
    (should-not niwa-meter-pricing--table)
    (funcall callback old 200)
    (should (eq old niwa-meter-pricing--table)))

  :doc "a 200 response needs usable models from both providers before replacing rates"
  (let ((old niwa-meter-pricing--table)
        (saved (with-temp-buffer (insert-file-contents file) (buffer-string))))
    (niwa-test--with-captured-diagnostics nil
      (dolist (provider '("anthropic" "openai"))
        (dolist (bad '(nil "false" "{}" "{\"models\":{}}" "{\"models\":{\"bad\":{\"cost\":{}}}}"
                       "{\"models\":{\"gpt-5.4\":{\"cost\":{\"output\":8}}}}"))
          (let ((catalog (json-parse-string niwa-meter-pricing-test--catalog)))
            (if bad (puthash provider (json-parse-string bad) catalog)
              (remhash provider catalog))
            (refresh (json-serialize catalog))
            (should (eq old niwa-meter-pricing--table))
            (should (equal saved (with-temp-buffer (insert-file-contents file) (buffer-string)))))))))

  :doc "refresh failures warn once and leave the last good file untouched"
  (let ((old (niwa--read-data-file file)) warnings)
    (cl-letf (((symbol-function 'display-warning) (lambda (_category text &rest _) (push text warnings))))
      (niwa-test--with-captured-messages nil
        (dolist (code '(503 200))
          (niwa-meter-pricing--refresh)
          (funcall callback nil code))))
    (should (= 3 calls))
    (should (= 1 (length warnings)))
    (should (= 2 (hash-table-count niwa-meter-pricing--table)))
    (should (equal (gethash '("openai" . "gpt-5.4") old)
                   (gethash '("openai" . "gpt-5.4") (niwa--read-data-file file))))))

(niwa-deftest niwa-meter-pricing-rates ()
  (let* ((niwa-meter-pricing--table (niwa-meter-pricing-test--parse #'niwa-meter-pricing--parse))
         (openai (gptel--make-openai :host "api.openai.com"))
         (codex (gptel--make-openai-oauth :name "Custom name")))
    (should (equal '(:input 2 :output 8 :cache_read 1
                     :tiers [(:input 4 :output 10 :cache_read 2 :tier (:type "context" :size 100))])
                   (niwa-meter-pricing-rates openai 'gpt-5.4)))
    (should (equal (niwa-meter-pricing-rates openai 'gpt-5.4)
                   (niwa-meter-pricing-rates codex 'gpt-5.4)))
    (should-not (niwa-meter-pricing-rates codex 'new-model))
    (should-not (niwa-meter-pricing-rates (gptel--make-openai :host "proxy.test") 'gpt-5.4))
    (should-not (niwa-meter-pricing-rates 'claude-code "sonnet"))
    (should-not (niwa-meter-pricing-rates 'claude-code "gpt-5.4"))
    (let ((niwa-context-meter-pricing (list (list codex 'gpt-5.4 '(:input 99)))))
      (should (equal '(:input 99) (niwa-meter-pricing-rates codex 'gpt-5.4)))
      (should-not (niwa-meter-pricing-rates openai 'gpt-5.4)))))

(provide 'test-niwa-meter-pricing)
;;; test-niwa-meter-pricing.el ends here
