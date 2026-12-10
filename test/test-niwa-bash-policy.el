;;; test-niwa-bash-policy.el -- Tests for Bash authorization and permission policy -*- lexical-binding: t -*-

;;; Commentary:

;; Tests for Bash authorization and permission policy.

;;; Code:

(require 'niwa-hooks)
(require 'gptel)
(require 'niwa-bash-policy)
(require 'cl-lib)
(require 'seq)
(require 'niwa-agents)
(require 'niwa-bash-analysis)
(require 'niwa-structs)
(require 'niwa-execution-target)
(require 'niwa-permission-rules)
(require 'niwa-plan-mode)
(require 'niwa-workspace)
(require 'helpers
         (file-name-concat
          (file-name-directory
           (or buffer-file-name load-file-name byte-compile-current-file))
          "helpers"))

(niwa-deftest niwa-bash-policy-read-only-p ()
  ,test
  (test)
  :doc "safe variants:
`niwa-bash-policy-read-only-p' accepts recognized inspection arguments"
  (dolist (argv
           '(("find" "." "-name" "*.el")
             ("rg" "TODO" "src")
             ("base64" "file")
             ("sed" "-n" "1,5p" "file")
             ("awk" "{print $1}" "file")
             ("diff" "-u" "one" "two")
             ("cmp" "--bytes=10" "one" "two")
             ("readlink" "-f" "file")
             ("realpath" "--relative-to=." "file")
             ("du" "-sh" ".")
             ("uniq")
             ("uniq" "-ci" "input")
             ("uniq" "--" "input" "-")
             ("test" "-f" "file")
             ("[" "1" "=" "2" "]")
             ("test" "1" "-eq" "2")
             ("cd" "sub")))
    (should (niwa-bash-policy-read-only-p argv)))
  :doc "Git variants:
`niwa-bash-policy-read-only-p' accepts hardened Git inspection arguments"
  (dolist (argv
           '(("git" "status")
             ("git" "--no-pager" "log" "-1")
             ("git" "branch" "--show-current")))
    (should (niwa-bash-policy-read-only-p argv)))
  :doc "unsafe variants:
`niwa-bash-policy-read-only-p' rejects writing and helper execution"
  (dolist (argv
           '(("git" "diff" "--output=file")
             ("diff" "--output=out" "one" "two")
             ("du" "--unknown" ".")
             ("uniq" "input" "output")
             ("uniq" "input" "-c")
             ("uniq" "--unknown")
             ("test" "-v" "x[$(touch marker)]")
             ("test" "x[$(touch marker)]" "-eq" "1")
             ("[" "-f" "file")
             ("git" "-c" "core.pager=cat" "log")
             ("git" "branch" "new-name")
             ("find" "." "-delete")
             ("find" "." "-exec" "printf" "{}" ";")
             ("rg" "--pre" "helper" "TODO")
             ("rg" "--search-zip" "TODO")
             ("base64" "-o" "output" "file")
             ("sed" "-n" "1,5d" "file")
             ("awk" "{system(\"id\")}" "file")
             ("awk" "BEGIN { f = \"sys\" \"tem\"; @f(\"id\") }")
             ("awk" "{print $1 > \"out\"}" "file")
             ;; A bare `cd' goes home and `cd -' to $OLDPWD.
             ("cd")
             ("cd" "-")
             ("cd" "--")
             ("cd" "-P" "sub")))
    (should-not (niwa-bash-policy-read-only-p argv))))

(niwa-deftest niwa-bash-policy-read-only-p/bundled-short-options ()
  ,test
  (test)
  :doc "bundled short options are judged like separate ones, case-sensitively"
  (dolist (ambient '(t nil))
    (let ((case-fold-search ambient))
      (pcase-dolist
          (`(,argv ,expected)
           '(;; ripgrep: -z/--search-zip launches decompressors.
             (("rg" "-z" "x" "a.gz") nil)
             (("rg" "-iz" "x" "a.gz") nil)
             (("rg" "-zi" "x" "a.gz") nil)
             (("rg" "-Sz" "x" "a.gz") nil)
             (("rg" "-inzS" "x" "a.gz") nil)
             ;; Fail closed even where z is an option value or a pattern.
             (("rg" "-ez" "x") nil)
             (("rg" "-e" "-z" "x") nil)
             (("rg" "--" "-z") nil)
             (("rg" "--search-zip" "x") nil)
             (("rg" "--pre=cat" "x") nil)
             (("rg" "--pre" "cat" "x") nil)
             (("rg" "--hostname-bin=h" "x") nil)
             (("rg" "--hostname-bin" "h" "x") nil)
             (("rg" "-i" "x") t)
             (("rg" "-inS" "x" "dir") t)
             (("rg" "-Z" "x") t)
             (("rg" "--no-search-zip" "x") t)
             (("rg" "--pre-glob=*.gz" "x") t)
             (("rg" "lazy" "zone") t)
             ;; base64: BSD/macOS -o and its getopt_long prefixes write a file.
             (("base64" "-o" "out" "f") nil)
             (("base64" "-oout" "f") nil)
             (("base64" "-Do" "out" "f") nil)
             (("base64" "-Doout" "f") nil)
             (("base64" "-io" "f") nil)
             (("base64" "--output=x" "f") nil)
             (("base64" "--output" "x" "f") nil)
             (("base64" "--outp=x" "f") nil)
             (("base64" "--o" "x" "f") nil)
             (("base64" "f") t)
             (("base64" "-d" "f") t)
             (("base64" "-D" "f") t)
             (("base64" "-w0" "f") t)
             (("base64" "--decode" "f") t)
             (("base64" "--" "f") t)
             (("base64" "-") t)
             (("base64" "out.b64") t)
             ;; Allowlisted inspection options, matched case-sensitively:
             ;; diff -l (--paginate) runs pr, unlike -L LABEL.
             (("diff" "-qr" "a" "b") t)
             (("diff" "-l" "a" "b") nil)
             (("diff" "-ul" "a" "b") nil)
             (("diff" "-wl" "a" "b") nil)
             (("diff" "-ql" "a" "b") nil)
             (("diff" "--pag" "a" "b") nil)
             (("diff" "-L" "left" "a" "b") t)
             (("diff" "-uLleft" "a" "b") nil)
             (("diff" "-Lleft" "a" "b") t)
             (("cmp" "-L" "a" "b") nil)
             (("du" "-Sh" ".") t)
             (("du" "-sH" ".") t)
             (("du" "-shx" ".") t)
             (("cmp" "-sl" "a" "b") t)
             (("readlink" "-fn" "f") t)))
        (should (equal (list argv expected)
                       (list argv (and (niwa-bash-policy-read-only-p argv) t))))))))

(niwa-deftest niwa-bash-policy--uniq-read-only-p ()
  ,test
  (test)
  :doc "recognized uniq flags and numeric values preserve stdout-only invocations"
  (dolist (argv
           '(("uniq") ("uniq" "input") ("uniq" "-") ("uniq" "-" "-")
             ("uniq" "input" "-") ("uniq" "--" "-named-input" "-")
             ("uniq" "--") ("uniq" "-cdiuz" "input") ("uniq" "-D" "input")
             ("uniq" "-cf" "2" "input") ("uniq" "-f2" "-s" "3" "-w4" "input")
             ("uniq" "-if+2" "input")
             ("uniq" "--skip-fields=2" "--skip-chars" "0" "--check-chars=10" "input")
             ("uniq" "--count" "--repeated" "--ignore-case" "--zero-terminated" "input")
             ("uniq" "--unique" "input") ("uniq" "--help") ("uniq" "--version")
             ("uniq" "--all-repeated" "input")
             ("uniq" "--all-repeated=none" "input")
             ("uniq" "--all-repeated=prepend" "input")
             ("uniq" "--all-repeated=separate" "input")
             ("uniq" "--group" "input") ("uniq" "--group=separate" "input")
             ("uniq" "--group=prepend" "input") ("uniq" "--group=append" "input")
             ("uniq" "--group=both" "input" "-")))
    (should (niwa-bash-policy--uniq-read-only-p argv)))
  :doc "GNU option case remains significant regardless of ambient case folding"
  (dolist (ambient '(t nil))
    (let ((case-fold-search ambient))
      (should (niwa-bash-policy--uniq-read-only-p '("uniq" "-cdiuz" "input")))
      (should (niwa-bash-policy-read-only-p '("uniq" "-cd" "input")))
      (dolist (argv '(("uniq" "-cD" "input") ("uniq" "-C" "input")
                      ("uniq" "-I" "input") ("uniq" "-F1" "input")
                      ("uniq" "--GROUP=both" "input")
                      ("uniq" "--group=BOTH" "input")
                      ("uniq" "--SKIP-FIELDS=1" "input")))
        (should-not (niwa-bash-policy--uniq-read-only-p argv)))
      (should (eq case-fold-search ambient))))
  :doc "output files, post-input options and malformed or unknown variants fail closed"
  (dolist (argv
           '(("uniq" "input" "output") ("uniq" "-c" "input" "output")
             ("uniq" "--" "input" "-c") ("uniq" "--" "input" "--output=out")
             ("uniq" "input" "-c") ("uniq" "input" "--help")
             ("uniq" "input" "-c" "-") ("uniq" "input" "-f" "1")
             ("uniq" "input" "-" "extra") ("uniq" "--" "input" "-" "extra")
             ("uniq" "--output=out") ("uniq" "--unknown") ("uniq" "--cou")
             ("uniq" "-Q") ("uniq" "-cQ") ("uniq" "-2")
             ("uniq" "-f") ("uniq" "-cf") ("uniq" "-f" "input")
             ("uniq" "-f-1") ("uniq" "-f1x") ("uniq" "-f" "-1")
             ("uniq" "--skip-fields") ("uniq" "--skip-chars=")
             ("uniq" "--check-chars=1k") ("uniq" "--skip-fields" "-")
             ("uniq" "--group=") ("uniq" "--group=unknown")
             ("uniq" "--all-repeated=both") ("uniq" "--count=yes")
             ("uniq" "--group" "-c") ("uniq" "--group" "-d")
             ("uniq" "--group" "-D") ("uniq" "--group" "-u")
             ("uniq" "-cD") ("uniq" "--count" "--all-repeated")
             ("uniq" nil) ("uniq" 3) ("cat" "input") nil))
    (should-not (niwa-bash-policy--uniq-read-only-p argv)))
  (should-not (niwa-bash-policy--uniq-read-only-p
               (list "uniq" (concat "input" (string 0))))))

(provide 'test-niwa-bash-policy)

;;; test-niwa-bash-policy.el ends here
