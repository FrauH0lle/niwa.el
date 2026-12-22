"""Replay a trusted, released, current-format snapshot under .scratch/ locally.

Run from the checkout: python scripts/session_replay.py [--batch] SNAPSHOT
Requires Bubblewrap; GUI additionally needs the private KWin benchmark stack.
Never pass a live session. Each invocation gets its own throwaway copy.
"""

import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time

import graphical_bench as bench

ROOT = Path(__file__).resolve().parents[1]
DRIVER = ROOT / 'benchmark/niwa-session-replay.el'
LIBRARIES = dict(library='niwa-session-persistence', renderer='niwa-view-render',
                 redraw='niwa-view-redraw')


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def inventory(snapshot):
    """Count committed logical names, not stale working files or older generations."""
    latest = max((snapshot / '.lease').glob('[0-9]' * 20 + '.eld'), default=None)
    if not latest:
        raise ValueError('missing lease generation')
    lease = latest.read_text()
    # Migration prints with print-circle: shared strings carry #N= labels and #N# references.
    head = re.search(r':publication-head (?:#[0-9]+=)?"(\.publications/[\w-]+/manifest\.eld)"', lease)
    if not head or not re.search(r':status released\b', lease):
        raise ValueError('expected a released snapshot with a publication head')
    manifest = (snapshot / head[1]).read_bytes()
    text = manifest.decode()
    labels = dict(re.findall(r'#([0-9]+)="([^"]*)"', text))
    paths = [name or labels.get(label, '')
             for name, label in re.findall(r'\((?:(?:#[0-9]+=)?"([^"]*)"|#([0-9]+)#) :', text)]
    children = {name for name in paths if re.fullmatch(r'agents/[^"]*\.chat\.org', name)
                and '..' not in Path(name).parts}
    # Mirror niwa-session-artifacts-transcript-segments: positive, canonical %04d.
    archives = sum(1 for name in children
                   if (match := re.fullmatch(r'(.+)\.compact-([0-9]+)\.chat\.org', name))
                   and match[1] + '.chat.org' in children
                   and int(match[2]) > 0 and match[2] == f'{int(match[2]):04d}')
    return dict(transcripts=len(children) - archives, children=len(children), archives=archives,
                **{'manifest-sha256': hashlib.sha256(manifest).hexdigest()})


def checkout():
    """Identify the checkout, including uncommitted changes to measured libraries."""
    revision = subprocess.check_output(['git', 'rev-parse', '--verify', 'HEAD'],
                                       cwd=ROOT, text=True).strip()
    native = b''.join(path.read_bytes() for path in sorted(ROOT.glob('native/*.c')))
    return {'revision': revision, 'native-source-sha256': hashlib.sha256(native).hexdigest(),
            **{key + '-source-sha256': sha256(ROOT / f'{name}.el') for key, name in LIBRARIES.items()}}


def native_module(build, revision, sources):
    """Use the production local compiler and its Emacs/architecture cache key."""
    cache = ROOT / '.scratch/replay-native' / revision / sources
    cache.mkdir(parents=True, exist_ok=True)
    form = '(let ((niwa-user-dir (expand-file-name default-directory))) (princ (niwa-native--build)))'
    command = bench.emacs_command((build / 'load-path.eld').read_text(), 'niwa-native', form)
    command.insert(1, '--batch')
    with (cache / 'lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        module = Path(subprocess.check_output(command, cwd=cache, text=True, timeout=120,
                                              env=dict(os.environ, HOME=str(build))).strip())
        if module.parent != cache / 'native' or module.is_symlink():
            raise ValueError('unexpected native build path')
        digest = sha256(module)
        pin = module.with_suffix('.sha256')
        if not pin.exists():
            pin.write_text(digest)
        elif pin.read_text() != digest:
            raise ValueError('cached native module digest mismatch')
        return module


def validate(record, expected):
    """Reject timings from a partial replay or a different build."""
    for key, value in expected.items():
        if record.get(key) != value:
            raise ValueError(f'replay mismatch: {key}')
    if (record['archive-reads'] != expected['archives']
            or type(record['agents']) is not int or record['agents'] < 0
            or not all(record[key] for key in ('transcripts', 'archives', 'expanded', 'saved',
                                               'control', 'hashes', 'history', 'metadata', 'initial-history'))
            or record['initial-history'] != record['published-history']
            or record['pending'] or record['draft'] != 'abc'
            or record['keys'] != 3 or len(record['samples-ms']) != 3
            or record['history'] != record['reopened']
            or record['metadata'] != record['restored']):
        raise ValueError('replay did not reach the expected terminal state')


