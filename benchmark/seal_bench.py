"""Measure transcript sealing against an unsealed control, compiled and offline.

Run from the checkout: python benchmark/seal_bench.py [--counts-only]
Each variant runs in its own batch Emacs over the same synthetic multibyte
transcript. Counts and sizes come from instrumented runs; timings from
separate uninstrumented runs in ABBA order, unless --counts-only.
"""

import argparse
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))
import graphical_bench as bench  # noqa: E402

DRIVER = ROOT / 'benchmark/niwa-session-seal-bench.el'
MIB = 1024 * 1024

LIMITS = """Synthetic: multibyte plain-text turns, one context edit per turn keeping the first
and latest turn, an OpenAI-shaped request, a local temporary session.
Not measured: tool rows, executions, child transcripts and their registry, mail,
the view and browser, any provider, TRAMP. File operations are local Emacs file
primitive calls, NOT remote round trips; counting those needs a real TRAMP host.
Peak RSS is per process and includes loading and building the transcript."""


def validate(runs):
    """Reject RUNS unless each variant took its path and sent the same requests."""
    requests = None
    for run in runs:
        sealed = run['variant'] == 'sealed'
        parts = run['checkpoints'][-1]['parts']
        if sealed and not (run['seals'] and parts):
            raise ValueError('no seal happened in the sealed variant')
        if not sealed and (run['seals'] or parts):
            raise ValueError('a seal happened in the control')
        sent = [(c['turn'], c['request-bytes'], c['request-sha256']) for c in run['checkpoints']]
        if requests not in (None, sent):
            raise ValueError('request bytes differ between runs')
        requests = sent


def self_check():
    """Show that `validate` rejects each way a comparison can be hollow."""
    def run(variant, seals, sha='a'):
        return {'variant': variant, 'seals': [{}] * seals,
                'checkpoints': [{'turn': 1, 'parts': seals, 'request-bytes': 1,
                                 'request-sha256': sha}]}
    validate([run('sealed', 1), run('control', 0)])
    for bad in ([run('sealed', 0), run('control', 0)],
                [run('sealed', 1), run('control', 1)],
                [run('sealed', 1), run('control', 0, 'b')]):
        try:
            validate(bad)
        except ValueError:
            continue
        raise AssertionError(f'accepted {bad}')


def child_env(build):
    """Isolate a run under BUILD, as the reused test helpers require."""
    roots = {f'XDG_{name}_HOME': str(build) for name in ('CACHE', 'CONFIG', 'DATA', 'STATE')}
    return dict(os.environ, HOME=str(build), TMPDIR=str(build), **roots)


def child(build, load_path, variant, counting, sizes, every, threshold):
    """Run one VARIANT in a fresh batch Emacs and return its record."""
    output = build / 'record.json'
    form = (f'(niwa-session-seal-bench {json.dumps(str(build / "compiled"))} '
            f'{json.dumps(str(ROOT / "test"))} "{variant}" {"t" if counting else "nil"} '
            f"'({' '.join(map(str, sizes))}) {every} {threshold} {json.dumps(str(output))})")
    return batch(build, load_path, DRIVER, form, output, variant)


def batch(build, load_path, driver, form, output, variant):
    """Run one isolated benchmark process and consume its JSON record."""
    command = bench.emacs_command(load_path, driver.stem,
                                  f'(let (print-length print-level) {form})')
    command[-1] = f'(let ((print-length 8) (print-level 4)) {command[-1]})'
    command.insert(1, '--batch')
    result = subprocess.run(command, cwd=build, capture_output=True, text=True, timeout=1800,
                            env=child_env(build))
    if result.returncode:
        raise SystemExit(f'{variant} run failed:\n{result.stderr[-4000:]}')
    record = json.loads(output.read_text())
    output.unlink()
    return record


def table(title, rows):
    print(f'\n{title}')
    widths = [max(len(str(row[i])) for row in rows) for i in range(len(rows[0]))]
    for row in rows:
        print('  '.join(str(value).rjust(width) for value, width in zip(row, widths)))


