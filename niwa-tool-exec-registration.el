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
                       "Short active label of three to six words, such as Run tests. Give one on every call: it names the command in background work and completion notices.")
          (yield_time_ms integer :optional
                         "Milliseconds to wait before yielding a still-running command. Defaults to 10000; range 250-30000."
                         :minimum 250 :maximum 30000)
          (tty boolean :optional
               "Allocate a PTY and retain stdin for prompts or REPL input. Defaults to false."))
   :async-p t
   :max-result-size 30000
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
                       "Short description of what is being watched, shown on every event.")
          (timeout_ms integer :optional
                      "monitor lifetime in milliseconds. Defaults to 300000 (5 minutes); re-arm explicitly after expiry."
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
                 "Input to send. Omit or use an empty string to poll. eval rejects non-empty input. Ordinary input requires a bash PTY; a single Ctrl-C interrupts bash or monitor.")
          (yield_time_ms integer :optional
                         "Wait before returning: polls default to 5000ms and clamp positive shorter waits to 5000ms (maximum 300000); input defaults to 250ms (250-30000)."
                         :minimum 250 :maximum 300000))
   :async-p t
   :max-result-size 30000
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
   :max-result-size 30000
   :groups (eval)
   :renderer #'niwa-tool-exec--render-bash)

  (niwa-define-tool
   :name "eval"
   :description "Evaluate Emacs Lisp and compose Niwa tools with niwa-call-tool in live mode."
   :prompt-file "prompts/tools/eval.md"
   :handler #'niwa-tool-exec--eval
   :args ((expression string :required "One Emacs Lisp form. Use progn to sequence forms.")
          (mode string :optional "live (default): running Emacs and tool bridge; batch: separate unconfined Emacs process."
                :enum ["live" "batch"])
          (preserve_ui boolean :optional "Live only: restore window layout before bridge waits and on return. Defaults to true.")
          (yield_time_ms integer :optional
                         "Batch only: milliseconds to wait before yielding an execution_id. Defaults to 10000."
                         :minimum 250 :maximum 30000))
   :async-p t
   :max-result-size 30000
   :groups (eval)
   :renderer #'niwa-tool-exec--render-eval))

(provide 'niwa-tool-exec-registration)
;;; niwa-tool-exec-registration.el ends here
