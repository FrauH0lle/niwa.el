"""Deterministic ACP peer for lifecycle tests, using the actual stdio transport."""

import json
import os
import signal
import sys
import subprocess
import time
import traceback
from pathlib import Path


def reply(request_id, result):
    print(json.dumps({"jsonrpc": "2.0", "id": request_id, "result": result}), flush=True)


def ask(method, params):
    """Send an agent->client request and return the client's response."""
    print(json.dumps({"jsonrpc": "2.0", "id": method, "method": method, "params": params}), flush=True)
    return json.loads(sys.stdin.readline())


def chunk(text, session=None, kind="agent_message_chunk"):
    session = session or session_id
    update = {"sessionUpdate": kind, "content": {"type": "text", "text": text}}
    if response_message_id:
        update["messageId"] = response_message_id
    print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {
        "sessionId": session, "update": update}}), flush=True)


def announce(tool_id):
    # The Claude adapter announces each tool use on stdout, after the text
    # streamed before it; the CLI calls the tool on the MCP bridge.
    print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {
        "sessionId": session_id, "update": {"sessionUpdate": "tool_call",
                                            "toolCallId": tool_id}}}), flush=True)


def live_batches(prefix):
    """Yield the tool batches a test scripts while the prompt runs.

    PREFIX-N-ready asks for step N, a JSON file PREFIX-N: a "thought" or "text"
    to stream, raw "updates", the "tools" to call, or "end" to finish the prompt,
    as "cancelled" if so.
    """
    global live_step, prompt_response
    while True:
        live_step += 1
        step = Path("%s-%d" % (prefix, live_step))
        Path("%s-ready" % step).touch()
        deadline = time.monotonic() + 30
        while not step.exists():
            if time.monotonic() >= deadline:
                raise TimeoutError("Step %s unavailable" % step)
            time.sleep(0.001)
        script = json.loads(step.read_text(encoding="utf-8"))
        if "thought" in script:
            chunk(script["thought"], kind="agent_thought_chunk")
        if "text" in script:
            chunk(script["text"])
        for update in script.get("updates", []):
            print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": session_id, "update": update}}), flush=True)
        if "tools" in script:
            yield script["tools"]
        if "cancelled" in script:
            prompt_response = cancel_response
        if "end" in script:
            return


def terminal_result(reason):
    # The CLI's raw SDK result ends each query, after hook receipts and
    # before the prompt reply.
    print(json.dumps({"jsonrpc": "2.0", "method": "_claude/sdkMessage", "params": {
        "sessionId": session_id, "message": {"type": "result", "subtype": "success",
                                             "is_error": False, "terminal_reason": reason}}}), flush=True)


def compact():
    for update in compaction_events:
        print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": session_id, "update": update}}), flush=True)


def reply_marker(prefix, stage):
    with open(prefix + "-" + stage, "w", encoding="utf-8") as marker:
        marker.write(stage)


def await_reply_release(prefix, timeout=10):
    """Let Emacs enter the pending reply before closing its real peer."""
    reply_marker(prefix, "entered")
    deadline = time.monotonic() + timeout
    while not os.path.exists(prefix + "-release"):
        if time.monotonic() >= deadline:
            raise TimeoutError("Reply release marker unavailable")
        time.sleep(0.001)


session_id = "fixture-session"
pending = None
mcp_servers = []
hook_command = None
pre_tool_hook = False
prompt_response = {"stopReason": "end_turn"}
cancel_response = {"stopReason": "cancelled"}
sdk_while_waiting = []
response_text = None
response_message_id = None
echo_all_text = False
tool_batches = []
live_steps = None
live_step = 0
hook_acknowledgement = True
after_hook_tool = None
prompt_acknowledgement = True
prompt_receipt_release = None
prompt_receipt_marker = None
compact_before_batch = None
compact_acknowledgement = True
crash_after_tool = False
drop_bridge = False
reply_barrier = None
late_announcement = False
terminal_reasons = False
hook_timeout = None
suppress_response_on_stop = False
expected_image = None
compaction_events = []
compaction_before_batch = None
client_compaction = False
sdk_before_batches = []
sdk_after_batches = []
continuation_prompts = []
prompt_number = 0
refresh_attempts = 0
stalls = 0
cancel_error = False
session_info = {}
config_behavior = None
applied = {}
inspection = None
history_root = os.getenv("NIWA_ACP_TEST_HISTORY")


