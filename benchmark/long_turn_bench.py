"""Run the child save (A) or attached view (B) benchmark; --smoke for a short check."""

import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from seal_bench import ROOT, batch, bench, table  # noqa: E402

DRIVER = ROOT / 'benchmark/niwa-long-turn-bench.el'
MASTER = '2d392ba5dbb25e49014bf8d00b616c57a868e6f0'


def spread(samples, p95=True):
    if not samples:
        return '-'
    values = [bench.median(samples), max(samples)]
    if p95:
        values.insert(1, bench.quantile(samples, .95))
    return '/'.join(f'{v:.4f}' for v in values)


def saves(run, batches):
    on, off = run('on'), run('off')
    if not on['seals'] or off['seals'] or on['digest'] != off['digest']:
        raise ValueError('missing/unexpected in-turn seal or unequal logical transcripts')
    if max(off['tails']) < batches * 128 or not off['final-cut']:
        raise ValueError('short control tail or missing final seal')
    table(f'A: {batches} batches, ms (median/p95/max; pairs median/max), tail KiB after idle; '
          'files = parts + indexes; * no cut', [
        ['idle', 'save', 'seal', 'tail', 'cuts', 'files', 'end seal'],
        *([name, spread(r['saves']), spread(r['seals'], False), spread(r['tails'], False),
           len(r['seals']), r['files'], f"{r['settled']:.4f}" + ('' if r['final-cut'] else '*')]
          for name, r in [('on', on), ('off', off)])])


def views(run, steps):
    order = ['branch', 'master', 'master', 'branch']
    runs = [run(name) for name in order]
    rows = [['view', 'build', 'scroll', 'parent insert']]
    for view in ('root', 'child'):
        if len({r[view]['digest'] for r in runs}) != 1:
            raise ValueError(f'{view} scroll content differs')
        for name in order[:2]:
            a, b = [r[view] for v, r in zip(order, runs) if v == name]
            rows.append([view, name, *(spread(a[k] + b[k]) for k in ('scroll', 'insert'))])
    table(f'B: ABBA vs 2d392ba5; {steps} steps/run, ms median/p95/max (no paint/input queue)', rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('part', choices=['A', 'B'])
    parser.add_argument('--smoke', action='store_true')
    args = parser.parse_args()
    batches, steps = (8, 4) if args.smoke else (64, 80)
    with tempfile.TemporaryDirectory(prefix='niwa-long-turn-') as tmp:
        builds = {}
        for name in (['branch'] if args.part == 'A' else ['branch', 'master']):
            build = Path(tmp) / name
            build.mkdir()
            source = ROOT
            if name == 'master':
                source = build / 'source'
                source.mkdir()
                subprocess.run(['git', 'archive', MASTER, '-o', build / 'master.tar'],
                               cwd=ROOT, check=True)
                subprocess.run(['tar', 'xf', build / 'master.tar'], cwd=source, check=True)
                (source / '.eask').symlink_to(ROOT / '.eask')
            builds[name] = build, source, bench.compile_build(source, build, DRIVER)

        def run(variant):
            build, source, path = builds['master' if variant == 'master' else 'branch']
            output = build / 'record.json'
            form = (f'(niwa-long-turn-bench {json.dumps(str(source / "test"))} '
                    f"'{variant} {batches} {steps} {json.dumps(str(output))})")
            return batch(build, path, DRIVER, form, output, variant)

        if args.part == 'A':
            saves(run, batches)
        else:
            views(run, steps)


if __name__ == '__main__':
    main()
