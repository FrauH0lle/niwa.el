;;; niwa-workspace-writer-test-support.el --- Writer claim test gates -*- lexical-binding: t -*-

;;; Commentary:

;; A gate at the final effect boundary for precise SIGSTOP/SIGKILL tests.

;;; Code:

(require 'niwa-workspace-outbox)

(cl-defstruct niwa-writer-test--gate
  "Park a test host just before or after a synthetic external effect."
  run)

(cl-defmethod niwa-workspace-adapter-send ((gate niwa-writer-test--gate) record callback)
  "Run GATE's effect barrier using RECORD and CALLBACK."
  (funcall (niwa-writer-test--gate-run gate) record callback))

(provide 'niwa-workspace-writer-test-support)
;;; niwa-workspace-writer-test-support.el ends here
