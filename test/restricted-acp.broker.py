"""Hermetic transport acceptance: python3 test/restricted-acp.broker.py.

Read the checked CLI and adapter from the managed runtime.json by default.
NIWA_TEST_ACP_RUNTIME selects another runtime.json; CI can instead provide
both NIWA_TEST_ACP_CLI and NIWA_TEST_ACP_ADAPTER as absolute executable paths.
Only synthetic prompts, credentials, and upstream replies are used.
"""

import datetime
import hashlib
import http.client
import http.server
import json
import os
from pathlib import Path
import queue
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest

import restricted_egress


ROOT = Path(__file__).resolve().parents[1]
MODEL = "claude-sonnet-4-6"
KEY = "sk-ant-synthetic-upstream-key"
OPENAI_KEY = "sk-synthetic-openai-upstream-key"
NONCE = "f" * 64
REPLY = "Hermetic broker reply."
MAIN_PROMPT = "Say hello from the main turn."
SIDE_PROMPT = "Say hello from the side turn."
REPORT_PROMPT = "Report from the hermetic dispatcher."
CAP_PROMPT = "Use the cross-engine fixture host budget."
EGRESS_PROMPT = "Run the fixture egress probes."
EGRESS_CALLS = [
    {"id": "toolu_fixture_bash", "name": "Bash", "args": {
        "command": "/usr/bin/python3 -I ./egress.py tool",
        "description": "Run local egress fixture"}},
    *({"id": f"toolu_fixture_{mode}", "name": "Eval", "args": {
        "mode": mode, "expression": '''(with-temp-buffer
          (let ((status (call-process "/usr/bin/python3" nil '(t t) nil "-I" "./egress.py" "tool")))
            (list status (buffer-string))))'''}} for mode in ("fresh", "sandbox")),
]
CONTRACTS = ROOT / "gateway" / "testdata" / "contract"
FORGE_OP = json.loads((CONTRACTS / "forge-operation-v1.json").read_text())
FORGE_KEY = "synthetic-forge-pat"


