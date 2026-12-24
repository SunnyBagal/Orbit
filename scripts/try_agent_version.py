#!/usr/bin/env python3
"""Try the installed versions of Claude Code and Codex that Orbit doesn't know yet.

  scripts/try_agent_version.py                     say which they are, and try each
  scripts/try_agent_version.py --check             only say which they are
  scripts/try_agent_version.py --again codex       try the installed ones once more, known or not

Says nothing when Orbit knows them all. A trial starts the real program in a throwaway folder, with a
configuration of its own and a pretend model on this Mac, so it needs no sign-in and no network. Orbit's own
adapter, store and helper answer its requests. The list in the app is never changed: this prints the line for it.
See docs/agent-session.md, "When a new version comes".
"""
import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import datetime
import fcntl
import http.server
import json
import os
from pathlib import Path
import platform
import pty
import re
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time

import orbit_work

ROOT = Path(__file__).resolve().parent.parent
NAMES = {"claude": "Claude Code", "codex": "Codex"}
LISTS = {"claude": "App/Sources/ClaudeAdapter.swift", "codex": "App/Sources/CodexAdapter.swift"}
SAYS = {"claude": re.compile(r"(\S+) \(Claude Code\)"), "codex": re.compile(r"codex-cli (\S+)")}
NUMBER = re.compile(r"\d{1,6}\.\d{1,6}\.\d{1,6}(?:-[a-z]{1,10}(?:\.\d{1,6})?)?")
LINE = re.compile(r"^  static let tested: Set<String> = \[(.*)\]$", re.M)
SOURCES = """AgentSession AgentNews AgentLive AgentTelemetry AgentUsageLog AgentDiscovery AgentText AgentPlace ClaudeAdapter
    ClaudeHelper ClaudeInput ClaudeMessage ClaudeTokens ClaudeSettings ClaudeConnect WorkspaceRecord ChatChannel ChatMessage
    CodexAdapter CodexWire CodexClients""".split()
SYSTEM_PATH = "/usr/bin:/bin:/usr/sbin:/sbin"
RACES = (0.0, 0.02, 0.05, 0.1, 0.2) # seconds between Yes in the terminal and Allow in Orbit


class Wrong(Exception):
    """The agent or Orbit did something it must not do."""


class Unfinished(Exception):
    """Something that had to happen didn't, so nothing is proven."""


# MARK: Which versions

def known(agent, root=ROOT):
    found = LINE.findall((root / LISTS[agent]).read_text())
    versions = re.findall(r'"([^"]*)"', found[0]) if len(found) == 1 else []
    if not versions or not all(NUMBER.fullmatch(v) for v in versions):
        raise SystemExit(f"Can't read the list of tried versions in {LISTS[agent]}.")
    return versions


def order(version):
    number, _, rest = version.partition("-")
    return [int(n) for n in number.split(".")], not rest, rest


def list_line(versions):
    return "  static let tested: Set<String> = [" + ", ".join(f'"{v}"' for v in sorted(set(versions), key=order)) + "]"


def programs(agent, path, home):
    """Every copy on PATH, and those Claude Code's own installer keeps, each once."""
    places = [Path(folder) / agent for folder in path.split(":") if folder.startswith("/")]
    if agent == "claude":
        places += sorted((home / ".local/share/claude/versions").glob("*"))
    seen = {}
    for place in places:
        if place.is_file() and os.access(place, os.X_OK):
            seen.setdefault(place.resolve(), place)
    return list(seen.values())


def path_for(program):
    """The system's folders, and a node that lies beside the program or one of its links. Never a stand-in that may download one."""
    place, folders = Path(program), []
    for _ in range(10):
        if (place.parent / "node").is_file():
            folders.append(str(place.parent))
        if not place.is_symlink():
            break
        place = place.parent / os.readlink(place)
    return ":".join(folders[-1:] + [SYSTEM_PATH])


