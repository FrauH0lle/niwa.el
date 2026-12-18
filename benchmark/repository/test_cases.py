"""CLI and isolation controls. Run cases.py verify for the behavioral pairs."""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import cases
import freeze
import rehearse


class CasesTest(unittest.TestCase):
    def test_rehearsal_presets(self):
        with tempfile.TemporaryDirectory() as tmp:
            snapshot = Path(tmp)
            src = snapshot / 'src'
            src.mkdir()
            definitions = src / 'niwa-presets.el'
            for preset in ('niwa-lean', 'niwa-standard'):
                definitions.write_text(f'(defun presets ()\n  (niwa-define-preset {preset}\n    :agents nil))')
                self.assertEqual(rehearse.session_preset(snapshot, 'A'), 'niwa-implement')
                for arm in 'BC':
                    self.assertEqual(rehearse.session_preset(snapshot, arm), preset)

    def test_snapshot_drift(self):
        with tempfile.TemporaryDirectory() as tmp:
            tree = Path(tmp) / 'snapshot'
            gptel, = (cases.ROOT / '.eask/31.1/elpa').glob('gptel-[0-9]*')
            key = freeze.freeze(tree, gptel)
            dependencies = freeze.verify_snapshot(tree, key)
            self.assertEqual(dependencies['frozen/gptel.el'], freeze.digest(gptel / 'gptel.el'))
            self.assertFalse((tree / 'src/test').exists())
            self.assertFalse((tree / 'src/benchmark').exists())
            with self.assertRaisesRegex(ValueError, 'manifest changed'):
                freeze.verify_snapshot(tree, 'wrong')
            stale = tree / 'src/niwa.elc'
            stale.touch()
            with self.assertRaisesRegex(ValueError, 'files changed'):
                freeze.verify_snapshot(tree, key)
            stale.unlink()
            (tree / 'src/niwa.el').write_text('drift')
            with self.assertRaisesRegex(ValueError, 'files changed'):
                freeze.verify_snapshot(tree, key)

    def test_inventory(self):
        self.assertEqual(len(cases.CASES), 6)
        self.assertEqual(len({c['fix'] for c in cases.CASES}), 6)
        self.assertCountEqual([c['id'] for c in cases.CASES], cases.PROBES)
        self.assertTrue(any(len(c['turns']) > 1 for c in cases.CASES))
        for case in cases.CASES:
            self.assertRegex(case['id'], '^[a-z0-9-]+$')
            for key in ['base', 'fix']:
                self.assertRegex(case[key], '^[0-9a-f]{40}$')
            self.assertTrue(case['turns'] and all(t.strip() for t in case['turns']))
            self.assertEqual({a == b for a, b in case['checks'].values()}, {False, True})

    def test_disposable_grade(self):
        case = next(c for c in cases.CASES if c['id'] == 'viewer-search')
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp) / 'candidate'

            def run(command, status):
                proc = subprocess.run([sys.executable, '-B', cases.__file__, command, case['id'], dest],
                                      cwd=tmp, capture_output=True, text=True, timeout=60)
                self.assertEqual(proc.returncode, status, proc.stderr)
                return proc.stdout

            run('prepare', 0)
            for path in dest.rglob('*'):
                self.assertNotIn(path.name, {'.git', '.niwa', 'cases.json', '.eask', 'cases.py'})
                self.assertFalse(path.is_symlink())
            visible = dest / 'test/collaboration-viewer-test.js'
            visible.write_text('throw new Error("must not run candidate tests")')
            run('prepare', 2)
            self.assertEqual(json.loads(run('grade', 1))['failed'], ['grep', 'glob'])
            source = 'relay/viewer/renderer.js'
            (dest / source).write_bytes(cases.git('show', case['fix'] + ':' + source))
            self.assertTrue(json.loads(run('grade', 0))['passed'])
            self.assertIn('must not run', visible.read_text())
            (dest / 'niwa-new.el').symlink_to(visible)
            run('grade', 2)

    def test_namespace(self):
        with tempfile.TemporaryDirectory() as tmp:
            tree = Path(tmp) / 'tree'
            tree.mkdir()
            (tree / 'visible').touch()
            (Path(tmp) / 'private').touch()
            subprocess.run(cases.sandbox() + [
                '--ro-bind', tree, '/work', '--chdir', '/work', '--remount-ro', '/',
                'sh', '-ec', 'test -f visible; test ! -w visible; test ! -e "$1/private"; '
                'test ! -e /home; test -w /tmp; test "$(readlink /proc/self/ns/net)" != "$2"',
                'check', tmp, str(Path('/proc/self/ns/net').readlink())],
                cwd=tmp, env={'PATH': '/usr/bin'}, check=True, timeout=10)


if __name__ == '__main__':
    unittest.main()
