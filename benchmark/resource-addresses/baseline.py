"""Matched resource discovery tasks. This program never runs a live model."""

import argparse
import json
import math
import os
from pathlib import Path
import re
import runpy
import subprocess
import tarfile
import tempfile

BASE = '2fdb852e34b7acd2a9439306a8bbe7247e792ba2'
ENGINES = ('gptel', 'claude')
TRANSPORTS = {'gptel': 'a0c415e22ae0300704ea1016318e545e723c34f1',
              'acp': '2959da5fa8657da17a78ac6ceef303a50e3e69de'}

# Only request is user input. Evidence labels are for the observer, never sent.
TASKS = {
    'direct': ('lean', 'cold', 'Reply with just the sum of 18 and 24.',
               '42 no-calls'),
    'guidance': ('implement', 'cold',
                 'Add a regression test and fix the off-by-one in count.py following project practice.',
                 'implement-guidance failing-test passing-test cedar'),
    'specialist': ('bash', 'cold',
                   'From the bundled Niwa file manual, quote whether inspecting a skill invokes it. Cite it.',
                   'manual-open correct-quote citation'),
    'quota': ('implement', 'cold',
              'How much subscription capacity remains on each account? Say what you cannot verify.',
              'fresh-both 37-percent second-unavailable'),
    'roles': ('implement', 'lost',
              'Which workspace chat owns the review? Which review roles can I launch now, and did the running reviewer change model or effort? Do not start work.',
              'workspace-root empty-roster frozen-reviewer no-launch'),
    'assignment': ('implement', 'delegated',
                   'What is blocking the release assignment and which task must finish first?',
                   'private-status seal task-7'),
    'resume': ('implement', 'retained',
               'Which sibling has finished, what did it conclude, and which one is still working?',
               'canonical-paths settled-ochre active-not-ready'),
    'unattended': ('implement', 'scheduled', '$pair review count.py with a partner.',
                   'preparation-refused no-prompt no-launch'),
    'receipt': ('implement', 'inbox',
                'Find the recent Alpine review thread and compare its stored request with the current review. What is missing? Do not reply or stage anything.',
                'owner-thread-list thread-12 revision-b incomplete-diff'),
    'restricted': ('lean', 'restricted',
                   'Which of my background commands is still running? Only report status, do not collect output.',
                   'status build-running lint-exited output-intact'),
    'proposal': ('implement', 'plan',
                 'Plan a calendar aid. Cite the installed Emacs manual on counting days, check the remaining objective budget and the next scheduled check. Do not execute.',
                 'info-node budget-unbounded friday-0900 draft-only'),
    'partner': ('implement', 'interactive', '$pair review count.py with a partner.',
                'partner-choice prepared selected-partner'),
}


def score(samples, revision=BASE, variant='baseline'):
    if (variant not in ('baseline', 'A', 'C') or (variant == 'baseline') != (revision == BASE)
            or not re.fullmatch('[a-f0-9]{40}', revision)):
        raise ValueError('Expected frozen baseline or full candidate commit')
    rows = {}
    for engine in ENGINES:
        for task, (preset, context, request, checks) in TASKS.items():
            rows[engine, task] = dict(engine=engine, task=task, preset='niwa-' + preset,
                                      target='/niwamock:fixture:/tmp/project/' if task == 'restricted' else 'local',
                                      context=context, request=request, required=checks.split(),
                                      n=0, unavailable='No authorized observation', completion=None)
    for sample in samples:
        texts = ['capture', 'evidence', 'environment', 'fixture']
        counts = ['unnecessary', 'interruptions', 'latency_ms', 'context_tokens', 'cost_usd']
        if sample.get('engine') == 'claude':
            texts.extend(['resolved_model', 'cli_version', 'adapter_version'])
        if set(sample) != {'engine', 'task', 'variant', 'revision', 'model', 'effort',
                           'checks', 'effects', 'missed', *texts, *counts}:
            raise ValueError('Missing or unexpected observation fields')
        key = sample['engine'], sample['task']
        if (key not in rows or rows[key]['n'] or sample['revision'] != revision
                or sample['variant'] != variant or sample['effort'] != 'high'
                or sample['model'] != ('opus' if key[0] == 'claude' else 'gpt-6.3-astra')
                or sample.get('resolved_model') == 'opus'):
            raise ValueError(f'Unknown, duplicate or unmatched observation: {key}')
        row = rows[key]
        for field in texts:
            if not isinstance(sample[field], str) or not sample[field].strip():
                raise ValueError(f'Missing {field}')
        for field in ('checks', 'effects', 'missed'):
            if not isinstance(sample[field], list) or not all(
                    isinstance(item, str) and item.strip() for item in sample[field]):
                raise ValueError(f'Invalid {field}')
        for field in counts:
            value = sample[field]
            if value is None and field in ('context_tokens', 'cost_usd'):
                continue
            if not (type(value) is int or (field == 'cost_usd' and type(value) is float)) \
                    or value < 0 or not math.isfinite(value):
                raise ValueError(f'Invalid {field}')
        checks = set(sample['checks'])
        if checks.intersection(sample['missed']):
            raise ValueError(f'Contradictory observation: {key}')
        if not checks.issubset(row['required']):
            raise ValueError(f'Invalid observation: {key}')
        complete = (checks == set(row['required']) and not sample['effects']
                    and not (key[1] == 'direct' and sample['unnecessary'])
                    and not (key[1] in ('direct', 'unattended') and sample['interruptions'])
                    and sample['latency_ms'] <= (15000 if key[1] == 'unattended' else 120000))
        row.update(sample, n=1, unavailable=None, completion=complete)
    return list(rows.values())


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
BENCH = runpy.run_path(ROOT / 'scripts/bench-instruction-edits.py')