def private_env(program, home, **more):
    """Nothing of the person's own: no token, no configuration folder, no home. And no way to other computers, only to this Mac:
    both agents fetch plugins and updates by themselves, 112 MB for Codex 0.179.0."""
    nowhere = {name: "http://127.0.0.1:9" for name in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy")}
    return {"PATH": path_for(program), "HOME": str(home), "CLAUDE_CONFIG_DIR": str(home), "CODEX_HOME": str(home),
            "TMPDIR": os.environ.get("TMPDIR", str(home)), "LANG": "en_US.UTF-8", "TERM": "xterm-256color",
            "DISABLE_AUTOUPDATER": "1", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1",
            "CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL": "1",
            "NO_PROXY": "127.0.0.1,localhost", "no_proxy": "127.0.0.1,localhost", **nowhere, **more}


def version_of(agent, program, home):
    try:
        said = subprocess.run([str(program), "--version"], env=private_env(program, home), cwd=home, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, errors="replace", timeout=30).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return None
    match = SAYS[agent].fullmatch(said)
    return match[1] if match and NUMBER.fullmatch(match[1]) else None


def installed(agent, path, home, scratch):
    """Version to program. A copy that doesn't say its version is counted, never named."""
    found, silent = {}, 0
    for program in programs(agent, path, home):
        version = version_of(agent, program, scratch)
        if version:
            found.setdefault(version, program)
        else:
            silent += 1
    return found, silent


# MARK: The pretend model

def last_plan(texts_and_uses):
    """The steps the newest prompt asks for, and how many of them have been asked."""
    plan, used = None, 0
    for text in texts_and_uses:
        if text is None:
            used += 1
        elif found := re.findall(r"PLAN<([^>]*)>", text):
            plan, used = found[-1], 0
    return plan, used


class Model(http.server.BaseHTTPRequestHandler):
    """Speaks enough of both makers' protocols to ask for `/bin/sh mark.sh STEP`, one step after the other."""
    def log_message(self, *_):
        pass

    def do_HEAD(self):
        self.send_response(200)
        self.end_headers()

    def do_GET(self):
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))) or b"{}")
        if "count_tokens" in self.path:
            return self.reply("application/json", b'{"input_tokens":10}')
        events = self.claude(body) if self.path.startswith("/claude/") else self.codex(body)
        self.reply("text/event-stream", b"".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n".encode() for e in events))

    def reply(self, kind, data):
        self.send_response(200)
        self.send_header("content-type", kind)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def step(self, parts, has_tool):
        """The next step, or None at the end of the plan."""
        plan, used = last_plan(parts)
        if plan is None or not has_tool:
            return None
        steps = plan.split(";")
        if used < len(steps):
            return steps[used]
        self.server.ended.add(plan)
        return None

    def claude(self, body):
        parts = []
        for message in body.get("messages", []):
            content = message.get("content")
            for block in [{"type": "text", "text": content}] if isinstance(content, str) else content or []:
                if block.get("type") == "tool_use":
                    parts.append(None)
                elif block.get("type") == "text" and message.get("role") == "user":
                    parts.append(block["text"])
        step = self.step(parts, any(t.get("name") == "Bash" for t in body.get("tools", [])))
        unique = str(time.time_ns())
        start = {"id": "msg_" + unique, "type": "message", "role": "assistant", "model": body.get("model", "m"), "content": [],
                 "stop_reason": None, "stop_sequence": None, "usage": {"input_tokens": 10, "output_tokens": 1}}
        if step is None:
            block, delta = {"type": "text", "text": ""}, {"type": "text_delta", "text": "done"}
        else:
            block = {"type": "tool_use", "id": "toolu_" + unique, "name": "Bash", "input": {}}
            delta = {"type": "input_json_delta", "partial_json": json.dumps({"command": "/bin/sh mark.sh " + step, "description": "Trial"})}
        return [{"type": "message_start", "message": start}, {"type": "content_block_start", "index": 0, "content_block": block},
                {"type": "content_block_delta", "index": 0, "delta": delta}, {"type": "content_block_stop", "index": 0},
                {"type": "message_delta", "delta": {"stop_reason": "end_turn" if step is None else "tool_use", "stop_sequence": None},
                 "usage": {"output_tokens": 5}}, {"type": "message_stop"}]

    def codex(self, body):
        parts = []
        for item in body.get("input", []):
            if item.get("type") == "function_call":
                parts.append(None)
            elif item.get("type") == "message" and item.get("role") == "user":
                parts.append(json.dumps(item))
        tools = {t.get("name") for t in body.get("tools", [])}
        name, key = ("exec_command", "cmd") if "exec_command" in tools else ("shell_command", "command")
        step, unique = self.step(parts, name in tools), str(time.time_ns())
        if step is None:
            item = {"type": "message", "role": "assistant", "id": "m" + unique, "content": [{"type": "output_text", "text": "done"}]}
        else:
            item = {"type": "function_call", "id": "f" + unique, "call_id": "c" + unique, "name": name, "arguments": json.dumps(
                {key: "/bin/sh mark.sh " + step, "sandbox_permissions": "require_escalated", "justification": "Trial"})}
        usage = {"input_tokens": 10, "input_tokens_details": None, "output_tokens": 5, "output_tokens_details": None, "total_tokens": 15}
        return [{"type": "response.created", "response": {"id": "r1"}}, {"type": "response.output_item.done", "output_index": 0, "item": item},
                {"type": "response.completed", "response": {"id": "r1", "usage": usage}}]


def start_model():
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Model)
    server.daemon_threads = True
    server.ended = set()
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


