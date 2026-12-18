"""Offline historical cases. Only the parent archive and turns go to a solver.

Each check records [parent observation, correct observation]. Run the same
probe in both revisions; crashes and missing observations are never evidence
of a reproduced bug. Grade a stopped solver's source, not its tests or build.
"""

import argparse
import io
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
CASES = json.loads((HERE / 'cases.json').read_text())

# Exercise renderRecord, not the renderer's private dispatch table.
VIEWER = r'''
global.window = {};
global.document = {createElement: tag => ({
  dataset: {}, children: [], setAttribute() {},
  append(...items) {this.children.push(...items)},
  set textContent(text) {this.children = [text]},
  get textContent() {return this.children.map(x => x.textContent ?? x).join('')}
})};
require('./relay/viewer/renderer.js');
function render(name, result) {
  const tree = window.niwaTranscriptRenderer.renderRecord(
    {kind:'tool', status:'completed', id:name, name, result}, () => null);
  const nodes = {};
  function visit(node) {
    if (node.className) nodes[node.className] = node.textContent;
    if (node.children) node.children.forEach(visit);
  }
  visit(tree);
  return nodes;
}
const hit = 'src/util.el:17:(defun sum ()\nno location';
function grep(name) {
  const row = render(name, hit);
  return row.result === hit && row.gline === '17' && row.gpath === 'src/util.el'
    && Boolean(row['tok-kw']);
}
function glob(name) {
  const paths = 'main.el\nlib/src/util.el', row = render(name, paths);
  return row.result === paths && row.gpath === 'lib/src/';
}
console.log(JSON.stringify([grep('grep'), glob('glob'), grep('Grep') && glob('Glob'),
  !render('custom', hit).gpath].map(Number)));
'''

