;;; niwa-bash-policy.el --- Argument-aware Bash command policies -*- lexical-binding: t -*-

;;; Commentary:

;; Read-only Bash classification for execution accounting, not authorization.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'niwa-bash-git)

(defconst niwa-bash-policy--simple-read-only-commands
  '("cat" "cut" "echo" "expr" "false" "grep" "head" "id" "ls"
    "nl" "paste" "pwd" "rev" "seq" "stat" "tail" "tr" "true" "uname"
    "wc" "which" "whoami")
  "Commands whose argument handling does not introduce child effects.")

(defconst niwa-bash-policy--unsafe-find-options
  '("-delete" "-exec" "-execdir" "-fls" "-fprint" "-fprint0"
    "-fprintf" "-ok" "-okdir")
  "Find options that mutate, execute commands, or write files.")

(defun niwa-bash-policy--base64-read-only-p (argv)
  "Return non-nil when base64 ARGV has no output-file option.
BSD base64 bundles short options (-Do FILE) and accepts long-option
prefixes (--outp), so any single-dash word containing o and any prefix of
--output are refused."
  (not
   (cl-some
    (lambda (argument)
      (or (niwa-bash-policy--bundled-short-option-p argument ?o)
          (let ((name (car (split-string argument "="))))
            (and (< 2 (length name)) (string-prefix-p name "--output")))))
    (cdr argv))))

(defun niwa-bash-policy--bundled-short-option-p (argument letter)
  "Return non-nil when ARGUMENT is a short-option word containing LETTER.
Fail closed: LETTER may also be the value of an earlier option (-eLETTER)."
  (and (string-match-p "\\`-[^-]" argument)
       (string-search (string letter) argument)))

(defun niwa-bash-policy--find-read-only-p (argv)
  "Return non-nil when find ARGV has no effectful primary."
  (not
   (cl-some
    (lambda (argument)
      (member argument niwa-bash-policy--unsafe-find-options))
    (cdr argv))))

(defun niwa-bash-policy--rg-read-only-p (argv)
  "Return non-nil when ripgrep ARGV cannot launch helper programs.
Ripgrep bundles short options, so -iz searches compressed files like -z."
  (not
   (cl-some
    (lambda (argument)
      (or (member argument '("--hostname-bin" "--pre" "--search-zip"))
          (niwa-bash-policy--bundled-short-option-p argument ?z)
          (string-prefix-p "--hostname-bin=" argument)
          (string-prefix-p "--pre=" argument)))
    (cdr argv))))

(defun niwa-bash-policy--uniq-read-only-p (argv)
  "Return non-nil for supported uniq ARGV writing only to standard output.
Recognize ordinary GNU flags, numeric option values and optional group methods.
Allow at most INPUT and a literal `-' OUTPUT.  Options must precede operands:
POSIXLY_CORRECT can turn an option after INPUT into an output filename.  Unknown
options, missing values and contradictory grouping modes remain unclassified."
  (and (consp argv)
       (proper-list-p argv)
       (equal (car argv) "uniq")
       (cl-every (lambda (word)
                   (and (stringp word) (not (string-match-p "\0" word))))
                 argv)
       (let ((case-fold-search nil)
             (args (cdr argv)) (valid t) operands (modes "") group)
         (while (and valid args)
           (let ((word (pop args)))
             (cond
              ((equal word "--") (setq operands args args nil))
              ((or (equal word "-") (not (string-prefix-p "-" word)))
               (setq operands (cons word args) args nil))
              ((member word '("--count" "--repeated" "--unique" "--ignore-case"
                              "--zero-terminated" "--help" "--version"))
               (setq modes (concat modes (pcase word
                                           ("--count" "c")
                                           ("--repeated" "d")
                                           ("--unique" "u")
                                           (_ "")))))
              ((string-match-p
                "\\`--all-repeated\\(?:=\\(?:none\\|prepend\\|separate\\)\\)?\\'" word)
               (setq modes (concat modes "D")))
              ((string-match-p
                "\\`--group\\(?:=\\(?:separate\\|prepend\\|append\\|both\\)\\)?\\'" word)
               (setq group t))
              ((member word '("--skip-fields" "--skip-chars" "--check-chars"))
               (unless (and args (string-match-p "\\`[+]?[0-9]+\\'" (pop args)))
                 (setq valid nil)))
              ((string-match-p
                "\\`--\\(?:skip-fields\\|skip-chars\\|check-chars\\)=[+]?[0-9]+\\'" word))
              ((string-match "\\`-\\([cduDiz]*\\)\\(?:[fsw]\\([+]?[0-9]+\\)?\\)?\\'" word)
               (setq modes (concat modes (match-string 1 word)))
               (when (string-match-p "[fsw]\\'" word)
                 (unless (and args (string-match-p "\\`[+]?[0-9]+\\'" (pop args)))
                   (setq valid nil))))
              (t (setq valid nil)))))
         (and valid
              (<= (length operands) 2)
              (or (< (length operands) 2) (equal (cadr operands) "-"))
              (not (and group (string-match-p "[cduD]" modes)))
              (not (and (string-match-p "c" modes)
                        (string-match-p "D" modes)))))))