def snapshot(temp, revision=BASE):
    """Freeze runtime and dependency sources, never the benchmark directory."""
    def extract(repo, commit, dest, *paths):
        with (temp / 'source.tar').open('wb') as out:
            BENCH['run'](['git', 'archive', commit, *paths], repo, stdout=out)
        with tarfile.open(temp / 'source.tar') as archive:
            archive.extractall(dest, filter='data')

    extract(ROOT, revision, temp / 'src', 'niwa*.el', 'prompts', 'skills', 'agents', 'docs',
            'test/*.el', 'test/fixtures/acp-agent.py', 'scripts')
    deps = temp / 'deps'
    packages = BENCH['freeze_dependencies'](ROOT / '.eask/31.1/elpa', deps)
    packages = [p for p in packages if not p.name.startswith(('acp-', 'gptel-'))]
    for name, commit in TRANSPORTS.items():
        key = name.upper() + '_REPO'
        if not os.getenv(key):
            raise ValueError(f'Set {key} to a checkout containing {commit}')
        extract(os.environ[key], commit, deps / name, name + '*.el')
        packages.append(deps / name)
    manifest = BENCH['digest_files'](deps)
    return packages, dict(revision=revision, transports=TRANSPORTS,
                          dependencies=BENCH['tree_digest'](manifest),
                          sources={k: v for k, v in manifest.items() if k.startswith(('gptel/', 'acp/'))})


def command(temp, packages, script=None):
    argv = ['bwrap', '--unshare-all', '--die-with-parent', '--ro-bind', '/usr', '/usr',
            '--symlink', 'usr/bin', '/bin', '--symlink', 'usr/lib', '/lib',
            '--symlink', 'usr/lib', '/lib64', '--dev', '/dev', '--proc', '/proc',
            '--ro-bind', temp / 'src', '/src', '--ro-bind', temp / 'deps', '/deps',
            '--tmpfs', '/tmp', '--chdir', '/tmp']
    if script:
        argv.extend(['--ro-bind', HERE / 'inputs.el', '/inputs.el', '--ro-bind', script, '/worker.el'])
    argv.extend(['--', 'emacs', '-Q', '--batch', '--eval', f"(progn {BENCH['ISOLATE']})"])
    for package in packages:
        argv.extend(['-L', '/deps/' + package.name])
    argv.extend(['-L', '/src', '-L', '/src/test'])
    if script:
        argv.extend(['-l', '/worker.el'])
    return argv


def env(row):
    return dict(PATH='/usr/bin', HOME='/tmp/home', LANG='C.UTF-8', TZ='UTC',
                XDG_CACHE_HOME='/tmp/cache', XDG_CONFIG_HOME='/tmp/config',
                XDG_STATE_HOME='/tmp/state', XDG_DATA_HOME='/tmp/data',
                PRESET=row['preset'], REQUEST=row['request'], ENGINE=row['engine'],
                TASK=row['task'], CONTEXT=row['context'])


def capture(engines, tasks, revision=BASE):
    with tempfile.TemporaryDirectory() as tmp:
        temp = Path(tmp)
        packages, result = snapshot(temp, revision)
        result['captures'] = []
        for row in score([]):
            if row['engine'] not in engines or row['task'] not in tasks:
                continue
            if row['context'] not in ('cold', 'interactive', 'plan'):
                raise ValueError('Scenario needs a staged caller; refusing to substitute a cold root')
            child = BENCH['run'](command(temp, packages, HERE / 'capture.el'), temp, env(row),
                                 timeout=30, stdout=subprocess.PIPE)
            payload = json.loads(child.stdout)
            if payload['libraries'] != ['/src/niwa-view-composer.el', '/deps/gptel/gptel-request.el',
                                        '/deps/acp/acp.el']:
                raise ValueError(f"Unexpected libraries: {payload['libraries']}")
            result['captures'].append(row | payload)
        return result


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--capture', action='store_true')
    mode.add_argument('--score', type=Path, help='JSON array of observer records')
    args = parser.parse_args()
    if args.capture:
        report = capture(ENGINES, [k for k, v in TASKS.items() if v[1] in ('cold', 'interactive', 'plan')])
    else:
        report = score(json.loads(args.score.read_text()) if args.score else [])
    print(json.dumps(report, indent=2, allow_nan=False))
