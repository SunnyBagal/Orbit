"""What the owner's two scripts start: run.sh word for word, and every program owner-session.sh names. The texts are read;
of the scripts only step B09 is run, with every program and the app's path replaced."""
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
RUN = HERE.parent / "tools/acceptance-driver/run.sh"
OWNER = HERE / "owner-session.sh"


def code(text):
    """The lines of a script that do something: no comments, no blank lines, no text it only prints (here-documents).
    A command inside such a text does run, so a line with one is code."""
    lines, end = [], None
    for line in text.splitlines():
        if end is not None:
            if line.strip() == end:
                end = None
            elif re.search(r"(?<!\\)(?:\$\(|`)", line):
                lines.append(line.strip())
            continue
        if line.strip() and not line.strip().startswith("#"):
            lines.append(line.strip())
            if opened := re.search(r"<<-?\s*['\"]?(\w+)['\"]?", line):
                end = opened.group(1)
    return lines


# A new or changed line has to be looked at here: what does it start, and could that reach another app?
RUN_LINES = r'''
set -euo pipefail
umask 077
if [[ "${1:-}" != --owner-run ]]; then
echo "Nothing was started. This run takes over your keyboard, pointer and clipboard, and quits and reopens the test copy of Orbit." >&2
echo "When you're ready: tools/acceptance-driver/run.sh --owner-run [driver options]" >&2
exit 2
fi
shift
for option in "$@"; do
case "$option" in
--out|--out=*|--revision|--revision=*|--owner-run|--owner-run=*)
echo "The start flag, results directory and revision are set by the wrapper." >&2
exit 2 ;;
esac
done
HERE="$(cd "$(dirname "$0")" && pwd)"
echo "Drives the real desktop: hands off the keyboard, pointer and clipboard until it ends. Ctrl-C stops it." >&2
WORK="$(python3 -IB "$HERE/../../scripts/orbit_work.py" acceptance)"
[[ "$WORK" == "$HOME/Projects/orbit-work/builds/acceptance-"* && -d "$WORK/tmp" \
&& "$(cd -P "$WORK/tmp" && pwd -P)" == "$WORK/tmp" ]] || exit 1
export TMPDIR="$WORK/tmp/" TMP="$WORK/tmp" TEMP="$WORK/tmp"
export CLANG_MODULE_CACHE_PATH="$WORK/clang" SWIFTPM_MODULECACHE_OVERRIDE="$WORK/swift"
OUT="$WORK/results"
mkdir "$OUT"
echo "Results folder: $OUT" >&2
trap 'rm -rf -- "$WORK/build" "$WORK/cache" "$WORK/config" "$WORK/security" "$WORK/clang" "$WORK/swift" "$WORK/tmp"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
BUILD=(swift build -c release --package-path "$HERE" --scratch-path "$WORK/build" --cache-path "$WORK/cache"
--config-path "$WORK/config" --security-path "$WORK/security")
if ! "${BUILD[@]}" > "$OUT/build.log" 2>&1; then
echo "Abort: the driver did not build; see $OUT/build.log" >&2
exit 1
fi
BIN="$("${BUILD[@]}" --show-bin-path)/orbit-acceptance"
REV="$(git -C "$HERE" rev-parse --short HEAD 2>/dev/null || printf '?')"
"$BIN" --owner-run --out "$OUT" --revision "$REV" "$@"
'''.strip().splitlines()

# Words that can start, stop, steer or replace an app, or run a text as a program.
ACTS = re.compile(r"(?<![\w.$/-])(?:/(?:usr/)?s?bin/)?(?:osascript|open|kill|pkill|killall|launchctl|defaults|tccutil|shortcuts|automator|"
                  r"ditto|rm|mv|cp|ln|tee|dd|install|eval|exec|source|nohup|env|perl|ruby|node|swift|python3?|bash|zsh|sh|command|builtin|"
                  r"curl|ssh|nc|rsync)(?![\w./=-])"
                  r"|quit app|tell app|/MacOS/|\bscripts/[\w.-]+")
