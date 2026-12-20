;;; niwa-tool-exec-registration.el --- Exec tool catalog -*- lexical-binding: t -*-

;;; Commentary:

;; Complete discovery metadata; implementation loads at first use.

;;; Code:

(require 'niwa-tool-registry)

(autoload 'niwa-tool-exec--bash "niwa-tool-exec")
(autoload 'niwa-tool-exec--eval "niwa-tool-exec")
(autoload 'niwa-tool-exec--monitor "niwa-tool-exec")
(autoload 'niwa-tool-exec--render-bash "niwa-tool-exec")
(autoload 'niwa-tool-exec--render-eval "niwa-tool-exec")
(autoload 'niwa-tool-exec--stop-execution "niwa-tool-exec")
(autoload 'niwa-tool-exec--write-stdin "niwa-tool-exec")

(defun niwa-tool-exec--register ()
  "Register managed execution and eval tools."
  (niwa-define-tool
   :name "bash"
   :description "Execute bash commands."
   :prompt-file "prompts/tools/bash.md"
   :handler #'niwa-tool-exec--bash
   :args ((command string :required
                   "The bash command to execute from the session working directory. Can include pipes and standard shell operators.")
          (description string :required
                       "Active label of three to six words for background work and completion notices, e.g. Run focused tests.")
          (yield_time_ms integer :optional
                         "Milliseconds to wait before yielding a still-running command. Defaults to 10000; range 250-30000."
                         :minimum 250 :maximum 30000)
          (tty boolean :optional
               "Allocate a PTY and retain stdin for prompts or REPL input. Defaults to false."))
   :async-p t
   :max-result-size 50000
   :groups (eval)
   :get-pattern (lambda (input) (plist-get input :command))
   :renderer #'niwa-tool-exec--render-bash)

  (niwa-define-tool
   :name "monitor"
   :description "Watch a command's stdout for repeated events that wake the model."
   :prompt-file "prompts/tools/monitor.md"
   :handler #'niwa-tool-exec--monitor
   :args ((command string :required
                   "Watcher command to execute from the session working directory. Each stdout line is an event.")
          (description string :required
                       "Nonempty label for the watcher and its event notifications.")
          (timeout_ms integer :optional
                      "Lifetime from process start in milliseconds. Defaults to 300000 (5 minutes); range 1000-3600000."
                      :minimum 1000 :maximum 3600000))
   :async-p t
   :max-result-size 30000
   :groups (eval)
   :get-pattern (lambda (input) (plist-get input :command))
   :renderer #'niwa-tool-exec--render-bash)

  (niwa-define-tool
   :name "execution-io"
   :description "Poll unread output or send input to a managed execution."
   :prompt-file "prompts/tools/writestdin.md"
   :handler #'niwa-tool-exec--write-stdin
   :args ((execution_id string :required
                        "Your yielded execution ID from bash, eval (batch), or monitor.")
          (chars string :optional
                 "Omit or pass an empty string to poll. Send text to a bash PTY or a single Ctrl-C to request a bash or monitor interrupt (not on Windows). Batch eval only accepts polls.")
          (yield_time_ms integer :optional
                         "Wait in milliseconds (250-3600000). Polls default to 5000 with a 5000 minimum and return early at completion or on mail; input defaults to 250 with a 30000 maximum."
                         :minimum 250 :maximum 3600000))
   :async-p t
   :max-result-size 50000
   :groups (eval)
   :renderer #'niwa-tool-exec--render-bash)

  (niwa-define-tool
   :name "execution-stop"
   :description "Stop one yielded bash, eval (batch), or monitor execution owned by the caller."
   :prompt-file "prompts/tools/stopexecution.md"
   :handler #'niwa-tool-exec--stop-execution
   :args ((execution_id string :required
                        "Your yielded execution ID from bash, eval (batch), or monitor."))
   :async-p t
   :max-result-size 50000
   :groups (eval)
   :renderer #'niwa-tool-exec--render-bash)

  (niwa-define-tool
   :name "eval"
   :description "Run unsandboxed Emacs Lisp. Live mode can change editor state and compose Niwa tools with niwa-call-tool."
   :prompt-file "prompts/tools/eval.md"
   :handler #'niwa-tool-exec--eval
   :args ((expression string :required "One Emacs Lisp form. Use progn to sequence forms.")
          (mode string :optional "live (default): running Emacs and tool bridge; batch: separate unconfined Emacs process."
                :enum ["live" "batch"])
          (preserve_ui boolean :optional "Live only: restore window layout before bridge waits and on return. Defaults to true.")
          (yield_time_ms integer :optional
                         "Batch only: milliseconds to wait before yielding an execution_id. Defaults to 10000; range 250-30000."
                         :minimum 250 :maximum 30000))
   :async-p t
   :max-result-size 50000
   :groups (eval)
   :renderer #'niwa-tool-exec--render-eval))

(provide 'niwa-tool-exec-registration)
;;; niwa-tool-exec-registration.el ends here