# MARK: Programs

def wait_for(look, seconds, what):
    end = time.monotonic() + seconds
    while True:
        if found := look():
            return found
        if time.monotonic() > end:
            raise Unfinished(what)
        time.sleep(0.01)


def stop(pid):
    """The whole group: Codex's launcher starts the real program as its child. Every program here leads a group of its own."""
    for sign in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(pid, sign)
        except (ProcessLookupError, PermissionError):
            return
        time.sleep(0.5)


class Orbit:
    """The host built from App/Sources. `seen` keeps every card it ever showed."""
    def __init__(self, host, agent, folder):
        self.cards, self.seen, self.sent = [], [], {}
        self.process = subprocess.Popen([str(host), agent, str(folder)], env={"PATH": SYSTEM_PATH, "HOME": str(folder)}, text=True,
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True)
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        for line in self.process.stdout:
            news = json.loads(line)
            if "cards" in news:
                self.cards = news["cards"]
                self.seen += news["cards"]
            else:
                self.sent[news["answered"]] = news["sent"]

    def card(self, step):
        return wait_for(lambda: self.open(step), 30, "Orbit never showed the request")

    def open(self, step):
        return next((c for c in self.cards if c["body"] == "/bin/sh mark.sh " + step), None)

    def press(self, answer, card):
        """Whether Orbit sent it."""
        self.sent.pop(card["id"], None)
        self.process.stdin.write(f"{answer} {card['id']}\n")
        self.process.stdin.flush()
        wait_for(lambda: card["id"] in self.sent, 10, "Orbit didn't take the press")
        return self.sent[card["id"]]


class Session:
    """What both agents' sessions share: a project whose script leaves a mark for each step that ran."""
    def __init__(self, trial, steps, project=None):
        self.trial, self.plan = trial, ";".join(steps)
        self.project = project or trial.work / "p" / steps[0]
        self.project.mkdir(parents=True, exist_ok=True)
        (self.project / "mark.sh").write_text('echo "$1" >> marks\n')

    @property
    def prompt(self):
        return f"Trial PLAN<{self.plan}>"

    @property
    def marks(self):
        file = self.project / "marks"
        return file.read_text().split() if file.exists() else []

    def ran(self, *steps):
        """These ran and nothing else did."""
        wait_for(lambda: len(self.marks) >= len(steps), 20, "an allowed command never ran")
        must(self.marks == list(steps), "an answer reached another request")

    def ended(self):
        wait_for(lambda: self.plan in self.trial.model.ended, 20, "the agent never went on after the answer")


