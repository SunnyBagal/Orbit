"""Empties the clipboard after a check, but only while it still holds the made-up clip that the check put there.

It never reads what was copied. macOS counts every change of the clipboard, and each helper notes the number
of its own last change. The clipboard is emptied only while that number stands: any copy made since raises it."""

import json
import os
import re
import subprocess

import orbit_work


CLIPBOARD = """ObjC.import('AppKit');
function run(a) {
  const board = a[0] ? $.NSPasteboard.pasteboardWithName(a[0]) : $.NSPasteboard.generalPasteboard;
  const count = Number(board.changeCount);
  if (a[1]) {
    if (Number(a[1]) !== count) return 'changed';
    board.clearContents;
    return 'emptied';
  }
  const types = ObjC.deepUnwrap(board.types) || [];
  // Only this mark is read, never a clip: it names the program that made the copy.
  const source = types.includes('org.nspasteboard.source') ? ObjC.unwrap(board.stringForType('org.nspasteboard.source')) : '';
  return JSON.stringify({count, by_orbit: types.includes('com.sunnybagal.orbit.item-id'),
                         test_clip: source === undefined || source.startsWith('com.sunnybagal.orbit.test')});
}"""


PATIENCE = 20  # seconds. If macOS ever shows a question first, a step says so instead of hanging


def ask(*arguments, run=subprocess.run):
    done = run(["/usr/bin/osascript", "-l", "JavaScript", "-e", CLIPBOARD, *arguments], capture_output=True, text=True,
               timeout=PATIENCE)
    if done.returncode:
        raise ValueError("the clipboard can't be looked at")
    return done.stdout.strip()


def look(board="", run=subprocess.run):
    """{count, by_orbit: an Orbit wrote it, test_clip: marked as one of the checks' own clips}"""
    return json.loads(ask(board, run=run))


def empty(count, board="", run=subprocess.run):
    """True if it was emptied, False if something else was copied since."""
    return ask(board, str(count), run=run) == "emptied"


def note(run=subprocess.run):
    """The file for the number. It carries the clipboard server's start, because a new login counts from 0 again.
    Only this user's server, in UTC: neither a second user nor another time zone may change the name."""
    listed = run(["/usr/bin/env", "LC_ALL=C", "TZ=UTC", "/bin/ps", "-xww", "-U", str(os.getuid()), "-o", "pid=,lstart=,comm="],
                 capture_output=True, text=True)
    servers = [line.split() for line in listed.stdout.splitlines() if line.endswith(" /usr/libexec/pboard")]
    if listed.returncode or not servers:
        raise ValueError("the clipboard server can't be found")
    started = "-".join("_".join(fields[:-1]) for fields in sorted(servers))
    return orbit_work.builds() / ("own-clip-" + re.sub(r"[^\w-]", "", started))


def noted(path):
    try:
        text = path.read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        return None
    return int(text) if text.isdecimal() else None
