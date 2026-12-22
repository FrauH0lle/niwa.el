"""Check the presentation gate without running a compositor."""

import hashlib
import io
import tempfile
from pathlib import Path
import unittest
from unittest.mock import patch

import graphical_bench
import session_replay


class GraphicalBenchTests(unittest.TestCase):
    def test_requires_both_presentation_probes(self):
        def client(load_path, bench, form, probe_form, probes):
            probes[0].write_text(("-> wl_surface@1.frame(new id wl_callback@7)\n"
                                  "wl_callback@7.done(123)\n") * 20)
            return []

        with (patch.object(graphical_bench, "compile_build", return_value="nil"),
              patch.object(graphical_bench, "client_command", side_effect=client),
              patch.object(graphical_bench, "load_kwin_runner") as kwin,
              patch("sys.stdout", new_callable=io.StringIO),
              patch("sys.stderr", new_callable=io.StringIO),
              self.assertRaises(SystemExit) as failure):
            kwin.return_value.run_session.return_value = 0
            graphical_bench.run_benchmark(Path("."), Path("bench.el"), str, "(ignore)")
        self.assertEqual(failure.exception.code, 1)

    def test_requires_matching_frame_not_unrelated_sync_callbacks(self):
        from tempfile import TemporaryDirectory
        with TemporaryDirectory() as directory:
            log = Path(directory) / 'probe'
            log.write_text('-> wl_surface#7.frame(new id wl_callback#8)\n'
                           'wl_callback#5.done(123)\n' * 20)
            self.assertEqual(graphical_bench.callbacks(log), (20, 0))
            log.write_text('-> wl_surface@7.frame(new id wl_callback@8)\n'
                           'wl_callback@8.done(123)\n' * 20)
            self.assertEqual(graphical_bench.callbacks(log), (20, 20))

    def test_synthetic_replay(self):
        expected = dict(library='/build/niwa-session-persistence.elc',
                        renderer='/build/niwa-view-render.elc', redraw='/build/niwa-view-redraw.elc',
                        presenter='native', transcripts=2, children=4, archives=2,
                        **{'manifest-sha256': 'expected', 'native-sha256': 'build', 'page-bytes': 262144})
        record = dict(expected, agents=0, expanded=1, saved=100, pending=0,
                      draft='abc', keys=3, history='ab', reopened='ab',
                      metadata=['x', 2], restored=['x', 2], control=True,
                      hashes=True, **{'samples-ms': [3, 5, 1], 'archive-reads': 2,
                                     'initial-history': 'start', 'published-history': 'start'})
        session_replay.validate(record, expected)
        self.assertEqual(graphical_bench.metrics(record)['worst key'], ('ms', 5))
        for field, value in dict(library='/other/niwa-session-persistence.elc',
                                 renderer='/other/niwa-view-render.elc', redraw='/build/niwa-view-redraw.el',
                                 presenter='lisp', agents=-1, transcripts=1, children=2,
                                 archives=0, expanded=0, saved=0,
                                 draft='ab', keys=2, pending=1, reopened='ba',
                                 restored=['x', 1], control=False, hashes=False,
                                 **{'archive-reads': 1, 'manifest-sha256': 'different',
                                    'native-sha256': 'other', 'page-bytes': 0, 'initial-history': 'wrong'}).items():
            with self.subTest(field=field), self.assertRaises(ValueError):
                session_replay.validate(dict(record, **{field: value}), expected)
        for reduced in (dict(transcripts=1, children=3),
                        dict(archives=1, children=3, **{'archive-reads': 1})):
            with self.subTest(reduced=reduced), self.assertRaises(ValueError):
                session_replay.validate(record | reduced, expected)

    def test_paired_replay_latency(self):
        data = {'emacs-version': '31', 'library': 'test', 'records': [
            dict(scenario=name, workload='restore', round=1, reopened='ab', saved=10,
                 **{'samples-ms': samples})
            for name, samples in [('candidate', [3, 5, 1]), ('base', [6, 2, 4])]]}
        with patch('sys.stdout', new_callable=io.StringIO) as output:
            graphical_bench.report(data, [('candidate', 'base')])
        self.assertIn('latency (run median): 3.00 vs 4.00 ms', output.getvalue())

    def test_inventory_reads_print_circle_labels(self):
        # Migration prints with print-circle: a shared logical name is labelled
        # at its first key and back-referenced afterwards, as the Lisp reader sees it.
        with tempfile.TemporaryDirectory() as directory:
            snapshot = Path(directory)
            (snapshot / '.lease').mkdir()
            (snapshot / '.lease' / ('0' * 19 + '1.eld')).write_text(
                '(:status released :publication-head #1=".publications/g/manifest.eld")\n')
            (snapshot / '.publications/g').mkdir(parents=True)
            (snapshot / '.publications/g/manifest.eld').write_text(
                '(:head ".publications/g/manifest.eld" :sidecar "session.meta.eld" :artifacts'
                ' ((#1="agents/a.chat.org" :sha256 "x" :parent #2="agents/b.chat.org")'
                ' (#3="agents/a.compact-0001.chat.org" :of #1#)'
                ' ("agents/a.compact-0000.chat.org" :sha256 "x")'
                ' ("agents/a.compact-1.chat.org" :sha256 "x")'
                ' ("agents/c.compact-0002.chat.org" :sha256 "x")'
                ' (#2# :sha256 "x") (#3# :sha256 "x")'
                ' ("agents/../d.chat.org" :sha256 "x") ("tool-results/x.chat.org" :sha256 "x")))\n')
            counts = session_replay.inventory(snapshot)
        # Only a positive, canonical %04d number of an existing transcript is an archive.
        self.assertEqual((counts['transcripts'], counts['archives'], counts['children']), (5, 1, 6))

    def test_native_cache_verifies_build_and_tracks_revision_and_sources(self):
        builds = []

        def build(command, **kwargs):
            self.assertIn('niwa-native--build', command[-1])
            module = Path(kwargs['cwd']) / 'native/native-test.so'
            if not module.exists():
                builds.append(module)
                module.parent.mkdir()
                module.write_text('compiled')
            return str(module)

        with (tempfile.TemporaryDirectory() as directory,
              patch.object(session_replay, 'ROOT', Path(directory)) as root,
              patch('subprocess.check_output', side_effect=build)):
            (root / 'load-path.eld').write_text('nil')
            module = session_replay.native_module(root, 'revision', 'sources')
            self.assertEqual(session_replay.native_module(root, 'revision', 'sources'), module)
            self.assertEqual(builds, [module])
            self.assertNotEqual(module, session_replay.native_module(root, 'new', 'sources'))
            self.assertNotEqual(module, session_replay.native_module(root, 'revision', 'changed'))
            module.write_text('corrupt')
            with self.assertRaisesRegex(ValueError, 'native'):
                session_replay.native_module(root, 'revision', 'sources')

    def test_driver_modifies_only_its_private_copy(self):
        import contextlib
        import json

        def compile_build(root, private, driver):
            compiled = private / 'compiled'
            compiled.mkdir()
            for name in ('niwa-session-persistence', 'niwa-view-render', 'niwa-view-redraw'):
                (compiled / f'{name}.elc').write_text(name)
            return 'nil'

        def run(command, **kwargs):
            native = Path(command[command.index('NIWA_REPLAY_NATIVE') + 1])
            self.assertEqual(native.read_text(), 'module')
            self.assertIn('--unshare-net', command)
            private = Path(command[command.index('--chdir') + 1])
            self.assertEqual(native.parent, private / 'user/native')
            compiled = private / 'compiled'
            self.assertTrue((compiled / 'native').samefile(root / 'native'))
            snapshot = private / '.niwa/sessions/synthetic'
            lease = snapshot / '.lease' / generation
            self.assertIn('released', lease.read_text())
            lease.write_text('acquired')
            digest = hashlib.sha256((snapshot / head).read_bytes()).hexdigest()
            (snapshot / head).write_text('overwritten')
            (private / 'raw.json').write_text(json.dumps(dict(
                library=str(compiled / 'niwa-session-persistence.elc'),
                renderer=str(compiled / 'niwa-view-render.elc'),
                redraw=str(compiled / 'niwa-view-redraw.elc'), gptel=str(gptel), presenter='none',
                agents=1, transcripts=2, children=3, archives=1, expanded=1, saved=11, pending=0,
                draft='abc', keys=3, history='ab', reopened='ab', metadata=['x'],
                restored=['x'], control=True, hashes=True,
                **{'samples-ms': [1, 2, 1], 'archive-reads': 1, 'manifest-sha256': digest,
                   'native-sha256': session_replay.sha256(native), 'page-bytes': 262144,
                   'initial-history': 'start', 'published-history': 'start'})))

        with (tempfile.TemporaryDirectory() as directory,
              patch.object(session_replay, 'ROOT', Path(directory)) as root,
              patch.object(graphical_bench, 'compile_build', side_effect=compile_build),
              patch.object(session_replay, 'native_module', return_value=Path(directory) / 'test.so'),
              patch('subprocess.check_output', return_value='a' * 40) as revision,
              patch('subprocess.run', side_effect=run),
              contextlib.redirect_stdout(io.StringIO()) as output):
            (root / 'native').mkdir()
            (root / 'native/test.c').write_text('native source')
            (root / 'test.so').write_text('module')
            for name in session_replay.LIBRARIES.values():
                (root / f'{name}.el').write_text(name + ' source')
            gptel = root / '.eask/31.1/elpa/gptel-2026/gptel-request.elc'
            gptel.parent.mkdir(parents=True)
            gptel.write_text('dependency')
            source = root / '.scratch/synthetic'
            (source / '.lease').mkdir(parents=True)
            generation = '00000000000000000002.eld'
            head = '.publications/current/manifest.eld'
            (source / '.lease/00000000000000000001.eld').write_text('stale')
            (source / '.lease' / generation).write_text(f'(:status released :publication-head "{head}")')
            (source / head).parent.mkdir(parents=True)
            (source / head).write_text('(:artifacts (("agents/a.chat.org" :published "old") '
                                       '("agents/team.compact-x/review.compact-test.chat.org" :published "inherited") '
                                       '("agents/../bad.chat.org" :published "outside") '
                                       '("agents/notes.org" :published "other") '
                                       '("agents/a.compact-0001.chat.org" :published "new")))')
            session_replay.replay(source, True)
            record = json.loads(output.getvalue())
            self.assertEqual(record['saved'], 11)
            self.assertEqual(record['revision'], 'a' * 40)
            for key, contents in dict(renderer='niwa-view-render', redraw='niwa-view-redraw',
                                      library='niwa-session-persistence', gptel='dependency').items():
                self.assertEqual(record[key + '-sha256'], hashlib.sha256(contents.encode()).hexdigest())
                if key != 'gptel':
                    self.assertEqual(record[key + '-source-sha256'],
                                     hashlib.sha256((contents + ' source').encode()).hexdigest())
            revision.side_effect = ['a' * 40, 'b' * 40]
            with self.assertRaisesRegex(ValueError, 'checkout changed'):
                session_replay.replay(source, True)
            revision.side_effect = None
            gptel = root / 'gptel-request.elc'
            gptel.write_text('other build')
            with self.assertRaisesRegex(ValueError, 'gptel-request'):
                session_replay.replay(source, True)
            self.assertIn('released', (source / '.lease' / generation).read_text())
            self.assertEqual(list(source.parent.iterdir()), [source])
