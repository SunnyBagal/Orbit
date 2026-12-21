"""Local metadata adapter. See docs/agent-session.md. No provider login or hook input."""
import argparse
import json
import math
import os
from pathlib import Path
import selectors
import socket
import stat
import sys
import tempfile
import unicodedata
import uuid


# Explicit counters supplied by the calling integration. Never inspect client logs.
COUNTERS = {
    "claude": ("input_tokens", "output_tokens", "cache_read_input_tokens"),
    "codex": ("input_tokens", "output_tokens", "cached_input_tokens"),
    "gemini": ("promptTokenCount", "candidatesTokenCount", "cachedContentTokenCount"),
    "cursor": ("input", "output", "cache"),
    "copilot": ("input", "output", "cache"),
    "antigravity": ("input", "output", "cache"),
    "other": ("input", "output", "cache"),
}
TEXT = {"title", "project", "model", "action", "summary", "period"}
TIMES = {"turnStarted", "periodStarted", "resets"}
COUNTS = {"input", "output", "cache", "context", "contextUsed"}
FIELDS = TEXT | TIMES | COUNTS | {"rate", "estimatedCostUSD", "remaining", "plan", "completed"}
FINAL = {"Succeeded", "Failed", "Stopped"}


def require(condition):
    if not condition:
        raise ValueError("invalid metadata")


def label(value):
    return (isinstance(value, str) and 0 < len(value) <= 160 and
            all(unicodedata.category(ch) not in {"Cc", "Cf", "Cs", "Zl", "Zp"} for ch in value))