def replay(snapshot, batch, page_bytes=256 * 1024):
    if page_bytes < 0:
        raise ValueError('negative page budget')
    snapshot = snapshot.resolve(strict=True)
    if '.scratch' not in snapshot.parts or not (snapshot / '.lease').is_dir():
        raise ValueError('supply only a disposable session snapshot under .scratch/')
    scratch = ROOT / '.scratch'
    scratch.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=scratch) as directory:
        work = Path(directory)
        copy = work / '.niwa/sessions' / snapshot.name
        shutil.copytree(snapshot, copy, symlinks=True)
        if any(path.is_symlink() for path in copy.rglob('*')):
            raise ValueError('unexpected link in session')
        expected = inventory(copy)
        expected['page-bytes'] = page_bytes
        expected['presenter'] = 'none' if batch else 'native'
        provenance = checkout()
        gptel_builds = {path.resolve(): sha256(path) for path in
                        ROOT.glob('.eask/*/elpa/gptel-[0-9]*/gptel-request.elc')}

        def form(output):
            return f'(niwa-session-replay {json.dumps(str(copy))} {json.dumps(str(output))} {page_bytes})'

        def isolate(command, build):
            compiled = build / 'compiled'
            (compiled / 'native').symlink_to(ROOT / 'native', target_is_directory=True)
            module = native_module(build, provenance['revision'], provenance['native-source-sha256'])
            if checkout() != provenance:
                raise ValueError('checkout changed during compilation')
            native = work / 'user/native' / module.name
            native.parent.mkdir(parents=True)
            shutil.copyfile(module, native)
            expected['native-sha256'] = sha256(module)
            # The GUI runner removes its build before returning the record.
            for key, name in LIBRARIES.items():
                path = compiled / f'{name}.elc'
                expected[key] = str(path)
                provenance[key + '-sha256'] = sha256(path)
            return ['bwrap', '--unshare-net', '--die-with-parent', '--ro-bind', '/', '/',
                    '--dev', '/dev', '--proc', '/proc', '--bind', str(build), str(build),
                    '--bind', str(work), str(work), '--setenv', 'HOME', str(work),
                    '--setenv', 'NIWA_REPLAY_NATIVE', str(native),
                    '--setenv', 'GSETTINGS_BACKEND', 'memory',
                    '--setenv', 'TMPDIR', str(work), '--setenv', 'PWD', str(work),
                    '--chdir', str(work), *command]

        load = os.getloadavg()
        start = time.clock_gettime(time.CLOCK_BOOTTIME) - time.monotonic()
        if batch:
            path = bench.compile_build(ROOT, work, DRIVER)
            output = work / 'raw.json'
            command = bench.emacs_command(path, DRIVER.stem, form(output))
            command.insert(1, '--batch')
            subprocess.run(isolate(command, work), check=True, timeout=7200)
            record = json.loads(output.read_text())
        else:
            record = bench.run_benchmark(ROOT, DRIVER, form, '(niwa-session-replay-probe)',
                                         wrap=isolate)
        validate(record, expected)
        gptel = Path(record['gptel']).resolve(strict=True)
        if gptel not in gptel_builds or gptel_builds[gptel] != sha256(gptel):
            raise ValueError('expected an unchanged checkout Eask gptel-request build')
        record.update(provenance)
        record['gptel-sha256'] = gptel_builds[gptel]
        record.update(load=[load, os.getloadavg()],
                      suspend_seconds=round(time.clock_gettime(time.CLOCK_BOOTTIME)
                                            - time.monotonic() - start, 3))
        print(json.dumps(record | {'metrics': bench.metrics(record)}, indent=2))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('snapshot', type=Path)
    parser.add_argument('--batch', action='store_true')
    parser.add_argument('--page-bytes', type=int, default=256 * 1024, help='0 for the unpaged control')
    args = parser.parse_args()
    replay(args.snapshot, args.batch, args.page_bytes)