(defun niwa-bash-policy--sed-address-p (program)
  "Return non-nil when PROGRAM is one numeric print address."
  (and program
       (string-match-p "\\`[0-9]+\\(?:,[0-9]+\\)?p\\'" program)))

(defun niwa-bash-policy--sed-read-only-p (argv)
  "Return non-nil when sed ARGV is the recognized numeric print form."
  (and (<= 3 (length argv))
       (<= (length argv) 4)
       (string-equal (nth 1 argv) "-n")
       (niwa-bash-policy--sed-address-p (nth 2 argv))
       (or (= (length argv) 3)
           (string-equal (nth 3 argv) "-")
           (not (string-prefix-p "-" (nth 3 argv))))))

(defun niwa-bash-policy--awk-read-only-p (argv)
  "Return non-nil when AWK ARGV uses one effect-free inline program."
  (let ((program (nth 1 argv)))
    (and (<= 2 (length argv))
         program
         (not (string-prefix-p "-" program))
         (not (cl-some
               (lambda (argument)
                 (string-prefix-p "-" argument))
               (cddr argv)))
         (not (string-match-p
               "\\(?:@[[:space:]]*[[:alpha:]_]\\|\\_<\\(?:close\\|getline\\|system\\)\\_>\\|[>|]\\)"
               program)))))

(defun niwa-bash-policy--inspection-options-p (args flags values short)
  "Validate inspection ARGS against FLAGS, VALUES and SHORT options.
FLAGS are complete long options without operands; VALUES take an operand.
SHORT is a regexp matching one entire short option (possibly with its value).
After `--', remaining words are literal operands."
  (let ((valid t)
        ;; -l is not -L: diff's -l pipes output through pr.
        (case-fold-search nil))
    (while (and valid args)
      (let ((word (pop args)))
        (cond
         ((equal word "--") (setq args nil))
         ((or (equal word "-") (not (string-prefix-p "-" word))))
         ((member word flags))
         ((member word values)
          (if args (pop args) (setq valid nil)))
         ((cl-some (lambda (option)
                     (string-prefix-p (concat option "=") word))
                   values))
         ((and short (string-match-p short word)))
         (t (setq valid nil)))))
    valid))

(defun niwa-bash-policy--inspection-read-only-p (argv)
  "Return non-nil for supported file-inspection ARGV.
These GNU utility options only read inputs and emit to standard output;
unrecognized variants remain unknown rather than inheriting name authority."
  (pcase (car argv)
    ("diff"
     (niwa-bash-policy--inspection-options-p
      (cdr argv)
      '("--normal" "--brief" "--report-identical-files" "--context"
        "--unified" "--ed" "--rcs" "--side-by-side" "--left-column"
        "--suppress-common-lines" "--show-c-function" "--recursive"
        "--new-file" "--unidirectional-new-file" "--ignore-case"
        "--ignore-all-space" "--ignore-space-change" "--ignore-blank-lines"
        "--strip-trailing-cr" "--no-dereference" "--text" "--binary"
        "--minimal" "--speed-large-files" "--help" "--version")
      '("--context" "--unified" "--width" "--label" "--exclude"
        "--exclude-from" "--from-file" "--to-file" "--ignore-matching-lines")
      "\\`-\\(?:[qscuenypPrNaiwbBtTd]+\\|[CUWILxXSF]\\(?:.*\\)\\)\\'"))
    ("cmp"
     (niwa-bash-policy--inspection-options-p
      (cdr argv) '("--silent" "--quiet" "--verbose" "--print-bytes"
                   "--help" "--version")
      '("--ignore-initial" "--bytes")
      "\\`-\\(?:[slb]+\\|[in].*\\)\\'"))
    ((or "readlink" "realpath")
     (niwa-bash-policy--inspection-options-p
      (cdr argv)
      '("--canonicalize" "--canonicalize-existing" "--canonicalize-missing"
        "--logical" "--physical" "--no-symlinks" "--strip" "--zero"
        "--no-newline" "--quiet" "--silent" "--verbose" "--help" "--version")
      '("--relative-to" "--relative-base") "\\`-[efmLPsnqvz]+\\'"))
    ("du"
     (niwa-bash-policy--inspection-options-p
      (cdr argv)
      '("--all" "--apparent-size" "--bytes" "--total" "--human-readable"
        "--si" "--count-links" "--dereference" "--no-dereference"
        "--separate-dirs" "--summarize" "--one-file-system" "--null"
        "--help" "--version")
      '("--block-size" "--max-depth" "--exclude" "--exclude-from"
        "--files0-from" "--threshold" "--time" "--time-style")
      "\\`-\\(?:[abcDhHklLmPsSx0]+\\|[BdXt].*\\)\\'"))))