def encode(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode()


def normalize(event, provider, interactive):
    require(isinstance(event, dict) and event.keys() <= {"state", "progress", "details", "usage"})
    state = event["state"]
    require(state in FINAL | {"Watching", "Needs attention"})
    d = event.get("details", {})
    require(isinstance(d, dict) and d.keys() <= FIELDS | {"session", "reply", "open"})
    d = dict(d)
    usage = event.get("usage", {})
    require(isinstance(usage, dict) and usage.keys() <= set(COUNTERS[provider]))
    for key, name in zip(COUNTERS[provider], ("input", "output", "cache")):
        if key in usage:
            require(name not in d)
            d[name] = usage[key]
    for key in TEXT & d.keys():
        require(label(d[key]))
    for key in COUNTS & d.keys():
        require(type(d[key]) is int and 0 <= d[key] <= 10**12)
    for key in TIMES & d.keys():
        require(type(d[key]) is int and 0 <= d[key] <= 32503680000)
    for key in {"rate", "estimatedCostUSD"} & d.keys():
        require(type(d[key]) in (int, float) and 0 <= d[key] <= 10**6 and math.isfinite(d[key]))
    require(d.get("context") != 0 and d.get("periodStarted", -1) < d.get("resets", 32503680001))
    plan = d.get("plan", [])
    require(isinstance(plan, list) and len(plan) <= 24 and all(label(item) for item in plan))
    require(type(d.get("completed", 0)) is int and 0 <= d.get("completed", 0) <= len(plan))
    for n in (event.get("progress", 0), d.get("remaining", 0)):
        require(type(n) is int and 0 <= n <= 100)
    require(type(d.get("open", False)) is bool)
    if interactive:
        d["session"] = str(uuid.UUID(d["session"])).upper()
        if "reply" in d:
            require(state == "Watching")
            d["reply"] = str(uuid.UUID(d["reply"])).upper()
        if state in FINAL:
            d.pop("open", None)
    else:
        require(not {"reply", "open", "session"}.intersection(d))
    signal = {"state": state, "details": d}
    if "progress" in event:
        signal["progress"] = event["progress"]
    require(len(encode(signal)) <= 4096)
    return signal


def publish(folder, signal):
    data = encode(signal)
    with tempfile.NamedTemporaryFile(dir=folder, delete=False) as temp:
        temp.write(data)
    os.replace(temp.name, folder / "status.json")


def action(data, signal):
    # Reject stale or unsolicited messages. Never forward additional fields.
    if not signal or signal["state"] in FINAL or len(data) > 2048:
        return None
    try:
        message = json.loads(data)
    except (ValueError, RecursionError):
        return None
    d = signal["details"]
    if not isinstance(message, dict) or not d.get("session") or message.get("session") != d["session"]:
        return None
    if message.get("action") == "open" and d.get("open"):
        return {"session": d["session"], "action": "open"}
    if (signal["state"] != "Watching" or message.get("action") != "reply" or
            not d.get("reply") or message.get("reply") != d["reply"]):
        return None
    text = message.get("text")
    if not isinstance(text, str) or not text.strip() or len(text.encode()) > 1024:
        return None
    return {"session": d["session"], "action": "reply", "reply": d["reply"], "text": text}


def advance(previous, update, retired):
    """A superseded prompt must never become actionable again."""
    current = update["details"]
    if previous:
        old = previous["details"]
        require(current["session"] == old["session"])
        if old.get("reply") and old["reply"] != current.get("reply"):
            require(len(retired) < 4096)
            retired.add(old["reply"])
    if current.get("reply") in retired:
        current.pop("reply")


def serve(folder, provider, endpoint):
    signal, pending, used = None, b"", set()
    with selectors.DefaultSelector() as events:
        events.register(0, selectors.EVENT_READ)
        if endpoint:
            events.register(endpoint, selectors.EVENT_READ)
        try:
            while True:
                ready = {key.fd for key, _ in events.select()}
                if 0 in ready:
                    block = os.read(0, 8192)
                    if not block:
                        require(not pending)
                        return
                    pending += block
                    while b"\n" in pending:
                        line, pending = pending.split(b"\n", 1)
                        require(len(line) <= 8192)
                        update = normalize(json.loads(line), provider, endpoint is not None)
                        if endpoint:
                            advance(signal, update, used)
                        publish(folder, update)
                        signal = update
                        if signal["state"] in FINAL:
                            return
                    require(len(pending) <= 8192)
                    # Process newer state before admitting a pending user action.
                    continue
                if endpoint and endpoint.fileno() in ready:
                    message = action(endpoint.recv(2049), signal)
                    if not message:
                        continue
                    if message["action"] == "reply":
                        require(len(used) < 4096)
                        used.add(signal["details"].pop("reply"))
                        publish(folder, signal)
                    # A private pipe to the parent, never a terminal or log file.
                    data = encode(message) + b"\n"
                    require(os.write(1, data) == len(data))
        finally:
            if signal and signal["state"] not in FINAL:
                publish(folder, {"state": "Stopped"})


def self_test():
    """Exercise adapters and routing with generated metadata only, without any I/O."""
    for provider, keys in COUNTERS.items():
        usage = dict(zip(keys, [13, 21, 8]))
        event = normalize({"state": "Watching", "usage": usage}, provider, False)
        require(event["details"] == {"input": 13, "output": 21, "cache": 8})
        require(normalize({"state": "Watching"}, provider, False)["details"] == {})
    for bad in ({"remaining": 101}, {"plan": ["a"], "completed": 2}, {"rate": -1},
                {"context": 0}, {"open": True}, {"title": "a\nb"}, {"estimatedCostUSD": float("nan")},
                {"prompt": "x"}, {"reply": "x"}, {"text": "x"}):
        try:
            normalize({"state": "Watching", "details": bad}, "other", False)
        except ValueError:
            continue
        raise ValueError("invalid metadata accepted")
    sid, rid = (str(uuid.uuid4()).upper() for _ in range(2))
    s = normalize({"state": "Watching", "details": {"session": sid, "reply": rid, "open": True}}, "other", True)
    msg = {"session": sid, "action": "reply", "reply": rid, "text": "x"}
    require(action(encode(msg), s) == msg)
    for change in ({"session": rid}, {"reply": sid}, {"text": ""}, {"action": "approve"}, {"text": "x" * 1025}):
        require(action(encode({**msg, **change}), s) is None)
    require(action(encode(msg), {**s, "state": "Needs attention"}) is None)
    request = encode({"session": sid, "action": "open"})
    require(action(request, s)["action"] == "open")
    require(action(request, {**s, "state": "Stopped"}) is None)
    retired = set()
    cleared = {"state": "Needs attention", "details": {"session": sid}}
    advance(s, cleared, retired)
    advance(cleared, s, retired)
    require("reply" not in s["details"])
    require(action(encode(msg), s) is None)
    print("PASS metadata normalization, privacy checks and session routing")


def main():
    if sys.argv[1:] == ["--self-test"]:
        return self_test()
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("provider", choices=sorted(COUNTERS))
    parser.add_argument("folder", type=Path)
    parser.add_argument("--interactive", action="store_true")
    args = parser.parse_args()
    os.umask(0o077)
    folder = args.folder
    require(folder.is_absolute() and folder.resolve() == folder)
    if args.interactive:
        require(all(stat.S_ISFIFO(os.fstat(fd).st_mode) or stat.S_ISSOCK(os.fstat(fd).st_mode) for fd in (0, 1)))
        require(len(os.fsencode(folder / "orbit.sock")) < 104)
    folder.mkdir(mode=0o700, exist_ok=False)
    if not args.interactive:
        serve(folder, args.provider, None)
        return
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as endpoint:
        address = folder / "orbit.sock"
        endpoint.bind(str(address))
        try:
            serve(folder, args.provider, endpoint)
        finally:
            address.unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, AttributeError, TypeError, OverflowError, RecursionError):
        sys.exit("Agent adapter stopped. Check the private directory, pipes and telemetry schema.")
