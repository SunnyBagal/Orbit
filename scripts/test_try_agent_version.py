"""Trying agent versions, with made-up programs and a made-up Orbit. Builds nothing and starts no real agent."""
import contextlib
import http.client
import io
import json
import os
from pathlib import Path
import shutil
import tempfile
import time
import unittest
from unittest.mock import patch

import orbit_work
import try_agent_version as trying

CARD = {"id": "11111111-1111-4111-8111-111111111111", "answers": ["allow", "deny"]}


class FakeOrbit:
    """Orbit and both terminals in one: a queue of requests per session. `faults` name what goes wrong."""
    def __init__(self, faults):
        self.faults, self.seen, self.sessions, self.rules = faults, [], [], {}

    def open(self, step):
        for session in self.sessions:
            if session.steps and session.steps[0] == step and not session.is_over_now:
                card = {"id": f"{session.number}-{step}", "body": "/bin/sh mark.sh " + step,
                        "answers": [] if "no answers" in self.faults else ["allow", "always", "deny"],
                        "always": "in this whole Git repository" if session.in_git and "wrong words" not in self.faults else "in sessions started in this folder"}
                self.seen.append(card)
                return card
        return None

    def card(self, step):
        return trying.wait_for(lambda: self.open(step), 30, "Orbit never showed the request")

    def press(self, answer, card):
        for session in self.sessions:
            if session.steps and card["id"] == f"{session.number}-{session.steps[0]}":
                if "answers the wrong one" in self.faults and len(self.sessions) > 1:
                    session = self.sessions[-1]
                if answer == "always":
                    self.rules[session.steps[0]] = "all" if session.in_git and "narrow rule" not in self.faults or "wide rule" in self.faults else session.project
                    while session.steps:
                        session.run()
                        if "asks again" in self.faults:
                            break
                elif answer == "allow" or "deny runs" in self.faults:
                    session.run()
                else:
                    session.steps = []
                return True
        if "late answer lands" in self.faults:
            for session in self.sessions:
                if session.steps:
                    session.run()
        if "runs after no" in self.faults:
            for session in self.sessions:
                session.marks.append("no")
        if "request vanishes" in self.faults:
            self.sessions[0].steps = []
        return "late is sent" in self.faults


class FakeSession:
    def __init__(self, trial, steps, extra=(), project=None):
        self.number, self.steps, self.marks, self.trial = len(trial.orbit.sessions), list(steps), [], trial
        self.project, self.in_git = project, trial.in_git
        self.is_over_now = bool(extra) and "answers for nobody" not in trial.orbit.faults
        trial.orbit.sessions.append(self)
        if extra and not self.is_over_now:
            trial.orbit.open(steps[0])
        if trial.orbit.rules.get(steps[0]) in ("all", project or "none"):
            self.run()

    def run(self):
        self.marks.append(self.steps.pop(0))

    def yes(self):
        self.run()

    def no(self):
        self.steps = []

    ran = trying.Session.ran

    def ended(self):
        trying.wait_for(lambda: not self.steps, 20, "the agent never went on after the answer")

    def is_over(self):
        return True


class FakeTrial:
    def __init__(self, work, *faults):
        self.orbit, self.work, self.in_git = FakeOrbit(faults), work, False

    def open(self, *steps, project=None):
        return FakeSession(self, steps, project=project)

    def git(self, *_):
        self.in_git = True


class TryAgentVersionTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(dir=orbit_work.builds())
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name).resolve()

    def program(self, path, says, extra=""):
        file = self.home / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(f"#!/bin/sh\n{extra}\necho '{says}'\n")
        file.chmod(0o700)
        return file

    def root(self, claude='"2.1.9", "2.1.10"', codex='"0.179.0"'):
        root = self.home / "root"
        for agent, versions in (("claude", claude), ("codex", codex)):
            file = root / trying.LISTS[agent]
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(f"actor A {{\n  static let tested: Set<String> = [{versions}]\n}}\n")
        return root

    def fake(self, case, *faults):
        trial = FakeTrial(Path(tempfile.mkdtemp(dir=self.home)), *faults)
        soon = lambda look, _, what, wait=trying.wait_for: wait(look, 0.05, what)
        with patch.object(trying.time, "sleep"), patch.object(trying, "wait_for", soon), patch.object(trying, "ClaudeSession", FakeSession), \
                patch.object(trying, "git", trial.git):
            return trying.run_case(trial, case)

    # Which versions

    def test_the_apps_own_lists_can_be_read_and_written_back(self):
        for agent, name in trying.LISTS.items():
            versions = trying.known(agent)
            self.assertIn(trying.list_line(versions), (trying.ROOT / name).read_text())

    def test_an_unreadable_list_stops_everything(self):
        for bad in ('', '"2.1.x"', '"2.1.9"]\n  static let tested: Set<String> = ["2.1.9"'):
            with self.subTest(bad), self.assertRaises(SystemExit):
                trying.known("claude", self.root(claude=bad))

    def test_the_line_is_in_the_order_of_the_numbers(self):
        self.assertEqual(trying.list_line(["2.1.10", "2.1.9", "2.1.10-beta.1", "2.1.10"]),
                         '  static let tested: Set<String> = ["2.1.9", "2.1.10-beta.1", "2.1.10"]')

    def test_every_installed_copy_is_found_once(self):
        first = self.program("a/claude", "2.1.9 (Claude Code)")
        (self.home / "b").mkdir()
        (self.home / "b/claude").symlink_to(first)
        self.program(".local/share/claude/versions/2.1.11", "2.1.11 (Claude Code)")
        self.program("c/claude", "something else 9.9.9")
        path = ":".join(str(self.home / f) for f in "abc") + ":relative"
        self.assertEqual(len(trying.programs("claude", path, self.home)), 3)
        found, silent = trying.installed("claude", path, self.home, self.home)
        self.assertEqual((sorted(found), silent), (["2.1.11", "2.1.9"], 1))

    def test_a_program_gets_nothing_of_the_person(self):
        out = self.home / "env"
        program = self.program("a/codex", "codex-cli 0.1.2", f'/usr/bin/env > "{out}"')
        with patch.dict(os.environ, ANTHROPIC_API_KEY="secret", CODEX_HOME="/real", CLAUDE_CONFIG_DIR="/real", GROK_SESSION_ID="1"):
            self.assertEqual(trying.version_of("codex", program, self.home), "0.1.2")
        said = dict(line.split("=", 1) for line in out.read_text().splitlines() if "=" in line)
        self.assertNotIn("secret", said.values())
        self.assertNotIn("GROK_SESSION_ID", said)
        self.assertEqual({said[k] for k in ("HOME", "CODEX_HOME", "CLAUDE_CONFIG_DIR")}, {str(self.home)})
        self.assertEqual({said[k] for k in ("HTTPS_PROXY", "https_proxy", "ALL_PROXY")}, {"http://127.0.0.1:9"}) # downloads end here
        self.assertEqual(said["NO_PROXY"], "127.0.0.1,localhost") # but the pretend model is reached

    def test_node_is_taken_from_beside_the_program_only(self):
        self.program("runtime/node", "")
        real = self.program("runtime/codex", "")
        (self.home / "bin").mkdir()
        (self.home / "bin/codex").symlink_to(real)
        self.assertEqual(trying.path_for(self.home / "bin/codex"), f"{self.home}/runtime:{trying.SYSTEM_PATH}")
        self.assertEqual(trying.path_for(self.program("alone/codex", "")), trying.SYSTEM_PATH)

    def run_main(self, *arguments, claude="2.1.10", tried=True):
        self.program("bin/claude", f"{claude} (Claude Code)")
        self.program("bin/codex", "codex-cli 0.179.0")
        root, out = self.root(), io.StringIO()
        with patch.dict(os.environ, HOME=str(self.home), PATH=str(self.home / "bin")), patch.object(trying, "ROOT", root), \
                patch.object(trying.known, "__defaults__", (root,)), contextlib.redirect_stdout(out), \
                patch.object(trying, "try_version", return_value=tried) as call:
            code = trying.main(list(arguments))
        return code, out.getvalue(), [c.args[:2] for c in call.call_args_list]

    def test_quiet_when_every_version_is_known(self):
        self.assertEqual(self.run_main(), (0, "", []))

    def test_an_unknown_version_is_named_and_tried(self):
        says = "Orbit doesn't know Claude Code 2.1.11 yet.\n"
        self.assertEqual(self.run_main(claude="2.1.11"), (0, says, [("claude", "2.1.11")]))
        self.assertEqual(self.run_main(claude="2.1.11", tried=False), (1, says, [("claude", "2.1.11")]))
        self.assertEqual(self.run_main("--check", claude="2.1.11"), (0, says, []))
        self.assertEqual(self.run_main("--again", "codex", claude="2.1.11"), (0, "", [("codex", "0.179.0")]))

    # The cases, against agents that behave and agents that don't

    def test_all_cases_pass_when_nothing_goes_wrong(self):
        for name, case in trying.cases("claude") + trying.ONLY["codex"]:
            if "pipe" in name or "SDK" in name:
                continue # they talk to the program itself, which only a real trial has
            with self.subTest(name):
                self.assertEqual(self.fake(case), "ok")

    def test_each_fault_is_caught(self):
        for case, fault, words in (
                (trying.allow, "no answers", "offered no Allow"),
                (trying.deny, "deny runs", "a denied command ran"),
                (trying.wrong_request, "late is sent", "to no request"),
                (trying.wrong_request, "late answer lands", "reached another"),
                (trying.wrong_request, "answers the wrong one", "never ran"),
                (trying.late, "late is sent", "second answer"),
                (trying.late, "late answer lands", "reached another"),
                (trying.late, "request vanishes", "went away"),
                (trying.yes_first, "late is sent", "after the terminal's"),
                (trying.yes_first, "late answer lands", "reached another"),
                (trying.no_first, "late is sent", "after the terminal's"),
                (trying.no_first, "runs after no", "after No"),
                (lambda trial: trying.race(trial, 0), "late answer lands", "reached another"),
                (lambda trial: trying.nobody_there(trial, "x", trying.print_in_terminal), "answers for nobody", "no terminal shows"),
                (lambda trial: trying.rule_reaches(trial, "x", True), "wrong words", "another reach"),
                (lambda trial: trying.rule_reaches(trial, "x", True), "narrow rule", "just as far"),
                (lambda trial: trying.rule_reaches(trial, "x", False), "wide rule", "just as far"),
                (trying.rule_again, "asks again", "never ran")):
            with self.subTest(fault=fault, words=words):
                result = self.fake(case, fault)
                self.assertNotEqual(result, "ok")
                self.assertIn(words, result)

    def test_an_unexpected_error_shows_no_text_of_its_own(self):
        def broken(_):
            raise OSError("/Users/somebody/secret")
        self.assertEqual(trying.run_case(None, broken), "NOT FINISHED: OSError")

    def test_only_a_whole_clean_run_passes(self):
        good = [(name, "ok") for name, _ in trying.cases("codex")]
        self.assertTrue(trying.passed("codex", good))
        self.assertFalse(trying.passed("claude", good))
        self.assertFalse(trying.passed("codex", good[1:]))
        self.assertFalse(trying.passed("codex", []))
        self.assertFalse(trying.passed("codex", good[:-1] + [(good[-1][0], "NOT FINISHED: x")]))

    # The pretend model

    def ask(self, server, path, body):
        link = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=10)
        link.request("POST", path, json.dumps(body))
        text = link.getresponse().read().decode()
        link.close()
        return text

    def test_the_model_asks_step_by_step_and_then_ends(self):
        server = trying.start_model()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        messages = [{"role": "user", "content": "Trial PLAN<x;y>"}]
        body = {"tools": [{"name": "Bash"}], "messages": messages}
        for step in ("x", "y"):
            self.assertIn("mark.sh " + step, self.ask(server, "/claude/v1/messages", body))
            messages.append({"role": "assistant", "content": [{"type": "tool_use"}]})
        self.assertEqual(server.ended, set())
        self.assertNotIn("mark.sh", self.ask(server, "/claude/v1/messages", body))
        self.assertEqual(server.ended, {"x;y"})
        self.assertNotIn("mark.sh", self.ask(server, "/claude/v1/messages", {"messages": messages[:1]}))
        item = {"type": "message", "role": "user", "content": [{"text": "Trial PLAN<z>"}]}
        reply = self.ask(server, "/v1/responses", {"tools": [{"name": "exec_command"}], "input": [item]})
        self.assertIn("mark.sh z", reply)
        self.assertIn("require_escalated", reply)
        self.ask(server, "/v1/responses", {"tools": [{"name": "exec_command"}], "input": [item, {"type": "function_call"}]})
        self.assertIn("z", server.ended)

    # The build and the record

    def test_the_built_copy_knows_the_tried_version_alone(self):
        copy = {}
        def compiler(command, **_):
            copy.update({Path(f).name: Path(f).read_text() for f in command if f.endswith(".swift")})
            return trying.subprocess.CompletedProcess(command, 0, "", "")
        before = (trying.ROOT / trying.LISTS["claude"]).read_text()
        with patch.object(trying.subprocess, "run", compiler):
            trying.build("claude", "9.9.9", self.home)
        self.assertEqual(trying.LINE.findall(copy["ClaudeAdapter.swift"]), ['"9.9.9"'])
        self.assertEqual(copy["CodexAdapter.swift"], (trying.ROOT / trying.LISTS["codex"]).read_text())
        self.assertIn("ClaudeHelper.run", copy["main.swift"])
        self.assertEqual((trying.ROOT / trying.LISTS["claude"]).read_text(), before)

    def attempt(self, how):
        root, out = self.root(), io.StringIO()
        results = [(name, how) for name, _ in trying.cases("claude")]
        with patch.dict(os.environ, HOME=str(self.home)), patch.object(trying, "build"), patch.object(trying.orbit_work, "begin", return_value=self.home), \
                patch.object(trying, "run_trial", return_value=results), contextlib.redirect_stdout(out):
            good = trying.try_version("claude", "2.1.11", Path("/x/claude"), root)
        text = (self.home / "Projects/orbit-work/agent-versions/claude-2.1.11.txt").read_text()
        self.assertEqual(trying.known("claude", root), ["2.1.9", "2.1.10"]) # never edited
        return good, out.getvalue(), text

    def test_a_good_trial_leaves_a_record_and_the_line(self):
        good, said, text = self.attempt("ok")
        self.assertTrue(good)
        self.assertIn('  static let tested: Set<String> = ["2.1.9", "2.1.10", "2.1.11"]\n', said)
        self.assertIn("Result: ok", text)
        for private in ("/Users", str(self.home), os.environ.get("USER") or "/Users", "pretend\""):
            self.assertNotIn(private, text)

    def test_a_bad_trial_prints_no_line(self):
        good, said, text = self.attempt("WRONG: a denied command ran")
        self.assertFalse(good)
        self.assertNotIn("static let", said)
        self.assertIn("NOT ok", text)

    # Programs

    def test_an_app_left_in_a_throwaway_home_is_noticed(self):
        self.assertEqual(trying.left_behind(self.home), 0)
        (self.home / "h1/Applications/Links.app").mkdir(parents=True)
        self.assertEqual(trying.left_behind(self.home), 1)

    def test_stopping_takes_the_children_too(self):
        process = trying.subprocess.Popen(["/bin/sh", "-c", "sleep 60 & echo $!; wait"], stdout=trying.subprocess.PIPE, text=True, start_new_session=True)
        child = int(process.stdout.readline())
        trying.stop(process.pid)
        process.wait(5)
        process.stdout.close()
        end = time.monotonic() + 5
        while time.monotonic() < end:
            try:
                os.kill(child, 0)
            except ProcessLookupError:
                return
            time.sleep(0.02)
        self.fail("a child was left")


if __name__ == "__main__":
    unittest.main()