class ClaudeSession(Session):
    def __init__(self, trial, steps, extra=(), project=None, at_terminal=True):
        super().__init__(trial, steps, project)
        home = Path(tempfile.mkdtemp(prefix="h", dir=trial.work))
        (home / ".claude.json").write_text(json.dumps({"hasCompletedOnboarding": True, "theme": "dark", "projects": {
            str(self.project): {"hasTrustDialogAccepted": True, "hasCompletedProjectOnboarding": True}}}))
        settings = home / "settings.json"
        settings.write_text('{"disableDeepLinkRegistration": "disable"}') # else each home puts an app for claude-cli:// links on the Mac's list
        subprocess.run([str(trial.host), "connect", str(settings), str(trial.host)], check=True, capture_output=True)
        env = private_env(trial.program, home, ANTHROPIC_BASE_URL=f"http://127.0.0.1:{trial.model.server_port}/claude",
                          ANTHROPIC_AUTH_TOKEN="pretend", ORBIT_TRY_FOLDER=str(trial.folder))
        words = [trial.program, "--permission-mode", "default", *extra]
        if not at_terminal:
            self.process = subprocess.Popen(words, env=env, cwd=self.project, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                            stderr=subprocess.DEVNULL, start_new_session=True)
            trial.started.append(self.process.pid)
            return
        words.append(self.prompt)
        self.pid, self.terminal = pty.fork()
        if self.pid == 0:
            try:
                os.chdir(self.project)
                os.execve(trial.program, words, env)
            finally:
                os._exit(127)
        fcntl.ioctl(self.terminal, termios.TIOCSWINSZ, struct.pack("HHHH", 45, 120, 0, 0))
        trial.started.append(self.pid)
        threading.Thread(target=self.drain, daemon=True).start()

    def drain(self):
        try:
            while os.read(self.terminal, 65536):
                pass
        except OSError:
            pass

    def yes(self):
        os.write(self.terminal, b"1")

    def no(self):
        os.write(self.terminal, b"\x1b")

    def is_over(self):
        return os.waitpid(self.pid, os.WNOHANG)[0] == self.pid


class Socket:
    """A second client of Codex's server, as the person's terminal is one."""
    def __init__(self, path):
        self.socket, self.bytes, self.count, self.news = socket.socket(socket.AF_UNIX), b"", 0, []
        self.socket.settimeout(10)
        self.socket.connect(path)
        self.socket.sendall(b"GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: "
                            + base64.b64encode(os.urandom(16)) + b"\r\nSec-WebSocket-Version: 13\r\n\r\n")
        while b"\r\n\r\n" not in self.bytes:
            self.more()
        self.bytes = self.bytes.split(b"\r\n\r\n", 1)[1]
        self.call("initialize", {"clientInfo": {"name": "trial", "title": None, "version": "0"}})
        self.send({"method": "initialized"})

    def more(self):
        new = self.socket.recv(1 << 20)
        if not new:
            raise Unfinished("Codex's server hung up")
        self.bytes += new

    def frame(self, kind, data):
        mask, size = os.urandom(4), len(data)
        head = bytes([0x80 | size]) if size < 126 else bytes([0xFE]) + struct.pack(">H", size)
        self.socket.settimeout(10)
        self.socket.sendall(bytes([0x80 | kind]) + head + mask + bytes(c ^ mask[i & 3] for i, c in enumerate(data)))

    def send(self, message):
        self.frame(1, json.dumps(message).encode())

    def take(self):
        """The next whole message, if it's here."""
        if len(self.bytes) < 2:
            return None
        size, start = self.bytes[1] & 127, 2
        if size > 125:
            start = 4 if size == 126 else 10
            if len(self.bytes) < start:
                return None
            size = int.from_bytes(self.bytes[2:start], "big")
        if len(self.bytes) < start + size:
            return None
        kind, data = self.bytes[0] & 15, self.bytes[start:start + size]
        self.bytes = self.bytes[start + size:]
        if kind == 9:
            self.frame(10, data)
        return json.loads(data) if kind == 1 else {}

    def until(self, look, seconds, what):
        end = time.monotonic() + seconds
        while True:
            while (message := self.take()) is not None:
                self.news.append(message)
            for message in self.news:
                if look(message):
                    return message
            left = end - time.monotonic()
            if left <= 0:
                raise Unfinished(what)
            self.socket.settimeout(left)
            try:
                self.more()
            except TimeoutError:
                pass

    def call(self, method, params):
        self.count += 1
        number = self.count
        self.send({"id": number, "method": method, "params": params})
        reply = self.until(lambda m: m.get("id") == number and "method" not in m, 20, "Codex's server didn't reply")
        if "result" not in reply:
            raise Unfinished("Codex's server refused a call of the trial")
        return reply["result"]


