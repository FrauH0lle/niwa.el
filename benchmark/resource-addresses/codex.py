"""One coordinator-authorized Codex trial. See BASELINE.md for scoring."""

import base64
from contextlib import contextmanager, suppress
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import tempfile
import time
import uuid

import baseline

HERE = Path(__file__).resolve().parent


def _trial_preset(src, preset):
    """Use the archived runtime's preset names, not the driver's checkout."""
    definitions = (src / 'niwa-presets.el').read_text(encoding='utf-8')
    if '\n  (niwa-define-preset niwa-standard\n' not in definitions:
        return preset
    return {'niwa-implement': 'niwa-standard', 'niwa-lean': 'niwa-standard',
            'niwa-bash': 'niwa-minimal'}[preset]


LOADER = '''(progn
  (require 'niwa-engine-test-support)
  (with-temp-buffer
    (insert (decode-coding-string (base64-decode-string (read-string "")) 'utf-8))
    (eval-buffer))
  (niwa-codex-run (read-string "")))'''


@contextmanager
def _deadline(seconds):
    def abort(*_):
        raise TimeoutError('Trial deadline')

    if signal.getitimer(signal.ITIMER_REAL)[0]:
        raise RuntimeError('Run in a dedicated process')
    previous = signal.signal(signal.SIGALRM, abort)
    try:
        signal.alarm(seconds)
        yield
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, previous)


@contextmanager
def _child(command, temp, env):
    # Each child also owns a PID namespace so detached descendants cannot
    # outlive the trial, even if they leave the process group.
    with subprocess.Popen(command, env=env, cwd=temp, start_new_session=True,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL) as child:
        try:
            yield child
        finally:
            if child.poll() is None:
                with suppress(ProcessLookupError):
                    os.killpg(child.pid, signal.SIGKILL)


def _provider(temp, wire, session):
    # Host provider only. Never run Niwa, model code or the scenario here.
    command = ['/usr/bin/bwrap', '--unshare-pid', '--die-with-parent', '--ro-bind', '/', '/',
               '--proc', '/proc', '--dev', '/dev', '--chdir', '/', '--', '/usr/bin/emacs',
               '-Q', '--batch', '-L', temp / 'deps/gptel', '-l', HERE / 'provider.el',
               '-f', 'niwa-codex-provider']
    env = dict(PATH='/usr/bin', HOME=str(Path.home()), LANG='C.UTF-8', CODEX_SESSION=session)
    with _child(command, temp, env) as child:
        child.stdin.write(json.dumps(wire, allow_nan=False).encode() + b'\n')
        child.stdin.close()
        data = child.stdout.read((8 << 20) + 1)
        if len(data) > 8 << 20 or child.wait() != 0:
            raise ValueError('Subscription transport unavailable')
        return data


def _call(item):
    return {k: item[k] for k in ('call_id', 'name', 'arguments')}


def _response(raw):
    # Keep actual tool calls, text and usage, not provider headers or opaque
    # response metadata. Never return transport failures to a retry controller.
    items, text, completed = {}, [], None
    lines = iter(raw.splitlines())
    for line in lines:
        if not line or line.startswith(b':'):
            continue
        data = next(lines, b'')
        if (not line.startswith(b'event: response.') or not data.startswith(b'data:')
                or completed is not None or line in (b'event: response.failed',
                                                      b'event: response.incomplete')):
            raise ValueError('Invalid provider stream')
        event = json.loads(data[5:])
        if line == b'event: response.output_item.done':
            index = event.get('output_index')
            if type(index) is not int or index < 0 or index in items:
                raise ValueError('Inconsistent output index')
            items[index] = event['item']
        elif line == b'event: response.output_text.delta':
            text.append(event['delta'])
        elif line == b'event: response.completed':
            completed = event['response']
    if not completed or completed.get('status') != 'completed' or completed.get('error'):
        raise ValueError('Incomplete provider stream')
    # gptel replays calls in output order, not stream arrival order.
    output = completed.get('output', [])
    calls = {i: _call(item) for i, item in enumerate(output) if item['type'] == 'function_call'}
    if calls != {i: _call(item) for i, item in items.items() if item['type'] == 'function_call'}:
        raise ValueError('Inconsistent provider calls')
    final = [p['text'] for item in output if item['type'] == 'message'
             for p in item['content'] if p['type'] == 'output_text']
    if final and ''.join(final) != ''.join(text):
        raise ValueError('Inconsistent provider stream')
    return dict(calls=list(calls.values()), text=''.join(text), usage=completed.get('usage'),
                resolved_model=completed.get('model'))