(defun niwa-bash-policy--test-read-only-p (argv)
  "Return non-nil for literal file/string/integer test ARGV.
Exclude variable lookup and arithmetic expressions that Bash can evaluate
recursively, even when the original shell word is quoted."
  (let ((args (cdr argv)))
    (when (equal (car argv) "[")
      (setq args (and (equal (car (last args)) "]") (butlast args))))
    (and (or (equal (car argv) "test") (equal (car (last argv)) "]"))
         (pcase (length args)
           ((or 0 1) t)
           (2 (or (member (car args)
                          '("-b" "-c" "-d" "-e" "-f" "-g" "-h" "-k"
                            "-L" "-p" "-r" "-s" "-S" "-u" "-w" "-x"
                            "-O" "-G" "-N" "-n" "-z"))
                  (and (equal (car args) "-t")
                       (string-match-p "\\`[0-9]+\\'" (cadr args)))))
           (3 (or (member (cadr args) '("=" "==" "!=" "-ef" "-nt" "-ot"))
                  (and (member (cadr args) '("-eq" "-ne" "-lt" "-le" "-gt" "-ge"))
                       (cl-every (lambda (word)
                                   (string-match-p "\\`[+-]?[0-9]+\\'" word))
                                 (list (car args) (caddr args))))))))))


;;
;;; Public interface

;;;###autoload
(defun niwa-bash-policy-read-only-p (argv)
  "Return non-nil when parsed command ARGV has a read-only built-in policy."
  (let ((command (car argv)))
    (and command
         (not (string-match-p "/" command))
         (cond
          ((member command niwa-bash-policy--simple-read-only-commands) t)
          ;; A bare `cd' goes home and `cd -' to $OLDPWD; neither is literal.
          ((string-equal command "cd")
           (and (= (length argv) 2)
                (not (string-prefix-p "-" (cadr argv)))))
          ((string-equal command "git")
           (niwa-bash-git-read-only-p argv))
          ((member command '("diff" "cmp" "readlink" "realpath" "du"))
           (niwa-bash-policy--inspection-read-only-p argv))
          ((member command '("test" "["))
           (niwa-bash-policy--test-read-only-p argv))
          ((string-equal command "awk")
           (niwa-bash-policy--awk-read-only-p argv))
          ((string-equal command "base64")
           (niwa-bash-policy--base64-read-only-p argv))
          ((string-equal command "find")
           (niwa-bash-policy--find-read-only-p argv))
          ((string-equal command "rg")
           (niwa-bash-policy--rg-read-only-p argv))
          ((string-equal command "sed")
           (niwa-bash-policy--sed-read-only-p argv))
          ((string-equal command "uniq")
           (niwa-bash-policy--uniq-read-only-p argv))))))

(provide 'niwa-bash-policy)
;;; niwa-bash-policy.el ends here