def wait_gate(name):
    gate = os.getenv(name)
    if gate:
        Path(gate + ".ready").touch()
        while not Path(gate).exists():
            time.sleep(0.01)


def sdk_messages(batches, index):
    if index < len(batches):
        for message in batches[index]:
            print(json.dumps({"jsonrpc": "2.0", "method": "_claude/sdkMessage", "params": {
                "sessionId": session_id, "message": message}}), flush=True)


for line in sys.stdin:
    message = json.loads(line)
    request_id = message.get("id")
    try:
        method = message.get("method")
        params = message.get("params", {})
        if trace := os.getenv("NIWA_ACP_TEST_TRACE"):
            with open(trace, "a", encoding="utf-8") as log:
                log.write(json.dumps(message) + "\n")
        auth_failure = os.getenv("NIWA_ACP_TEST_AUTH_FAILURE")
        if method == auth_failure:
            print(json.dumps({"jsonrpc": "2.0", "id": request_id,
                              "error": {"code": -32000, "message": "Fixture auth required"}}), flush=True)
            continue
        if method == "initialize":
            client_compaction = isinstance(params.get("clientCapabilities", {}).get("session", {}).get("compaction"), dict)
            capabilities = {"resume": {}}
            if history_root:
                capabilities.update({"fork": {}, "delete": {}})
            capabilities.pop(os.getenv("NIWA_ACP_TEST_MISSING_CAP"), None)
            reply(request_id, {"protocolVersion": 1, "agentInfo": {"name": "fixture-agent"},
                "authMethods": [{"id": "sso", "name": "Browser sign-in"}, {"id": "backup"}],
                "agentCapabilities": {
                "loadSession": True, "promptCapabilities": {"image": not os.getenv("NIWA_ACP_TEST_NO_IMAGES")},
                "sessionCapabilities": capabilities}})
        elif method == "session/fork":
            source = Path(history_root, params["sessionId"] + ".json")
            fork_id = os.getenv("NIWA_ACP_TEST_FORK_ID", "fixture-fork")
            if fork_id and fork_id != params["sessionId"]:
                Path(history_root, fork_id + ".json").write_bytes(source.read_bytes())
            wait_gate("NIWA_ACP_TEST_FORK_GATE")
            reply(request_id, {"sessionId": fork_id})
        elif method == "session/delete":
            if Path(history_root, "delete-fails").exists():
                print(json.dumps({"jsonrpc": "2.0", "id": request_id,
                                  "error": {"code": -32603, "message": "Fixture deletion failed"}}), flush=True)
                continue
            Path(history_root, params["sessionId"] + ".json").unlink(missing_ok=True)
            reply(request_id, {})
        elif method in ("session/new", "session/resume", "session/load"):
            session_id = params.get("_meta", {}).get("fixtureSessionId", "fixture-session")
            if history_root and params.get("sessionId"):
                session_id = params["sessionId"]
            if params.get("sessionId", session_id) != session_id:
                print(json.dumps({"jsonrpc": "2.0", "id": request_id,
                                  "error": {"code": -32603, "message": "Missing history"}}), flush=True)
            else:
                # Real adapters log routine startup progress on stderr.
                print("[session/create] sessionId=%s phase=register" % session_id, file=sys.stderr, flush=True)
                mcp_servers = params.get("mcpServers", [])
                hook_command = params.get("_meta", {}).get("hookCommand")
                pre_tool_hook = params.get("_meta", {}).get("preToolHook", False)
                prompt_response = params.get("_meta", {}).get("promptResponse", {"stopReason": "end_turn"})
                cancel_response = params.get("_meta", {}).get("cancelResponse", {"stopReason": "cancelled"})
                sdk_while_waiting = params.get("_meta", {}).get("sdkWhileWaiting", [])
                response_text = params.get("_meta", {}).get("responseText")
                response_message_id = params.get("_meta", {}).get("responseMessageId")
                echo_all_text = params.get("_meta", {}).get("echoAllText", False)
                tool_batches = params.get("_meta", {}).get("toolBatches", [])
                # A path prefix: the test scripts each step while the prompt runs.
                live_steps = params.get("_meta", {}).get("liveSteps")
                roster_log = params.get("_meta", {}).get("rosterLog")
                sdk_before_batches = params.get("_meta", {}).get("sdkBeforeBatches", [])
                sdk_after_batches = params.get("_meta", {}).get("sdkAfterBatches", [])
                continuation_prompts = params.get("_meta", {}).get("continuationPrompts", [])
                hook_acknowledgement = params.get("_meta", {}).get("hookAcknowledgement", True)
                after_hook_tool = params.get("_meta", {}).get("afterHookTool")
                crash_after_tool = params.get("_meta", {}).get("crashAfterTool", False)
                # The CLI loses only its MCP server after sending a call; the
                # prompt still ends with the CLI's own outcome.
                drop_bridge = params.get("_meta", {}).get("dropBridge", False)
                reply_barrier = params.get("_meta", {}).get("replyBarrier")
                # A native hook killed at its timeout: no reply, no receipt.
                hook_timeout = params.get("_meta", {}).get("hookTimeout")
                suppress_response_on_stop = params.get("_meta", {}).get("suppressResponseOnStop", False)
                expected_image = params.get("_meta", {}).get("expectedImage")
                compact_before_batch = params.get("_meta", {}).get("compactBeforeBatch")
                compact_acknowledgement = params.get("_meta", {}).get("compactAcknowledgement", hook_acknowledgement)
                prompt_acknowledgement = params.get("_meta", {}).get("promptAcknowledgement", True)
                prompt_receipt_release = params.get("_meta", {}).get("promptReceiptRelease")
                prompt_receipt_marker = params.get("_meta", {}).get("promptReceiptMarker")
                compaction_events = params.get("_meta", {}).get("compactionEvents", [])
                compaction_before_batch = params.get("_meta", {}).get("compactionBeforeBatch")
                late_announcement = params.get("_meta", {}).get("lateAnnouncement", False)
                terminal_reasons = params.get("_meta", {}).get("terminalReasons", False)
                if compaction_events and not client_compaction:
                    print(json.dumps({"jsonrpc": "2.0", "id": request_id,
                                      "error": {"code": -32603, "message": "Compaction capability was not advertised"}}), flush=True)
                    continue
                session_info = params.get("_meta", {}).get("sessionInfo", {})
                config_behavior = params.get("_meta", {}).get("configBehavior")
                inspection = params.get("_meta", {}).get("inspection")
                def advertise():
                    commands = [] if inspection.get("missing") else [{"name": "usage", "description": "Subscription usage"}]
                    print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {
                        "sessionId": session_id, "update": {
                            "sessionUpdate": "available_commands_update", "availableCommands": commands}}}), flush=True)
                if inspection and inspection.get("advertise") == "before":
                    advertise()
                if params.get("_meta", {}).get("replayOnLoad"):
                    assert method == "session/load" and compaction_events
                    compact()
                    compaction_events = []
                reply(request_id, {**session_info, "sessionId": session_id})
                if inspection and inspection.get("advertise") == "after":
                    time.sleep(0.02)
                    advertise()
        elif method == "session/set_config_option":
            option = next(row for row in session_info["configOptions"] if row["id"] == params["configId"])
            assert params["value"] in [row["value"] for row in option["options"]]
            if config_behavior == "wait":
                continue
            if config_behavior == "error":
                print(json.dumps({"jsonrpc": "2.0", "id": request_id,
                                  "error": {"code": -32602, "message": "Fixture config rejected"}}), flush=True)
                continue
            if config_behavior != "mismatch":
                option["currentValue"] = params["value"]
                applied[params["configId"]] = params["value"]
            reply(request_id, session_info)
        elif method == "session/prompt":
            if not prompt_number:
                wait_gate("NIWA_ACP_TEST_FIRST_PROMPT_GATE")
            texts = [part["text"] for part in params["prompt"] if part["type"] == "text"]
            # Fixture commands exercise authored input, not a leading delivery.
            prompt = next((text for text in texts if not text.startswith("<!-- niwa-delivery:")), "")
            history_response = None
            if history_root:
                history_path = Path(history_root, session_id + ".json")
                history = json.loads(history_path.read_text())
                history.append(prompt)
                history_path.write_text(json.dumps(history))
                command = prompt.partition("\n\n<!-- niwa-delivery:")[0].strip()
                if command == "wait":
                    pending = request_id
                    continue
                if command == "crash":
                    os._exit(7)
                if command == "fail":
                    print(json.dumps({"jsonrpc": "2.0", "id": request_id,
                                      "error": {"code": -32603, "message": "Fixture prompt failed"}}), flush=True)
                    continue
                if not tool_batches and not compaction_events and response_text is None:
                    history_response = "History: " + " | ".join(history)
            if inspection:
                with open(inspection["promptLog"], "a", encoding="utf-8") as log:
                    log.write(json.dumps(params) + "\n")
                assert not mcp_servers
                assert params["prompt"] == [{"type": "text", "text": "/usage"}]
                if inspection.get("wait"):
                    pending = request_id
                    continue
            if prompt_number:
                script = continuation_prompts[prompt_number - 1] if prompt_number <= len(continuation_prompts) else {}
                tool_batches = script.get("toolBatches", [])
                sdk_before_batches = script.get("sdkBeforeBatches", [])
                sdk_after_batches = script.get("sdkAfterBatches", [])
                compact_before_batch = script.get("compactBeforeBatch")
                compaction_before_batch = None
                compaction_events = []
                prompt_acknowledgement = script.get("promptAcknowledgement", True)
                prompt_response = script.get("promptResponse", {"stopReason": "end_turn"})
                response_text = script.get("responseText", "continued after full context")
            prompt_number += 1
            if live_steps:
                tool_batches = live_batches(live_steps)
            if prompt == "buffered-after-response":
                terminal = {"jsonrpc": "2.0", "id": request_id, "result": {"stopReason": "end_turn"}}
                stale = {"jsonrpc": "2.0", "method": "session/update", "params": {
                    "sessionId": session_id, "update": {"sessionUpdate": "usage_update", "size": 999}}}
                # One complete stale frame, another waiting for its final newline.
                print(json.dumps(terminal), json.dumps(stale), json.dumps(stale),
                      sep="\n", end="", flush=True)
                continue
            if prompt == "finish-buffered-line":
                print(flush=True)
            if compaction_before_batch is None:
                compact()
            if prompt_acknowledgement:
                receipt = {"jsonrpc": "2.0", "method": "_claude/sdkMessage", "params": {
                    "sessionId": session_id, "message": {
                        "type": "user", "uuid": "fixture-user", "parent_tool_use_id": None,
                        "message": {"role": "user", "content": [
                            {"type": "image", "source": {"type": "base64", "data": block["data"],
                                                            "media_type": block["mimeType"]}}
                            if block["type"] == "image" else block for block in params["prompt"]]}}}}
                if prompt_acknowledgement == "foreign":
                    receipt["params"]["sessionId"] = "another-session"
                elif prompt_acknowledgement == "mismatch":
                    receipt["params"]["message"]["message"]["content"] = [{"type": "text", "text": "truncated"}]
                elif prompt_acknowledgement == "authored-mismatch":
                    for block in reversed(receipt["params"]["message"]["message"]["content"]):
                        if block["type"] == "text":
                            block["text"] = "corrupted authored steering"
                            break
                elif prompt_acknowledgement == "nested":
                    receipt["params"]["message"]["parent_tool_use_id"] = "nested-agent"
                elif prompt_acknowledgement == "image-resized":
                    # Claude Code resizes and may re-encode large images.
                    for block in receipt["params"]["message"]["message"]["content"]:
                        if block["type"] == "image":
                            block["source"]["data"] = "UkVTSVpFRA=="
                            block["source"]["media_type"] = "image/jpeg"
                elif prompt_acknowledgement == "image-missing":
                    content = receipt["params"]["message"]["message"]["content"]
                    receipt["params"]["message"]["message"]["content"] = [
                        block for block in content if block["type"] != "image"]
                elif prompt_acknowledgement == "image-one-missing":
                    content = receipt["params"]["message"]["message"]["content"]
                    index = max(i for i, block in enumerate(content) if block["type"] == "image")
                    del content[index]
                if prompt_acknowledgement != "late":
                    # Receipts and terminal replies are sent twice throughout:
                    # observation and settlement must be idempotent.
                    if prompt_acknowledgement == "split":
                        content = receipt["params"]["message"]["message"]["content"]
                        index = max(i for i, block in enumerate(content) if block["type"] == "text")
                        for group in (content[:index], content[index:]):
                            receipt["params"]["message"]["message"]["content"] = group
                            print(json.dumps(receipt), flush=True)
                    else:
                        print(json.dumps(receipt), flush=True)
                        print(json.dumps(receipt), flush=True)
            if history_response is not None:
                chunk(history_response)
                reply(request_id, {"stopReason": "end_turn"})
                continue
            if expected_image:
                images = [block for block in params["prompt"] if block["type"] == "image"]
                if images == [{"type": "image", "data": expected_image, "mimeType": "image/png"}]:
                    chunk("Image accepted")
                    reply(request_id, {"stopReason": "end_turn"})
                else:
                    print(json.dumps({"jsonrpc": "2.0", "id": request_id,
                                      "error": {"code": -32602, "message": "Image payload mismatch"}}), flush=True)
            elif prompt == "report-effort":
                chunk(applied.get("effort", "unset") + (" mode:" + applied["mode"] if "mode" in applied else ""))
                reply(request_id, {"stopReason": "end_turn"})
            elif prompt == "crash":
                print("fixture crash: native binary missing", file=sys.stderr, flush=True)
                sys.exit(7)
            elif prompt == "ask-permission":
                permission = ask("session/request_permission", {
                    "sessionId": session_id, "toolCall": {"toolCallId": "native-1"},
                    "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"}]})
                read = ask("fs/read_text_file", {"sessionId": session_id, "path": "/etc/hostname"})
                chunk(json.dumps({"permission": permission.get("result"), "fs": read.get("error")}))
                reply(request_id, {"stopReason": "end_turn"})
            elif prompt == "wait":
                pending = request_id
                sdk_messages([sdk_while_waiting], 0)
                chunk("waiting")
                if prompt_acknowledgement == "late":
                    # Written while the test keeps Emacs from reading, so the
                    # receipt races a tool call the test reads first.
                    assert prompt_receipt_release and prompt_receipt_marker
                    deadline = time.monotonic() + 10
                    while not os.path.exists(prompt_receipt_release):
                        if time.monotonic() >= deadline:
                            raise TimeoutError("Receipt release marker unavailable")
                        time.sleep(0.01)
                    print(json.dumps(receipt), flush=True)
                    with open(prompt_receipt_marker, "w", encoding="utf-8") as marker:
                        marker.write("written")
            elif prompt == "wait-silent":
                pending = request_id
            elif prompt in ("stall-once", "stall-after-tool", "stall-cancel-fails"):
                # One update, then silence until cancelled; stall-once recovers.
                stalls += 1
                cancel_error = prompt == "stall-cancel-fails"
                if prompt == "stall-once" and stalls > 1:
                    chunk("recovered")
                    reply(request_id, {"stopReason": "end_turn"})
                else:
                    if prompt == "stall-after-tool":
                        print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {
                            "sessionId": session_id, "update": {
                                "sessionUpdate": "tool_call", "toolCallId": "native-1"}}}), flush=True)
                    else:
                        chunk("stalling")
                    pending = request_id
            elif prompt == "stall-boundary":
                # Reasoning and text with a message id, then silence; the
                # retry stays silent for 1.5 s, then answers without an id.
                stalls += 1
                if stalls > 1:
                    time.sleep(1.5)
                    chunk("recovered")
                    reply(request_id, {"stopReason": "end_turn"})
                else:
                    for kind, text in (("agent_thought_chunk", "pondering"),
                                       ("agent_message_chunk", "stalling")):
                        print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {
                            "sessionId": session_id, "update": {
                                "sessionUpdate": kind, "messageId": "m-abandoned",
                                "content": {"type": "text", "text": text}}}}), flush=True)
                    pending = request_id
            elif prompt.startswith("periodic:"):
                # Updates every 0.3 s, then silence (commands) or an answer (text).
                stalls += 1
                if stalls > 1:
                    chunk("recovered")
                    reply(request_id, {"stopReason": "end_turn"})
                else:
                    for index in range(10):
                        time.sleep(0.3)
                        if prompt == "periodic:text":
                            chunk("more ")
                        else:
                            print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {
                                "sessionId": session_id, "update": {
                                    "sessionUpdate": "available_commands_update",
                                    "availableCommands": []}}}), flush=True)
                    if prompt == "periodic:text":
                        reply(request_id, {"stopReason": "end_turn"})
                    else:
                        pending = request_id
            elif prompt == "late":
                time.sleep(1.5)
                chunk("late")
                reply(request_id, {"stopReason": "end_turn"})
            elif prompt == "slow":
                for index in range(6):
                    time.sleep(0.3)
                    chunk("slow %d " % index)
                reply(request_id, {"stopReason": "end_turn"})
            elif prompt.startswith("refresh-race"):
                # The Claude CLI streams its refusal, then fails the prompt
                # while another process holds the credential refresh lock.
                refresh_attempts += 1
                if prompt == "refresh-race-after-tool":
                    print(json.dumps({"jsonrpc": "2.0", "method": "session/update", "params": {
                        "sessionId": session_id, "update": {
                            "sessionUpdate": "tool_call", "toolCallId": "native-1"}}}), flush=True)
                if refresh_attempts == 1 or prompt not in ("refresh-race", "refresh-race-wait"):
                    chunk("Failed to refresh OAuth token")
                    refusal = {"jsonrpc": "2.0", "id": request_id, "error": {
                        "code": -32603, "message": "Internal error: Failed to refresh OAuth token: "
                        "another Claude Code process is refreshing it or exited mid-refresh."}}
                    # A duplicated failure must not schedule another replay.
                    print(json.dumps(refusal), flush=True)
                    print(json.dumps(refusal), flush=True)
                elif prompt == "refresh-race-wait":
                    pending = request_id
                    chunk("retry waiting")
                else:
                    chunk("answer:attempt-%d" % refresh_attempts)
                    reply(request_id, {"stopReason": "end_turn"})
            elif tool_batches:
                config = mcp_servers[0]
                with subprocess.Popen([config["command"], *config["args"]],
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      text=True) as bridge:
                    def call(value):
                        bridge.stdin.write(json.dumps(value) + "\n")
                        bridge.stdin.flush()
                        return json.loads(bridge.stdout.readline())
                    call({"jsonrpc": "2.0", "id": 1, "method": "initialize"})
                    bridge.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
                    next_id = 2
                    if roster_log:
                        schemas = call({"jsonrpc": "2.0", "id": 0, "method": "tools/list"})
                        receipts = []
                    stopped = False
                    for batch_index, batch in enumerate(tool_batches):
                        sdk_messages(sdk_before_batches, batch_index)
                        if batch_index and not live_steps:
                            chunk("Continuing to the next batch.\n")
                        if compaction_before_batch == batch_index:
                            compact()
                        if compact_before_batch == batch_index and hook_command:
                            output = subprocess.run(hook_command, shell=True, check=True,
                                                    input=json.dumps({"hook_event_name": "SessionStart", "source": "compact"}),
                                                    capture_output=True, text=True, timeout=5)
                            if roster_log:
                                receipts.append({"compactContext": output.stdout})
                            if compact_acknowledgement:
                                receipt = {"jsonrpc": "2.0", "method": "_claude/sdkMessage", "params": {
                                    "sessionId": session_id, "message": {
                                        "type": "system", "subtype": "hook_response", "hook_event": "SessionStart",
                                        "outcome": "success", "exit_code": 0, "stdout": output.stdout}}}
                                print(json.dumps(receipt), flush=True)
                                print(json.dumps(receipt), flush=True)
                            # The real CLI continues after SessionStart(compact),
                            # even when this hook returns continue:false.
                        for tool in batch:
                            if hook_command and pre_tool_hook:
                                output = subprocess.run(hook_command, shell=True, check=True,
                                                        input=json.dumps({"hook_event_name": "PreToolUse",
                                                                          "tool_name": tool["name"]}),
                                                        capture_output=True, text=True, timeout=5)
                                decision = json.loads(output.stdout)
                                # The real CLI reports each command hook's stdout in a
                                # hook_response receipt before acting on it.
                                print(json.dumps({"jsonrpc": "2.0", "method": "_claude/sdkMessage", "params": {
                                    "sessionId": session_id, "message": {
                                        "type": "system", "subtype": "hook_response",
                                        "hook_event": "PreToolUse", "outcome": "success",
                                        "exit_code": 0, "stdout": output.stdout}}}), flush=True)
                                if decision.get("continue") is False:
                                    stopped = True
                                    break
                            request = {"jsonrpc": "2.0", "id": next_id, "method": "tools/call",
                                       "params": {"name": tool["name"], "arguments": tool["args"],
                                                  "_meta": {"claudecode/toolUseId": tool["id"]}}}
                            if drop_bridge:
                                bridge.stdin.write(json.dumps(request) + "\n")
                                bridge.stdin.flush()
                                if reply_barrier:
                                    await_reply_release(reply_barrier + "-tool")
                                else:
                                    time.sleep(0.2)
                                bridge.kill()
                                bridge.wait(timeout=5)
                                if reply_barrier:
                                    reply_marker(reply_barrier + "-tool", "closed")
                                stopped = True
                                break
                            if late_announcement:
                                # The bridge delivers the call while the text before
                                # it and its announcement are still in the adapter.
                                bridge.stdin.write(json.dumps(request) + "\n")
                                bridge.stdin.flush()
                                time.sleep(0.3)
                                chunk("Text streamed before " + tool["id"] + ".")
                                announce(tool["id"])
                                json.loads(bridge.stdout.readline())
                            else:
                                announce(tool["id"])
                                tool_reply = call(request)
                                if roster_log:
                                    receipts.append(tool_reply)
                            next_id += 1
                            if crash_after_tool:
                                sys.exit(7)
                        if stopped:
                            break
                        if roster_log:
                            with open(roster_log, "w", encoding="utf-8") as log:
                                json.dump([schemas["result"]["tools"], params["prompt"], receipts], log)
                        sdk_messages(sdk_after_batches, batch_index)
                        if hook_command and batch:
                            if hook_timeout or reply_barrier:
                                hook = subprocess.Popen(hook_command, shell=True, text=True,
                                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                                        stderr=subprocess.PIPE, start_new_session=True)
                                try:
                                    if reply_barrier:
                                        hook.stdin.write(json.dumps({"hook_event_name": "PostToolBatch"}))
                                        hook.stdin.close()
                                        hook.stdin = None
                                        prefix = reply_barrier + "-hook-" + str(batch_index + 1)
                                        await_reply_release(prefix)
                                    else:
                                        hook.communicate(json.dumps({"hook_event_name": "PostToolBatch"}),
                                                         timeout=hook_timeout)
                                except subprocess.TimeoutExpired:
                                    pass
                                finally:
                                    if hook.poll() is None:
                                        os.killpg(hook.pid, signal.SIGKILL)
                                    hook.communicate()
                                if reply_barrier:
                                    reply_marker(prefix, "closed")
                                # The CLI treats a failed hook as advisory and continues.
                                continue
                            output = subprocess.run(hook_command, shell=True, check=True,
                                                    input=json.dumps({"hook_event_name": "PostToolBatch"}),
                                                    capture_output=True, text=True, timeout=5)
                            # A model call racing the hook receipt; Claude makes
                            # none after the hook stops the turn.
                            if after_hook_tool and json.loads(output.stdout).get("continue") is not False:
                                announce("after-hook")
                                call({"jsonrpc": "2.0", "id": next_id, "method": "tools/call",
                                      "params": {"name": after_hook_tool["name"],
                                                 "arguments": after_hook_tool["args"],
                                                 "_meta": {"claudecode/toolUseId": "after-hook"}}})
                                next_id += 1
                                after_hook_tool = None
                            if hook_acknowledgement:
                                receipt = {"jsonrpc": "2.0", "method": "_claude/sdkMessage",
                                           "params": {"sessionId": session_id, "message": {
                                               "type": "system", "subtype": "hook_response",
                                               "hook_event": "PostToolBatch", "outcome": "success",
                                               "exit_code": 0, "stdout": output.stdout}}}
                                if hook_acknowledgement == "foreign":
                                    receipt["params"]["sessionId"] = "another-session"
                                elif hook_acknowledgement == "mismatch":
                                    receipt["params"]["message"]["stdout"] = json.dumps({
                                        "hookSpecificOutput": {"hookEventName": "PostToolBatch",
                                                               "additionalContext": "truncated"}})
                                elif hook_acknowledgement == "error":
                                    receipt["params"]["message"]["outcome"] = "error"
                                elif hook_acknowledgement == "malformed":
                                    receipt["params"]["message"]["stdout"] = "not JSON"
                                print(json.dumps(receipt), flush=True)
                                print(json.dumps(receipt), flush=True)
                            if json.loads(output.stdout).get("continue") is False:
                                stopped = True
                                break
                    bridge.stdin.close()
                    bridge.wait(timeout=5)
                if not live_steps and not (stopped and suppress_response_on_stop):
                    chunk(response_text or "workload complete")
                if terminal_reasons:
                    terminal_result("hook_stopped" if stopped else "completed")
                reply(request_id, prompt_response)
                reply(request_id, prompt_response)
            elif prompt.startswith(("read:", "read-stall:")):
                path = prompt.split(":", 1)[1]
                config = mcp_servers[0]
                with subprocess.Popen([config["command"], *config["args"]],
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      text=True) as bridge:
                    def send(value):
                        bridge.stdin.write(json.dumps(value) + "\n")
                        bridge.stdin.flush()
                    send({"jsonrpc": "2.0", "id": 1, "method": "initialize"})
                    json.loads(bridge.stdout.readline())
                    send({"jsonrpc": "2.0", "method": "notifications/initialized"})
                    send({"jsonrpc": "2.0", "id": 2, "method": "tools/call",
                          "params": {"name": "read", "arguments": {"file_path": path},
                                     "_meta": {"fixtureToolId": "fixture-read"}}})
                    result = json.loads(bridge.stdout.readline())["result"]
                    bridge.stdin.close()
                    bridge.wait(timeout=5)
                if prompt.startswith("read-stall:"):
                    # The tool ran unannounced; now the agent goes silent.
                    pending = request_id
                    continue
                elif hook_command:
                    hook_reply = subprocess.run(hook_command, shell=True, check=True,
                                                input=json.dumps({"hook_event_name": "PostToolBatch"}),
                                                capture_output=True, text=True, timeout=5)
                    decision = json.loads(hook_reply.stdout)
                    chunk(decision.get("stopReason", "unexpected continuation"))
                else:
                    chunk("read finished")
                reply(request_id, prompt_response)
                reply(request_id, prompt_response)
            else:
                chunk("foreign", "another-session")
                if response_text is None:
                    if echo_all_text:
                        prompt = "\n".join(texts)
                    chunk("answer:")
                    chunk(prompt)
                else:
                    chunk(response_text)
                if terminal_reasons:
                    terminal_result("completed")
                reply(request_id, prompt_response)
                reply(request_id, prompt_response)
        elif method == "session/cancel" and pending is not None:
            wait_gate("NIWA_ACP_TEST_CANCEL_GATE")
            if cancel_error:
                print(json.dumps({"jsonrpc": "2.0", "id": pending, "error": {
                    "code": -32603, "message": "Fixture prompt failed during cancellation"}}), flush=True)
            else:
                reply(pending, cancel_response)
            pending = None
    except Exception:
        # A scripting mistake reaches the test as this request's error,
        # naming the fixture line, instead of looking like a peer crash.
        traceback.print_exc()
        if request_id is not None:
            print(json.dumps({"jsonrpc": "2.0", "id": request_id, "error": {
                "code": -32603, "message": traceback.format_exc()}}), flush=True)
