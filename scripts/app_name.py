#!/usr/bin/env python3
"""The app is called Soltro. Its inner names still say Orbit, on purpose: people's history, settings and permissions hang on them.

  scripts/app_name.py            list every visible text that still says Orbit (exit 1 if there is one)
  scripts/app_name.py --write    change those texts, in the app, the docs for people and the probes. Can be run again.
  scripts/app_name.py --kept     list the texts with Orbit that stay, each with its reason

It reads the text inside Swift strings, never code, comments or the code inside \\(…)."""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OLD, NEW = "Orbit", "Soltro"

SWIFT = ("App/Sources", "ChatHelper", "ClaudeHelper", "Packages/ClipCore/Sources/ClipCore")
PROBES = "App/Tests"
# In these files only the lines that a person sees.
KEYS = {
    "project.yml": r"^\s*(CFBundleName|NS\w+UsageDescription):",
    "App/Info.plist": r"^\s*<string>(?!Orbit</string>)",  # CFBundleDisplayName stays: it has to be the name of the file
    "App/Resources/en.lproj/InfoPlist.strings": r'^"',
    "BrowserExtension/extension/manifest.json": r'^\s*"(name|short_name|description)":',
}
DOCS = (
    "README.md", "THIRD_PARTY_NOTICES.md", "BrowserExtension/README.md",
    "App/Resources/Assets.xcassets/CompanyLogos/README.md",
    "docs/agent-discovery-checks.md", "docs/agent-session.md", "docs/cutover.md", "docs/drafts/README-public.md", "docs/first-run.md",
    "docs/hand-checks.md", "docs/orbit-workspace.md", "docs/owner-runbook.md", "docs/privacy.md", "docs/uninstall.md",
)

# (file name, or "" for any; the text that stays; why). A text here is left alone wherever it stands inside a longer one.
KEEP = (
    ("", "Orbit Secure Texts", "a folder that people already have files in"),
    ("", "Orbit: T3 Code", "the name of the key in the keychain"),
    ("", "Orbit Test Copy", "the test copy that scripts/prepare_test_copy.py makes"),
    ("README.md", "called Orbit until December 2026", "says what the name was"),
)
# The same, but only when it is the whole string.
KEEP_WHOLE = (
    ("BenchStoreLease.swift", "Orbit", "the folder with the history"),
    ("AgentLook.swift", "Orbit", "a loading picture named after the movement, and its saved setting"),
    ("PanelBackgrounds.swift", "Orbit Graphite", "the saved setting; the menu shows its title"),
)

# Orbit as a word of its own. Not OrbitSettings, com.sunnybagal.orbit, Orbit.app, Application Support/Orbit or MacOS/Orbit.
WORD = re.compile(rf"(?:(?<![\w./-])|(?<=\\n)|(?<=\\t)){OLD}(?![\w/]|\.(?:app|xcodeproj|entitlements|sqlite|zip|dmg)\b)")
# "An Orbit window" becomes "A Soltro window".
ARTICLE = re.compile(rf"\b([Aa])n (?={NEW}\b)")
# A name of a menu, window or button that a doc sets as code.
NAMED = re.compile(rf"(?:About|Quit) {OLD}|{OLD} (?:Settings|Library)|Open {OLD} Library…?|Allow and Deny from {OLD}")

QUOTE = re.compile(r'#*"')
PATTERN = re.compile(r"/(?![ /*])(?:\\.|[^/\\\n])+/|#/.*?/#")  # a regular expression may hold a quotation mark


def literals(source):
    """(start, end, string) for each stretch of text in a Swift string. `string` tells which stretches belong together."""
    found, at, size, count = [], 0, len(source), 0

    def string(at):
        nonlocal count
        count += 1
        me = count
        hashes = 0
        while source[at] == "#":
            hashes, at = hashes + 1, at + 1
        quote = '"""' if source.startswith('"""\n', at) else '"'  # #"""# is one quotation mark
        at += len(quote)
        closing, escape, begin = quote + "#" * hashes, "\\" + "#" * hashes, at
        while at < size:
            if source.startswith(closing, at):
                found.append((begin, at, me))
                return at + len(closing)
            if source.startswith(escape, at):
                at += len(escape)
                if source[at] == "(":
                    found.append((begin, at - len(escape), me))
                    begin = at = code(at + 1, nested=True)
                else:
                    at += 1
            elif source[at] == "\n" and quote == '"':
                raise ValueError(f"a string that does not end, line {source.count(chr(10), 0, at) + 1}")
            else:
                at += 1
        raise ValueError("a string that does not end")

    def code(at, nested=False):
        depth = 0
        while at < size:
            if source.startswith("//", at):
                end = source.find("\n", at)
                at = size if end < 0 else end
            elif source.startswith("/*", at):
                level, at = 1, at + 2
                while level and at < size:
                    step = {"/*": 1, "*/": -1}.get(source[at:at + 2], 0)
                    level, at = level + step, at + (2 if step else 1)
            elif QUOTE.match(source, at):
                at = string(at)
            elif (pattern := PATTERN.match(source, at)) and source[max(0, at - 40):at].rstrip(" ")[-1:] in "(,:=[{\n":
                at = pattern.end()
            else:
                if source[at] == "(":
                    depth += 1
                elif source[at] == ")":
                    if nested and not depth:
                        return at + 1
                    depth -= 1
                at += 1
        return at

    code(at)
    return sorted(found)


