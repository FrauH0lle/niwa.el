"""Run the offline matrix on frozen sources; never dispatch to a provider.

A keeps the frozen Full preset. On the current candidate, B and C both use
Standard, with legacy context in B and the opt-in editor in C.
"""

import argparse
import itertools
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

from cases import CASES, HERE, archive, failures, git, probe, sandbox
from freeze import verify_snapshot


MODELS = ('gpt-6.3-astra', 'deepseek-flash')


def runtime(case, snapshot, src):
    """Remove the task's own solution from the harness visible through Eval."""
    shutil.copytree(snapshot / 'src', src)
    name = case['id']
    if name == 'viewer-search':
        if (src / 'relay').exists():
            raise ValueError('Browser implementation visible')
        return
    # Do not undo unrelated grant or hook changes in mixed commits.
    paths = {'org-replay': ['niwa-view-tool-render.el'],
             'frozen-guards': ['niwa-session-rewind-review.el', 'docs/sessions.md',
                               'docs/hooks.md']}.get(name, ['niwa-*.el'])
    patch = git('diff', '--no-ext-diff', '--no-textconv', case['base'], case['fix'], '--', *paths)
    subprocess.run(['patch', '--batch', '--fuzz=0', '--no-backup-if-mismatch', '-R', '-p1'],
                   input=patch, cwd=src, check=True, stdout=subprocess.DEVNULL)
    # The migration utility is not a harness dependency: check with the broken
    # utility, then remove it so the runner cannot deliver it to the solver.
    if name == 'frozen-guards':
        utility = src / 'scripts/migrate-sessions.el'
        with utility.open('xb') as f:
            f.write(git('show', case['base'] + ':scripts/migrate-sessions.el'))
    observed = probe(case, src, True, snapshot)
    if name == 'frozen-guards':
        utility.unlink()
    if failures(case, observed, 0) or not failures(case, observed, 1):
        raise ValueError(f'Running harness does not reproduce {name}: {observed}')


def session_preset(snapshot, arm):
    """Keep the frozen control and historical rehearsals on their original presets."""
    if arm == 'A':
        return 'niwa-implement'
    definitions = (snapshot / 'src/niwa-presets.el').read_text(encoding='utf-8')
    if '\n  (niwa-define-preset niwa-standard\n' in definitions:
        return 'niwa-standard'
    return 'niwa-lean'


def session(snapshot, src, task, turns, arm, model):
    cmd = sandbox() + ['--dir', '/tmp/home', '--ro-bind', src, '/bench/src',
                       '--ro-bind', snapshot / 'frozen', '/bench/frozen',
                       '--ro-bind', snapshot / 'elpa', '/bench/elpa',
                       '--ro-bind', HERE / 'session.el', '/bench/session.el',
                       '--bind', task, '/task', '--chdir', '/task', '--remount-ro', '/',
                       'prlimit', '--cpu=45', '--core=0', '--',
                       'emacs', '-Q', '--batch', '-l', '/bench/session.el']
    preset = session_preset(snapshot, arm)
    packet = dict(arm=arm, model=model, turns=turns, preset=preset)
    result = subprocess.run(cmd, input=json.dumps(packet), capture_output=True, text=True,
                            env={'HOME': '/tmp/home', 'LANG': 'C.UTF-8', 'PATH': '/usr/bin'},
                            timeout=60)
    lines = [line.removeprefix('NIWA_RESULT=') for line in result.stdout.splitlines()
             if line.startswith('NIWA_RESULT=')]
    if len(lines) != 1:
        raise RuntimeError(f'Missing or duplicate session result (exit {result.returncode})')
    row = json.loads(lines[0])
    expected = dict(arm=arm, model=model, turns=len(turns), requests=(5 if arm == 'C' else 4) + len(turns),
                    preset=preset, effort='high',
                    context_window=100000, threshold=64000, auto_summary=arm != 'C',
                    working_context=arm == 'C', meter=arm == 'C', persisted=True, read_verified=True)
    if (result.returncode or any(row.get(k) != v for k, v in expected.items())
            or len(row.get('body_hashes', [])) != expected['requests']):
        raise RuntimeError(f"Invalid session {model} {arm} at {row.get('stage', 'result')}")
    return row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('snapshot', type=Path)
    parser.add_argument('sha256')
    parser.add_argument('--candidate', nargs=2, metavar=('DIR', 'SHA256'))
    parser.add_argument('--case', choices=[case['id'] for case in CASES])
    args = parser.parse_args()
    snapshot = args.snapshot.resolve()
    deps = verify_snapshot(snapshot, args.sha256)
    candidate, candidate_id = snapshot, args.sha256
    if args.candidate:
        candidate, candidate_id = Path(args.candidate[0]).resolve(), args.candidate[1]
        if verify_snapshot(candidate, candidate_id) != deps:
            raise ValueError('Candidate dependencies differ from baseline')
    for case, order in zip(CASES, itertools.permutations('ABC'), strict=True):
        if args.case and case['id'] != args.case:
            continue
        with tempfile.TemporaryDirectory() as tmp:
            sources = {}
            for tree in (snapshot, candidate):
                if tree not in sources:
                    sources[tree] = Path(tmp) / f'src{len(sources)}'
                    runtime(case, tree, sources[tree])
            for model, arm in itertools.product(MODELS, order):
                tree = snapshot if arm == 'A' else candidate
                with tempfile.TemporaryDirectory(dir=tmp) as cell:
                    task = Path(cell) / 'task'
                    archive(case['base'], task)
                    result = session(tree, sources[tree], task, case['turns'], arm, model)
                    if case['id'] != 'viewer-search':
                        control = Path(cell) / 'control'
                        archive(case['base'], control)
                        reference = session(tree, tree / 'src', control, case['turns'], arm, model)
                        if reference['body_hashes'] != result['body_hashes']:
                            raise ValueError(f"Request drift for {case['id']} {model} {arm}")
                    print(json.dumps(dict(case=case['id'], baseline=args.sha256,
                                          candidate=candidate_id, **result)), flush=True)


if __name__ == '__main__':
    main()
