"""Exercise the offline replay CLI against a freshly published session."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class SessionReplayTest(unittest.TestCase):
    def test_batch_round_trip_with_archived_agent(self):
        scratch = ROOT / '.scratch'
        scratch.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=scratch) as home:
            env = dict(os.environ, HOME=home,
                       TMPDIR=home, XDG_CACHE_HOME=home, XDG_CONFIG_HOME=home,
                       XDG_DATA_HOME=home, XDG_STATE_HOME=home,
                       NPM_CONFIG_CACHE=os.environ.get('NPM_CONFIG_CACHE', str(Path.home() / '.npm')))
            fixture = subprocess.run(
                ['npx', '--offline', '@emacs-eask/cli', 'emacs', '--batch', '-L', '.',
                 '-L', 'test', '-L', 'benchmark', '-l', 'niwa-session-replay-fixture',
                 '-f', 'niwa-session-replay-fixture', home],
                cwd=ROOT, env=env, capture_output=True, text=True, timeout=120)
            self.assertEqual(fixture.returncode, 0, fixture.stdout + fixture.stderr)
            snapshot, = (Path(home) / '.niwa/sessions').iterdir()
            # Corrupt an earlier result after the arrival, before persistence.
            fault = r"""
import session_replay as replay, sys
command = replay.bench.emacs_command
advice = '''(advice-add 'niwa-view--full-rerender :after
  (lambda (&rest _)
    (with-current-buffer niwa--data-buffer
      (save-excursion
        (goto-char (point-max))
        (when (search-backward "xxxxxxxxxxxxxxxxxxxxxxxx" nil t)
          (search-backward "Fixture line.")
          (replace-match "Damaged line." t t)
          (princ "Injected history drift" #'external-debugging-output))))))'''
def inject(path, library, form):
    if library == replay.DRIVER.stem:
        form = '(progn ' + advice + ' ' + form + ')'
    return command(path, library, form)
replay.bench.emacs_command = inject
replay.replay(replay.Path(sys.argv[1]), True)
"""
            damaged = subprocess.run([sys.executable, '-c', fault, snapshot], cwd=ROOT / 'scripts',
                                     env=env, capture_output=True, text=True, timeout=300)
            self.assertIn('Injected history drift', damaged.stderr)
            self.assertNotEqual(damaged.returncode, 0)
            self.assertIn('History changed during replay', damaged.stderr)
            replay = subprocess.run(
                [sys.executable, 'scripts/session_replay.py', '--batch', snapshot],
                cwd=ROOT, env=env, capture_output=True, text=True, timeout=300)
            self.assertEqual(replay.returncode, 0, replay.stdout + replay.stderr)
            record = json.loads(replay.stdout)
            self.assertEqual(record['page-bytes'], 262144)
            self.assertGreater(record['view-bytes'], 0)
            self.assertGreater(record['cache-bytes'], 0)
            self.assertEqual(record['transformed-response-bytes'], 0)
            self.assertEqual(record['decorated-response-bytes'], [])
            self.assertEqual(record['response-map-bytes'], [])
            self.assertEqual(record['indexed-body-bytes'], 0)
            self.assertEqual(record['body-map-bytes'], 0)
            self.assertEqual(record['decorated-body-bytes'], 0)
            self.assertEqual(record['readers'], 1)
            self.assertEqual(record['edge-misses'], 0)
            self.assertEqual(record['pinned-bytes'], 0)
            self.assertEqual(record['agents'], 1)
            self.assertEqual(record['transcripts'], 2)
            self.assertEqual(record['archives'], 1)
            self.assertEqual(record['archive-reads'], 1)
            self.assertEqual(record['children'], 3)
            self.assertEqual(record['expanded'], 1)
            self.assertEqual(record['pending'], 0)
            self.assertEqual(record['draft'], 'abc')
            self.assertTrue(record['initial-history'])
            self.assertEqual(record['initial-history'], record['published-history'])
            self.assertEqual(record['history'], record['reopened'])
            self.assertEqual(record['metadata'], record['restored'])


if __name__ == '__main__':
    unittest.main()