OWNER_ACTS = r'''
WORK="$(python3 -IB "$SCRIPT_DIR/orbit_work.py" owner-session)"
eval "STATUS_${key}=\"\$val\""
eval "printf '%s' \"\$STATUS_${key}\""
eval "printf '%s' \"\$OUT_${key}\""
build)       printf 'Step 1 [build]: Build and install from HEAD without local signing settings. Use --skip-build for the installed signed app.' ;;
pids="$(/usr/bin/pgrep -f '^/Applications/Orbit\.app/Contents/MacOS/Orbit( |$)')" || return 1
kill -TERM "$BENCH_PID" || return 1
elif kill -0 "$BENCH_PID" 2>/dev/null; then
rm -rf -- "$ACTIVE_FIXTURE_ROOT" || return 1
&& ditto build/DerivedData/Build/Products/Release/Orbit.app /Applications/Orbit.app \
&& open /Applications/Orbit.app); then
if scripts/preflight-check.sh && scripts/preflight-check.sh --json > "$RESULTS_DIR/preflight.json"; then
scripts/preflight-check.sh --json > "$RESULTS_DIR/preflight.json" || true
if ! pid="$(installed_pid)" || ! rows="$(scripts/signpost-report.sh --count-rows-of "$pid")" \
scripts/signpost-report.sh "$RAW_DIR/orbit-signposts.xml" "${build[@]}" --code-hash "$code_hash" \
--count-rows-of "$pid" | tee "$RESULTS_DIR/signpost-report.md" || rc=$?
scripts/paste-trials.sh --owner-run 2>&1 | tee "$out_log" || paste_rc=$?
&& cp "$md_path" "$RESULTS_DIR/paste-trials.md"; then
if ! scripts/bench-seed.sh --db "$fixture_store" > "$RAW_DIR/b09-seed.log" 2>&1; then
|| ! LC_ALL=C grep -aF 'OrbitBenchOffscreen' /Applications/Orbit.app/Contents/MacOS/Orbit >/dev/null; then
/Applications/Orbit.app/Contents/MacOS/Orbit -OrbitBenchHooks YES -OrbitBenchOffscreen YES \
bench_running && scripts/copy-latency.sh --owner-run --store-dir "$fixture_store" \
local b11_cmd="scripts/cpu-wakeups.sh --owner-run"
scripts/cpu-wakeups.sh "${b11_args[@]}" > "$RESULTS_DIR/b11-cpu-wakeups.json" || b11_rc=$?
render_summary | tee "$RESULTS_DIR/session-summary.md"
'''.strip().splitlines()


def only_prints(line):
    return re.match(r"echo |printf |set_status ", line) and not re.search(r"[;&|`]|\$\(", line.replace(">&2", ""))


class StartedProgramsTests(unittest.TestCase):
    maxDiff = None

    def test_s1_run_sh_is_this_and_nothing_more(self):
        self.assertEqual(code(RUN.read_text()), RUN_LINES)

    def test_s6_every_line_of_the_owner_session_that_can_act_on_an_app_is_known(self):
        self.assertEqual([line for line in code(OWNER.read_text()) if ACTS.search(line) and not only_prints(line)], OWNER_ACTS)

    def test_s8_step_b09_starts_nothing_beside_a_running_orbit(self):
        # Orbit runs from the first look on, only from the second look on, or not at all.
        for seen, happened, status in (([1], [], "FAIL"), ([0, 1], ["seed", "cleaned"], "FAIL"), ([0, 0], ["seed", "app", "latency", "cleaned"], "PASS")):
            with self.subTest(seen=seen):
                self.assertEqual(self.b09(seen), (happened, status))

    def b09(self, looks):
        """Runs only `step_b09`: what it started, in order, and its status. `looks` answers each look for a running Orbit (1: there is one)."""
        script = OWNER.read_text()
        body = script[script.index("step_b09() {"):script.index("step_b11() {")]
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            for name, note in {"scripts/bench-seed.sh": "seed", "scripts/copy-latency.sh": "latency", "Orbit.app/Contents/MacOS/Orbit": "app"}.items():
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(f'#!/bin/bash\n# OrbitBenchOffscreen\necho {note} >> "{root}/happened"\n')
                path.chmod(0o700)
            (root / "tmp").mkdir()
            body = body.replace("/Applications/Orbit.app", f"{root}/Orbit.app")
            self.assertNotIn("/Applications/", body, "no path to the real app is left")
            stubs = f'''
set -euo pipefail
cd "{root}"
DRY_RUN=0 WORK="{root}" RAW_REL=raw RESULTS_REL=out RAW_DIR="{root}" RESULTS_DIR="{root}" ACTIVE_FIXTURE_ROOT="" BENCH_PID=""
print_step_header() {{ :; }}
prompt_step() {{ return 0; }}
set_status() {{ echo "STATUS $1 $2"; }}
no_orbit() {{ local looks=({" ".join(map(str, looks))}) n; n="$(cat looks 2>/dev/null || echo 0)"; echo $((n + 1)) > looks; return "${{looks[$n]}}"; }}
codesign() {{ return 0; }}
sleep() {{ wait; }}
bench_running() {{ return 0; }}
cleanup_tmp() {{ echo cleaned >> happened; }}
'''
            run = subprocess.run(["/bin/bash", "-c", stubs + body + "\nstep_b09\n"], capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(run.returncode, 0, run.stderr)
            log = root / "happened"
            [status] = re.findall(r"^STATUS b09 (\w+)$", run.stdout, re.M)
            return log.read_text().split() if log.exists() else [], status

    def test_an_orbit_is_ruled_out_only_by_a_search_that_found_none(self):
        script = OWNER.read_text()
        function = script[script.index("no_orbit() {"):script.index("can_install() {")]
        self.assertEqual(function.count("/usr/bin/pgrep -x Orbit "), 1)
        for code_, closed in ((0, 1), (1, 0), (2, 1), (3, 1)):
            stub = function.replace("/usr/bin/pgrep", "looked") + f"looked() {{ return {code_}; }}\nno_orbit\n"
            self.assertEqual(subprocess.run(["/bin/bash", "-c", stub], capture_output=True).returncode, closed, code_)


if __name__ == "__main__":
    unittest.main()
