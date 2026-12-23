"""Checks for complete-suite partitioning and measurement reporting."""

import csv
import contextlib
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from pathlib import Path

import run_tests
import affected_tests


def write_tree(root, files):
    """Create FILES, a mapping of relative paths to text, under ROOT."""
    for name, text in files.items():
        path = Path(root) / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)


# A miniature package: core is broad, ui and ui-table are ordinary libraries.
LIBRARIES = {
    'core.el': "(provide 'core)\n",
    'ui.el': "(require 'core)\n(provide 'ui)\n",
    'ui-table.el': "(require 'ui)\n(provide 'ui-table)\n",
    'orphan.el': "(provide 'orphan)\n",
    'test/fixtures-lib.el': "(provide 'fixtures-lib)\n",
    'test/test-core.el': "(require 'core)\n",
    'test/test-ui.el': "(require 'ui)\n",
    'test/test-ui-extra.el': "(require 'core)\n",
    'test/test-ui-table.el': "(require 'ui-table)\n(require 'fixtures-lib)\n",
    'test/test-docs.el': '(require \'core)\n"docs/guide.md" "data/table.json"\n',
    'docs/guide.md': 'Guide\n',
    'docs/other.md': 'Other\n',
}


class RunnerTests(unittest.TestCase):
    def test_worktree_without_timings_falls_back_to_main_checkout(self):
        with tempfile.TemporaryDirectory() as directory:
            main = Path(directory) / 'main'
            work = Path(directory) / 'work'
            git = ['git', '-c', 'user.name=t', '-c', 'user.email=t@t', '-C', str(main)]
            subprocess.run(['git', 'init', '-q', str(main)], check=True)
            subprocess.run(git + ['commit', '-q', '--allow-empty', '-m', 'x'], check=True)
            subprocess.run(git + ['worktree', 'add', '-q', str(work)], check=True)
            history = main / '.scratch/test-suite-performance/latest-durations.csv'
            history.parent.mkdir(parents=True)
            history.write_text('test,seconds\n')
            own = work / '.scratch/test-suite-performance/latest-durations.csv'
            with patch.object(run_tests, 'ROOT', work), \
                 patch.object(run_tests, 'REPORTS', work / '.scratch/test-suite-performance'):
                self.assertEqual(run_tests.default_durations().resolve(), history.resolve())
                own.parent.mkdir(parents=True)
                own.write_text('test,seconds\n')
                self.assertEqual(run_tests.default_durations(), own)
            with patch.object(run_tests, 'ROOT', main), \
                 patch.object(run_tests, 'REPORTS', main / '.scratch/test-suite-performance'):
                self.assertEqual(run_tests.default_durations(), history)

    def test_bare_repository_metadata_is_not_mistaken_for_the_main_checkout(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            seed, bare, work = base / 'seed', base / 'meta.git', base / 'work'
            subprocess.run(['git', 'init', '-q', str(seed)], check=True)
            subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@t', '-C', str(seed),
                            'commit', '-q', '--allow-empty', '-m', 'x'], check=True)
            subprocess.run(['git', 'clone', '-q', '--bare', str(seed), str(bare)], check=True)
            subprocess.run(['git', '-C', str(bare), 'worktree', 'add', '-q', '--detach', str(work)],
                           check=True)
            # Beside the metadata directory, where a --git-common-dir parent would look.
            decoy = base / '.scratch/test-suite-performance/latest-durations.csv'
            decoy.parent.mkdir(parents=True)
            decoy.write_text('test,seconds\n')
            reports = work / '.scratch/test-suite-performance'
            with patch.object(run_tests, 'ROOT', work), patch.object(run_tests, 'REPORTS', reports):
                self.assertEqual(run_tests.default_durations(), reports / 'latest-durations.csv')

    def test_main_checkout_path_with_a_line_separator_is_kept_whole(self):
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            # U+2028 splits str.splitlines(); the decoy sits under the truncated prefix.
            main, work = base / 'main tail', base / 'work'
            git = ['git', '-c', 'user.name=t', '-c', 'user.email=t@t', '-C', str(main)]
            subprocess.run(['git', 'init', '-q', str(main)], check=True)
            subprocess.run(git + ['commit', '-q', '--allow-empty', '-m', 'x'], check=True)
            subprocess.run(git + ['worktree', 'add', '-q', str(work)], check=True)
            name = '.scratch/test-suite-performance/latest-durations.csv'
            for parent in (main, base / 'main'):
                (parent / name).parent.mkdir(parents=True)
                (parent / name).write_text('test,seconds\n')
            with patch.object(run_tests, 'ROOT', work), \
                 patch.object(run_tests, 'REPORTS', work / '.scratch/test-suite-performance'):
                self.assertEqual(run_tests.default_durations(), main / name)

    def test_jobs_default_comes_from_environment_and_explicit_flag_wins(self):
        for environment, arguments, message in (
            ({'NIWA_TEST_JOBS': '0'}, [], '--jobs must be positive'),
            ({'NIWA_TEST_JOBS': 'two'}, [], "invalid int value: 'two'"),
            ({'NIWA_TEST_JOBS': '0'}, ['--jobs', '3'], 'stop after jobs'),
        ):
            stderr = io.StringIO()
            with self.subTest(environment=environment, arguments=arguments), \
                 patch.dict(os.environ, environment, clear=True), \
                 patch.object(sys, 'argv', ['run_tests.py', *arguments]), \
                 patch.object(run_tests, 'yield_to_oom_killer'), \
                 patch.object(run_tests, 'select_files',
                              side_effect=ValueError('stop after jobs')), \
                 contextlib.redirect_stderr(stderr), self.assertRaises(SystemExit) as error:
                run_tests.main()
            self.assertEqual(error.exception.code, 2)
            self.assertIn(message, stderr.getvalue())

    def test_runner_volunteers_as_oom_victim(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'oom_score_adj'
            run_tests.yield_to_oom_killer(path)
            self.assertEqual(path.read_text(), '1000')
            # A system without the file is skipped, not an error.
            run_tests.yield_to_oom_killer(Path(directory) / 'missing' / 'oom_score_adj')
        if Path('/proc/self/oom_score_adj').exists():
            child = subprocess.run(
                [sys.executable, '-c',
                 'import run_tests; run_tests.yield_to_oom_killer(); '
                 'print(open("/proc/self/oom_score_adj").read().strip())'],
                cwd=Path(run_tests.__file__).parent, capture_output=True, text=True, check=True)
            self.assertEqual(child.stdout.strip(), '1000')

    def test_affected_base_precedence(self):
        for environment, arguments, pinned, expected in (
            ({}, ['--affected'], 'master', 'master'),
            ({}, ['--affected'], 'pinned', 'pinned'),
            ({'NIWA_AFFECTED_BASE': 'branch-point'}, ['--affected'], 'pinned', 'branch-point'),
            ({'NIWA_AFFECTED_BASE': 'branch-point'},
             ['--affected', 'explicit-revision'], 'pinned', 'explicit-revision'),
            ({'NIWA_AFFECTED_BASE': ''}, ['--affected'], 'pinned', 'pinned'),
        ):
            with self.subTest(environment=environment, arguments=arguments), \
                 patch.dict(os.environ, environment, clear=True), \
                 patch.object(sys, 'argv', ['run_tests.py', *arguments]), \
                 patch.object(affected_tests, 'git', return_value=[pinned]), \
                 patch.object(affected_tests, 'changed_files',
                              side_effect=ValueError('stop after base selection')) as changed, \
                 contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error:
                run_tests.main()
            self.assertEqual(error.exception.code, 2)
            changed.assert_called_once_with(run_tests.ROOT, expected)

    def test_affected_environment_does_not_enable_affected_mode(self):
        with tempfile.TemporaryDirectory() as directory, \
             patch.dict(os.environ, {'NIWA_AFFECTED_BASE': 'branch-point'}), \
             patch.object(sys, 'argv', ['run_tests.py', '--output', directory + '/reports',
                                       'test/test-niwa-test-runner.el']), \
             patch.object(affected_tests, 'changed_files') as changed, \
             patch.object(run_tests, 'run_logged', return_value=(23, 0)), \
             contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(run_tests.main(), 23)
            changed.assert_not_called()

    def test_same_timestamp_runs_get_distinct_sortable_reports_and_replay(self):
        with tempfile.TemporaryDirectory() as directory:
            reports = Path(directory) / 'reports'
            stamp = '20261031-185939-693891'

            def run(command, log, env=None):
                log.write_text('native log\n')
                if log.name == 'inventory.log':
                    data = dict(inventory=['a'], files=[''])
                elif log.name == '0.log':
                    data = dict(ert_seconds=1, tests=[dict(
                        test='a', seconds=1, status='ert-test-passed', expected=True)])
                else:
                    return 0, 1
                Path(env['NIWA_TEST_RESULTS']).write_text(json.dumps(data))
                return 0, 1

            with patch.object(run_tests, 'REPORTS', reports), \
                 patch.object(run_tests.datetime, 'datetime') as clock, \
                 patch.object(run_tests, 'run_logged', side_effect=run), \
                 contextlib.redirect_stdout(io.StringIO()):
                clock.now.return_value.strftime.return_value = stamp
                for arguments in (['test/test-niwa-test-runner.el'],
                                  ['test/test-niwa-test-runner.el'],
                                  ['--replay', str(reports / stamp / '0-partition.json')]):
                    with patch.object(sys, 'argv', ['run_tests.py', '--jobs', '1', *arguments]):
                        self.assertEqual(run_tests.main(), 0)
                runs = sorted(path for path in reports.iterdir() if path.is_dir())
                self.assertEqual(len(runs), 3)
                self.assertEqual(runs[0].name, stamp)
                for path in runs:
                    self.assertTrue(path.name.startswith(stamp))
                    self.assertEqual(json.loads((path / 'summary.json').read_text())['count'], 1)
                self.assertEqual(json.loads((runs[-1] / 'summary.json').read_text())['mode'], 'replay')
                with patch.object(sys, 'argv', ['run_tests.py', '--output', str(runs[0])]), \
                     self.assertRaises(FileExistsError):
                    run_tests.main()

    def test_public_cli_preserves_native_worker_exit_and_bounds_failures(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            executable = path / 'eask'
            executable.write_text(f'''#!{sys.executable}
import json, os, pathlib, sys
if sys.argv[1] == 'clean':
    sys.exit(0)
names = ['failing-' + str(i) for i in range(30)]
output = pathlib.Path(os.environ['NIWA_TEST_RESULTS'])
if 'NIWA_TEST_PARTITION' not in os.environ:
    output.write_text(json.dumps(dict(inventory=names, files=[''] * len(names))))
else:
    request = json.loads(pathlib.Path(os.environ['NIWA_TEST_PARTITION']).read_text())
    output.write_text(json.dumps(dict(ert_seconds=1, tests=[dict(
        test=name, seconds=0.01, status='ert-test-failed', expected=False,
        condition='(ert-test-failed\\n' + '\\n'.join(['x' * 500] * 50))
        for name in request['tests']])))
    print('native failure diagnostics')
    sys.exit(7)
''')
            executable.chmod(0o755)
            output = path / 'reports'
            result = subprocess.run(
                [sys.executable, str(run_tests.ROOT / 'test/run_tests.py'),
                 'test/test-niwa-test-runner.el', '--jobs', '1', '--output', str(output)],
                env={**os.environ, 'PATH': str(path)}, capture_output=True, text=True)
            self.assertEqual(result.returncode, 7, result.stderr)
            self.assertEqual(result.stdout.count('FAIL: '), 20)
            # Each shown failure carries a bounded excerpt of its condition.
            self.assertEqual(result.stdout.count('    (ert-test-failed'), 20)
            self.assertTrue(all(len(line) < 200 for line in result.stdout.splitlines()))
            self.assertIn('10 more', result.stdout)
            self.assertLess(len(result.stdout.splitlines()), 130)
            self.assertIn('native failure diagnostics', (output / '0.log').read_text())
            self.assertEqual(json.loads((output / 'summary.json').read_text())['unexpected'], 30)

    def test_file_selection_expands_deduplicates_and_rejects_typos(self):
        expected = ['test/test-niwa-test-runner.el']
        self.assertEqual(run_tests.select_files(['test/test-niwa-test-runne?.el',
                                                expected[0]]), expected)
        self.assertEqual(run_tests.select_files([str(run_tests.ROOT / expected[0])]), expected)
        for pattern in ('test/not-present*.el', 'README.md', '/etc/passwd'):
            with self.subTest(pattern=pattern), self.assertRaises(ValueError):
                run_tests.select_files([pattern])

    def test_shards_cover_every_file_exactly_once(self):
        files = [f'test/test-{index:02}.el' for index in range(11)]
        parts = [run_tests.shard_files(files, (number, 4)) for number in range(1, 5)]
        self.assertEqual(files, sorted(sum(parts, [])))
        self.assertLessEqual(max(map(len, parts)) - min(map(len, parts)), 1)

    def test_shard_rejects_invalid_parts_and_replay(self):
        for arguments in (['--shard', '0/2'], ['--shard', '3/2'], ['--shard', '2'],
                          ['--shard', '1/2', '--replay', 'missing.json'],
                          ['--shard', '2/2', 'test/test-niwa.el']):
            with self.subTest(arguments=arguments):
                result = subprocess.run([sys.executable, run_tests.__file__, *arguments],
                                        capture_output=True, text=True)
                self.assertEqual(2, result.returncode)
                self.assertIn('shard', result.stderr.lower())

    def test_replay_keeps_order_and_validates_saved_roster(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'partition.json'
            request = dict(files=['test/test-niwa-test-runner.el'],
                           inventory=['a', 'b'], tests=['b', 'a'])
            path.write_text(json.dumps(request))
            self.assertEqual(run_tests.read_replay(path), request)
            for change in (dict(tests=['a', 'a']), dict(tests=['missing']),
                           dict(files=['test/missing.el']), dict(inventory=[])):
                path.write_text(json.dumps({**request, **change}))
                with self.subTest(change=change), self.assertRaises(ValueError):
                    run_tests.read_replay(path)

    def test_focused_fresh_replay_and_shuffled_lanes_preserve_failures_and_history(self):
        for lane in ('focused', 'fresh', 'replay', 'shuffled'):
            with self.subTest(lane=lane), tempfile.TemporaryDirectory() as directory:
                path = Path(directory)
                output = path / 'reports'
                history = path / 'latest-durations.csv'
                history.write_text('previous timings\n')
                files = ['test/test-niwa-test-runner.el']
                request = dict(files=files, inventory=['a', 'b'], tests=['b', 'a'])
                saved = path / 'saved.json'
                saved.write_text(json.dumps(request))
                arguments = ['--replay', str(saved)] if lane == 'replay' else files
                if lane == 'fresh':
                    arguments = ['--fresh-files', *files]
                if lane == 'shuffled':
                    arguments = [*files, '--shuffle', '5']
                commands = []

                def run(command, log, env=None):
                    commands.append(command)
                    log.write_text('native log\n')
                    if log.name == 'inventory.log':
                        Path(env['NIWA_TEST_RESULTS']).write_text(
                            '{"inventory": ["a", "b"], "files": ["", ""]}')
                    elif log.name == '0.log':
                        if lane == 'fresh':
                            self.assertEqual(env['NIWA_TEST_FRESH_FILE'], '1')
                            names = ['a', 'b']
                        else:
                            assignment = json.loads(Path(env['NIWA_TEST_PARTITION']).read_text())
                            self.assertEqual(assignment['files'], files)
                            names = assignment['tests']
                            if lane == 'replay':
                                self.assertEqual(assignment, request)
                        Path(env['NIWA_TEST_RESULTS']).write_text(json.dumps(dict(
                            inventory=['a', 'b'], ert_seconds=1,
                            tests=[dict(test=name, seconds=0.5, status='ert-test-failed',
                                        expected=False, condition=f'(void-function {name}-fn)\n')
                                   for name in names])))
                        return 7, 1
                    return 0, 1

                console = io.StringIO()
                with patch.object(sys, 'argv', ['run_tests.py', '--jobs', '1',
                                               '--output', str(output), '--durations',
                                               str(path / 'absent.csv'), *arguments]), \
                     patch.object(run_tests, 'REPORTS', path), \
                     patch.object(run_tests, 'run_logged', side_effect=run), \
                     contextlib.redirect_stdout(console):
                    self.assertEqual(run_tests.main(), 7)
                self.assertEqual(history.read_text(), 'previous timings\n')
                self.assertIn('FAIL: b', console.getvalue())
                self.assertIn('FAIL: b\n    (void-function b-fn)\n', console.getvalue())
                if lane == 'shuffled':
                    self.assertIn('Shuffle seed 5; reproduce with --shuffle 5 --jobs 1',
                                  console.getvalue())
                    self.assertEqual(json.loads((output / 'summary.json').read_text())['mode'],
                                     'shuffled')
                self.assertEqual(commands[0], run_tests.EASK + ['clean', 'elc'])
                self.assertEqual(commands[-1][-1:], files)
                self.assertEqual(json.loads((output / '0-partition.json').read_text())['files'], files)
                self.assertEqual(json.loads((output / 'summary.json').read_text())['count'], 2)

    def test_fresh_lane_rejects_cross_file_duplicate_names_in_summary(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'reports'

            def run(command, log, env=None):
                log.write_text('native log\n')
                if log.name != 'clean.log':
                    Path(env['NIWA_TEST_RESULTS']).write_text(json.dumps(dict(
                        inventory=['duplicate'], ert_seconds=1,
                        tests=[dict(test='duplicate', seconds=1,
                                    status='ert-test-passed', expected=True)])))
                return 0, 1

            with patch.object(sys, 'argv', ['run_tests.py', '--fresh-files', '--output',
                                           str(output), 'test/test-niwa-test-runner.el',
                                           'test/test-niwa-test-helpers.el']), \
                 patch.object(run_tests, 'run_logged', side_effect=run), \
                 contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(run_tests.main(), 1)
            summary = json.loads((output / 'summary.json').read_text())
            self.assertTrue(summary['failed'])
            self.assertIn('exactly once', summary['error'])

    def test_crashed_fresh_file_does_not_claim_complete_inventory(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'reports'

            def run(command, log, env=None):
                log.write_text('load failed\n')
                return (3 if log.name == '0.log' else 0), 1

            with patch.object(sys, 'argv', ['run_tests.py', '--fresh-files', '--output',
                                           str(output), 'test/test-niwa-test-runner.el']), \
                 patch.object(run_tests, 'run_logged', side_effect=run), \
                 contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(run_tests.main(), 3)
            summary = json.loads((output / 'summary.json').read_text())
            self.assertTrue(summary['failed'])
            self.assertIsNone(summary['expected_count'])
            self.assertEqual(summary['workers'][0]['files'], ['test/test-niwa-test-runner.el'])

    def test_default_concurrency_respects_cpu_affinity(self):
        original = os.sched_getaffinity(0)
        try:
            for count in sorted({1, min(2, len(original)), len(original)}):
                with self.subTest(cpus=count):
                    os.sched_setaffinity(0, set(sorted(original)[:count]))
                    result = subprocess.run(
                        [sys.executable, str(run_tests.ROOT / 'test/run_tests.py'), '--help'],
                        capture_output=True, text=True, check=True)
                    self.assertIn(f'default: NIWA_TEST_JOBS, else {min(8, count)}; '
                                  f'{count} CPUs available',
                                  ' '.join(result.stdout.split()))
        finally:
            os.sched_setaffinity(0, original)

    def test_launcher_prefers_installed_eask_and_preserves_cleanup_failure(self):
        for installed in (True, False):
            with self.subTest(installed=installed), tempfile.TemporaryDirectory() as directory:
                path = Path(directory)
                for name in (('eask', 'npx') if installed else ('npx',)):
                    executable = path / name
                    executable.write_text(f'#!/bin/sh\necho {name} "$@"\nexit 3\n')
                    executable.chmod(0o755)
                output = path / 'reports'
                result = subprocess.run(
                    [sys.executable, str(run_tests.ROOT / 'test/run_tests.py'),
                     '--output', str(output)],
                    env={**os.environ, 'PATH': str(path)},
                    capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('Cleanup failed', result.stderr)
                launcher = 'eask' if installed else 'npx --offline @emacs-eask/cli'
                self.assertEqual((output / 'clean.log').read_text(),
                                 f'{launcher} clean elc\n')

    def test_launcher_does_not_inherit_the_parent_eask_launch(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            executable = path / 'eask'
            executable.write_text('#!/bin/sh\necho "${PKG_EXECPATH-unset}"\nexit 3\n')
            executable.chmod(0o755)
            output = path / 'reports'
            subprocess.run(
                [sys.executable, str(run_tests.ROOT / 'test/run_tests.py'),
                 '--output', str(output)],
                env={**os.environ, 'PATH': str(path), 'PKG_EXECPATH': '/parent/eask'},
                capture_output=True, text=True)
            self.assertEqual((output / 'clean.log').read_text(), 'unset\n')

    def test_partition_covers_inventory_and_balances_measured_cost(self):
        names = ['slow', 'medium', 'short', 'new']
        groups = run_tests.partition_tests(names, {'slow': 10, 'medium': 6, 'short': 4}, 2)
        self.assertEqual(sorted(sum(groups, [])), sorted(names))
        self.assertEqual(groups, [['slow', 'new'], ['medium', 'short']])
        self.assertEqual(run_tests.partition_tests(names, {}, 20), [[n] for n in names])
        self.assertTrue(all(run_tests.partition_tests(names, dict.fromkeys(names, 0), 2)))
        for inventory, weights, jobs in [([], {}, 1), (['a', 'a'], {}, 1),
                                         (names, {}, 0), (names, {'slow': -1}, 2),
                                         (names, {'slow': float('nan')}, 2)]:
            with self.assertRaises(ValueError):
                run_tests.partition_tests(inventory, weights, jobs)

    def test_shuffle_is_seeded_complete_and_reorders(self):
        names = [f't{i}' for i in range(40)]
        groups = run_tests.shuffle_tests(names, 3, 11)
        self.assertEqual(groups, run_tests.shuffle_tests(names, 3, 11))
        self.assertEqual(len(groups), 3)
        self.assertEqual(sorted(sum(groups, [])), sorted(names))
        self.assertNotEqual(sum(groups, []), names)
        self.assertNotEqual(groups, run_tests.shuffle_tests(names, 3, 12))
        self.assertEqual(len(run_tests.shuffle_tests(['a', 'b'], 8, 1)), 2)

    def test_shuffle_accepts_bare_flag_and_seeds_but_rejects_negative_seeds(self):
        for arguments, accepted in ((['--shuffle'], True), (['--shuffle', '0'], True),
                                    (['--shuffle=7'], True), (['--shuffle', '-1'], False),
                                    (['--shuffle', '-5'], False), (['--shuffle', 'x'], False)):
            stderr = io.StringIO()
            # Stop at file selection, after parsing, so no run starts.
            with self.subTest(arguments=arguments), \
                 patch.object(sys, 'argv', ['run_tests.py', *arguments]), \
                 patch.object(run_tests, 'yield_to_oom_killer'), \
                 patch.object(run_tests, 'select_files',
                              side_effect=ValueError('seed accepted')), \
                 contextlib.redirect_stderr(stderr), self.assertRaises(SystemExit) as error:
                run_tests.main()
            self.assertEqual(error.exception.code, 2)
            if accepted:
                self.assertIn('error: seed accepted', stderr.getvalue())
            else:
                self.assertIn('argument --shuffle: SEED must be a nonnegative integer',
                              stderr.getvalue())

    def test_failure_excerpt_is_bounded(self):
        self.assertEqual(run_tests.failure_excerpt(None), [])
        self.assertEqual(run_tests.failure_excerpt('(void-function f)\n'), ['(void-function f)'])
        excerpt = run_tests.failure_excerpt('\n'.join(['y' * 900] * 9))
        self.assertEqual(len(excerpt), 5)
        self.assertEqual(excerpt[-1], '...')
        self.assertTrue(all(len(line) <= 160 for line in excerpt))

    def test_partition_keeps_files_and_deftests_on_one_worker_until_too_large(self):
        files = {'f/test@1': 'one.el', 'f/test@2': 'one.el', 'g/test': 'one.el',
                 'h/test@1': 'two.el', 'h/test@2': 'two.el', 'h/test@3': 'two.el',
                 'i/test': 'three.el'}
        names = list(files)
        # Each file fits a worker's share, so each stays whole, in inventory order.
        self.assertEqual(run_tests.partition_tests(names, dict.fromkeys(names, 1), 2, files),
                         [['f/test@1', 'f/test@2', 'g/test', 'i/test'],
                          ['h/test@1', 'h/test@2', 'h/test@3']])
        # One file exceeding the share splits at deftests, then at contiguous cases.
        weights = {**dict.fromkeys(names, 1), 'h/test@1': 3, 'h/test@2': 3, 'h/test@3': 3}
        groups = run_tests.partition_tests(names, weights, 4, files)
        self.assertEqual(sorted(sum(groups, [])), sorted(names))
        self.assertEqual(max(sum(weights[name] for name in group) for group in groups), 4)
        self.assertIn(['f/test@1', 'f/test@2', 'g/test'], [group[:3] for group in groups])
        # Without file names, a deftest is the unit; unmeasured cases spread evenly.
        many = [f'new/test@{index}' for index in range(1, 9)] + ['other/test']
        groups = run_tests.partition_tests(many, {}, 3)
        self.assertEqual(sorted(len(group) for group in groups), [3, 3, 3])
        self.assertEqual(sorted(sum(groups, [])), sorted(many))
        self.assertEqual(run_tests.partition_tests(many, {}, 1), [many])
        # Measured cases group; a new deftest without timings still spreads.
        files = {**dict.fromkeys(['f/test@1', 'f/test@2'], 'one.el'),
                 **dict.fromkeys(['g/test@1', 'g/test@2'], 'two.el'),
                 **{f'u/test@{index}': 'three.el' for index in range(1, 5)}}
        weights = dict.fromkeys(['f/test@1', 'f/test@2', 'g/test@1', 'g/test@2'], 0.1)
        self.assertEqual(run_tests.partition_tests(list(files), weights, 2, files),
                         [['f/test@1', 'f/test@2', 'u/test@1', 'u/test@3'],
                          ['g/test@1', 'g/test@2', 'u/test@2', 'u/test@4']])
        # Observed 2026-10-31: eleven untimed cases all joined the least loaded
        # worker because 0.01-second estimates never caught up with the others.
        files = {'a/test': 'a.el', 'b/test': 'b.el', 'c/test': 'c.el',
                 **{f'new/test@{index}': 'new.el' for index in range(1, 12)}}
        groups = run_tests.partition_tests(list(files), {'a/test': 80, 'b/test': 79,
                                                         'c/test': 78}, 3, files)
        self.assertEqual([sum(name.startswith('new/') for name in group) for group in groups],
                         [3, 4, 4])

    def test_affected_selection_follows_direct_requires_and_falls_back(self):
        with tempfile.TemporaryDirectory() as root:
            write_tree(root, LIBRARIES)
            with patch.object(affected_tests, 'BROAD_SHARE', 0.5):
                def select(*changed):
                    return affected_tests.select(root, list(changed))[0]

                # Direct requirers and owner-named tests; the longest stem owns a test.
                self.assertEqual(select('ui.el'), ['test/test-ui-extra.el', 'test/test-ui.el'])
                self.assertEqual(select('ui-table.el'), ['test/test-ui-table.el'])
                self.assertEqual(select('test/fixtures-lib.el'), ['test/test-ui-table.el'])
                self.assertEqual(select('test/test-ui.el'), ['test/test-ui.el'])
                # Referenced data and documentation select their readers.
                self.assertEqual(select('data/table.json'), ['test/test-docs.el'])
                self.assertEqual(select('docs/other.md'), ['test/test-docs.el'])
                # Unreferenced documentation and deleted tests select nothing, with a note.
                selected, notes = affected_tests.select(
                    root, ['README.md', 'test/test-gone.el', 'test/viewer.browser.mjs'])
                self.assertEqual(selected, [])
                self.assertEqual(notes, ['README.md: documentation; smoke set only',
                                         'test/test-gone.el: deleted test file; nothing to run',
                                         'test/viewer.browser.mjs: Node/browser test; '
                                         'run by its own runner'])
                # Full-suite fallbacks: support, broad libraries, unmapped code.
                for changed in ('test/helpers.el', 'Eask', 'test/run_tests.py', 'core.el',
                                'orphan.el', 'gone.el', 'scripts/tool.py'):
                    with self.subTest(changed=changed):
                        selected, notes = affected_tests.select(root, ['ui.el', changed])
                        self.assertIsNone(selected)
                        self.assertIn(f'{changed}: full suite', notes[-1])

    def test_dynamic_tool_calls_select_their_integration_suites(self):
        with tempfile.TemporaryDirectory() as root:
            catalog = {'test/test-niwa-tools-naming.el', 'test/test-niwa-view-tool-render.el'}
            coordination = 'test/test-niwa-coordination-cutover.el'
            inbox = 'test/test-niwa-workspace-inbox.el'
            executions = {'test/test-niwa-resource-executions.el', 'test/test-niwa-presets-roster.el',
                          'test/test-niwa-execution-remote.el'}
            write_tree(root, {**LIBRARIES, **dict.fromkeys([*catalog, coordination, inbox, *executions], '')})
            names = ('notify', 'schedule', 'delegate', 'fs-search', 'exec', 'exec-registration')
            for name in names:
                write_tree(root, {f'niwa-tool-{name}.el': '', f'test/test-niwa-tool-{name}.el': ''})
            write_tree(root, {'niwa-tool-inbox.el': '', 'niwa-tool-orphan.el': ''})
            for name in (*names, 'inbox'):
                expected = catalog | {inbox if name == 'inbox' else f'test/test-niwa-tool-{name}.el'}
                if name in ('schedule', 'inbox', 'delegate'):
                    expected.add(coordination)
                if name in ('exec', 'exec-registration'):
                    expected.update(executions)
                with self.subTest(name=name):
                    self.assertEqual(affected_tests.select(root, [f'niwa-tool-{name}.el'])[0],
                                     sorted(expected))
            self.assertIsNone(affected_tests.select(root, ['niwa-tool-orphan.el'])[0])

    def test_full_suite_reasons_survive_long_selection_reports(self):
        with tempfile.TemporaryDirectory() as root:
            write_tree(root, LIBRARIES)
            changed = ['Eask', *(f'docs/{i}.md' for i in range(25)), 'orphan.el', 'core.el']
            selected, notes = affected_tests.select(root, changed)
            self.assertIsNone(selected)
            self.assertIn('... 5 more changed files', notes)
            self.assertEqual([n.split(':')[0] for n in notes if ': full suite (' in n],
                             ['Eask', 'orphan.el', 'core.el'])

    def test_affected_changes_include_commits_worktree_and_untracked_files(self):
        with tempfile.TemporaryDirectory() as root:
            write_tree(root, {'kept.el': '', 'removed.el': '', 'edited.el': ''})

            def git(*arguments):
                subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@t',
                                *arguments], cwd=root, check=True, capture_output=True)

            git('init', '-q', '-b', 'master')
            git('add', '.')
            git('commit', '-qm', 'base')
            git('checkout', '-qb', 'topic')
            write_tree(root, {'committed.el': ''})
            git('add', '.')
            git('commit', '-qm', 'topic')
            git('checkout', '-q', 'master')
            write_tree(root, {'master-only.el': ''})
            git('add', '.')
            git('commit', '-qm', 'later master')
            git('checkout', '-q', 'topic')
            write_tree(root, {'edited.el': 'changed', 'untracked.el': ''})
            (Path(root) / 'removed.el').unlink()
            self.assertEqual(affected_tests.changed_files(root, 'master'),
                             ['committed.el', 'edited.el', 'removed.el', 'untracked.el'])
            with self.assertRaises(subprocess.CalledProcessError):
                affected_tests.changed_files(root, 'no-such-revision')

    def test_affected_tooling_runs_python_tests_and_only_relevant_ert(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            write_tree(root, {**LIBRARIES, **dict.fromkeys(affected_tests.SMOKE, ''),
                              'test/test_tools.py': 'raise SystemExit(23)',
                              'test/test-bench.el': '"bench.el"\n',
                              'test/test-other-bench.el': '"benchmark/other.el"\n'})
            for path in ('benchmark/x.sh', 'benchmark/x.py', 'benchmark/x.el',
                         'benchmark/README.md'):
                with self.subTest(path=path):
                    selected, notes = affected_tests.select(root, [path])
                    self.assertEqual(selected, [])
                    self.assertEqual(notes, [f'{path}: standalone check; no matching ERT smoke test'])
            write_tree(root, {'test/test-script.el': '"benchmark/x.py"\n'})
            self.assertEqual(affected_tests.select(root, ['benchmark/x.py'])[0],
                             ['test/test-script.el'])
            changed = ['test/test_tools.py', 'test/test_deleted.py', 'test/terminal-check.el',
                       'benchmark/bench.el', 'benchmark/no-smoke.el']
            self.assertEqual(affected_tests.select(root, changed)[0], ['test/test-bench.el'])
            with patch.object(run_tests, 'ROOT', root), \
                 patch.object(affected_tests, 'changed_files', return_value=changed), \
                 patch.object(sys, 'argv', ['run_tests.py', '--affected', 'HEAD',
                                           '--output', str(root / 'reports')]), \
                 patch.object(run_tests, 'run_logged', return_value=(7, 0)):
                self.assertEqual(run_tests.main(), 23)

    def test_affected_cli_adds_smoke_set_and_never_runs_zero_files(self):
        self.assertEqual(run_tests.select_files(list(affected_tests.SMOKE)),
                         sorted(affected_tests.SMOKE))
        everything = run_tests.select_files([])
        for selection, expected in (([], sorted(affected_tests.SMOKE)),
                                    (['test/test-niwa-test-runner.el'],
                                     sorted({'test/test-niwa-test-runner.el',
                                             *affected_tests.SMOKE})),
                                    (None, everything)):
            with self.subTest(selection=selection), tempfile.TemporaryDirectory() as directory:
                output = Path(directory) / 'reports'
                commands = []

                def run(command, log, env=None):
                    commands.append(command)
                    return (0 if log.name == 'clean.log' else 5), 1

                console = io.StringIO()
                with patch.object(sys, 'argv', ['run_tests.py', '--affected', '--output',
                                               str(output)]), \
                     patch.object(affected_tests, 'changed_files', return_value=['x']), \
                     patch.object(affected_tests, 'select', return_value=(selection, ['x: note'])), \
                     patch.object(run_tests, 'run_logged', side_effect=run), \
                     contextlib.redirect_stdout(console), \
                     contextlib.redirect_stderr(io.StringIO()):
                    self.assertEqual(run_tests.main(), 5)
                self.assertEqual(commands[1][len(run_tests.EASK) + 3:], expected)
                self.assertIn('x: note', console.getvalue())
                self.assertIn('full suite' if selection is None else 'plus the smoke set',
                              console.getvalue())
        with patch.object(sys, 'argv', ['run_tests.py', '--affected', 'test/test-x.el']), \
             contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            run_tests.main()

    def test_results_reject_missing_duplicate_and_extra_cases(self):
        run_tests.check_results(['a', 'b'], [{'test': 'b'}, {'test': 'a'}])
        for observed in [[], ['a'], ['a', 'a'], ['a', 'b', 'extra']]:
            with self.assertRaises(ValueError):
                run_tests.check_results(['a', 'b'], [{'test': name} for name in observed])

    def test_crashed_worker_keeps_summary_and_identifies_its_log(self):
        for broken, exit_code in ((None, 1), ('{', 0), ('{"tests": []}', 0)):
            with self.subTest(results=broken), tempfile.TemporaryDirectory() as directory:
                path = Path(directory)
                output = path / 'reports'
                history = path / 'latest-durations.csv'
                history.write_text('previous successful timings\n')

                def run(command, log, env=None):
                    log.write_text('error in process filter: No match data\n')
                    if log.name == 'inventory.log':
                        Path(env['NIWA_TEST_RESULTS']).write_text(
                            '{"inventory": ["a", "b"], "files": ["", ""]}')
                    elif log.name == '0.log':
                        Path(env['NIWA_TEST_RESULTS']).write_text(json.dumps({
                            'ert_seconds': 1,
                            'tests': [dict(test='a', seconds=1,
                                           status='ert-test-passed', expected=True)]}))
                    elif log.name == '1.log':
                        if broken is not None:
                            Path(env['NIWA_TEST_RESULTS']).write_text(broken)
                        return exit_code, 1
                    return 0, 1

                console = io.StringIO()
                with patch.object(sys, 'argv', ['run_tests.py', '--jobs', '2',
                                               '--output', str(output), '--durations',
                                               str(path / 'absent.csv')]), \
                     patch.object(run_tests, 'REPORTS', path), \
                     patch.object(run_tests, 'run_logged', side_effect=run), \
                     contextlib.redirect_stdout(console):
                    self.assertEqual(run_tests.main(), 1)
                summary = json.loads((output / 'summary.json').read_text())
                self.assertEqual(summary['count'], 1)
                self.assertEqual(summary['expected_count'], 2)
                self.assertEqual(summary['workers'][1]['exit_code'], exit_code)
                self.assertTrue(summary['workers'][1]['error'])
                self.assertIn(str(output / '1.log'), console.getvalue())
                self.assertEqual(history.read_text(), 'previous successful timings\n')
                with (output / 'durations.csv').open() as stream:
                    self.assertEqual([row['test'] for row in csv.DictReader(stream)], ['a'])

    def test_report_and_subprocess_failure_remain_observable(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            code, seconds = run_tests.run_logged(
                [sys.executable, '-c', 'print("failure details"); raise SystemExit(3)'],
                path / 'worker.log')
            self.assertEqual(code, 3)
            self.assertGreater(seconds, 0)
            self.assertIn('failure details', (path / 'worker.log').read_text())
            rows = [dict(test=name, seconds=duration, status='ert-test-passed', expected=True)
                    for name, duration in [('fast', 1), ('slow', 3)]]
            run_tests.write_durations(path / 'durations.csv', rows, 2)
            with (path / 'durations.csv').open() as stream:
                report = list(csv.DictReader(stream))
            self.assertEqual([row['test'] for row in report], ['slow', 'fast'])
            self.assertEqual(float(report[-1]['cumulative_seconds']), 4)
            self.assertEqual(float(report[0]['test_time_percent']), 75)
            self.assertEqual(float(report[0]['wall_time_percent']), 150)


if __name__ == '__main__':
    unittest.main()