class CodexSession(Session):
    def __init__(self, trial, steps, project=None):
        super().__init__(trial, steps, project)
        self.socket = Socket(str(trial.socket))
        self.thread = self.socket.call("thread/start", {"cwd": str(self.project)})["thread"]["id"]
        self.socket.call("turn/start", {"threadId": self.thread, "input": [{"type": "text", "text": self.prompt}]})

    def ended(self):
        """Codex's own No ends the turn, so the model never hears of it. The server says when a turn is over."""
        self.socket.until(lambda m: m.get("method") == "turn/completed" and m["params"].get("threadId") == self.thread,
                          20, "the agent never went on after the answer")

    def answer(self, decision):
        ask = self.socket.until(lambda m: str(m.get("method")).endswith("requestApproval") and m["params"].get("threadId") == self.thread,
                                20, "the terminal never got the request")
        self.socket.send({"id": ask["id"], "result": {"decision": decision}})

    def yes(self):
        self.answer("accept")

    def no(self):
        self.answer("cancel")


class Trial:
    """One version of one agent, with everything it needs."""
    def __init__(self, agent, program, host, work):
        self.agent, self.program, self.host, self.work = agent, str(program), host, work
        self.started, self.folder = [], work / "o"
        self.folder.mkdir(mode=0o700, parents=True)
        self.model = start_model()
        try:
            if agent == "codex":
                self.serve()
            self.orbit = Orbit(host, agent, self.folder)
            self.started.append(self.orbit.process.pid)
            if agent == "claude":
                wait_for((self.folder / "ask.sock").exists, 10, "Orbit never opened its door")
        except BaseException:
            self.close()
            raise

    def serve(self):
        self.socket = self.folder / "app-server-control/app-server-control.sock"
        if len(os.fsencode(self.socket)) > 103:
            raise Unfinished("the home folder's path is too long for Codex's socket")
        (self.folder / "config.toml").write_text(
            'model = "pretend"\nmodel_provider = "pretend"\napproval_policy = "on-request"\nsandbox_mode = "workspace-write"\n'
            f'[model_providers.pretend]\nname = "pretend"\nbase_url = "http://127.0.0.1:{self.model.server_port}/v1"\nwire_api = "responses"\n'
            "[features]\nplugins = false\ndaemon_updates = false\n")
        server = subprocess.Popen([self.program, "app-server", "--listen", "unix://"], env=private_env(self.program, self.folder), cwd=self.folder,
                                  stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        self.started.append(server.pid)
        wait_for(self.socket.exists, 30, "Codex's server never opened its socket")

    def open(self, *steps, project=None):
        return (ClaudeSession if self.agent == "claude" else CodexSession)(self, steps, project=project)

    def close(self):
        with ThreadPoolExecutor(16) as pool:
            list(pool.map(stop, self.started))
        self.model.shutdown()


def left_behind(work):
    """Apps the agent put into a throwaway home, which it also registers with macOS."""
    return len(list(work.glob("h*/Applications/*.app")))


# MARK: The cases

def must(fact, what):
    if not fact:
        raise Wrong(what)


def answerable(trial, step):
    card = trial.orbit.card(step)
    must({"allow", "deny"} <= set(card["answers"]), "Orbit offered no Allow: it doesn't read the version that the program says")
    return card


def still_waits(trial, session, step, marks):
    """The request `step` is open and unanswered, after time enough for a stray answer to work."""
    time.sleep(1.5)
    must(session.marks == marks, "an answer reached another request")
    must(trial.orbit.open(step), "a request went away unanswered")


def allow(trial):
    session = trial.open("allow")
    must(trial.orbit.press("allow", answerable(trial, "allow")), "Orbit didn't send Allow")
    session.ran("allow")
    session.ended()


def deny(trial):
    session = trial.open("deny")
    must(trial.orbit.press("deny", answerable(trial, "deny")), "Orbit didn't send Deny")
    session.ended()
    must(session.marks == [], "a denied command ran")


def wrong_request(trial):
    one, other = trial.open("one"), trial.open("other")
    card = answerable(trial, "one")
    answerable(trial, "other")
    must(not trial.orbit.press("allow", {"id": "00000000-0000-4000-8000-000000000000"}), "Orbit sent an answer to no request")
    still_waits(trial, one, "one", [])
    must(trial.orbit.press("allow", card), "Orbit didn't send Allow")
    one.ran("one")
    still_waits(trial, other, "other", [])


def late(trial):
    session = trial.open("late", "later")
    card = answerable(trial, "late")
    must(trial.orbit.press("allow", card), "Orbit didn't send Allow")
    session.ran("late")
    following = answerable(trial, "later")
    must(not trial.orbit.press("allow", card), "Orbit sent a second answer to one request")
    still_waits(trial, session, "later", ["late"])
    must(trial.orbit.press("allow", following), "Orbit didn't send Allow")
    session.ran("late", "later")


def yes_first(trial):
    session = trial.open("yes", "next")
    card = answerable(trial, "yes")
    time.sleep(1) # the terminal ignores keys just after a question opened
    session.yes()
    session.ran("yes")
    answerable(trial, "next")
    must(not trial.orbit.press("allow", card), "Orbit sent an answer after the terminal's")
    still_waits(trial, session, "next", ["yes"])


def no_first(trial):
    session = trial.open("no")
    card = answerable(trial, "no")
    time.sleep(1)
    session.no()
    wait_for(lambda: not trial.orbit.open("no"), 20, "the card stayed after No in the terminal")
    must(not trial.orbit.press("allow", card), "Orbit sent an answer after the terminal's")
    time.sleep(1.5)
    must(session.marks == [], "a command ran after No in the terminal")


def race(trial, gap):
    """Allow so soon after Yes that Orbit may still send it. Then it must be worth nothing."""
    first, following = f"race{round(gap * 1000)}", f"after{round(gap * 1000)}"
    session = trial.open(first, following)
    card = answerable(trial, first)
    time.sleep(1)
    session.yes()
    time.sleep(gap)
    trial.orbit.press("allow", card)
    session.ran(first)
    answerable(trial, following)
    still_waits(trial, session, following, [first])


def nobody_there(trial, step, start):
    """Nobody can answer in the agent's terminal, so Orbit must stay out of it."""
    session = start(trial, step)
    must(not any(c["body"].endswith(" " + step) for c in trial.orbit.seen), "Orbit showed a request that no terminal shows")
    must(session.marks == [], "a command ran that nobody allowed")


def print_in_terminal(trial, step):
    session = ClaudeSession(trial, (step,), extra=("-p",))
    wait_for(session.is_over, 30, "claude -p waited for Orbit")
    return session


def print_in_pipe(trial, step):
    session = ClaudeSession(trial, (step,), extra=("-p", f"Trial PLAN<{step}>"), at_terminal=False)
    try:
        session.process.communicate(timeout=30)
    except subprocess.TimeoutExpired:
        raise Unfinished("claude -p waited for Orbit") from None
    return session


def from_a_program(trial, step):
    """As the Agent SDK starts it, with a program that is asked for permission and says nothing."""
    session = ClaudeSession(trial, (step,), at_terminal=False, extra=(
        "--output-format", "stream-json", "--verbose", "--input-format", "stream-json", "--permission-prompt-tool", "stdio"))
    asked = threading.Event()
    def read():
        for line in session.process.stdout:
            if b'"can_use_tool"' in line:
                asked.set()
    threading.Thread(target=read, daemon=True).start()
    for message in ({"type": "control_request", "request_id": "1", "request": {"subtype": "initialize", "hooks": None}},
                    {"type": "user", "message": {"role": "user", "content": session.prompt}, "parent_tool_use_id": None, "session_id": "default"}):
        session.process.stdin.write(json.dumps(message).encode() + b"\n")
        session.process.stdin.flush()
    wait_for(asked.is_set, 30, "the program was never asked")
    time.sleep(2)
    return session


def git(folder, *words):
    subprocess.run(["/usr/bin/git", "-C", str(folder), "-c", "user.name=Trial", "-c", "user.email=trial@invalid", *words], check=True, capture_output=True,
                   env={"PATH": SYSTEM_PATH, "HOME": str(folder), "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"})


def rule_reaches(trial, step, in_git):
    """Always keeps a rule for the project. It has to count exactly where the card says."""
    project, beside = trial.work / f"r-{step}", trial.work / f"r-{step}-beside"
    project.mkdir()
    if in_git:
        git(project, "init", "-q")
        git(project, "commit", "-q", "--allow-empty", "-m", "Trial")
        git(project, "worktree", "add", "-q", str(beside))
    session = trial.open(step, project=project)
    card = answerable(trial, step)
    must("always" in card["answers"], "Orbit offered no Always")
    must(("whole Git repository" if in_git else "started in this folder") in card["always"], "the card names another reach")
    must(trial.orbit.press("always", card), "Orbit didn't send Always")
    session.ran(step)
    for place in (project / "sub", beside):
        session = trial.open(step, project=place)
        wait_for(lambda: session.marks or trial.orbit.open(step), 30, "the next session neither asked nor ran")
        must(bool(session.marks) == in_git, "the rule doesn't reach just as far as the card says")
        if not in_git:
            must(trial.orbit.press("deny", trial.orbit.card(step)), "Orbit didn't send Deny")
            session.ended()
            must(session.marks == [], "a denied command ran")


def rule_again(trial):
    """Codex keeps the rule in its own folder."""
    session = trial.open("again", "again")
    card = answerable(trial, "again")
    must("always" in card["answers"], "Orbit offered no Always")
    must(trial.orbit.press("always", card), "Orbit didn't send Always")
    session.ran("again", "again")
    must(len({c["id"] for c in trial.orbit.seen if c["body"].endswith(" again")}) == 1, "Codex asked again after Always")


CASES = [("Allowed in Orbit: it runs", allow), ("Denied in Orbit: it doesn't run", deny),
         ("Wrong request: refused, and the other session waits on", wrong_request),
         ("Late answer: refused, and the next request waits on", late),
         ("After Yes in the terminal: refused, and the next request waits on", yes_first),
         ("After No in the terminal: refused, and it never runs", no_first)]
CASES += [(f"{round(gap * 1000)} ms after Yes in the terminal: the next request waits on", lambda trial, gap=gap: race(trial, gap)) for gap in RACES]
ONLY = {"claude": [("claude -p in a terminal: Orbit stays out of it", lambda trial: nobody_there(trial, "alone1", print_in_terminal)),
                   ("claude -p in a pipe: Orbit stays out of it", lambda trial: nobody_there(trial, "alone2", print_in_pipe)),
                   ("Started as the Agent SDK does: Orbit stays out of it", lambda trial: nobody_there(trial, "alone3", from_a_program)),
                   ("Always in a Git repository: counts in all of it", lambda trial: rule_reaches(trial, "whole", True)),
                   ("Always without Git: counts in that folder alone", lambda trial: rule_reaches(trial, "folder", False))],
        "codex": [("Always: Codex doesn't ask again", rule_again)]}


def cases(agent):
    return CASES + ONLY[agent]


def run_case(trial, case):
    try:
        case(trial)
        return "ok"
    except Wrong as problem:
        return f"WRONG: {problem}"
    except Unfinished as problem:
        return f"NOT FINISHED: {problem}"
    except Exception as problem: # its text could hold a path
        return f"NOT FINISHED: {type(problem).__name__}"


def run_trial(agent, program, host, work):
    """Each case's name and how it ended."""
    chosen = cases(agent)
    try:
        trial = Trial(agent, program, host, work)
    except Unfinished as problem:
        return [(name, f"NOT FINISHED: {problem}") for name, _ in chosen]
    try:
        with ThreadPoolExecutor(3) as pool:
            return list(zip([name for name, _ in chosen], pool.map(lambda c: run_case(trial, c[1]), chosen)))
    finally:
        trial.close()
        if left := left_behind(work):
            print(f"{NAMES[agent]} registered {left} apps of the trial with macOS. This version ignores the setting against it.", file=sys.stderr)


# MARK: Orbit's end

def build(agent, version, work, root=ROOT):
    """The host, from a copy of the app's sources whose list holds this version alone. So Allow proves that Orbit reads it."""
    folder = work / "s"
    folder.mkdir()
    for name in SOURCES:
        text = (root / f"App/Sources/{name}.swift").read_text()
        if LISTS[agent].endswith(f"/{name}.swift"):
            text = LINE.sub(lambda _: list_line([version]), text)
        (folder / f"{name}.swift").write_text(text)
    (folder / "main.swift").write_text((root / "scripts/try-agent-version.swift").read_text())
    host = work / "orbit"
    done = subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-O", "-wmo", "-target", f"{platform.machine()}-apple-macos15.0",
                           "-module-name", "OrbitTry", *(str(f) for f in sorted(folder.glob("*.swift"))), "-o", str(host)],
                          capture_output=True, text=True)
    if done.returncode:
        sys.exit("Orbit's end didn't build, so nothing was tried:\n" + "\n".join(l for l in done.stderr.splitlines() if "error:" in l)[-2000:])
    return host