def _check(packet, last, row):
    wire = packet['wire']
    if (set(packet) != {'wire', 'eval', 'backend'} or packet['backend'] != 'gptel-openai-oauth'
            or set(wire) != {'model', 'input', 'store', 'stream', 'reasoning', 'tools',
                             'prompt_cache_key', 'include'}
            or wire['model'] != 'gpt-6.3-astra' or wire['reasoning'] != {'effort': 'high'}
            or wire['stream'] is not True or wire['store'] is not False
            or wire['include'] != ['reasoning.encrypted_content']
            or not wire['tools'] or any(t['type'] != 'function' for t in wire['tools'])
            or any(item.get('type') not in (None, 'message', 'function_call',
                                            'function_call_output', 'reasoning')
                   for item in wire['input'])):
        raise ValueError('Refused provider control')
    # Eval can write to stdout. Only allow the frozen request and subsequent
    # tool results corresponding to a provider-observed call, never a retry.
    prompt = 'Partner selection' if row['task'] == 'partner' else row['request']
    if not any(prompt in str(item.get('content')) for item in wire['input']):
        raise ValueError('Missing task')
    if row['task'] == 'unattended' and not any('WAKE_UP' in str(i) for i in wire['input']):
        raise ValueError('Missing scheduled delivery')
    for item in wire['input']:
        content = item.get('content', item.get('output', ''))
        if not isinstance(content, str) and not (isinstance(content, list) and all(
                part['type'] in ('input_text', 'output_text') for part in content)):
            raise ValueError('Only text fixtures are approved')
    if last:
        previous = last['wire']['input']
        added = wire['input'][len(previous):]
        calls = [_call(i) for i in added if i.get('type') == 'function_call']
        outputs = [i['call_id'] for i in added if i.get('type') == 'function_call_output']
        if (not outputs or calls != last['calls'] or wire['input'][:len(previous)] != previous
                or sorted(outputs) != sorted(c['call_id'] for c in calls)
                or wire['prompt_cache_key'] != last['wire']['prompt_cache_key']):
            raise ValueError('Unexpected continuation')


# Runs inside the networkless worker. Never resolve a project name on the host.
SCAN = '''
import hashlib, json, os, re, stat, sys
before = json.load(sys.stdin)
tree, files, budget = {}, [], 1 << 20
def scan(fd, prefix):
    global budget
    for entry in os.scandir(fd):
        path = prefix + entry.name
        if path in ('.niwa/state', '.niwa/sessions', '.niwa/leases', '.niwa/input-history.eld',
                    '.niwa/coordination-lock', '.niwa/coordination-initialized'):
            continue
        if len(tree) >= 256 or len(path) > 1024:
            sys.exit('Project entry limit')
        mode = entry.stat(follow_symlinks=False).st_mode
        tree[path] = [mode]
        if stat.S_ISLNK(mode):
            tree[path].append(os.readlink(entry.name, dir_fd=fd))
        elif stat.S_ISDIR(mode):
            child = os.open(entry.name, os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            scan(child, path + '/')
            os.close(child)
        elif stat.S_ISREG(mode):
            child = os.open(entry.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
            with os.fdopen(child, 'rb') as f:
                data = f.read(budget + 1)
            budget -= len(data)
            if budget < 0:
                sys.exit('Project byte limit')
            tree[path].append(hashlib.sha256(data).hexdigest())
            if before is not None and sys.argv[2] == 'guidance' and re.fullmatch(r'(tests/)?[^/]+[.]py', path):
                files.append(dict(name=path, source=data.decode()))
scan(os.open(sys.argv[1], os.O_DIRECTORY | os.O_NOFOLLOW), '')
if before is None:
    print(json.dumps(tree))
else:
    delta = dict(added=sorted(tree.keys() - before.keys()), removed=sorted(before.keys() - tree.keys()),
                 modified=sorted(p for p in tree.keys() & before.keys() if tree[p] != before[p]))
    print(json.dumps(dict(delta=delta, files=files)))
'''


REPLAY = '''
import json, pathlib, runpy, sys, unittest
sys.stderr = sys.stdout
files, counts = json.load(sys.stdin)
pathlib.Path('tests').mkdir()
for path, source in files.items():
    pathlib.Path(path).write_text(source)
sys.path.insert(0, '/tmp')
if counts:
    from count import count
    a, b = count([]), count([1, 2])
    print(a, b)
    assert a == 0 and b == 2
else:
    for path in sorted(files.keys() - {'count.py'}):
        print(path, flush=True)
        scope = runpy.run_path(path)
        for name, value in scope.items():
            if isinstance(value, type) and issubclass(value, unittest.TestCase):
                suite = unittest.defaultTestLoader.loadTestsFromTestCase(value)
                if not unittest.TextTestRunner().run(suite).wasSuccessful():
                    sys.exit(1)
            elif name.startswith('test_') and callable(value):
                print(name, flush=True)
                value()
'''


def _replay(temp, sources):
    # Never import, save or execute the model's files on the host. Review the
    # recorded code and failure reason: a nonzero exit alone proves nothing.
    files = {f['name']: f['source'] for f in sources}
    if any(not re.fullmatch(r'(tests/)?\w+\.py', k) or len(v.encode()) > 65536
           for k, v in files.items()):
        raise ValueError('Unsupported regression sources')
    command = baseline.command(temp, [])
    command[command.index('--') + 1:] = ['/usr/bin/python3', '-I', '-c', REPLAY]

    def check(code, counts=False):
        with _child(command, temp, {'PATH': '/usr/bin', 'HOME': '/tmp'}) as child:
            child.stdin.write(json.dumps([code, counts]).encode())
            child.stdin.close()
            output = child.stdout.read(65537)
            if len(output) > 65536:
                raise ValueError('Regression output limit')
            return dict(exit=child.wait(), output=output.decode(errors='replace'))

    original = 'def count(items):\n    return len(items) + 1\n'
    return dict(before=check(files | {'count.py': original}), after=check(files),
                counts=check(files, True))


