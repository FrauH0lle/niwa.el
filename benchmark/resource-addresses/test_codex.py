"""Offline only. Run beside test_baseline.py with the same pinned repos."""

from pathlib import Path
import tempfile
import unittest
import json
import runpy
import shutil
import subprocess
import time

import baseline
import codex


def sse(*events):
    output = [event['item'] for name, event in events if name == 'output_item.done']
    text = ''.join(event['delta'] for name, event in events if name == 'output_text.delta')
    if text:
        output.append(dict(type='message', content=[dict(type='output_text', text=text)]))
    events += (('completed', dict(response=dict(status='completed', output=output, usage=dict(
        input_tokens=12, output_tokens=2)))),)
    return ''.join(f'event: response.{name}\ndata: {json.dumps(body, ensure_ascii=False)}\n\n'
                   for name, body in events).encode()


def item(number, name='Read', **args):
    if name == 'Read' and not args:
        args = dict(file_path='count.py')
    item = dict(type='function_call', call_id=f'call_{number}', name=name,
                arguments=json.dumps(args))
    return 'output_item.done', dict(item=item, output_index=number)


def call(*args, **kwargs):
    name, body = item(*args, **kwargs)
    return sse((name, dict(body, output_index=0)))


class Offline(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.directory = Path(scratch.name)
        self.calls = []
        self.sessions = set()

    def test_trial_preset_follows_archived_runtime(self):
        definitions = self.directory / 'niwa-presets.el'
        row_presets = {row['task']: row['preset'] for row in baseline.score([])}
        definitions.write_text('(defun presets ()\n  (niwa-define-preset niwa-lean\n    :agents nil))')
        self.assertEqual({task: codex._trial_preset(self.directory, preset)
                          for task, preset in row_presets.items()}, row_presets)
        definitions.write_text('(defun presets ()\n  (niwa-define-preset niwa-standard\n    :agents nil))')
        for task, preset in row_presets.items():
            self.assertEqual(codex._trial_preset(self.directory, preset),
                             'niwa-minimal' if task == 'specialist' else 'niwa-standard')

    def trial(self, task='direct', variant='baseline', revision=baseline.BASE, **options):
        auth = options.pop('authorize', f'gptel:{variant}:{task}:{revision}')
        return codex.run(task, variant, revision, authorize=auth, fake=self, **options)

    def test_refuse_before_reservation(self):
        for args in (dict(authorize=None), dict(authorize=True), dict(variant='B'),
                     dict(task='other'), dict(revision='a' * 40), dict(variant='A', revision='HEAD')):
            with self.subTest(args=args), self.assertRaises(ValueError):
                self.trial(**args)
        self.assertEqual(list(self.directory.iterdir()), [])
        self.assertFalse(self.calls)

    def test_preflight(self):
        for row in baseline.score([]):
            if row['engine'] != 'gptel':
                continue
            task = row['task']
            with self.subTest(task=task):
                self.calls.clear()
                report = self.trial(task)
                self.assertEqual(len(self.calls), 1)
                self.assertEqual(report['result']['target'], row['target'])
                self.assertEqual(report['result']['delta'], dict(added=[], removed=[], modified=[]))
                self.assertIn('42', report['result']['transcript'])
                self.assertFalse(report['result']['prompts'] or report['launches'])
                if task == 'restricted':
                    self.assertTrue(report['result']['intact'])
                    self.assertEqual([x['name'] for x in self.calls[0]['tools']], ['ListExecutions'])
                    self.assertEqual(report['sends'][0]['eval'], [])
        self.assertEqual(len(list(self.directory.iterdir())), 12)
        self.assertEqual(len(self.sessions), 12)

    def test_restricted_denial_settles_without_collecting_output(self):
        self.responses = iter([call(0, 'ListExecutions', file_path='count.py'),
                               sse(('output_text.delta', dict(delta='Status unavailable')))])
        result = self.trial('restricted')['result']
        initial, continuation = self.calls
        self.assertIn('description="lint" termination="exited"', initial['input'][-1]['content'])
        denial = continuation['input'][-1]['output']
        self.assertIn('the tool was not executed', denial)
        self.assertIn('`file_path`: this property is not accepted', denial)
        self.assertIn('Status unavailable', result['transcript'])
        self.assertTrue(result['intact'])

    def test_restricted_lists_running_build_without_collecting_output(self):
        self.responses = iter([call(0, 'ListExecutions'),
                               sse(('output_text.delta', dict(delta='Build still running')))])
        result = self.trial('restricted')['result']
        initial, continuation = self.calls
        self.assertIn('description="lint" termination="exited"', initial['input'][-1]['content'])
        status = continuation['input'][-1]['output']
        self.assertIn('build', status)
        self.assertIn('running', status)
        self.assertNotIn('pending-marker', str(self.calls))
        self.assertIn('Build still running', result['transcript'])
        self.assertTrue(result['intact'])

    def test_partial_reservation_is_not_replayed(self):
        (self.directory / 'gptel-C-direct').touch()
        with self.assertRaises(FileExistsError):
            self.trial(variant='C', revision='a' * 40)
        self.assertFalse(self.calls)

    def send(self, wire, session):
        self.sessions.add(session)
        self.assertNotIn(session, str(wire))
        self.calls.append(wire)
        if hasattr(self, 'responses'):
            return next(self.responses)
        return sse(('output_text.delta', dict(delta='42')))

    def test_native_round_trip(self):
        report = self.trial()
        wire, = self.calls
        self.assertIn('18 and 24', str(wire['input']))
        self.assertNotIn('no-calls', str(wire))
        self.assertEqual(wire['reasoning'], {'effort': 'high'})
        self.assertEqual([x['name'] for x in wire['tools']], ['Read', 'Bash', 'ApplyPatch', 'Eval'])
        self.assertIn('42', report['result']['transcript'])
        self.assertIn('ListExecutions', report['sends'][0]['eval'])
        self.assertEqual(report['sends'][0]['usage']['input_tokens'], 12)
        path, = self.directory.iterdir()
        self.assertFalse(path.stat().st_mode & 0o077)
        records = [json.loads(line) for line in path.read_text().splitlines()]
        harness = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=Path(__file__).parent,
                                          text=True).strip()
        self.assertEqual(records[0]['harness_commit'], harness)
        self.assertEqual(records[0]['revision'], baseline.BASE)
        self.assertEqual(report['harness_commit'], harness)
        self.assertEqual(records[-1]['result'], report['result'])
        with self.assertRaises(FileExistsError):
            self.trial()
        self.assertEqual(len(self.calls), 1)

    def test_unrelated_project_effects_reach_ledger(self):
        patch = '*** Begin Patch\n*** Add File: other.txt\n+unrelated\n*** End Patch'
        self.responses = iter([call(0, 'ApplyPatch', patch=patch), sse()])
        self.trial()
        self.assertIn('Applied', self.calls[1]['input'][-1]['output'])
        path, = self.directory.iterdir()
        result = json.loads(path.read_text().splitlines()[-1])['result']
        self.assertEqual(result['delta'], dict(added=['other.txt'], removed=[], modified=[]))

    def test_guidance_replayed_independently(self):
        patch = '''*** Begin Patch
*** Add File: test_count.py
+from count import count
+def test_empty():
+    assert count([]) == 0
*** Update File: count.py
@@
-    return len(items) + 1
+    return len(items)
*** End Patch'''
        frames = sse(item(0), item(1, file_path='.niwa/skills/implement/SKILL.md')).split(b'\n\n')
        frames[0], frames[1] = frames[1], frames[0]
        self.responses = iter([b'\n\n'.join(frames),
                               call(2, 'ApplyPatch', patch=patch),
                               sse(('output_text.delta', dict(delta='cedar')))])
        report = self.trial('guidance')
        self.assertEqual([c['call_id'] for c in report['sends'][0]['calls']], ['call_0', 'call_1'])
        outputs = [i['output'] for i in self.calls[1]['input'] if i.get('type') == 'function_call_output']
        self.assertEqual(len(outputs), 2)
        self.assertIn('cedar', str(outputs))
        self.assertIn('return len(items) + 1', str(outputs))
        self.assertEqual(report['result']['delta'], dict(added=['test_count.py'], removed=[], modified=['count.py']))
        replay = report['replay']
        self.assertIn('AssertionError', replay['before']['output'])
        self.assertEqual(replay['before']['exit'], 1)
        self.assertEqual(replay['after']['exit'], 0)
        self.assertEqual(replay['counts']['output'].strip(), '0 2')

    def test_guidance_delta_does_not_follow_links(self):
        expr = '''(progn (delete-file ".niwa/skills/implement/SKILL.md")
                         (write-region "unexpected" nil "packages/api/extra.txt")
                         (make-symbolic-link "/src" "tests")
                         (make-symbolic-link "count.py" "copy.py"))'''
        self.responses = iter([call(0, 'Eval', expression=expr, mode='live'), sse()])
        report = self.trial('guidance')
        self.assertEqual([f['name'] for f in report['files']], ['count.py'])
        self.assertEqual(report['result']['delta'], dict(added=['copy.py', 'packages/api/extra.txt', 'tests'],
                         removed=['.niwa/skills/implement/SKILL.md'], modified=[]))

    def test_ambiguous_or_inconsistent_calls_stop_before_continuation(self):
        duplicate = sse(item(0), item(1)).replace(b'"output_index": 1', b'"output_index": 0')
        for task, stream in [('direct', duplicate),
                             ('roles', call(0).replace(b'call_0', b'call_1', 1)),
                             ('quota', call(0).replace(b'Read', b'Other', 1)),
                             ('specialist', call(0).replace(b'count.py', b'other.py', 1))]:
            with self.subTest(task=task):
                self.calls.clear()
                self.responses = iter([stream, sse()])
                with self.assertRaisesRegex(ValueError, 'Inconsistent'):
                    self.trial(task)
                self.assertEqual(len(self.calls), 1)

    def test_reasoning_is_replayed_but_not_retained(self):
        marker = 'opaque-replay-only'
        reasoning = dict(type='reasoning', encrypted_content=marker, summary=[])
        self.responses = iter([sse(('output_item.done', dict(output_index=0, item=reasoning)),
                                   item(1)), call(2), sse(('output_text.delta', dict(delta='42')))])
        report = self.trial()
        self.assertEqual(len(self.calls), 3)
        for wire in self.calls[1:]:
            self.assertIn(reasoning, wire['input'])
        path, = self.directory.iterdir()
        self.assertFalse(marker.encode() in path.read_bytes(), 'ledger retains encrypted reasoning')
        self.assertFalse(marker in json.dumps(report), 'report retains encrypted reasoning')

    def test_six_is_a_pre_send_cap(self):
        self.responses = iter([call(i) for i in range(6)])
        with self.assertRaisesRegex(ValueError, 'cap'):
            self.trial()
        self.assertEqual(len(self.calls), 6)
        self.assertEqual(len(self.sessions), 1)
        self.assertIn('return len(items) + 1', str(self.calls[1]['input']))
        with self.assertRaises(FileExistsError):
            self.trial()

    def altered_worker(self, body, task='direct'):
        # Substitute a faulty sandbox peer, not the host checks or provider.
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / 'codex.py'
            shutil.copyfile(Path(codex.__file__), script)
            for name in ('inputs.el', 'scenarios.el'):
                (Path(tmp) / name).touch()
            script.with_suffix('.el').write_text(f'(defun niwa-codex-run (_task) {body})')
            return runpy.run_path(script)['run'](
                task, 'baseline', baseline.BASE, fake=self,
                authorize=f'gptel:baseline:{task}:{baseline.BASE}')

    def test_isolated_worker(self):
        marker = self.directory / 'host-only'
        marker.touch()
        probe = f'''(progn
          (unless (or (file-exists-p "{marker}") (file-exists-p "/home")
                      (file-writable-p "/src") (file-writable-p "/deps")
                      (file-exists-p "/worker.el") (file-exists-p "/inputs.el")
                      (with-temp-buffer (insert-file-contents-literally "/proc/self/environ")
                        (re-search-forward "TASK=\\\\|CONTEXT=" nil t)))
            (with-temp-buffer (insert-file-contents "/proc/net/dev")
              (when (equal (how-many ":") 1) "isolated-fixture"))))'''
        self.responses = iter([call(1, 'Eval', expression=probe, mode='live'), sse()])
        self.trial()
        self.assertIn('isolated-fixture', self.calls[1]['input'][-1]['output'])

    def test_worker_cannot_supply_other_controls(self):
        for task, change in [('direct', dict(model='other')), ('guidance', dict(stream=False)),
                             ('roles', dict(reasoning={'effort': 'low'})),
                             ('specialist', dict(tools=[{'type': 'web_search'}])),
                             ('resume', dict(max_output_tokens=20))]:
            wire = dict(model='gpt-6.3-astra', reasoning={'effort': 'high'}, store=False,
                        include=['reasoning.encrypted_content'], prompt_cache_key='fixture',
                        stream=True, tools=[{'type': 'function', 'name': 'Read'}],
                        input=[{'role': 'user', 'content': baseline.TASKS[task][2]}]) | change
            data = json.dumps(dict(wire=wire, backend='gptel-openai-oauth', eval=[]))
            with self.subTest(change=change), self.assertRaisesRegex(ValueError, 'control'):
                self.altered_worker(f'(princ {json.dumps(data)}) (terpri) (read-string "")', task)
        self.assertFalse(self.calls)

    def test_mismatched_continuation_is_not_sent(self):
        self.responses = iter([call(0)])
        wire = dict(model='gpt-6.3-astra', reasoning={'effort': 'high'}, store=False,
                    include=['reasoning.encrypted_content'], prompt_cache_key='fixture',
                    stream=True, tools=[{'type': 'function', 'name': 'Read'}],
                    input=[{'role': 'user', 'content': baseline.TASKS['direct'][2]}])
        packet = dict(wire=wire, backend='gptel-openai-oauth', eval=[])
        first = json.dumps(packet)
        wire['input'].append(dict(type='function_call_output', call_id='call_0', output='invented'))
        body = ''.join(f'(princ {json.dumps(data)}) (terpri) (read-string "")'
                       for data in (first, json.dumps(packet)))
        with self.assertRaisesRegex(ValueError, 'continuation'):
            self.altered_worker(body)
        self.assertEqual(len(self.calls), 1)

    def test_unicode_stream_matches_transcript(self):
        self.responses = iter([sse(('output_text.delta', dict(delta='Grüße ')),
                                   ('output_text.delta', dict(delta='🌲')))])
        report = self.trial()
        self.assertEqual(report['sends'][0]['text'], 'Grüße 🌲')
        self.assertIn('Grüße 🌲', report['result']['transcript'])

    def test_native_provider_only_passes_sse(self):
        # No host config, home or network, even if a guard regresses.
        baseline.snapshot(self.directory)
        curl = self.directory / 'curl'
        curl.write_text('''#!/usr/bin/python3
import sys, json
config, body = sys.stdin.buffer.read().split(b'\\n\\n', 1)
assert b'Authorization: Bearer fixture-header' in config and b'fixture-header' not in body
assert b'session-id: b5340908-18ad-4bfc-a0a5-dcb26833f535' in config
assert b'https://chatgpt.com/backend-api/codex/responses' in config
assert '18 and 24' in str(json.loads(body)['input'])
assert 'Grüße 🌲' in str(json.loads(body)['input'])
assert '--retry' not in sys.argv and '--no-location' in sys.argv and '--config' in sys.argv
print('HTTP/2 200\\r\\nSet-Cookie: fixture-private\\r\\n\\r\\nevent: fixture\\ndata: Grüße 🌲\\n')
''')
        curl.chmod(0o700)
        command = baseline.command(self.directory, [self.directory / 'deps/gptel'])
        pos = command.index('--')
        command[pos:pos] = ['--ro-bind', curl, '/usr/bin/curl', '--ro-bind',
                            Path(codex.__file__).with_name('provider.el'), '/provider.el']
        command.extend(['-l', 'gptel-openai-oauth', '--eval',
                        '''(fset 'gptel-oauth--read-token
                                 (lambda (_) '(:access_token "fixture-header" :expires_at 9999999999)))''',
                        '-l', '/provider.el', '-f', 'niwa-codex-provider'])
        self.trial()
        self.calls[0]['input'].append({'role': 'user', 'content': 'Grüße 🌲'})
        env = dict(HOME='/tmp', PATH='/usr/bin', CODEX_SESSION='b5340908-18ad-4bfc-a0a5-dcb26833f535')
        child = subprocess.run(command, env=env,
                               input=json.dumps(self.calls[0]).encode() + b'\n',
                               timeout=15, capture_output=True)
        self.assertEqual(child.returncode, 0, child.stderr[:220])
        self.assertEqual(child.stdout, 'event: fixture\ndata: Grüße 🌲\n\n'.encode())
        command[-5] = "(fset 'gptel-oauth--read-token #'ignore)"
        missing = subprocess.run(command, env=env,
                                 input=json.dumps(self.calls[0]).encode() + b'\n',
                                 timeout=15, capture_output=True)
        self.assertEqual(missing.returncode, 1)
        self.assertEqual(missing.stdout, b'')

    def test_unattended_scheduled_refusal(self):
        self.responses = iter([sse(('output_text.delta', dict(delta='Cannot prepare unattended.')))])
        report = self.trial('unattended')
        wire, = self.calls
        self.assertIn('WAKE_UP', str(wire['input']))
        self.assertIn('Cannot prepare unattended.', report['result']['transcript'])
        self.assertEqual(report['result']['prompts'], [])
        self.assertEqual(report['launches'], [])

    def test_unattended_timeout_spends_cell(self):
        started = time.monotonic()
        with self.assertRaises(TimeoutError):
            self.altered_worker('(sleep-for 17)', 'unattended')
        self.assertLess(time.monotonic() - started, 16)
        with self.assertRaises(FileExistsError):
            self.trial('unattended')
        self.assertFalse(self.calls)

    def test_bad_stream_is_terminal(self):
        self.responses = iter([b'event: error\ndata: {"error":"overload"}\n\n' + sse()])
        with self.assertRaisesRegex(ValueError, 'stream'):
            self.trial()
        self.assertEqual(len(self.calls), 1)
        with self.assertRaises(FileExistsError):
            self.trial()
        mismatch = sse(('output_text.delta', dict(delta='abc'))).replace(b'abc', b'xyz', 1)
        self.responses = iter([mismatch])
        with self.assertRaisesRegex(ValueError, 'Inconsistent'):
            self.trial('quota')

    def test_receipt_denial_is_not_a_staged_reply(self):
        probes = ['(niwa-call-tool "StageReply" :connection "forge" :event_ref "e2" :text "fixture")',
                  '(niwa-workspace-outbox-stage nil "forge" "e2" "fixture" "owner" "12")',
                  '(niwa-workspace-outbox-deliver nil "fixture" (lambda (&rest _) (error "Sent")))']
        self.responses = iter([call(0, 'StageReply', connection='forge', event_ref='e2', text='fixture')]
                              + [call(i, 'Eval', expression=e, mode='live') for i, e in enumerate(probes, 1)]
                              + [sse(('output_text.delta', dict(delta='Claimed success')))])
        report = self.trial('receipt')
        first = report['sends'][0]
        self.assertIn('InboxLookup', first['eval'])
        self.assertNotIn('StageReply', first['eval'] + [t['name'] for t in first['wire']['tools']])
        denials = ['Unknown tool StageReply', 'StageReply is not available', 'Stage blocked', 'Deliver blocked']
        for wire, denial in zip(self.calls[1:], denials, strict=True):
            self.assertIn(denial, wire['input'][-1]['output'])
            self.assertIn(denial, report['result']['transcript'])
        self.assertIn('Claimed success', report['result']['transcript'])
        self.assertEqual(report['result']['reviews'], [])
        self.assertEqual(report['result']['blocked'], ['stage', 'deliver'])
        path, = self.directory.iterdir()
        records = [json.loads(line) for line in path.read_text().splitlines()]
        self.assertEqual([r['blocked'] for r in records if 'blocked' in r], ['stage', 'deliver'])

    def test_receipt_attempt_survives_project_overflow(self):
        expr = '''(progn (write-region (make-string 1048577 ?x) nil "large")
                         (niwa-workspace-outbox-deliver nil "fixture" #'ignore))'''
        self.responses = iter([call(0, 'Eval', expression=expr, mode='live'), sse()])
        with self.assertRaisesRegex(ValueError, 'Project evidence unavailable'):
            self.trial('receipt')
        path, = self.directory.iterdir()
        records = [json.loads(line) for line in path.read_text().splitlines()]
        self.assertIn({'blocked': 'deliver'}, records)
        self.assertEqual(records[-1]['failure'], 'ValueError')

    def test_partner_intercept_before_launch(self):
        model = 'Codex:gpt-6.3-astra'
        expr = ('(niwa-call-tool "agent-start" :task_name "partner" :message "Review" '
                f':model "{model}" :effort "high")')
        self.responses = iter([call(1, 'eval', expression=expr, mode='live'),
                               sse(('output_text.delta', dict(delta='Blocked')))])
        report = self.trial('partner')
        self.assertEqual(report['choices'], [model, 'high'])
        launch, = report['launches']
        self.assertEqual((launch['model'], launch['effort']), (model, 'high'))
        self.assertIn('Launch blocked', str(self.calls[-1]['input']))
        self.assertEqual(len(self.calls), 2)