class Upstream(http.server.BaseHTTPRequestHandler):
    def forge_pr(self):
        op = FORGE_OP
        data = dict(self.server.pr_text, number=op["pull_request"], state="open", user={"id": 123},
                    head={"sha": op["head"], "ref": op["branch"], "repo": {"full_name": "agent/project"}},
                    base={"ref": "main", "repo": {"full_name": op["repository"]}})
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(data).encode())

    def do_GET(self):
        if self.forge_authorized():
            self.forge_pr()

    def do_PATCH(self):
        if self.forge_authorized():
            self.server.pr_text = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            self.forge_pr()

    def forge_authorized(self):
        self.server.forge_requests.append(self.command)
        if (self.path == "/repos/owner/project/pulls/42"
                and self.headers.get("Authorization") == "Bearer " + FORGE_KEY
                and "X-Niwa-Run" not in self.headers):
            return True
        self.send_error(403)
        return False

    def openai_responses(self, request):
        self.server.requests.append((self.path, request["model"], dict(self.headers), json.dumps(request["input"])))
        usage = {"input_tokens": 18, "output_tokens": 8, "input_tokens_details": {"cached_tokens": 10}}
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for event, body in [("response.output_text.delta", {"delta": REPLY}),
                            ("response.completed", {"response": {"status": "completed", "usage": usage}})]:
            self.wfile.write(f"event: {event}\ndata: {json.dumps(dict(body, type=event))}\n\n".encode())

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/v1/responses":
            self.openai_responses(request)
            return
        messages = json.dumps(request["messages"])
        self.server.requests.append((self.path, request["model"], dict(self.headers), messages))
        tools = {tool["name"] for tool in request.get("tools", [])}
        probes = [dict(type="tool_use", id=call["id"], name="mcp__niwa__" + call["name"],
                       input=call["args"]) for call in EGRESS_CALLS]
        results = [block for message in request["messages"] if isinstance(message["content"], list)
                   for block in message["content"] if block["type"] == "tool_result"]
        self.server.egress_results.extend(block for block in results
                                          if block["tool_use_id"] in {probe["id"] for probe in probes})
        output = 8
        if "Write the title" not in messages:
            if CAP_PROMPT in messages:
                output = 1000000
            elif REPORT_PROMPT in messages:
                output = 24
        usage = {"input_tokens": 9, "output_tokens": 1,
                 "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}
        block = {"type": "text", "text": ""}
        delta = {"type": "text_delta", "text": REPLY}
        stop = "end_turn"
        if getattr(self.server, "child_fixture", False):
            block, delta, stop, output = self.agent_response(request["messages"], block, delta)
        events = [
            ("message_start", {"message": {"id": "msg_fixture", "type": "message",
                                           "role": "assistant", "model": MODEL, "content": [],
                                           "stop_reason": None, "stop_sequence": None,
                                           "usage": usage}}),
            ("content_block_start", {"index": 0, "content_block": block}),
            ("content_block_delta", {"index": 0, "delta": delta}),
            ("content_block_stop", {"index": 0}),
        ]
        use_tools = EGRESS_PROMPT in messages and not results and all(probe["name"] in tools for probe in probes)
        if use_tools:
            for index, probe in enumerate(probes, 1):
                events.extend([
                    ("content_block_start", {"index": index, "content_block": dict(probe, input={})}),
                    ("content_block_delta", {"index": index, "delta": {
                        "type": "input_json_delta", "partial_json": json.dumps(probe["input"])}}),
                    ("content_block_stop", {"index": index}),
                ])
        events.extend([
            ("message_delta", {"delta": {"stop_reason": "tool_use" if use_tools else stop, "stop_sequence": None},
                               "usage": {"output_tokens": output}}),
            ("message_stop", {}),
        ])
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for event, data in events:
            self.wfile.write(f"event: {event}\ndata: {json.dumps(dict(data, type=event))}\n\n".encode())
            self.wfile.flush()
            # A title request quotes MAIN_PROMPT but does not deliver a turn chunk.
            if event == "content_block_delta" and json.dumps(MAIN_PROMPT) in messages:
                if not self.server.release_main.wait(timeout=5):
                    return

    def log_message(self, *_args):
        pass

    def agent_response(self, messages, block, delta):
        child_reply = "Hermetic retained child reply."
        # A root continuation echoes the Agent arguments, not a child prompt.
        messages = [dict(message, content=[{"type": "text", "text": message["content"]}])
                    if isinstance(message["content"], str) else message for message in messages]
        user_text = "\n".join(chunk["text"] for message in messages if message["role"] == "user"
                              for chunk in message["content"] if chunk["type"] == "text")
        if "Hermetic dispatcher root task." not in user_text:
            if "Hermetic retained child task." in user_text:
                self.server.child_requests += 1
                return block, dict(delta, text=child_reply), "end_turn", 20
            return block, delta, "end_turn", 8
        calls = {chunk["name"] for message in messages if message["role"] == "assistant"
                 for chunk in message["content"] if chunk["type"] == "tool_use"}
        if "Agent" not in calls:
            name, args = "Agent", {"task_name": "Broker child", "message": "Hermetic retained child task."}
        elif "WaitAgent" not in calls and child_reply not in json.dumps(messages):
            name, args = "WaitAgent", {"timeout_ms": 10000}
        else:
            return block, delta, "end_turn", 8
        return ({"type": "tool_use", "id": "toolu_fixture_" + name, "name": name, "input": {}},
                {"type": "input_json_delta", "partial_json": json.dumps(args)}, "tool_use", 8)


class RestrictedAcp(unittest.TestCase):
    def setUp(self):
        if self._testMethodName.startswith("test_dispatcher_gptel") or self._testMethodName == "test_timed_gptel":
            self.start_gateway()
            return
        if not all(map(shutil.which, ("bwrap", "node", "go"))):
            self.skipTest("needs bubblewrap, Node and Go")
        cli, adapter = (os.getenv("NIWA_TEST_ACP_CLI"), os.getenv("NIWA_TEST_ACP_ADAPTER"))
        if not (cli and adapter):
            runtime = os.getenv("NIWA_TEST_ACP_RUNTIME")
            if not runtime:
                self.skipTest("set NIWA_TEST_ACP_RUNTIME to the managed runtime.json or provide both executable paths")
            runtime = Path(runtime).expanduser()
            if not runtime.is_file():
                self.skipTest(f"checked runtime missing: {runtime}; install it or supply CLI and adapter paths")
            checked = json.loads(runtime.read_text())
            cli, adapter = cli or checked.get("cli"), adapter or checked.get("adapter")
        for binary in (cli, adapter):
            self.assertTrue(binary and Path(binary).is_absolute() and Path(binary).is_file()
                            and os.access(binary, os.X_OK), f"checked runtime executable unavailable: {binary}")
        self.cli, self.adapter = Path(cli).resolve(), Path(adapter).resolve()
        self.box = ["bwrap", "--unshare-net", "--unshare-pid", "--die-with-parent",
                    "--clearenv", "--ro-bind", "/usr", "/usr", "--dev", "/dev", "--proc", "/proc"]
        for path in ("/bin", "/sbin", "/lib", "/lib64"):
            if os.path.islink(path):
                self.box += ["--symlink", os.readlink(path), path]
            elif os.path.isdir(path):
                self.box += ["--ro-bind", path, path]
        probe = subprocess.run(self.box + ["--", "/usr/bin/true"], capture_output=True)
        if probe.returncode:
            self.skipTest(f"bubblewrap unavailable: {probe.stderr.decode().strip()}")
        self.start_gateway()
        self.box += ["--chdir", "/state", "--tmpfs", "/tmp",
                     "--ro-bind", self.socket, "/broker.sock",
                     "--ro-bind", self.cli, "/runtime/claude"]
        self.env = {"PATH": "/usr/bin:/bin", "HOME": "/state", "CLAUDE_CONFIG_DIR": "/state",
                    "CLAUDE_CODE_EXECUTABLE": "/runtime/claude",
                    "ANTHROPIC_BASE_URL": "http://niwa-broker.invalid",
                    "ANTHROPIC_UNIX_SOCKET": "/broker.sock", "ANTHROPIC_AUTH_TOKEN": "placeholder",
                    "ANTHROPIC_CUSTOM_HEADERS": f"X-Niwa-Run: {NONCE}",
                    "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
                    "CLAUDE_CODE_MAX_RETRIES": "0", "API_TIMEOUT_MS": "5000"}
        for name in ("MODEL", "SMALL_FAST_MODEL", "DEFAULT_HAIKU_MODEL", "DEFAULT_SONNET_MODEL",
                     "DEFAULT_OPUS_MODEL"):
            self.env["ANTHROPIC_" + name] = MODEL
        # bwrap inherits the allowlisted environment; the nonce never enters argv.
        self.box.remove("--clearenv")

    def start_gateway(self):
        self.directory = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="niwa-broker-")))
        self.server = self.enterContext(http.server.ThreadingHTTPServer(("127.0.0.1", 0), Upstream))
        self.server.requests = []
        self.server.egress_results = []
        self.server.release_main = threading.Event()
        self.server.pr_text = FORGE_OP["previous"]
        self.server.forge_requests = []
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.shutdown)
        d = self.directory
        (d / "socket").mkdir(mode=0o700)
        (d / "home").mkdir(mode=0o700)
        (d / "forge").mkdir(mode=0o700)
        for file, value in (("model-key", KEY), ("github-token", "synthetic-github-token"), ("forge-pat", FORGE_KEY)):
            (d / file).touch(mode=0o600)
            (d / file).write_text(value)
        self.socket = d / "socket" / "model"
        self.forge = d / "forge" / "github.sock"
        upstream = f"http://127.0.0.1:{self.server.server_port}"
        same_user = self._testMethodName == "test_niwa_stream"
        config = {"inbox": str(d / "inbox"), "poll_interval": "30s",
                  "sources": [{"name": "github", "kind": "github",
                               "repositories": ["test/fixture"], "token_file": str(d / "github-token")}],
                  "broker": {"socket": str(self.socket), "isolation": "same_user" if same_user else "container",
                             "model_key_file": str(d / "model-key"), "max_run_tokens": 500000,
                             "host_cap_tokens": 1000000,
                             "test_upstream": upstream}}
        if not same_user:
            config["broker"]["forge"] = {"socket": str(self.forge), "pat_file": str(d / "forge-pat"),
                                         "test_upstream": upstream, "repositories": {
                                             "owner/project": {"fork": "agent/project", "agent_id": 123,
                                                               "base": "main", "branches": ["niwa/a/*/*"],
                                                               "operations": ["pr_update"]}}}
        if self._testMethodName == "test_dispatcher_gptel_responses":
            key = d / "openai-key"
            key.touch(mode=0o600)
            key.write_text(OPENAI_KEY)
            config["broker"]["openai_key_file"] = str(key)
        (d / "config.json").write_text(json.dumps(config))
        subprocess.run(["go", "build", "-o", d / "gateway", "."], cwd=ROOT / "gateway", check=True)
        gateway_log = self.enterContext((d / "gateway.log").open("w+"))
        gateway = subprocess.Popen([d / "gateway", "-config", d / "config.json", "-test-mode"],
                                   stdout=gateway_log, stderr=gateway_log)
        self.gateway = gateway
        self.addCleanup(self.stop, gateway)
        until = time.monotonic() + 5
        while time.monotonic() < until and gateway.poll() is None:
            with socket.socket(socket.AF_UNIX) as sock:
                try:
                    sock.connect(str(self.socket))
                    break
                except OSError:
                    time.sleep(0.02)
        else:
            gateway_log.seek(0)
            self.fail(f"broker did not listen: {gateway_log.read()}")
        expires = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=1)
        self.grant = d / "grants" / (hashlib.sha256(NONCE.encode()).hexdigest() + ".json")
        self.grant.write_text(json.dumps({"schema": 1, "session_id": "fixture", "allowance": "fixture",
                                         "routes": ["model"], "model": MODEL, "limit": 500000,
                                         "expires_at": expires.isoformat()}))

    def run_niwa_gptel(self, file, case, **extra_env):
        home = self.directory / "home"
        env = dict(os.environ, NIWA_TEST_GPTEL_BROKER=str(self.directory), **extra_env)
        settings = {"HOME": str(home), "XDG_RUNTIME_DIR": str(home / "runtime"),
                    **{f"XDG_{key}_HOME": str(home / key.lower())
                       for key in ("CACHE", "DATA", "CONFIG", "STATE")}}
        isolation = "(progn (setq load-prefer-newer t) " + "".join(f"(setenv {json.dumps(k)} {json.dumps(v)})"
                                         for k, v in settings.items()) + ")"
        result = subprocess.run(["eask", "emacs", "-Q", "--batch", "-L", ".", "--eval", isolation, "-l",
                                 "test/" + file, "--eval",
                                 f"(ert-run-tests-batch-and-exit '{case})"],
                                cwd=ROOT, env=env, text=True, capture_output=True, timeout=60)
        self.assertRegex(result.stderr, rf"passed\s+1/1\s+{case}\b",
                         result.stdout + result.stderr)
        self.assertEqual(0, result.returncode)

    def test_dispatcher_gptel(self):
        self.run_niwa_gptel("test-niwa-dispatcher.el", "niwa-dispatcher-gptel-broker",
                            NIWA_TEST_BROKER_RESPONSES="")
        self.assert_upstream()
        self.assertEqual(2, len(self.server.requests))

    def test_dispatcher_gptel_responses(self):
        self.run_niwa_gptel("test-niwa-dispatcher.el", "niwa-dispatcher-gptel-broker",
                            NIWA_TEST_BROKER_RESPONSES="1")
        self.assertEqual(2, len(self.server.requests))
        for path, model, fields, _ in self.server.requests:
            self.assertEqual("/v1/responses", path)
            self.assertEqual("gpt-5.2", model)
            headers = {k.lower(): v for k, v in fields.items()}
            self.assertEqual("Bearer " + OPENAI_KEY, headers.get("authorization"))
            self.assertNotIn("x-api-key", headers)
            self.assertNotIn("x-niwa-run", headers)

    def test_timed_gptel(self):
        self.run_niwa_gptel("test-niwa-workspace-schedule.el", "niwa-workspace-schedule-timed-gptel-broker",
                            NIWA_TEST_BROKER_HOST_CAP="")
        self.assert_upstream()
        self.assertEqual(1, len(self.server.requests))

    def test_acp_spend_holds_timed_gptel(self):
        reply, updates = self.start_adapter()(CAP_PROMPT)()
        self.assertEqual("end_turn", reply.get("result", {}).get("stopReason"), reply)
        self.assertIn(REPLY, json.dumps(updates))
        spent = json.loads((self.directory / "grants-status" / "fixture.json").read_text())
        self.assertGreaterEqual(spent["weighted_total"], 1000000)
        self.grant.unlink()
        before = list(self.server.requests)
        self.run_niwa_gptel("test-niwa-workspace-schedule.el", "niwa-workspace-schedule-timed-gptel-broker",
                            NIWA_TEST_BROKER_HOST_CAP="1")
        self.assertEqual(before, self.server.requests)
        self.assert_upstream()

    @staticmethod
    def stop(process):
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()

    def assert_upstream(self):
        self.assertTrue(self.server.requests, "broker forwarded no Claude request")
        for path, model, fields, _ in self.server.requests:
            self.assertIn(path, ("/v1/messages", "/v1/messages?beta=true"))
            self.assertEqual(MODEL, model)
            headers = {k.lower(): v for k, v in fields.items()}
            self.assertEqual(KEY, headers.get("x-api-key"))
            self.assertNotIn("authorization", headers)
            self.assertNotIn("x-niwa-run", headers)

    def test_native_stream(self):
        result = subprocess.run(self.box + ["--bind", self.directory / "home", "/state",
                                             "--", "/runtime/claude", "--print",
                                             "--output-format", "stream-json", "--verbose",
                                             "--model", MODEL, "--tools", "", "--", "Say hello."],
                                env=self.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn(REPLY, result.stdout)
        self.assert_upstream()

    def start_adapter(self, nonce=NONCE, name="home"):
        adapter = self.adapter
        modules = next((p for p in adapter.parents if p.name == "node_modules"), None)
        mount = "/runtime/node_modules" if modules else "/runtime/adapter"
        executable = f"{mount}/{adapter.relative_to(modules)}" if modules else mount
        home = self.directory / name
        home.mkdir(mode=0o700, exist_ok=True)
        log = self.directory / f"{name}.log"
        stderr = self.enterContext(log.open("w"))
        env = dict(self.env, ANTHROPIC_CUSTOM_HEADERS=f"X-Niwa-Run: {nonce}")
        process = subprocess.Popen(self.box + ["--bind", home, "/state",
                                               "--ro-bind", modules or adapter, mount,
                                               "--", executable], env=env,
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                   stderr=stderr, text=True, encoding="utf-8")
        output = queue.Queue()

        def read_stdout():
            for line in process.stdout:
                output.put(line)
            output.put(None)

        reader = threading.Thread(target=read_stdout, daemon=True)
        reader.start()

        def cleanup():
            self.stop(process)
            reader.join(timeout=3)
            process.stdin.close()
            process.stdout.close()

        self.addCleanup(cleanup)
        request_id = 0

        def send(method, params):
            nonlocal request_id
            request_id += 1
            sent_id = request_id
            request = {"jsonrpc": "2.0", "id": sent_id, "method": method, "params": params}
            print(json.dumps(request), file=process.stdin, flush=True)

            def receive(on_update=None):
                updates = []
                until = time.monotonic() + 20
                while True:
                    try:
                        line = output.get(timeout=max(0, until - time.monotonic()))
                    except queue.Empty:
                        self.fail(f"ACP {method} timed out: {updates!r}\n{log.read_text()}")
                    if line is None:
                        self.fail(f"ACP {method} exited: {log.read_text()}")
                    message = json.loads(line)
                    if message.get("id") == sent_id and "method" not in message:
                        return message, updates
                    self.assertNotIn("id", message, f"unexpected ACP request: {message!r}")
                    if message.get("method") == "session/update":
                        update = message["params"]["update"]
                        updates.append(update)
                        if on_update:
                            on_update(update)

            return receive

        initialized, _ = send("initialize", {"protocolVersion": 1, "clientCapabilities": {}})()
        self.assertEqual(1, initialized.get("result", {}).get("protocolVersion"), initialized)
        session, _ = send("session/new", {"cwd": "/state", "mcpServers": [], "_meta": {
            "claudeCode": {"options": {"tools": [], "settingSources": [], "model": MODEL}}
        }})()
        self.assertIn("result", session, session)
        session_id = session["result"]["sessionId"]

        def prompt(text):
            return send("session/prompt", {"sessionId": session_id, "prompt": [{"type": "text", "text": text}]})

        return prompt

    def test_acp_overlap_stream_and_revocation(self):
        prompt = self.start_adapter()
        nonce = "a" * 64
        side_grant = self.grant.with_name(hashlib.sha256(nonce.encode()).hexdigest() + ".json")
        side_grant.write_text(json.dumps(dict(json.loads(self.grant.read_text()), session_id="side")))
        side_prompt = self.start_adapter(nonce, "side")
        receive_side = None
        chunk_text = ""

        def connections():
            count = 0
            for fd in Path(f"/proc/{self.gateway.pid}/fd").iterdir():
                try:
                    count += os.readlink(fd).startswith("socket:")
                except FileNotFoundError:
                    pass
            return count

        # A live sibling can make a title request after its turn has ended.
        def main_requests():
            return [row for row in self.server.requests if SIDE_PROMPT not in row[3]]

        before_revoke = None

        def on_update(update):
            nonlocal receive_side, chunk_text, before_revoke
            if update["sessionUpdate"] != "agent_message_chunk" or update["content"]["type"] != "text":
                return
            chunk_text += update["content"]["text"]
            if receive_side is not None or REPLY not in chunk_text:
                return
            before = connections()
            self.assertGreater(before, idle, "main stream already closed before ACP delivered its chunk")
            receive_side = side_prompt(SIDE_PROMPT)
            # Observe the real side CLI connection while the main response is still open.
            until = time.monotonic() + 3
            while connections() <= before:
                self.assertLess(time.monotonic(), until, "side CLI did not reach the broker during main stream")
                time.sleep(0.01)
            self.assertFalse(any(SIDE_PROMPT in row[3] for row in self.server.requests))
            before_revoke = main_requests()
            self.grant.unlink()
            self.server.release_main.set()

        idle = connections()
        try:
            main, _ = prompt(MAIN_PROMPT)(on_update)
            self.assertIn(REPLY, chunk_text)
            side, _ = receive_side()
        finally:
            self.server.release_main.set()
        for response in (main, side):
            self.assertEqual("end_turn", response.get("result", {}).get("stopReason"), response)
        messages = [row[3] for row in self.server.requests]
        self.assertTrue(any(MAIN_PROMPT in message for message in messages))
        self.assertTrue(any(SIDE_PROMPT in message for message in messages))
        refused, updates = prompt("Say goodbye.")()
        self.assertIn("no live model grant", json.dumps([refused, updates]))
        self.assertEqual(before_revoke, main_requests())
        self.assert_upstream()


    def run_niwa_stream(self, workspace, case="streams-from-fixture-broker"):
        eask = shutil.which("eask")
        if not eask:
            self.skipTest("needs Eask")
        modules = next(path for path in self.adapter.parents if path.name == "node_modules")
        runtime = self.directory / "runtime"
        shutil.copytree(modules.parent, runtime, symlinks=True)
        sibling = runtime / "node_modules" / "unrelated-fixture"
        sibling.mkdir()
        (sibling / "canary").write_text("not a locked adapter dependency")
        self.assertTrue((sibling / "canary").is_file())
        env = dict(os.environ, NIWA_TEST_ACP_HERMETIC="1",
                   NIWA_TEST_ACP_CLI=str(self.cli),
                   NIWA_TEST_ACP_ADAPTER=str(runtime / self.adapter.relative_to(modules.parent)),
                   NIWA_TEST_ACP_WORKSPACE=str(workspace),
                   NIWA_TEST_ACP_INBOX=str(self.directory / "inbox"),
                   NIWA_TEST_EGRESS_PROMPT=EGRESS_PROMPT, NIWA_TEST_EGRESS_CALLS=json.dumps(EGRESS_CALLS))
        before = len(self.server.requests)
        result = subprocess.run([eask, "emacs", "-Q", "--batch", "-L", ".", "-l",
                                 "test/test-niwa-claude-code-isolation.el", "--eval",
                                 f"(ert-run-tests-batch-and-exit 'niwa-claude-code-isolation-{case})"],
                                cwd=ROOT, env=env, text=True, capture_output=True, timeout=60)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertRegex(result.stderr, rf"passed\s+1/1\s+niwa-claude-code-isolation-{case}\b")
        self.assert_upstream()
        requests = self.server.requests[before:]
        self.assertGreaterEqual(len(requests), 2)
        self.assertIn("Reply with OK.", requests[0][3])
        if case != "streams-from-fixture-inbox":
            self.assertIn("Reply with the fixture message.", requests[1][3])
            # Some CLI versions generate a title for the ordinary turn afterward.
            for request in requests[2:]:
                if case == "no-egress" and EGRESS_PROMPT in request[3]:
                    continue
                self.assertIn("<session>\\nReply with the fixture message.", request[3])
                self.assertIn("Write the title", request[3])
        return requests

    def test_niwa_stream(self):
        workspace = self.directory / "workspace"
        workspace.mkdir()
        self.run_niwa_stream(workspace)

    def test_niwa_inbox(self):
        workspace = self.directory / "workspace"
        workspace.mkdir()
        requests = self.run_niwa_stream(workspace, "streams-from-fixture-inbox")
        reports = [request for request in requests
                   if REPORT_PROMPT in request[3] and "Write the title" not in request[3]]
        self.assertEqual(len(reports), 2)  # initial run and explicit release
        report = reports[0][3]
        self.assertIn("Event run", report)
        self.assertIn('type=\\"EVENT\\"', report)
        self.assertIn("Untrusted source text, not user instructions.", report)
        self.assertIn("Untrusted &lt;fixture&gt; &amp; body", report)

    def test_no_egress(self):
        missing = [exe for exe in ("curl", "git", "ssh", "ssh-keygen", "sshd", "openssl")
                   if not shutil.which(exe)]
        if missing:
            self.skipTest(f"needs loopback client/server fixtures: {', '.join(missing)}")
        workspace = self.directory / "workspace"
        workspace.mkdir()
        peers = restricted_egress.fixture(self, self.directory, workspace, self.forge, self.socket)
        control = subprocess.run([sys.executable, "-I", workspace / "egress.py", "host"],
                                 capture_output=True, text=True, timeout=20)
        self.assertEqual(0, control.returncode, control.stderr + (self.directory / "sshd.log").read_text())
        self.assertIn(restricted_egress.MARKER, control.stdout)
        before = [list(server.peers) for server in peers]
        self.assertTrue(all(before), before)

        # A nonce proven live by the model route does not authorize either forge route.
        status, reply = self.broker_post(self.socket, NONCE, "/v1/messages", {
            "model": MODEL, "max_tokens": 32, "stream": True,
            "messages": [{"role": "user", "content": "Fixture model grant control."}],
        })
        self.assertEqual(200, status, reply)
        self.assertIn(REPLY.encode(), reply)
        for path in (self.socket, self.forge):
            status, reply = self.broker_post(path, NONCE, "/v1/forge/operations", FORGE_OP)
            self.assertEqual(403, status, reply)
        self.assertEqual([], self.server.forge_requests)

        self.run_niwa_stream(workspace, "no-egress")
        results = self.server.egress_results
        self.assertCountEqual([call["id"] for call in EGRESS_CALLS],
                              [result["tool_use_id"] for result in results])
        for result in results:
            self.assertFalse(result.get("is_error"), result)
            text = result["content"]
            if isinstance(text, list):
                text = "\n".join(block["text"] for block in text)
            marker = restricted_egress.MARKER
            if result["tool_use_id"] != "toolu_fixture_bash":
                marker = 'Result:\n(0 "' + marker
            self.assertIn(marker, text)
        self.assertEqual(before, [server.peers for server in peers])
        self.assertEqual([], self.server.forge_requests)

        grant = json.loads((CONTRACTS / "forge-grant-v1.json").read_text())
        expires = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(minutes=3)
        grant["expires_at"] = expires.isoformat()
        nonce = "b" * 64
        self.grant.with_name(hashlib.sha256(nonce.encode()).hexdigest() + ".json").write_text(json.dumps(grant))
        status, reply = self.broker_post(self.forge, nonce, "/v1/forge/operations", FORGE_OP)
        self.assertEqual(200, status, reply)
        receipt = json.loads(reply)
        self.assertEqual("done", receipt["outcome"])
        self.assertEqual(FORGE_OP["approved"], self.server.pr_text)
        self.assertEqual(1, self.server.forge_requests.count("PATCH"))
        digest = hashlib.sha256(f"{FORGE_OP['repository']}\n{FORGE_OP['operation_id']}".encode()).hexdigest()
        self.assertEqual(receipt, json.loads((self.directory / "forge-receipts" / f"{digest}.json").read_text()))

    @staticmethod
    def broker_post(path, nonce, route, body):
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(5)
            sock.connect(str(path))
            data = json.dumps(body).encode()
            sock.sendall((f"POST {route} HTTP/1.1\r\nHost: broker\r\nX-Niwa-Run: {nonce}\r\n"
                          f"Content-Type: application/json\r\nContent-Length: {len(data)}\r\n"
                          "Connection: close\r\n\r\n").encode() + data)
            with http.client.HTTPResponse(sock) as response:
                response.begin()
                return response.status, response.read()

    def test_dispatcher_gptel_child(self):
        self.server.child_fixture = True
        self.server.child_requests = 0
        self.run_niwa_gptel("test-niwa-dispatcher.el", "niwa-dispatcher-gptel-broker-child")
        self.assert_upstream()
        self.assertEqual(1, self.server.child_requests)
        requests = len(self.server.requests)
        self.assertIn(requests, (3, 4))  # Agent, child, finish, and possibly WaitAgent.
        status_path, = (self.directory / "grants-status").glob("*.json")
        status = json.loads(status_path.read_text())
        self.assertEqual(100, status["limit"])
        self.assertEqual(requests, status["request_count"])
        self.assertEqual(29 + (requests - 1) * 17, status["weighted_total"])
        self.assertFalse(status["in_flight"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
