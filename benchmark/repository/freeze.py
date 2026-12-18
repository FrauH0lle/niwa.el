"""Freeze a local source-only harness, including uncommitted runtime edits."""

import argparse
from hashlib import sha256
import json
from pathlib import Path
import shutil

from cases import ROOT, git


def digest(path):
    return sha256(path.read_bytes()).hexdigest()


def inventory(snapshot):
    files = {}
    for folder in ('src', 'frozen', 'elpa', 'support'):
        root = snapshot / folder
        for path in (root, *root.rglob('*')):
            if path.is_symlink():
                raise ValueError('Unexpected snapshot link')
            if path.is_file():
                files[str(path.relative_to(snapshot))] = digest(path)
    return files


def verify_snapshot(snapshot, expected):
    manifest = snapshot / 'manifest.json'
    if digest(manifest) != expected:
        raise ValueError('Snapshot manifest changed')
    meta = json.loads(manifest.read_text())
    if digest(Path('/usr/bin/emacs')) != meta['emacs_hash']:
        raise ValueError('Emacs changed')
    files = inventory(snapshot)
    if files != meta['files']:
        raise ValueError('Snapshot files changed')
    return {k: v for k, v in files.items() if k.startswith(('elpa/', 'frozen/'))}


def freeze(dest, gptel):
    dest.mkdir(mode=0o700)
    paths = [':(top,glob)niwa*.el', 'agents', 'skills', 'prompts', 'native', 'docs',
             'scripts/niwa*', 'Eask', 'test', 'AGENTS.md', 'CODING_STANDARDS.md']
    sources = {}
    for name in git('ls-files', '-co', '--exclude-standard', '-z', '--', *paths).decode().split('\0'):
        if not name or not (ROOT / name).is_file():
            continue
        support = name.startswith('test/') or name in ('Eask', 'AGENTS.md', 'CODING_STANDARDS.md')
        sources[('support/' if support else 'src/') + name] = ROOT / name
    for path in (ROOT / '.eask/31.1/elpa').glob('*/*.el'):
        if not path.parent.name.startswith('gptel-'):
            sources[f'elpa/{path.parent.name}/{path.name}'] = path
    for path in gptel.glob('gptel*.el'):
        sources['frozen/' + path.name] = path
    if 'frozen/gptel.el' not in sources or not any(k.startswith('elpa/') for k in sources):
        raise ValueError('Missing gptel or Eask dependency sources')
    for name, path in sources.items():
        if path.is_symlink() and not name.startswith('frozen/'):
            raise ValueError(f'Unexpected link: {name}')
        (dest / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(path, dest / name)
    files = inventory(dest)
    if files != {name: digest(path) for name, path in sources.items()}:
        raise ValueError('Source changed during capture')
    meta = dict(head=git('rev-parse', 'HEAD').decode().strip(), files=files,
                dirty=git('status', '--porcelain', '--', *paths).decode().splitlines(),
                emacs_hash=digest(Path('/usr/bin/emacs')))
    manifest = dest / 'manifest.json'
    manifest.write_text(json.dumps(meta, indent=2, sort_keys=True) + '\n')
    return digest(manifest)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('dest', type=Path)
    parser.add_argument('gptel', type=Path)
    args = parser.parse_args()
    print(freeze(args.dest, args.gptel))