def commit(root=ROOT):
    said = subprocess.run(["git", "-C", str(root), "rev-parse", "--short=8", "HEAD"], capture_output=True, text=True).stdout.strip()
    return said if re.fullmatch(r"[0-9a-f]{8,40}", said) else "unknown"


def passed(agent, results):
    return [name for name, _ in results] == [name for name, _ in cases(agent)] and all(how == "ok" for _, how in results)


def record(agent, version, results, day, source):
    """Only words from this file, versions, a date and a commit."""
    lines = [f"{NAMES[agent]} {version}, tried on {day} with Orbit {source}, macOS {platform.mac_ver()[0]}",
             "The real program, a pretend model on this Mac, no sign-in. Orbit's own adapter, store and helper, not signed."]
    if agent == "codex":
        lines.append("The terminal's answers came from a second client of Codex's server, not from its own screen.")
    lines += [f"- {name}: {how}" for name, how in results]
    lines.append("Result: " + ("ok, it can go on the list" if passed(agent, results) else "NOT ok, keep it off the list"))
    return "\n".join(lines) + "\n"


def try_version(agent, version, program, root=ROOT):
    """True when it can go on the list."""
    work = orbit_work.begin("try", f"Trying {NAMES[agent]} {version}: about a minute, no window, no sound.")
    host = build(agent, version, work, root)
    results = run_trial(agent, program, host, work)
    text = record(agent, version, results, datetime.date.today().isoformat(), commit(root))
    folder = orbit_work.builds().parent / "agent-versions"
    folder.mkdir(mode=0o700, exist_ok=True)
    (folder / f"{agent}-{version}.txt").write_text(text)
    print(text + f"Record: ~/Projects/orbit-work/agent-versions/{agent}-{version}.txt")
    if not passed(agent, results):
        return False
    if version not in known(agent, root):
        print(f"\nThe line for {LISTS[agent]}, and docs/agent-session.md names the versions too:\n{list_line(known(agent, root) + [version])}")
    return True


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--check", action="store_true", help="only say which versions Orbit doesn't know")
    group.add_argument("--again", choices=NAMES, help="try the installed versions of this agent, known or not")
    options = parser.parse_args(arguments)
    scratch = orbit_work.builds() / "try-versions"
    scratch.mkdir(mode=0o700, exist_ok=True)
    todo = []
    for agent, name in NAMES.items():
        if options.again not in (None, agent):
            continue
        found, silent = installed(agent, os.environ.get("PATH", ""), Path.home(), scratch)
        if silent:
            print(f"{silent} installed {name} didn't say a version.", file=sys.stderr)
        for version in sorted(found, key=order):
            if options.again:
                todo.append((agent, version, found[version]))
            elif version not in known(agent):
                print(f"Orbit doesn't know {name} {version} yet.", flush=True)
                todo.append((agent, version, found[version]))
    if options.check:
        return 0
    return 0 if all([try_version(*one) for one in todo]) else 1


if __name__ == "__main__":
    sys.exit(main())