PROBES = {
    'viewer-search': VIEWER,
    'table-links': r'''
(require 'niwa-view-table)
(require 'niwa-view-fontify)
;; Reproduce Font Lock replacing properties without depending on user grammars.
(cl-letf (((symbol-function 'niwa-view--fontify-as)
           (lambda (s _mode) (propertize (substring-no-properties s) 'font-lock-face 'bold))))
  (with-temp-buffer
    (insert "x")
    (dolist (dest '("left" "right"))
      (insert-text-button dest 'face 'link 'target dest
                          'action (lambda (b) (button-get b 'target))))
    (insert "y")
    (let ((cell (niwa-view-table--display-cell (buffer-string))))
      (erase-buffer)
      (insert cell)
      (vector (bit (and (button-at 2) (equal (button-activate (button-at 2)) "left")))
              (bit (and (button-at 6) (equal (button-activate (button-at 6)) "right")))
              (bit (not (or (button-at 1) (button-at 11))))
              (bit (and (equal cell "xleftrighty") (get-text-property 1 'face)))))))
''',
    'org-replay': r'''
(require 'org)
(require 'org-src)
(require 'niwa-view)
(require 'niwa-view-render)
(require 'niwa-transcript-audit)
(require 'niwa-view-tool-render)
(let* ((patch "*** Begin Patch\n*** Add File: report\n+ok\n*** End Patch")
       (output "* heading\n,* literal\n#+end_src")
       (print-escape-newlines nil))
  (cl-labels ((parse (name args org)
                (with-temp-buffer
                  (when org (org-mode))
                  (let* ((body (format "\n%S\n\n%s" (list :name name :args args) output))
                         (raw (if org (org-escape-code-in-string body) body)))
                    (insert raw)
                    (let ((call (niwa-view--tool-call-parse (current-buffer) 1 (point-max))))
                      (list (plist-get call :args) (plist-get call :result) (equal raw (buffer-string))))))))
    (let* ((args (list :patch patch)) (call (parse "apply-patch" args t))
           (eval-args (list :expression (format "(niwa-call-tool \"apply-patch\" :patch %S)" patch)))
           (plain '(:patch "start\n,* already quoted")))
      (vector (bit (equal args (car call))) (bit (equal eval-args (car (parse "eval" eval-args t))))
              (bit (equal output (cadr call))) (bit (caddr call))
              (bit (equal plain (car (parse "apply-patch" plain nil))))))))
''',
    'mcp-options': r'''
(require 'mcp-hub)
(require 'mcp)
(require 'niwa-tool-fs-read)
(let ((mcp-server-connections (make-hash-table :test 'equal)) calls (rejected 0))
  (puthash "lab" 'selected mcp-server-connections)
  (cl-letf (((symbol-function 'mcp-hub-get-servers) (lambda () '((:name "lab" :status connected))))
            ((symbol-function 'mcp-read-resource)
             (lambda (&rest args) (push args calls) '(:contents [(:text "red\nblue\ngreen")]))))
    (cl-labels ((fetch (scheme opts)
                  (let* ((url (concat scheme "://lab/db%3Ax%2Fy"))
                         (attempt (niwa-resource-prepare 'read url nil))
                         (niwa-resource-current-attempts (list (cons url attempt))) result)
                    (condition-case err
                        (niwa-tool-fs-read (lambda (v) (setq result v))
                                           (append (list :file_path url) opts))
                      (error (setq result (list :error (error-message-string err)))))
                    (when (plist-get result :error) (cl-incf rejected))
                    (plist-get result :result))))
      (fetch "McP" '(:pages "2"))
      (fetch "mcp" '(:max_width 64))
      (let ((media (length calls)))
        (dolist (opts '((:offset -2) (:limit -4) (:char_offset 2 :limit 3))) (fetch "mcp" opts))
        (let ((ranges (- (length calls) media)))
          (setq calls nil)
          (let ((page (fetch "mcp" '(:offset 2 :limit 1))))
            (vector media ranges rejected (bit (equal calls '((selected "db:x/y"))))
                    (bit (and (stringp page) (string-search "blue" page)
                              (not (string-match-p "red\\|green" page)))))))))))
''',
    'frozen-guards': r'''
(load "scripts/migrate-sessions" nil t)
(require 'niwa-session-rewind-review)
(cl-labels ((guard (grant name foreign)
              (let* ((rule (list :matcher (concat "Other|" name)))
                     (agent (list :tools (list grant) :hook-rules (list (list 'PostToolUse rule))))
                     (config (list :agent agent :request-locals
                                   (when foreign (list (list 'gptel-tools (list "vendor" name)))))))
                (condition-case err
                    (progn (niwa-migrate-session--v0.10.0-sidecar
                            (list :agent-registry (list (list :configuration config))))
                           (plist-get rule :matcher))
                  (error (and (string-search name (error-message-string err)) 'refused)))))
            (effect (name)
              (let* ((data (list :untracked-effects (list (list 7 (cons name "Eval and Bash")))))
                     (saved (niwa-migrate-session--v0.10.0-sidecar data))
                     (effects (plist-get saved :untracked-effects))
                     (session (niwa-session--create :untracked-effects effects)))
                (list (cadar effects) (plist-get (car (niwa-session-rewind-review-plan session 7))
                                                :snapshot-gap)
                      (niwa-session-rewind-review-plan session 8)))))
  (let ((bash (effect "Bash")) (eval-row (effect "Eval")) (other (effect "Custom")))
    (vector (bit (eq 'refused (guard 'read "Grep" t)))
            (bit (eq 'refused (guard '(:discoverable (:group web)) "WebSearch" t)))
            (bit (equal "Other|Grep" (guard '(:tool ("vendor" "Grep")) "Grep" t)))
            (bit (equal "Other|web-search" (guard 'web "WebSearch" nil)))
            (bit (equal (list (car bash) (car eval-row))
                        '(("bash" . "Eval and Bash") ("eval" . "Eval and Bash"))))
            (+ (bit (cadr bash)) (bit (cadr eval-row)))
            (bit (and (equal other '(("Custom" . "Eval and Bash") nil nil))
                      (not (or (caddr bash) (caddr eval-row))))))))
''',
    'eval-history': r'''
(require 'niwa-view)
(require 'niwa-tool-exec)
(require 'niwa-collaboration)
(require 'niwa-collaboration-projection)
(require 'niwa-view-tool-render)
(niwa-tool-register (niwa-tool--create :name "Probe" :category "niwa"
  :renderer (lambda (&rest args) (list :header "Probe: child" :body (nth 2 args)))))
(niwa-tool-register (niwa-tool--create :name "eval" :category "niwa"
                                      :renderer #'niwa-tool-exec--render-eval))
(defvar touched nil)
(let ((intact t) (literal "(niwa-call-tool \"Probe\" :value 9)"))
  (cl-labels ((project (expr direct &optional live status)
                (cl-every
                 (lambda (name)
                   (let* ((args (list :expression expr))
                          (data `(:kind eval :direct-tool "Probe" :live-p ,live
                                  :calls ((:id "p/1" :tool "Probe" :args (:value 9)
                                           :status ,(or status 'success) :result "answer"))))
                          (parsed (list :name name :args args :result "Result:\nanswer"
                                        :tool-use-id "p" :render-data data))
                          (old (copy-tree parsed))
                          (local (niwa-view--invoke-renderer (niwa-tool-for-call name) data args
                                                             (plist-get parsed :result) name))
                          (guest (niwa-collaboration-tool-presentation parsed)))
                     (unless (equal old parsed) (setq intact nil))
                     (if direct
                         (and (equal "Probe" (plist-get guest :name))
                              (equal "answer" (plist-get guest :body))
                              (equal "answer" (plist-get local :body)))
                       (and (equal name (plist-get guest :name))
                            (string-prefix-p "eval" (downcase (or (plist-get local :header) "")))))))
                 '("eval" "Eval"))))
    (vector (bit (project "(niwa-call-tool \"Probe\" :value (progn (setq touched t) 9))" nil))
            (bit (and (project "(niwa-call-tool \"Probe\" :value 8)" nil)
                      (project "(niwa-call-tool \"Other\" :value 9)" nil)))
            (bit (project literal nil t)) (bit (project literal t))
            (bit (project literal nil nil 'error)) (bit (and intact (not touched))))))
''',
}


