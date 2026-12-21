"""JSON Lines runtime and durable event/send state for a forge connector."""

from collections import deque
from email.utils import parsedate_to_datetime
import fcntl
import hashlib
from heapq import heappop, heappush
from html.parser import HTMLParser
from http.client import HTTPException
import json
import os
from pathlib import Path
import queue
import re
import sys
import tempfile
import threading
import time
from urllib.error import URLError
from urllib.parse import urlsplit


MAX_LINE = 1024 * 1024
BODY_LIMIT = 4000
REVIEW_LIMIT = 32000
MARKER_START = "<!-- niwa-send:"
MARKED = re.compile(r"\n\n<!-- niwa-send:[a-f0-9]{64} -->\Z")
COMMENT_LINK = re.compile(r"(?:^|[\s([{<`'\"])(https://[^\s<>()\[\]`'\"#]+)?"
                          r"#(issuecomment-|discussion_r|note_)([1-9][0-9]{0,19})(?![\w-])", re.I)
OVERLAP = 120
OFFER_LIMIT = 100


class FetchError(Exception):
    def __init__(self, status, retry_at=0):
        super().__init__(f"Forge HTTP {status}")
        self.status = status
        self.retry_at = retry_at


NETWORK_ERRORS = (URLError, TimeoutError, ConnectionError, HTTPException)
POLL_ERRORS = (FetchError, ValueError, KeyError, TypeError) + NETWORK_ERRORS


def retry_deadline(headers, fallback, *, reset=None):
    retry = headers.get("Retry-After", "")
    reset = reset or headers.get("X-RateLimit-Reset") or headers.get("RateLimit-Reset")
    if retry.isdecimal():
        delay = int(retry)
    elif retry:
        try:
            delay = parsedate_to_datetime(retry).timestamp() - time.time()
        except (ValueError, TypeError, OverflowError):
            delay = fallback
    elif reset and str(reset).isdecimal():
        delay = int(reset) - time.time()
    else:
        delay = fallback
    return time.monotonic() + max(1, delay)


def defer(failures, key, error, *, base_delay=1):
    attempts = failures.get(key, (0, 0))[0] + 1
    failures[key] = (attempts, max(time.monotonic() + base_delay * backoff(attempts), getattr(error, "retry_at", 0)))


class Rejected(Exception):
    """The provider definitively rejected the write, or the target is gone."""

    def __init__(self, state="not_sent", error="The forge refused this reply"):
        self.state = state
        self.error = error


def thread_rejection(status):
    if status in (301, 308):
        return Rejected(error="Thread location changed; the connector did not follow the redirect")
    if status in (404, 410):
        return Rejected(error="The forge could not find or show this thread or its comments")
    return None


def marker(send_id):
    return MARKER_START + hashlib.sha256(send_id.encode()).hexdigest() + " -->"


class MentionLinks(HTMLParser):
    IGNORED = ("blockquote", "pre", "code")

    def __init__(self, host, css_class, login, *, require_user=False):
        super().__init__()
        self.host = host.lower()
        self.css_class = css_class
        self.login = login
        self.require_user = require_user
        self.ignored = []
        self.logins = set()
        self.user_ids = set()

    def handle_starttag(self, tag, attrs):
        if tag in self.IGNORED:
            self.ignored.append(tag)
        if self.ignored or tag != "a":
            return
        attrs = dict(attrs)
        if self.css_class not in (attrs.get("class") or "").split():
            return
        if self.require_user:
            user_id = attrs.get("data-user") or ""
            if user_id.isascii() and user_id.isdecimal():
                self.user_ids.add(int(user_id))
            return
        href = (attrs.get("href") or "").lower().removeprefix(self.host)
        if href.startswith("/") and self.login.fullmatch(href[1:]):
            self.logins.add(href[1:])

    def handle_endtag(self, tag):
        if self.ignored and tag == self.ignored[-1]:
            self.ignored.pop()