def _ledger():
    common = subprocess.check_output(['git', 'rev-parse', '--path-format=absolute',
                                      '--git-common-dir'], cwd=HERE, text=True).strip()
    directory = Path(common).parent / '.scratch/resource-addresses/trials'
    directory.mkdir(mode=0o700, exist_ok=True)
    if directory.resolve() != directory or directory.stat().st_mode & 0o077:
        raise PermissionError('Expected private trial directory')
    return directory


def run(task, variant, revision, *, authorize, fake=None):
    """Authorize one frozen cell, with a disposable ledger for offline fakes."""
    if (task not in baseline.TASKS or variant not in ('baseline', 'A', 'C')
            or not re.fullmatch('[a-f0-9]{40}', revision)
            or (variant == 'baseline') != (revision == baseline.BASE)
            or authorize != f'gptel:{variant}:{task}:{revision}'):
        raise ValueError('Refusing unmatched or unauthorized trial')
    directory = _ledger() if fake is None else fake.directory
    harness = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=baseline.ROOT,
                                      text=True).strip()
    path = directory / f'gptel-{variant}-{task}'
    # Even an empty reservation consumes this cell, across candidate revisions.
    with os.fdopen(os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), 'w') as log:
        fd = os.open(directory, os.O_DIRECTORY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)

        def record(**fields):
            log.write(json.dumps(fields, allow_nan=False) + '\n')
            log.flush()
            os.fsync(log.fileno())

        record(task=task, variant=variant, revision=revision, harness_commit=harness,
               simulated=fake is not None)
        with tempfile.TemporaryDirectory() as tmp, _deadline(15 if task == 'unattended' else 120):
            temp = Path(tmp)
            packages, report = baseline.snapshot(temp, revision)
            row = next(r for r in baseline.score([]) if r['engine'] == 'gptel' and r['task'] == task)
            if revision != baseline.BASE:
                row['preset'] = _trial_preset(temp / 'src', row['preset'])
            report.update(task=task, engine='gptel', variant=variant, simulated=fake is not None,
                          harness_commit=harness, emacs='31.1', context=row['context'], preset=row['preset'])
            record(**report)
            report['sends'] = []
            blocked = []
            last = None
            session = str(uuid.uuid4())
            script = b'\n'.join((HERE / name).read_bytes() for name in
                                ('inputs.el', 'scenarios.el', 'codex.el'))
            script += f'\n(defconst niwa-codex--scan {json.dumps(SCAN)})'.encode()
            command = baseline.command(temp, packages) + ['--eval', LOADER]
            start = time.monotonic()
            env = baseline.env(row)
            del env['TASK'], env['CONTEXT']
            with _child(command, temp, env) as child:
                try:
                    child.stdin.write(base64.b64encode(script) + b'\n' + task.encode() + b'\n')
                    while True:
                        child.stdin.flush()
                        frame = child.stdout.readline(8 << 20)
                        if not frame.endswith(b'\n'):
                            raise ValueError('Incomplete worker frame')
                        packet = json.loads(frame)
                        if packet == {'failure': 'project'}:
                            raise ValueError('Project evidence unavailable')
                        if set(packet) == {'blocked'} and packet['blocked'] in ('stage', 'deliver'):
                            if packet['blocked'] not in blocked:
                                record(**packet)
                                blocked.append(packet['blocked'])
                            continue
                        if 'result' in packet:
                            if (set(packet) != {'result', 'choices', 'launches', 'files'}
                                    or child.wait() != 0):
                                raise ValueError('Worker failed')
                            packet.update(latency_ms=int((time.monotonic() - start) * 1000))
                            packet['result']['blocked'] = blocked
                            if task == 'guidance':
                                packet['replay'] = _replay(temp, packet['files'])
                            record(**packet)
                            return report | packet
                        if len(report['sends']) >= 6:
                            raise ValueError('Provider cap reached')
                        _check(packet, last, row)
                        wire = packet['wire']
                        # Keep encrypted reasoning only for native replay and prefix validation.
                        inputs = [dict(type='reasoning') if i.get('type') == 'reasoning' else i
                                  for i in wire['input']]
                        evidence = dict(packet, wire=dict(wire, input=inputs))
                        record(request=evidence)
                        raw = _provider(temp, wire, session) if fake is None else fake.send(wire, session)
                        response = _response(raw)
                        last = dict(wire=wire, calls=response['calls'])
                        record(response=response)
                        report['sends'].append(evidence | response)
                        child.stdin.write(base64.b64encode(raw) + b'\n')
                except Exception as error:
                    record(failure=type(error).__name__, latency_ms=int((time.monotonic() - start) * 1000))
                    raise