def report_counts(name, sealed, control):
    """Print the load-independent figures of one scenario."""
    pairs = list(zip(sealed['checkpoints'], control['checkpoints']))

    def compare(title, header, figure):
        table(f'## {name}: {title}; each as sealed, control', [
            ['turn', *(f'{h}-{v}' for h in header for v in ('s', 'c'))],
            *([s['turn'], *(value for pair in zip(figure(s), figure(c)) for value in pair)]
              for s, c in pairs)])

    compare('transcript and request (bytes)', ['tail', 'request', 'parts'],
            lambda c: [c['tail-bytes'], c['request-bytes'], c['parts']])
    compare('per save, median since the previous row',
            ['transcript-bytes', 'all-bytes', 'file-ops'],
            lambda c: [int(statistics.median(save[key] for save in c['saves']))
                       for key in ('transcript', 'total', 'file-ops')])
    compare('disk and metadata (bytes)', ['archive', 'manifest', 'sidecar', 'indexes'],
            lambda c: [c[k] for k in ('disk-bytes', 'manifest-bytes', 'sidecar-bytes',
                                      'index-bytes')])
    compare('residency (bytes)', ['gc-heap', 'buffer-text', 'rss', 'peak-rss'],
            lambda c: [c[k] for k in ('post-gc-heap', 'buffer-text', 'rss', 'peak-rss')])
    compare('sealed reads and repeated-request allocation',
            ['first-reads', 'steady-reads', 'conses', 'string-chars'],
            lambda c: [c['first-reads'], c['steady-reads'],
                       c['request-allocated'][0], c['request-allocated'][4]])
    table(f'## {name}: caches, sealed variant (bytes; decoded parts bounded at 8 MiB)',
          [['turn', 'decoded-parts', 'frame-prefix', 'frame-verified', 'frame-parts'],
           *([c['turn'], c['part-cache'], c['frame-prefix'], c['frame-verified'],
              c['frame-parts']] for c in sealed['checkpoints'])])
    table(f'## {name}: each seal',
          [['turn', 'tail-before', 'tail-after', 'transcript-bytes', 'all-bytes', 'file-ops',
            'conses', 'string-chars'],
           *([s['turn'], s['tail-before'], s['tail-after'], s['transcript'], s['total'],
              s['file-ops'], s['allocated'][0], s['allocated'][4]] for s in sealed['seals'])])
    print(f"skipped settled turns at the end of the sealed run: {sealed['skipped']}")


def report_timings(name, runs):
    """Print the timings of one scenario's ABBA RUNS."""
    def spread(values):
        return f'{statistics.median(values):.1f} [{min(values):.1f}, {max(values):.1f}]'

    print(f"\n## {name}: timings in ms, order {' '.join(r['variant'] for r in runs)}; "
          'median [min, max]')
    for index, first in enumerate(runs[0]['checkpoints']):
        for variant in ('sealed', 'control'):
            points = [r['checkpoints'][index] for r in runs if r['variant'] == variant]
            print(f"turn {first['turn']} {variant}: checkpoint "
                  f"{spread([s['ms'] for p in points for s in p['saves']])}; first request "
                  f"{spread([p['first-request-ms'] for p in points])}; repeated request "
                  f"{spread([p['request-ms'] for p in points])}")
    seals = [s['ms'] for r in runs if r['variant'] == 'sealed' for s in r['seals']]
    print(f'one seal: {spread(seals)}; n {len(seals)}')


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--counts-only', action='store_true', help='skip the timing runs')
    parser.add_argument('--turns', type=int, default=64)
    parser.add_argument('--turn-kib', type=int, default=128)
    parser.add_argument('--threshold-kib', type=int, default=512,
                        help='tail size that seals; niwa itself uses 512')
    parser.add_argument('--every', type=int, default=8, help='turns between measurements')
    parser.add_argument('--long-mib', type=int, default=4,
                        help='response size of the one long turn; 0 skips that scenario')
    args = parser.parse_args()
    self_check()
    small, threshold = 64 * 1024, args.threshold_kib * 1024
    scenarios = [('many turns', [args.turn_kib * 1024] * args.turns, args.every)]
    if args.long_mib:
        scenarios.append(('one long turn (turn 5)',
                          [small] * 4 + [args.long_mib * MIB] + [small] * 3, 1))
    with tempfile.TemporaryDirectory(prefix='niwa-seal-bench-') as directory:
        build = Path(directory)
        load_path = bench.compile_build(ROOT, build, DRIVER)
        revision = subprocess.check_output(['git', 'rev-parse', '--short', 'HEAD'],
                                           cwd=ROOT, text=True).strip()
        print(f'Sealing measurement; revision {revision} plus working changes; '
              f'threshold {args.threshold_kib} KiB\n{LIMITS}')
        for name, sizes, every in scenarios:
            sealed, control = (child(build, load_path, v, True, sizes, every, threshold)
                               for v in ('sealed', 'control'))
            validate([sealed, control])
            if not all(save['transcript'] for run in (sealed, control)
                       for c in run['checkpoints'] for save in c['saves']):
                raise ValueError('a save wrote no recognised transcript bytes')
            print(f"\nEmacs {sealed['emacs']}; {sealed['compiled-libraries']} niwa libraries "
                  f'loaded as .elc; {len(sizes)} turns')
            report_counts(name, sealed, control)
            if not args.counts_only:
                runs = [child(build, load_path, v, False, sizes, every, threshold)
                        for v in ('sealed', 'control', 'control', 'sealed')]
                validate([sealed, control, *runs])
                report_timings(name, runs)


if __name__ == '__main__':
    main()