def current_facts(provider, event, sends_by_marker):
    facts = dict(event["facts"])
    body = facts["body"]
    if not provider.surfaces.get(facts["surface"]):
        return None
    trailer = MARKED.search(body) if facts["kind"] == "comment" else None
    entry = sends_by_marker.get(trailer[0][2:]) if trailer else None
    if (entry and entry.get("result", {}).get("state") not in ("not_sent", "gone")
            and (entry["thread"], entry["account"]) == (event["thread_id"], facts["author_id"])):
        return None
    facts["body"] = body[:BODY_LIMIT]
    if facts["surface"] == "pr":
        facts["review_thread"] = event["thread_id"]
    return facts


def reference_link(body, url, prefixes):
    thread = urlsplit(url)
    for link, prefix, number in COMMENT_LINK.findall(body):
        if prefix.lower() not in prefixes:
            continue
        if link:
            try:
                target = urlsplit(link)
            except ValueError:
                continue
            if (target.netloc.lower() != thread.netloc.lower()
                    or target.path.rstrip("/").lower() != thread.path.rstrip("/").lower()):
                continue
        return prefix.lower(), int(number)
    return None


def reference_facts(body, url):
    if isinstance(body, str) and body.strip() and url.startswith("https://"):
        return dict(referenced_comment_body=body[:2000], referenced_comment_url=url)
    return {}


def seen_at(entry):
    # Older ledgers stored just the timestamp.
    return entry if isinstance(entry, (tuple, list)) else (entry, None)


class State:
    def __init__(self, directory, source, now):
        self.directory = Path(directory)
        self.file = self.directory / "forge-v1.json"
        self.lock = (self.directory / "forge.lock").open("a")
        try:
            fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            if self.file.exists():
                self.data = json.loads(self.file.read_text(encoding="utf-8"))
                if self.data["source"] != source:
                    raise ValueError("Connector data belongs to a different source")
            else:
                self.data = dict(source=source, first=now, cursor=now, pending={}, seen={}, sends={})
                self.save()
        except BaseException:
            self.lock.close()
            raise

    def save(self):
        fd, tmp = tempfile.mkstemp(dir=self.directory)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as out:
                json.dump(self.data, out, ensure_ascii=True, separators=(",", ":"))
                out.flush()
                os.fsync(out.fileno())
            os.replace(tmp, self.file)
            directory = os.open(self.directory, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(directory)
            finally:
                os.close(directory)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)


