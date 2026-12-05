;;; test-niwa-launch-policy.el --- Delegated launch policy -*- lexical-binding: t -*-

;;; Commentary:
;; The resolver seam: a launch request in, the exact approved launch out, or a
;; visible rejection.  Presets and backends are real; nothing is sent.

;;; Code:

(require 'helpers
         (file-name-concat
          (file-name-directory (or load-file-name buffer-file-name)) "helpers"))
(require 'niwa-launch-policy)
(require 'niwa-presets)
(require 'niwa-models)
(require 'niwa-tools)

(defmacro niwa-launch-policy-test--with-menu (menu &rest body)
  "Run BODY with MENU as the owner's launch menu and chat default `lp-main'.
The host default provider is lp-test:lp-main; verifier resolves to lp-strong
in preset `lp-task' and to the unregistered lp-ghost in `lp-ghosty'."
  (declare (indent 1) (debug t))
  `(let* ((niwa-preset--registry niwa-preset--registry)
          (gptel--known-presets gptel--known-presets)
          (gptel--known-backends nil)
          (backend (gptel-make-openai "lp-test" :key "x"
                                      :models '(lp-main lp-strong lp-other)))
          (gptel-backend backend)
          (gptel-model 'lp-main)
          (gptel-reasoning-effort nil)
          (niwa-launch-default-preset 'lp-task)
          (niwa-launch-menu ,menu))
     (put 'lp-strong :reasoning-effort '(member low high))
     (niwa-tools-register)
     (niwa--define-presets)
     (niwa-preset--define 'lp-task
                          '(:parents (niwa-implement)
                            :model-workloads
                            ((verifier :provider "lp-test:lp-strong"))))
     (niwa-preset--define 'lp-ghosty
                          '(:parents (niwa-implement)
                            :model-workloads
                            ((verifier :provider "lp-test:lp-ghost"))))
     ,@body))

(defun niwa-launch-policy-test--reason (request)
  "Return the rejection reason for launch REQUEST."
  (condition-case err
      (progn (niwa-launch-resolve request) nil)
    (niwa-launch-rejected (cadr err))))

(niwa-deftest niwa-launch-resolve/menu-unset-fails-closed ()
  (niwa-launch-policy-test--with-menu nil
    (should (eq 'not-configured (niwa-launch-policy-test--reason nil)))))

(niwa-deftest niwa-launch-resolve/default-preset ()
  (niwa-launch-policy-test--with-menu '((lp-task "lp-test:lp-main"))
    (should (equal '(:preset lp-task :reason default
                     :provider "lp-test:lp-main" :effort nil)
                   (niwa-launch-resolve nil)))))

(niwa-deftest niwa-launch-resolve/unlisted-preset ()
  (niwa-launch-policy-test--with-menu '((lp-task "lp-test:lp-main"))
    (should (eq 'unlisted-preset
                (niwa-launch-policy-test--reason '(:preset lp-ghosty))))))

(niwa-deftest niwa-launch-resolve/workload-tier-on-unlisted-provider ()
  (progn
    (niwa-launch-policy-test--with-menu '((lp-task "lp-test:lp-main"))
      (should (eq 'unlisted-provider
                  (niwa-launch-policy-test--reason '(:workload verifier)))))
    (niwa-launch-policy-test--with-menu
        '((lp-task "lp-test:lp-main" "lp-test:lp-strong"))
      (should (equal '(:preset lp-task :reason workload
                       :provider "lp-test:lp-strong" :effort nil)
                     (niwa-launch-resolve '(:workload verifier)))))))

(niwa-deftest niwa-launch-resolve/unavailable-workload-provider-never-falls-back ()
  ;; The fallback lp-main is itself listed; it must not stand in for lp-ghost.
  (niwa-launch-policy-test--with-menu
      '((lp-ghosty "lp-test:lp-main" "lp-test:lp-ghost"))
    (should (eq 'unavailable-provider
                (niwa-launch-policy-test--reason
                 '(:preset lp-ghosty :workload verifier))))))

(niwa-deftest niwa-launch-resolve/explicit-override ()
  (niwa-launch-policy-test--with-menu
      '((lp-task "lp-test:lp-main" "lp-test:lp-other"))
    (should (equal "lp-test:lp-other"
                   (plist-get (niwa-launch-resolve
                               '(:model "lp-test:lp-other"))
                              :provider)))
    (should (eq 'override
                (plist-get (niwa-launch-resolve '(:model "lp-test:lp-other"))
                           :reason)))
    (should (eq 'unlisted-provider
                (niwa-launch-policy-test--reason
                 '(:model "lp-test:lp-strong"))))
    (should (eq 'unavailable-provider
                (niwa-launch-policy-test--reason
                 '(:model "lp-test:lp-nothere"))))))

(niwa-deftest niwa-launch-resolve/unsupported-effort ()
  (niwa-launch-policy-test--with-menu
      '((lp-task "lp-test:lp-main" "lp-test:lp-strong"))
    (should (eq 'unsupported-effort
                (niwa-launch-policy-test--reason
                 '(:model "lp-test:lp-main" :effort "high"))))
    (should (eq 'high
                (plist-get (niwa-launch-resolve
                            '(:model "lp-test:lp-strong" :effort "high"))
                           :effort)))))

(niwa-deftest niwa-launch-resolve/ignores-requester-buffer ()
  (niwa-launch-policy-test--with-menu
      '((lp-task "lp-test:lp-main" "lp-test:lp-strong"))
    (with-temp-buffer
      ;; The requester chose another model and its own verifier tier.
      (setq-local gptel-model 'lp-other
                  niwa-model-workloads '((verifier :provider "lp-test:lp-other")))
      (should (equal "lp-test:lp-main"
                     (plist-get (niwa-launch-resolve nil) :provider)))
      (should (equal "lp-test:lp-strong"
                     (plist-get (niwa-launch-resolve '(:workload verifier))
                                :provider))))))

(provide 'test-niwa-launch-policy)
;;; test-niwa-launch-policy.el ends here
