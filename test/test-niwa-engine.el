;;; test-niwa-engine.el --- Tests for niwa-engine.el -*- lexical-binding: t -*-

;;; Commentary:

;; Tests turn-engine context shared by native and external engines.

;;; Code:

(require 'niwa-engine)
(require 'helpers
         (file-name-concat
          (file-name-directory (or load-file-name buffer-file-name)) "helpers"))

(require 'gptel-openai-oauth)
(require 'niwa-agents)
(require 'niwa-context-summary)
(require 'url-vars)

(niwa-deftest niwa-engine--encode-request ()
  ,test
  (test)
  :doc "curl and URL encode retained dialogue, explicit summary and tool continuation once"
  (with-temp-buffer
    (let* ((gptel--known-backends nil)
           (gptel-backend (gptel-make-openai "Wire" :key "fixture" :models '(gpt-4o)))
           (gptel-model 'gpt-4o)
           (gptel-use-tools nil)
           (gptel--request-alist nil)
           (raw (decode-coding-string (unibyte-string #o200 #o231) 'utf-8-unix))
           (text (concat "old\u03bb" raw)))
      (insert text)
      (dolist (kind '(dialogue summary tool))
        (let* ((prompt (pcase kind
                         ('summary (niwa-context-summary--input (buffer-string) 'continuation nil nil nil))
                         ('tool "Inspect")))
               (fsm (gptel-request prompt :dry-run t :stream nil :system "fixture"))
               (info (gptel-fsm-info fsm))
               (data (plist-get info :data))
               (calls 0) body)
          (when (eq kind 'tool)
            (gptel--inject-prompt gptel-backend data
                                  (gptel--parse-tool-results gptel-backend
                                                             (list (list :id "call" :result text)))))
          (should-error (gptel--json-encode data) :type 'wrong-type-argument)
          (let ((config (gptel-curl--get-config info "fixture")))
            (with-temp-buffer
              (cl-letf (((symbol-function 'url-retrieve)
                         (lambda (&rest _) (cl-incf calls) (setq body url-request-data) (current-buffer))))
                (gptel--url-get-response fsm)))
            (should (= calls 1))
            (should (string-suffix-p body config))
            (should (string-search "old\u03bb\ufffd\ufffd" (decode-coding-string body 'utf-8-unix))))
          (should (equal text (buffer-string)))
          (should-error (gptel--json-encode data) :type 'wrong-type-argument))))))

(ert-deftest niwa-engine-codex-sends-session-cache-key ()
  "The realized request carries the cache key and the Codex session routing.
The key is the root id or the agent's own stable key; the routing names the
root session and that key's thread as UUIDs."
  (let* ((gptel--known-backends nil)
         (codex (gptel-make-openai-oauth "Cache Codex"))
         (plain (gptel-make-openai "Cache Plain" :key "x" :models '(gpt-4o)))
         (session (niwa-session--create :session-id "root-id"))
         (bufs nil))
    (cl-flet* ((buffer (agent-id)
                 ;; Nested agents share the top-level session, as in
                 ;; `niwa-agent-conversation-open'.
                 (with-current-buffer (generate-new-buffer " *cache-key*")
                   (push (current-buffer) bufs)
                   (setq-local niwa--session session)
                   (when agent-id
                     (setq-local niwa--agent-invocation
                                 (niwa-agent-invocation--create :agent-id agent-id)))
                   (current-buffer)))
               (info (buf backend model)
                 (with-current-buffer buf
                   (setq-local gptel-backend backend gptel-model model
                               gptel-use-tools nil)
                   (gptel-fsm-info
                    (gptel-request "hi" :buffer buf :dry-run t :stream nil))))
               (key (buf backend model)
                 (plist-get (plist-get (info buf backend model) :data)
                            :prompt_cache_key))
               (routing (buf backend model)
                 (plist-get (info buf backend model) :niwa-codex-routing))
               (uuid (name) (niwa-engine--codex-routing-uuid name)))
      (unwind-protect
          (let ((root (buffer nil)) (agent (buffer "a--11111111"))
                (nested (buffer "a--22222222")))
            (should (equal "root-id" (key root codex 'gpt-5.5)))
            (should (equal "root-id:a--11111111" (key agent codex 'gpt-5.5)))
            (should (equal (key agent codex 'gpt-5.5) (key agent codex 'gpt-5.5)))
            (should (equal "root-id:a--22222222" (key nested codex 'gpt-5.5)))
            (should-not (key root plain 'gpt-4o))
            (should-not (key agent plain 'gpt-4o))
            (should (equal `(("session-id" . ,(uuid "root-id"))
                             ("thread-id" . ,(uuid "root-id")))
                           (routing root codex 'gpt-5.5)))
            (should (equal `(("session-id" . ,(uuid "root-id"))
                             ("thread-id" . ,(uuid "root-id:a--11111111")))
                           (routing agent codex 'gpt-5.5)))
            (should-not (routing root plain 'gpt-4o))
            (should (string-match-p
                     "\\`[0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-5[0-9a-f]\\{3\\}-[89ab][0-9a-f]\\{3\\}-[0-9a-f]\\{12\\}\\'"
                     (uuid "root-id")))
            (should-not (equal (uuid "root-id") (uuid "root-id:a--11111111")))
            (should (equal '(("Authorization" . "Bearer t") ("thread-id" . "u"))
                           (niwa-engine--codex-session-headers
                            (lambda (_) '(("Authorization" . "Bearer t")))
                            '(:niwa-codex-routing (("thread-id" . "u"))))))
            (should (equal '(("Authorization" . "Bearer t"))
                           (niwa-engine--codex-session-headers
                            (lambda (_) '(("Authorization" . "Bearer t"))) nil))))
        (mapc #'kill-buffer bufs)))))

(ert-deftest niwa-engine-responses-system-prompt-leads-input ()
  "Responses requests carry the system prompt as their first developer message.
Top-level instructions sit outside the cacheable prefix on GPT-6.2 and later."
  (let ((gptel--known-backends nil))
    (dolist (backend (list (gptel-make-openai-responses "Prompt Responses" :key "x")
                           (gptel-make-openai-oauth "Prompt Codex")))
      (cl-flet ((data (system)
                  (with-temp-buffer
                    (setq-local gptel-backend backend gptel-model 'gpt-5.5
                                gptel-use-tools nil)
                    (plist-get (gptel-fsm-info
                                (gptel-request "hi" :system system :dry-run t :stream nil))
                               :data))))
        (let* ((with (data "Be brief."))
               (input (plist-get with :input)))
          (should-not (plist-member with :instructions))
          (should (equal '(:role "developer" :content "Be brief.") (aref input 0)))
          (should (equal "user" (plist-get (aref input 1) :role)))
          (should (= 2 (length input))))
        (let ((without (data nil)))
          (should-not (plist-member without :instructions))
          (should (equal "user" (plist-get (aref (plist-get without :input) 0) :role))))))))

(niwa-deftest niwa-engine-steerable-p ()
  ,test
  (test)
  :doc "a gptel turn takes steering until its machine terminates"
  (dolist (state '(WAIT TOOL TYPE))
    (should (niwa-engine-steerable-p (gptel-make-fsm :state state))))
  (dolist (state '(DONE ERRS ABRT))
    (should-not (niwa-engine-steerable-p (gptel-make-fsm :state state))))
  :doc "an external turn takes steering until it settles or stops at a boundary"
  (let ((request (niwa-request--create :id "native" :context '(:external-history t))))
    (should (niwa-engine-steerable-p request))
    (dolist (key '(:niwa-acp-outcome :niwa-end-turn))
      (setf (niwa-request-context request) (list :external-history t key 'stop))
      (should-not (niwa-engine-steerable-p request))))
  (should-not (niwa-engine-steerable-p (niwa-request--create :id "plain"))))

(niwa-deftest niwa-engine-request-text ()
  ,test
  (test)
  :doc "a gptel request notifies readiness once, after the request is submitted"
  (with-temp-buffer
    (let ((gptel-backend (gptel--make-backend :name "engine-test"))
          (gptel-tools nil)
          events)
      (cl-letf (((symbol-function 'gptel-request)
                 (lambda (&rest _) (push 'submitted events))))
        (should (functionp (niwa-engine-request-text
                            gptel-backend "prompt" "system" #'ignore nil nil
                            (lambda () (push 'ready events))))))
      (should (equal '(submitted ready) (reverse events)))))
  :doc "a refused submission never reports readiness"
  (with-temp-buffer
    (let ((gptel-backend (gptel--make-backend :name "engine-test"))
          (gptel-tools nil))
      (cl-letf (((symbol-function 'gptel-request)
                 (lambda (&rest _) (user-error "Refused"))))
        (should-error (niwa-engine-request-text
                       gptel-backend "prompt" "system" #'ignore nil nil
                       (lambda () (ert-fail "Readiness after refusal")))
                      :type 'user-error)))))

(niwa-deftest niwa-engine-text-unavailable ()
  ,test
  (test)
  :doc "a ready API-key backend reports no unavailability"
  (with-temp-buffer
    (should-not (niwa-engine-text-unavailable
                 (gptel--make-backend :name "engine-test")))))

(provide 'test-niwa-engine)
;;; test-niwa-engine.el ends here
