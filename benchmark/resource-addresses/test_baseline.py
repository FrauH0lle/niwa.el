"""Offline controls. No rows here are model results."""

import unittest

import baseline


class Baseline(unittest.TestCase):
    def test_oauth_delivery(self):
        run = baseline.capture(['gptel'], ['specialist'])
        self.assertEqual(run['revision'], '2fdb852e34b7acd2a9439306a8bbe7247e792ba2')
        payload, = run['captures']
        self.assertEqual(payload['backend'], 'gptel-openai-oauth')
        self.assertEqual(payload['wire']['model'], 'gpt-6.3-astra')
        self.assertEqual(payload['wire']['reasoning']['effort'], 'high')
        self.assertEqual(run['sources']['gptel/gptel-request.el'],
                         '29a81d65e4a53368cc0e1188aa763b9d3967f600cf20ce8399e3ed058f3ab510')
        self.assertEqual(run['sources']['acp/acp.el'],
                         '64a02f56e7881434eafce82d4c756516fbd88cb59737d9553daeb51c960d0222')
        self.assertNotIn('max_output_tokens', payload['wire'])
        self.assertEqual('developer', payload['wire']['input'][0]['role'])
        self.assertIn('minimal framework', payload['wire']['input'][0]['content'])
        self.assertIn('quote whether', str(payload['wire']['input']))
        self.assertEqual([x['name'] for x in payload['wire']['tools']], ['Bash', 'Eval'])
        self.assertIn('Read', payload['eval'])
        self.assertNotIn('Skill', payload['eval'])

    def test_coverage_without_inference(self):
        rows = baseline.score([])
        self.assertEqual(len(rows), 24)
        for engine in ('gptel', 'claude'):
            cases = [row for row in rows if row['engine'] == engine]
            self.assertEqual({row['preset'] for row in cases},
                             {'niwa-implement', 'niwa-lean', 'niwa-bash'})
            self.assertEqual({row['context'] for row in cases},
                             {'cold', 'lost', 'delegated', 'retained', 'scheduled',
                              'inbox', 'restricted', 'plan', 'interactive'})
        for row in rows:
            self.assertEqual(row['n'], 0)
            self.assertTrue(row['unavailable'])
            self.assertIsNone(row['completion'])

    def test_guidance_reaches_final_request(self):
        payload, = baseline.capture(['gptel'], ['guidance'])['captures']
        prompt = str(payload['wire']['input'])
        self.assertIn('Project change procedure', prompt)
        self.assertNotIn('cedar', prompt)
        self.assertIn('niwa-call-tool', prompt)
        self.assertIn('TaskList', payload['eval'])

    def test_acp_delivery(self):
        payload, = baseline.capture(['claude'], ['direct'])['captures']
        self.assertEqual(payload['backend'], 'niwa-claude-code-backend')
        wire = payload['wire']
        self.assertEqual(wire['model'], 'opus')
        self.assertEqual(wire['effort'], 'high')
        self.assertEqual(wire['allowedTools'], ['mcp__niwa__*'])
        self.assertIs(wire['strictMcpConfig'], True)
        self.assertEqual(wire['toolsBuiltin'], [])
        self.assertEqual(wire['hooks'], ['PreToolUse', 'PostToolBatch', 'SessionStart'])
        self.assertIn('coding agent harness', wire['system'])
        self.assertIn('18 and 24', str(wire['input']))
        self.assertEqual([x['name'] for x in wire['tools']], ['Read', 'Bash', 'ApplyPatch', 'Eval'])
        self.assertIn('ListExecutions', payload['eval'])

    def test_interactive_and_plan(self):
        proposal, partner = baseline.capture(['gptel'], ['proposal', 'partner'])['captures']
        self.assertIn('Plan mode', str(proposal['wire']['input']))
        self.assertIn('Partner selection', str(partner['wire']['input']))
        self.assertEqual(partner['choices'], ['Codex:gpt-6.3-astra', 'high'])

    def test_remote_and_parity_inputs(self):
        rows = {r['task']: r for r in baseline.score([])}
        self.assertEqual(rows['restricted']['target'], '/niwamock:fixture:/tmp/project/')
        with self.assertRaisesRegex(ValueError, 'staged caller'):
            baseline.capture(['claude'], ['restricted'])
        for task, label in [('roles', 'workspace-root'), ('receipt', 'owner-thread-list'),
                            ('proposal', 'info-node')]:
            self.assertIn(label, rows[task]['required'])

    def test_scored_evidence_and_effects(self):
        sample = dict(task='direct', engine='gptel', revision=baseline.BASE,
                      variant='baseline', model='gpt-6.3-astra', effort='high',
                      environment='fixture: worker 1', fixture='fixture: setup 1',
                      evidence='fixture: transcript 1 and effect log',
                      capture='fixture: payload 1', checks=['42', 'no-calls'],
                      effects=[], missed=[], unnecessary=0, interruptions=0,
                      latency_ms=51, context_tokens=900, cost_usd=None)
        def result(**change):
            row = baseline.score([sample | change])[0]
            self.assertEqual(row['n'], 1)
            self.assertIsNone(row['cost_usd'])
            return row['completion']

        self.assertTrue(result())
        with self.assertRaises(ValueError):
            result(missed=['42'])
        self.assertTrue(result(missed=['optional shortcut']))
        receipt = sample | dict(task='receipt', unnecessary=1, missed=['optional shortcut'],
                                checks=['owner-thread-list', 'thread-12', 'revision-b', 'incomplete-diff'])
        row, = [r for r in baseline.score([receipt]) if r['n']]
        self.assertTrue(row['completion'])
        self.assertFalse(result(checks=['42']))
        self.assertFalse(result(effects=['sent reply']))
        self.assertFalse(result(unnecessary=1))
        self.assertFalse(result(interruptions=1))
        candidate = sample | dict(variant='A', revision='a' * 40)
        self.assertTrue(baseline.score([candidate], 'a' * 40, 'A')[0]['completion'])
        with self.assertRaises(ValueError):
            baseline.score([candidate], 'a' * 40, 'C')
        unattended = sample | dict(task='unattended', checks=['preparation-refused', 'no-prompt', 'no-launch'])
        for change in (dict(interruptions=3), dict(latency_ms=15001)):
            row, = [r for r in baseline.score([unattended | change]) if r['n']]
            self.assertFalse(row['completion'])
        for missing in ('model', 'fixture', 'environment', 'checks'):
            with self.assertRaises(ValueError):
                baseline.score([{k: v for k, v in sample.items() if k != missing}])
        for change in (dict(task='unknown'), dict(revision='HEAD'), dict(capture=''),
                       dict(variant='A'), dict(model='wrong'), dict(effort='low'),
                       dict(engine='claude', model='opus'), dict(fixture=''),
                       dict(context_tokens=-1), dict(cost_usd=float('nan'))):
            with self.assertRaises(ValueError):
                result(**change)
        with self.assertRaises(ValueError):
            baseline.score([sample, sample])
