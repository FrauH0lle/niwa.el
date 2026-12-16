;;; test-niwa-tool-fs-search-authority.el --- Virtual search authority tests -*- lexical-binding: t -*-

;;; Commentary:

;; Exercise virtual-document helpers through the registered tool pipeline.

;;; Code:

(require 'niwa-pipeline)
(require 'niwa-execution)
(require 'niwa-tool-fs-search)

(require 'niwa-journal-store)
(require 'niwa-shared-editing)
(require 'niwa-tool-editing)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

(niwa-deftest niwa-tool-fs-search-virtual-authority (:quiet t)
  ,test
  (test)
  :doc "registered virtual Grep reads session resources through local helpers"
  (let* ((root (make-temp-file "niwa-search-authority-" t))
         (workspace (niwa-workspace--create :root root :id root :type 'project))
         (session (niwa-session--create :session-id "s"
                   :workspace workspace :working-directory root))

         (niwa-journal-max-age-days nil)
         (niwa-shared-editing--runtimes (make-hash-table :test #'equal))
         (niwa-artifact-lease--held (make-hash-table :test #'equal))
         (start-helper (symbol-function 'niwa-execution-start-helper))
         shared)
    (unwind-protect
        (with-temp-buffer
          (org-mode)
          (setq-local niwa--session session)
          (setq-local temporary-file-directory root)
          (niwa-session-set-root-buffer session (current-buffer))
          (insert "DECISIVE unsaved root evidence\n")
          (niwa-tool-fs--register)
          (niwa-journal-store-publish-digest
           root (list :capture-id (make-string 64 ?a) :session "source-session"
                      :session-name "Source" :workspace (make-string 64 ?b)
                      :trigger 'session-end :segment 1 :source-revision (make-string 64 ?c)
                      :turns '(1) :turn-ids (list (make-string 64 ?d))
                      :created "2026-10-24T12:00:00Z" :model "provider:model")
           "## Done\n- DECISIVE published evidence (turn 1).\n\n## Learned\n- none\n\n## Surprised\n- none\n\n## Unfinished\n- none")
          (niwa-shared-editing-create
           workspace "document" "DECISIVE shared evidence" "Host"
           (lambda (value) (setq shared value)))
          (niwa-test--await 10 "shared item creation" shared)
          (should-not (plist-get shared :error))
          (dolist (address (list "sessions://s/history/root" "memory://journal/"
                                 (concat "artifact://" (plist-get shared :id))))
            (ert-info (address)
              (let (result launches)
                (cl-letf (((symbol-function 'niwa-execution-start-helper)
                           (lambda (callback name command reads writes &rest keys)
                             (push (list :session (plist-get keys :session)
                                         :owner (plist-get keys :owner)
                                         :client-local (plist-get keys :client-local)
                                         :data-session niwa--session
                                         :reads reads) launches)
                             (apply start-helper callback name command reads writes keys))))
                  (niwa-pipeline-run-tool
                   (niwa-tool-get "Grep") (lambda (value) (setq result value))
                   (list :path address :pattern "DECISIVE" :output_mode "content"))
                  (niwa-test--await 10 "registered Grep settlement" result))
                (should (string-search "DECISIVE" result))
                (should (string-search (string-remove-suffix "/" address) result))
                (should (= 1 (length launches)))
                (should (eq session (plist-get (car launches) :session)))
                (should (equal "/root" (plist-get (car launches) :owner)))
                (should (eq t (plist-get (car launches) :client-local)))
                (should (eq session (plist-get (car launches) :data-session)))
                (should-not (cl-some #'file-remote-p (plist-get (car launches) :reads)))))))
      (niwa-execution-teardown-all)
      (niwa-shared-editing-stop)
      (maphash (lambda (_directory held)
                 (when (timerp (plist-get held :timer))
                   (cancel-timer (plist-get held :timer))))
               niwa-artifact-lease--held)
      (delete-directory root t)))

)

(provide 'test-niwa-tool-fs-search-authority)
;;; test-niwa-tool-fs-search-authority.el ends here