def renamed(text, file="", whole=False, kept=None):
    """`text` with the new name. What has to stay is noted in `kept` with its reason."""
    if whole:
        for name, stays, why in KEEP_WHOLE:
            if text == stays and Path(file).name == name:
                if kept is not None:
                    kept.append((text, why))
                return text
    safe = []
    for name, stays, why in KEEP:
        if name in ("", Path(file).name):
            for hit in re.finditer(re.escape(stays), text):
                safe.append(hit.span())
                if kept is not None:
                    kept.append((stays, why))
    changed = WORD.sub(lambda hit: hit[0] if any(a <= hit.start() < b for a, b in safe) else NEW, text)
    return ARTICLE.sub(r"\1 ", changed) if changed != text else text


def swift(source, file, kept=None):
    out, last, spans = [], 0, literals(source)
    parts = {}
    for _, _, string in spans:
        parts[string] = parts.get(string, 0) + 1
    for begin, end, string in spans:
        out += [source[last:begin], renamed(source[begin:end], file, parts[string] == 1, kept)]
        last = end
    return "".join(out) + source[last:]


def doc(source, file, kept=None):
    """Prose changes. Blocks and `code` stay, except a menu's or window's name; so do the targets of links."""
    out, block = [], False
    for line in source.splitlines(keepends=True):
        fence = line.lstrip().startswith("```")
        if fence or block:
            block = block != fence
            out.append(line)
            continue
        pieces = re.split(r"(`[^`]*`|\]\([^)]*\)|<[^>]*>)", line)
        for i, piece in enumerate(pieces):
            if i % 2 == 0:
                pieces[i] = renamed(piece, file, kept=kept)
            elif piece[0] == "`":
                pieces[i] = NAMED.sub(lambda hit: hit[0].replace(OLD, NEW), piece)
        out.append(ARTICLE.sub(r"\1 ", "".join(pieces)))
    return "".join(out)


def keyed(source, file, kept=None):
    shown = re.compile(KEYS[file])
    return "".join(renamed(line, file, kept=kept) if shown.match(line) else line for line in source.splitlines(keepends=True))


def app_words(root=ROOT):
    """All the app's texts, with the new name, to know which of a probe's texts are the app's."""
    return "\n".join(text for path in swift_files(root) for text in stretches(renamed_file(path, root)[1]))


def stretches(source):
    return [source[a:b] for a, b, _ in literals(source)]


def probe(source, file, words):
    """Only texts that the app says. A probe's own made-up data and messages may go on saying Orbit."""
    out, last = [], 0
    for begin, end, _ in literals(source):
        text = source[begin:end]
        new = renamed(text, file)
        out += [source[last:begin], new if new != text and len(new) > len(NEW) + 2 and new.strip() in words else text]
        last = end
    return "".join(out) + source[last:]


def swift_files(root=ROOT):
    return [path for folder in SWIFT for path in sorted((root / folder).rglob("*.swift"))]


def renamed_file(path, root=ROOT, kept=None):
    file, source = path.relative_to(root).as_posix(), path.read_text(encoding="utf-8")
    change = keyed if file in KEYS else doc if file in DOCS else swift
    return source, change(source, file, kept)


def changes(root=ROOT, probes=True, kept=None):
    """[(path, source, source with the new name)] for each file that still says Orbit where a person can read it."""
    paths = swift_files(root) + [root / file for file in (*KEYS, *DOCS)]
    found = [(path, *renamed_file(path, root, kept)) for path in paths]
    if probes:
        words = app_words(root)
        for path in sorted((root / PROBES).rglob("*.swift")):
            source = path.read_text(encoding="utf-8")
            found.append((path, source, probe(source, path.name, words)))
    return [item for item in found if item[1] != item[2]]


def listed(found, root=ROOT):
    lines = []
    for path, old, new in found:
        for number, (a, b) in enumerate(zip(old.split("\n"), new.split("\n")), 1):
            if a != b:
                lines.append(f"{path.relative_to(root)}:{number}: {a.strip()}")
    return lines


def main(arguments):
    if arguments not in ([], ["--write"], ["--kept"]):
        print(__doc__)
        return 2
    kept = []
    found = changes(kept=kept)
    if arguments == ["--kept"]:
        for text, why in sorted(set(kept)):
            print(f"{text}: {why}")
        return 0
    print("\n".join(listed(found)))
    if arguments == ["--write"]:
        for path, _, new in found:
            path.write_text(new, encoding="utf-8")
        print(f"changed {len(listed(found))} lines in {len(found)} files")
        return 0
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
