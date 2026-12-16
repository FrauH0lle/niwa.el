"""A stdlib-only connector with a file-backed fake receiver, for ERT."""

import json
from pathlib import Path
import sys


def emit(kind, **fields):
    print(json.dumps({"type": kind, **fields}), flush=True)


def record(path, message):
    with path.open("a", encoding="utf-8") as file:
        file.write(json.dumps(message) + "\n")


def posts(path):
    if path.exists():
        return {post["send_id"]: post for post in map(json.loads, path.read_text().splitlines())}
    return {}


def main():
    # Split the first frame across writes; stderr must not be interpreted as stdout.
    print('{"type":', end="", flush=True)
    print("recording connector stderr", file=sys.stderr, flush=True)
    print('"ready"}', flush=True)
    for line in sys.stdin:
        message = json.loads(line)
        kind = message["type"]
        if kind == "configure":
            root = Path(message["state_dir"])
            answers = message["values"].get("answers", {})
            hold = message["values"].get("hold", False)
            receiver = root / "posts.jsonl"
            if message.get("probe"):
                emit("configured", ok=True, account="fresh probe", can_read=True, can_post=True)
                return
            retry = message["values"].get("retry")
            attempted = root / "configured-once"
            if retry and not attempted.exists():
                attempted.touch()
                emit("configured", ok=False, retryable=True, retry_in=1, error="Temporary refusal")
                if retry == "exit":
                    return
            emit("configured", ok=True, account="recording", can_read=True, can_post=True,
                 **message["values"].get("capabilities", {}))
            for event in message["values"].get("events", []):
                emit("event", **event)
        record(root / "input.jsonl", message)
        if kind == "fixture_event":
            emit("event", **message["event"])
        elif kind == "fetch":
            key = "event_id" if "event_id" in message else "thread_id"
            answer = answers.get(message[key])
            pending = {"request_id": message["request_id"], key: message[key]}
            pending.update({"body": answer} if answer is not None else {"reason": "PRIVATE failure"})
            if not hold:
                emit("fetch_result", **pending)
        elif kind == "fixture_release":
            emit("fetch_result", **pending)
        elif kind in ("send", "status"):
            send_id = message["send_id"]
            prior = posts(receiver).get(send_id)
            if prior and prior["thread_id"] != "crash-unconfirmed":
                emit("send_result", send_id=send_id, state="sent", remote_id=send_id)
            elif kind == "status":
                emit("send_result", send_id=send_id, state="unknown")
            else:
                thread = message["thread_id"]
                if thread == "crash-before":
                    return
                if thread in ("gone", "refuse"):
                    emit("send_result", send_id=send_id,
                         state="gone" if thread == "gone" else "not_sent",
                         error="Thread is locked" if thread == "refuse" else None)
                    continue
                record(receiver, message)
                if thread in ("crash-after", "crash-unconfirmed"):
                    return
                emit("send_result", send_id=send_id, state="sent", remote_id=send_id)


if __name__ == "__main__":
    main()