class Connector:
    def __init__(self, provider, directory, clock=time.time):
        self.provider = provider
        self.clock = clock
        self.state = State(directory, provider.source, clock())
        self.sends_by_marker = {marker(key): entry for key, entry in self.state.data["sends"].items()}
        self.offered = {}
        self.rendered_mentions = {}
        self.last_render = {}
        self.render_retry_at = 0
        self.identity_failures = 0
        self.failures = {}
        self.scan_failures = {}
        self.round = 0

    def poll(self, emit):
        state = self.state.data
        cutoff = self.clock()
        scans = self.provider.scans()
        incomplete = set(state.get("incomplete", ())) & scans.keys()
        cursors = state["cursors"] = {name: cursor for name, cursor in state.get("cursors", {}).items()
                                      if name in scans}
        for name, (_, scan) in scans.items():
            cursor = cursors.setdefault(name, state["cursor"])
            if cutoff < cursor or time.monotonic() < self.scan_failures.get(name, (0, 0))[1]:
                continue
            since = max(state["first"], cursor - OVERLAP)
            try:
                for timestamp, event in scan(since):
                    event_id = event["event_id"]
                    if since <= timestamp <= cutoff and (event_id not in state["seen"]
                                                         or event_id in state["pending"]):
                        state["seen"][event_id] = (timestamp, name)
                        state["pending"][event_id] = event
            except POLL_ERRORS as err:
                incomplete.add(name)
                defer(self.scan_failures, name, err)
                print(f"{name} poll failed: {type(err).__name__}", file=sys.stderr)
            else:
                incomplete.discard(name)
                self.scan_failures.pop(name, None)
                cursors[name] = cutoff
        state["incomplete"] = sorted(incomplete)
        state["cursor"] = max((cursors[name] for name in scans), default=cutoff)
        oldest = min((cursors[name] for name in scans), default=cutoff)
        state["seen"] = {key: (when, name) for key, entry in state["seen"].items()
                         for when, name in (seen_at(entry),)
                         if when >= cursors.get(name, oldest) - OVERLAP or key in state["pending"]}
        # A scan may advance past an unacknowledged event only with a durable copy.
        self.state.save()
        self.offer(emit)
        return not incomplete if scans else None

    def offer(self, emit):
        state = self.state.data
        self.round += 1
        now = time.monotonic()
        ordered = []
        dropped = []
        identity = getattr(self.provider, "mention_identity", None)
        mention_candidates = set()
        scans = self.provider.scans()
        incomplete = {surface for name in state.get("incomplete", ()) if name in scans for surface in scans[name][0]}
        for event_id, event in state["pending"].items():
            facts = current_facts(self.provider, event, self.sends_by_marker)
            if facts is None:
                dropped.append(event_id)
            else:
                checked = event.get("opening_edit_checked", False) if facts["kind"] == "opened" else True
                mention = (facts["kind"] in ("opened", "comment") and checked
                           and not event.get("edited", True) and self.provider.mentions(event))
                if mention is None:
                    mention_candidates.add(event_id)
                    body, rendered_for, cached = self.rendered_mentions.get(event_id, (None, None, None))
                    if body == event["facts"]["body"] and rendered_for == identity:
                        mention = cached
                facts["mentions_agent"] = mention
                remote_id = event.get("remote_order", event_id)
                lifecycle = {"pr_merged": 1, "thread_closed": 2}.get(facts["kind"], 0)
                order = (seen_at(state["seen"][event_id])[0], lifecycle,
                         type(remote_id) is not int, remote_id, event_id)
                ordered.append((order, event, facts))
        for event_id in dropped:
            self.retire(event_id)
        if dropped:
            self.state.save()
        authors = {}
        ordered.sort()
        prepare_authors = getattr(self.provider, "prepare_authors", None)
        if prepare_authors is not None:
            prepare_authors(facts for _, _, facts in self.eligible(ordered, incomplete, now))
            # A definitive denial never needs the renderer, even during alias backoff.
            for _, event, facts in ordered:
                event_id = event["event_id"]
                if event_id in mention_candidates and self.author_allowed(facts, authors) is False:
                    facts["mentions_agent"] = False
                    mention_candidates.remove(event_id)
                    self.failures.pop(event_id, None)
        identity = self.render_mentions(self.eligible(ordered, incomplete, now), authors, identity)

        def ready():
            # An unresolved mention may be a starter, so it blocks tied follow-ups on its thread.
            ranked = sorted((order[:2] + (facts["mentions_agent"] is False,) + order[2:], event, facts)
                            for order, event, facts in ordered)
            return self.eligible(ranked, incomplete, now, require_mention_decision=True)

        # Reserve a slice for the least recently offered replays without wasting empty slots.
        candidates = sorted(ready(), key=lambda row: (self.offered.get(row[1]["event_id"], 0), row[0]))
        fresh, replay = deque(), deque()
        for row in candidates:
            (replay if row[1]["event_id"] in self.offered else fresh).append(row)
        reserved = min(OFFER_LIMIT - 1, max(1, OFFER_LIMIT // 10))
        batch = []
        blocked = set()
        while len(batch) < OFFER_LIMIT and (fresh or replay):
            lane = replay if replay and (not fresh or len(batch) < reserved) else fresh
            order, event, facts = lane.popleft()
            event_id, thread = event["event_id"], event["thread_id"]
            if thread in blocked:
                continue
            decision = self.author_allowed(facts, authors)
            if decision is None or isinstance(decision, Exception):
                if decision is not None:
                    defer(self.failures, event_id, decision)
                if event_id not in self.offered:
                    blocked.add(thread)
                continue
            facts["author_allowed"] = decision
            if facts["author_allowed"]:
                try:
                    facts.update(self.provider.reference(event))
                except POLL_ERRORS:
                    pass  # Enrichment is optional; do not hold the event for a quote.
            self.failures.pop(event_id, None)
            batch.append((order, event, facts))
        if batch and identity is not None and identity != self.provider.mention_identity:
            # Reference reads can cross the expiry deadline. Drop all decisions from that snapshot.
            for _, event, facts in ordered:
                if event["event_id"] in mention_candidates:
                    facts["mentions_agent"] = None
            ready_ids = {event["event_id"] for _, event, _ in ready()}
            batch = [row for row in batch if row[1]["event_id"] in ready_ids]
        for _, event, facts in sorted(batch):
            emit(dict(type="event", event_id=event["event_id"], thread_id=event["thread_id"], facts=facts))
            self.offered[event["event_id"]] = self.round

    def eligible(self, ordered, incomplete, now, *, require_mention_decision=False):
        blocked = set()
        for row in ordered:
            _, event, facts = row
            event_id, thread = event["event_id"], event["thread_id"]
            if thread in blocked:
                continue
            # A missing page can hide an earlier event on any thread covered by its scan.
            if (facts["surface"] in incomplete or now < self.failures.get(event_id, (0, 0))[1]
                    or (require_mention_decision and facts["mentions_agent"] is None)):
                if event_id not in self.offered:
                    blocked.add(thread)
                continue
            yield row

    def author_allowed(self, facts, authors):
        author = facts["author_id"]
        if author not in authors:
            try:
                authors[author] = self.provider.allowed(facts)
            except POLL_ERRORS as err:
                authors[author] = err
        return authors[author]

    def render_mentions(self, eligible, authors, identity):
        if time.monotonic() < self.render_retry_at:
            return identity
        # Only thread heads compete for budget. Replays don't gate first deliveries.
        queues = {}
        for order, event, facts in eligible:
            if facts["mentions_agent"] is None:
                replay = event["event_id"] in self.offered
                queues.setdefault((event["thread_id"], replay), []).append((order, event, facts))
        pending = []
        reserved = []

        def enqueue(rows):
            for rank, (order, event, facts) in rows:
                event_id = event["event_id"]
                last = self.last_render.get(event_id, 0)
                queue = reserved if event_id in self.offered or (last and event_id in self.failures) else pending
                heappush(queue, (last, rank, order, event, facts, rows))
                break

        for rows in queues.values():
            enqueue(iter(enumerate(rows)))
        blocked = set()
        attempts = 0
        # Fresh work cannot use the slots for due retries and replays needing a new decision.
        fresh_limit = max(1, OFFER_LIMIT - max(1, OFFER_LIMIT // 10))
        while (pending or reserved) and attempts < OFFER_LIMIT:
            queue = reserved if reserved and (not pending or attempts >= fresh_limit) else pending
            _, _, _, event, facts, rows = heappop(queue)
            thread, event_id = event["thread_id"], event["event_id"]
            if thread in blocked:
                continue
            allowed = self.author_allowed(facts, authors)
            if allowed is None or isinstance(allowed, Exception):
                if allowed is not None:
                    defer(self.failures, event_id, allowed)
                if event_id not in self.offered:
                    blocked.add(thread)
                else:
                    enqueue(rows)
                continue
            if not allowed:
                facts["mentions_agent"] = False
                enqueue(rows)
                continue
            if identity is None:
                try:
                    identity = self.provider.resolve_mention()
                except POLL_ERRORS as err:
                    self.identity_failures += 1
                    delay = 2 * self.provider.interval * backoff(self.identity_failures)
                    self.render_retry_at = max(time.monotonic() + delay, getattr(err, "retry_at", 0))
                    break
                attempts += 1
                self.identity_failures = 0
                if attempts == OFFER_LIMIT:
                    break
            attempts += 1
            self.last_render[event_id] = self.round
            try:
                mention = self.provider.render_mention(event, identity[0])
            except POLL_ERRORS as err:
                retry_at = getattr(err, "retry_at", 0)
                # The row needs a retry slot even if the whole endpoint is paused.
                defer(self.failures, event_id, err, base_delay=0 if retry_at else 2 * self.provider.interval)
                if retry_at:
                    self.render_retry_at = retry_at
                    break
                if event_id not in self.offered:
                    blocked.add(thread)
                else:
                    enqueue(rows)
            else:
                self.failures.pop(event_id, None)
                facts["mentions_agent"] = bool(mention)
                if mention is not None:
                    self.rendered_mentions[event_id] = (event["facts"]["body"], identity, mention)
                enqueue(rows)
        return identity

    def retire(self, event_id):
        self.offered.pop(event_id, None)
        self.rendered_mentions.pop(event_id, None)
        self.last_render.pop(event_id, None)
        self.failures.pop(event_id, None)
        return self.state.data["pending"].pop(event_id, None)

    def ack(self, event_id):
        if self.retire(event_id) is not None:
            self.state.save()

    def result(self, message):
        send_id = message["send_id"]
        if not isinstance(send_id, str) or not send_id:
            raise ValueError("Invalid send ID")
        sends = self.state.data["sends"]
        entry = sends.get(send_id)
        if entry:
            if message["type"] == "send" and entry["thread"] != message.get("thread_id"):
                return dict(state="unknown", error="Send ID already belongs to another thread")
            if "result" in entry:
                return entry["result"]
            try:
                found = self.provider.find(entry["thread"], marker(send_id), entry["account"])
            except Exception:
                found = None
            if found:
                entry["result"] = dict(found, state="sent")
                self.state.save()
                return entry["result"]
            return dict(state="unknown", error="No matching remote post confirmed; not retried")
        if message["type"] == "status":
            return dict(state="unknown", error="No durable send intent")

        thread, text = message.get("thread_id"), message.get("text")
        entry = sends[send_id] = dict(thread=thread, account=self.provider.account_id)

        def finish(result):
            entry["result"] = result
            self.state.save()
            return result

        if not self.provider.can_post or not isinstance(text, str) or not text:
            return finish(dict(state="not_sent", error="Missing text or posting capability"))
        try:
            target = self.provider.target(thread)
            found = self.provider.find(thread, marker(send_id), self.provider.account_id)
        except Rejected as err:
            return finish(dict(state=err.state, error=err.error))
        except POLL_ERRORS as err:
            rejected = thread_rejection(err.status) if isinstance(err, FetchError) else None
            if rejected:
                return finish(dict(state=rejected.state, error=rejected.error))
            return finish(dict(state="not_sent", error="Could not verify thread and previous posts"))
        if found:
            self.sends_by_marker[marker(send_id)] = entry
            return finish(dict(found, state="sent"))
        # An interrupted POST leaves this intent. Never issue another POST for it.
        self.state.save()
        self.sends_by_marker[marker(send_id)] = entry
        try:
            result = dict(self.provider.post(target, text + "\n\n" + marker(send_id)), state="sent")
        except Rejected as err:
            result = dict(state=err.state, error=err.error)
        except Exception:
            return dict(state="unknown", error="Posting outcome could not be verified")
        return finish(result)


def emit(message):
    line = json.dumps(message, ensure_ascii=True, separators=(",", ":"))
    if len(line) > MAX_LINE:
        raise ValueError("Connector message is too long")
    print(line, flush=True)


def fetch_result(provider, message):
    review = "thread_id" in message
    key = "thread_id" if review else "event_id"
    request_id, target = message.get("request_id"), message.get(key)
    if review and "event_id" in message:
        return None
    if not all(isinstance(value, str) and 0 < len(value) <= 256 for value in (request_id, target)):
        return None
    result = {"type": "fetch_result", "request_id": request_id, key: target}
    try:
        body = provider.review(target) if review else provider.fetch(target)
    except FetchError as err:
        if not review and err.status in (403, 404, 410):
            return dict(result, reason="Event not found or accessible")
    except POLL_ERRORS + (AttributeError,):
        pass
    else:
        if isinstance(body, str):
            return dict(result, body=body[:REVIEW_LIMIT if review else BODY_LIMIT])
    return dict(result, reason="Review unavailable" if review else "Event body unavailable")


def backoff(attempt):
    return min(60, 2 ** min(attempt - 1, 6))


def run(provider_factory):
    messages = queue.Queue(maxsize=256)

    def receive():
        with os.fdopen(os.dup(0), "rb") as stream:
            while raw := stream.readline(MAX_LINE + 1):
                if len(raw) > MAX_LINE:
                    break
                try:
                    message = json.loads(raw)
                    if isinstance(message, dict):
                        messages.put(message)
                except (UnicodeError, ValueError):
                    print("Invalid connector JSON", file=sys.stderr)
        messages.put(None)

    emit(dict(type="ready"))
    threading.Thread(target=receive, daemon=True).start()
    config = messages.get()
    if not config or config.get("type") != "configure":
        return
    probe = config.get("probe") is True
    attempt = 0
    while True:
        try:
            provider = provider_factory(config["values"], probe=probe)
            if not probe:
                connector = Connector(provider, config["state_dir"])
            break
        except Exception as err:
            retryable = isinstance(err, (BlockingIOError,) + NETWORK_ERRORS) or (
                isinstance(err, FetchError) and (err.retry_at or err.status in (429, 500, 502, 503, 504)))
            response = dict(type="configured", ok=False, retryable=bool(retryable),
                            error=str(err) if isinstance(err, ValueError)
                            else "Could not verify forge credentials, read access, or state lock")
            if retryable and not probe:
                attempt += 1
                now = time.monotonic()
                deadline = max(now + backoff(attempt), getattr(err, "retry_at", 0))
                response["retry_in"] = deadline - now
            emit(response)
            if probe or not retryable:
                return
            while time.monotonic() < deadline:
                try:
                    if messages.get(timeout=max(0, deadline - time.monotonic())) is None:
                        return
                except queue.Empty:
                    break
    response = dict(type="configured", ok=True, account=provider.login, can_read=None if probe else True,
                    can_post=provider.can_post)
    if getattr(provider, "publish_to", None):
        response.update(can_publish=True, publish_repository=provider.publish_to[0],
                        publish_base=provider.publish_to[1])
    if probe:
        response["error"] = "Feed access was not verified"
    else:
        response["can_fetch"] = True
        response["can_review"] = provider.surfaces["pr"]
        response["inbox_views"] = [dict(name="body", target="event_id", kinds=["opened", "comment"],
                                        surfaces=[s for s, enabled in provider.surfaces.items() if enabled])]
        if response["can_review"]:
            response["inbox_views"].append(dict(name="review", target="thread_id", thread_prefix="pr:"))
    emit(response)
    if probe:
        return
    deadline = 0
    health = object()  # None is a reported state: no feeds enabled.
    while True:
        try:
            message = messages.get(timeout=max(0, deadline - time.monotonic()))
        except queue.Empty:
            message = {}
        if message is None:
            return
        kind = message.get("type")
        if kind == "ack" and isinstance(message.get("event_id"), str):
            connector.ack(message["event_id"])
        elif kind in ("send", "status") and isinstance(message.get("send_id"), str) and message["send_id"]:
            emit(dict(connector.result(message), type="send_result", send_id=message["send_id"]))
        elif kind == "fetch":
            result = fetch_result(provider, message)
            if result:
                emit(result)
        elif kind == "publish" and isinstance(message.get("send_id"), str) and message["send_id"]:
            if getattr(provider, "publisher", None):
                emit(dict(provider.publish(message), type="publish_result", send_id=message["send_id"]))
            else:
                emit(dict(type="publish_result", send_id=message["send_id"], state="not_sent",
                          error="This connection has no publisher"))
        if time.monotonic() >= deadline:
            current = connector.poll(emit)
            if current != health:
                health = current
                emit(dict(type="poll_health", ok=health))
            deadline = time.monotonic() + provider.interval