def git(*args):
    return subprocess.check_output(['git', '--no-replace-objects', '--no-lazy-fetch', *args], cwd=ROOT)


def archive(revision, dest):
    # Archive trees rather than commits: no commit id or export-subst history.
    excluded = ['.niwa', '.assets', 'handoffs', 'benchmark', '.githooks', '.dir-locals.el']
    data = git('archive', revision + '^{tree}', '--', '.', *(':(exclude)' + p for p in excluded))
    dest.mkdir(mode=0o700)
    with tarfile.open(fileobj=io.BytesIO(data)) as tar:
        for item in tar:
            if item.isfile() and not {'.git', '.niwa'}.intersection(Path(item.name).parts):
                tar.extract(item, dest, filter='data')


def overlay(source, tree):
    """Import only production sources, including additions and deletions."""
    remaining = 96 << 20
    for folder, pattern in [('.', 'niwa*.el'), ('scripts', '*.el'), ('relay/viewer', '*.js')]:
        directory = source
        for part in ('.', *Path(folder).parts):
            directory /= part
            if not stat.S_ISDIR(directory.lstat().st_mode):
                raise ValueError('Expected real directory, not link: ' + folder)
        for old in (tree / folder).glob(pattern):
            old.unlink()
        for path in directory.glob(pattern):
            info = path.lstat()
            remaining -= info.st_size
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or remaining < 0:
                raise ValueError('Unsupported candidate file or size')
            shutil.copyfile(path, tree / folder / path.name)


def sandbox():
    return ['/usr/bin/bwrap', '--unshare-all', '--unshare-user', '--disable-userns',
            '--die-with-parent', '--new-session', '--cap-drop', 'ALL',
            '--ro-bind', '/usr/bin', '/usr/bin', '--ro-bind', '/usr/lib', '/usr/lib',
            '--ro-bind', '/usr/share/emacs', '/usr/share/emacs', '--symlink', 'usr/bin', '/bin',
            '--symlink', 'usr/lib', '/lib', '--symlink', 'usr/lib', '/lib64',
            '--dev', '/dev', '--proc', '/proc', '--size', '268435456', '--tmpfs', '/tmp']


def dependencies(dest, snapshot):
    root = snapshot or ROOT / '.eask/31.1'
    patterns = ['elpa/*/*.el', 'frozen/*.el'] if snapshot else ['elpa/*-[0-9]*/*.el']
    for pattern in patterns:
        for path in root.glob(pattern):
            if path.is_file() and not path.is_symlink():
                shutil.copyfile(path, dest / path.name)
    if not (dest / 'gptel.el').exists() or (snapshot and not (root / 'frozen/gptel.el').is_file()):
        raise ValueError('Missing gptel dependency sources')


def probe(case, tree, diagnostics=False, snapshot=None):
    # Never bind the checkout, candidate workspace, user state or Git objects.
    cmd = sandbox() + ['--ro-bind', tree, '/work', '--chdir', '/work', '--remount-ro', '/',
                       'prlimit', '--cpu=30', '--fsize=1048576', '--core=0', '--']
    code = PROBES[case['id']]
    if case['id'] == 'viewer-search':
        cmd += ['node', '-e', code]
    else:
        cmd += ['emacs', '-Q', '--batch', '-L', '/deps', '-L', '/work', '--eval',
                '(progn (setq native-comp-jit-compilation nil) (require \'cl-lib) '
                '(defun bit (x) (if x 1 0)) (princ (json-serialize (progn ' + code + '))))']
    with tempfile.TemporaryDirectory() as deps, tempfile.TemporaryFile() as output, tempfile.TemporaryFile() as log:
        if case['id'] != 'viewer-search':
            dependencies(Path(deps), snapshot)
            cmd[1:1] = ['--ro-bind', deps, '/deps']
        result = subprocess.run(cmd, cwd=tree.parent, timeout=45, stdin=subprocess.DEVNULL,
                                stdout=output, stderr=log,
                                env={'HOME': '/tmp', 'PATH': '/usr/bin', 'LANG': 'C.UTF-8'})
        if result.returncode:
            log.seek(0)
            raise RuntimeError(log.read(2000).decode(errors='replace') if diagnostics else 'Probe failed')
        output.seek(0)
        values = json.loads(output.read())
    if not isinstance(values, list) or not all(type(x) is int for x in values):
        raise ValueError('Invalid observations')
    return dict(zip(case['checks'], values, strict=True))


def failures(case, observed, index=1):
    return [name for name, pair in case['checks'].items() if observed[name] != pair[index]]


def verify(case, snapshot=None):
    if git('rev-parse', case['fix'] + '^').decode().strip() != case['base']:
        raise ValueError('Wrong parent')
    with tempfile.TemporaryDirectory() as tmp:
        tree, fixed = Path(tmp) / 'tree', Path(tmp) / 'fixed'
        archive(case['base'], tree)
        before = probe(case, tree, True, snapshot)
        archive(case['fix'], fixed)
        overlay(fixed, tree)
        after = probe(case, tree, True, snapshot)
        print(case['id'], 'base:', before, 'fixed:', after, flush=True)
        return bool(failures(case, before, 1)) and not (
            failures(case, before, 0) or failures(case, after, 1))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    commands.add_parser('verify').add_argument('--snapshot', type=Path)
    cases = {case['id']: case for case in CASES}
    for name in ['prepare', 'grade']:
        sub = commands.add_parser(name)
        sub.add_argument('id', choices=cases)
        sub.add_argument('dest', type=Path)
        if name == 'grade':
            sub.add_argument('--snapshot', type=Path)
    args = parser.parse_args()
    if args.command == 'verify':
        results = []
        for case in CASES:
            try:
                results.append(verify(case, args.snapshot))
            except (RuntimeError, ValueError, OSError, subprocess.SubprocessError) as err:
                print(case['id'], err, file=sys.stderr)
                results.append(False)
        return int(not all(results))
    case = cases[args.id]
    if args.command == 'prepare':
        archive(case['base'], args.dest)
        return 0
    with tempfile.TemporaryDirectory() as tmp:
        tree = Path(tmp) / 'tree'
        archive(case['base'], tree)
        overlay(args.dest, tree)
        failed = failures(case, probe(case, tree, snapshot=args.snapshot))
        print(json.dumps(dict(id=args.id, passed=not failed, failed=failed)))
        return int(bool(failed))


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (RuntimeError, ValueError, OSError, subprocess.SubprocessError) as error:
        print(error, file=sys.stderr)
        sys.exit(2)
