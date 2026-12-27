# Soltro Owner Runbook — Installed-App Verification in One Sitting

One sequential pass for the owner to run every installed-app check against a signed Release build of `/Applications/Orbit.app`, with exact commands verified against the repository scripts and what to paste back into GitHub issues.

> **Privacy rule (applies to every step):** Result files (`run.json`, `<ID>.json`, `paste-trials.md`, `bench/results/*.json`, and `scripts/signpost-report.sh` tables) hold **shape only** — counts, timings, byte sizes, booleans, and fixed phrases. **Never paste clipboard content, item titles, window titles, screenshots of real clipboard history, or raw `.trace`/`.xml` files into any GitHub issue or commit.** Keep `.trace` and `.xml` files local and use synthetic copies only.

---

## Offscreen development checks

Run `scripts/run-app-probes.sh --task local-probes --self-test` before relying on the guard. Use a unique task name and keep raw logs private. The runner matches process launches to guard logs by PID and run token. Each parent and guarded child needs exactly one completion after its checks. A zero exit alone can hide an interrupted check. Only LibraryUndoDelete, DeletedRow, DeletePaths and QuitRepairedClearNotice can mark completion directly before a successful `_exit`. The undo probe also requires both final boundary messages. DeletePaths asks both clipboard providers to finish through a pipe and checks normal exit. Killing a provider cannot pass.

When adding a probe, wait for each child and require normal termination with status zero. A child can write its completion record and then crash or fail.

The accessibility audit checks its 20 isolated children through exact result lines and exit statuses, including controls for missing and incorrect output. PanelBackground runs one system `defaults` writer outside the guard. The runner checks its launch identity and the probe checks both exit status and the live change in its private suite.
A fast PanelBackground writer can finish before the guard records its PID. A missing external defaults proof can therefore be a false alarm. Keep the failure and inspect the launch journal and exit status.

The host records requested window state separately from the enforced offscreen state. Negative controls cover an interrupted parent, a child stopping before or after parent success, a completed sibling beside an incomplete child, missing mouse transparency, a surviving child, a suppressed input request, a silent child trying to open a link, and private Find and drag boards. Treat any missing refusal or residual child as a failure.

Run only reviewed code. The host can write its own evidence and process journal. Deliberate tampering could hide a failure or direct cleanup at another process with a matching user, PID and start time. A raw `fork()` without exec bypasses launch tracking. Use Foundation Process for probe children. If a PID becomes inaccessible, cleanup stops because the PID may have been reused. Inspect the private logs before starting another run. Keep MissingFile serial as scheduled by the runner. The parallel stress harness saw intermittent paste failures. Preserve the first failure for diagnosis.

Build products and evidence stay under `~/Projects/orbit-work/builds/<task>/`. The macOS Swift build step has also left an empty `TemporaryDirectory.*` under the system per-user temporary directory despite the runner setting `TMPDIR`. Do not delete folders outside the task directory. This observation does not establish ownership of any individual system folder.

## Guided One-Sitting Session (`scripts/owner-session.sh`)

To run the remaining owner-only release-readiness checks in one guided sitting (signed Release build & install, preflight, `B04`–`B08` signposts, `B09` copy latency and pointer-moving `B11` CPU/wakeups), use [`scripts/owner-session.sh`](../scripts/owner-session.sh). Its `paste` and `delete-quit` steps refuse until they are moved to the test copy:

```sh
# Preview every step, exact commands, output paths, and features.json IDs without running anything:
scripts/owner-session.sh --dry-run

# Run the guided interactive session (prompts before each step; supports --only, --skip-build, --build-sha, --allow-battery):
scripts/owner-session.sh

# With an app that is already installed, name the commit it was built from. Only a session that also
# runs the build step can prove the build, so the signposts step then ends in UNPROVEN at best, not PASS:
scripts/owner-session.sh --skip-build --build-sha SHA
```

- **Live sessions** require an interactive terminal. The session asks before each step and passes `--owner-run` to the live tools for you. Use `scripts/owner-session.sh --skip-build` for an existing signed installation. The build step uses a clean archive of HEAD, so it excludes untracked signing settings. It requires Soltro to be closed and the install path to be vacant.
- **Session files** live outside the checkout. The script prints the session root under `~/Projects/orbit-work/builds/owner-session-<unique>/`. Inside it, review summaries in `bench/results/owner-session-<sha>-<timestamp>/`. Keep traces, XML and build logs in `bench/results/raw/owner-session-<sha>-<timestamp>/` private.
- **End-of-session summary:** prints pass/fail/skip status per step and lists which `features.json` IDs (`B04`–`B09`, `B11`) each passing result can flip. `B08` can't be finished here while the paste step refuses: its correct pastes come from `A004` and `A005`, on a test copy of the same build. Full acceptance (`A001`–`A028`), `B01` (`scripts/test-day.sh step 1`), `B02`/`B12`, `B03`, `B10`, `B13`, and `D001`–`D004` remain in Steps 1, 3B–3D, 3G–3H, and 4 below.

---

## The day of the checks (`scripts/test-day.sh`)

`B01` to `B13`, one command per step. Without arguments it lists the nine steps: what each does on the screen, how long it takes, and whose hands it needs.

```sh
scripts/test-day.sh                       # the list, and what is done
scripts/test-day.sh step 4 --owner-run    # one step; without --owner-run nothing starts
scripts/test-day.sh table                 # the results so far against bench/budgets.json
```

- **The order.** Step 1 first: it builds and installs the Soltro that everything else measures. Then the test copy for the acceptance driver (Step 1 below), made from that installed app, so nothing is moved in between. Then steps 2 to 9. The table's second line says whether the test copy is the same build as step 1; if not, its results, `B08`'s pastes included, don't count for this build.
- **It refuses** while a clipboard manager or any Soltro runs, on battery, while the screen is locked, with less than 10 GB free, and when the installed Soltro isn't the one step 1 installed. It finds clipboard managers by their app's name, so it can miss one with an unusual name. The scripts of Steps 3C and 3E to 3H refuse for the same reasons, but expect the Soltro they measure to be open (3G: none).
- **The clipboard.** Each step empties it of its own last made-up clip, also after Control-C. Something copied since stays, but copy nothing during steps 4 and 7: the next made-up clip replaces it within about a second. It compares macOS's count of clipboard changes and never reads what was copied.
- **The pointer.** Steps 4 to 7 move it and put it back where it was when they end, also after Control-C. A single script below, started by itself, doesn't put it back.
- **Step 7:** hands off, the pointer moves by itself. Its table row says `can't judge` instead of `pass` if Soltro stored fewer than the 20 pictures.
- **What spoils a round:** a screen locked meanwhile, a clipboard manager that came up, another Soltro in `/Applications`, or a Soltro that didn't have its made-up store open.
- **Control-C** stops a step. It closes the Soltro it opened, also one that was still starting; if that fails, it says so. Finished rounds stay, and the same command goes on with the next one. Step 1 is the exception: it can't go on (Step 3B). Press it once and wait up to a minute: further presses are ignored until everything is closed and saved.
- **It keeps numbers only**, in `~/Projects/orbit-work/builds/test-day-results/`. `--again` measures a finished step once more; the old rounds are set aside and the table says how many.
- **Step 5** opens your own Soltro with your history five times, because this check measures it as you use it. An ordinary launch saves what is on the clipboard, so this step refuses while a test clip may be there. It also refuses while saving copies is paused. It ends Soltro without the ordinary quit, so "Clear all history when quitting" doesn't run.
- **Two checks can't pass yet**, however good the numbers are. `B10`: nobody has said how many milliseconds "unchanged within noise" allows. `B11`: `top`'s `idlew` stays near zero whatever Soltro does, so within the limit it proves nothing. Their other numbers count.
- `can't judge` in the table always comes with the reason. A pass there is not yet a tick in `features.json`.

The eight checks by hand are in [`hand-checks.md`](hand-checks.md). The single scripts below still work on their own.

---

## Step 0 — Prepare the signed Release build (~3 min)

Sources: `CLAUDE.md`, `Config/Signing.local.xcconfig.example`, `scripts/mem-gate.sh`.

1. Check out the commit you want to verify on `main`, record the SHA, and confirm AC power (required by `scripts/mem-gate.sh` unless `--allow-battery` is passed):
   ```sh
   git rev-parse --short HEAD
   pmset -g batt | head -1
   ```
2. Quit Soltro yourself. If the correct signed build is already installed, continue to step 3. Otherwise use a vacant `/Applications/Orbit.app` path. Build from the checkout to include your local, git-ignored `Config/Signing.local.xcconfig`.
   ```sh
   xcodegen generate &&
   xcodebuild -project Orbit.xcodeproj -scheme Orbit -configuration Release \
     -derivedDataPath build/DerivedData build &&
   codesign --verify --strict build/DerivedData/Build/Products/Release/Orbit.app &&
   mkdir /Applications/Orbit.app &&
     ditto build/DerivedData/Build/Products/Release/Orbit.app /Applications/Orbit.app &&
     codesign --verify --strict /Applications/Orbit.app &&
     open /Applications/Orbit.app
   ```
3. Verify permissions in **System Settings → Privacy & Security**:
   - **Accessibility:** granted to **Soltro** (`/Applications/Orbit.app`) and to the **terminal app** running the scripts.
   - **Input Monitoring:** granted to the **terminal app** running the scripts.
   - **Automation:** allow your terminal app to control **TextEdit**, **Safari**, and **Terminal** when macOS prompts on the first run.
4. Run the read-only preflight check from the repository root to verify signed `/Applications/Orbit.app`, AC power, single running Soltro process, data folder permissions/Spotlight/Time Machine metadata, and `scripts/mem-gate.sh` status:
   ```sh
   scripts/preflight-check.sh
   ```
   *(Pass `--json` for shape-only JSON. Exit `0` means no failing checks; warnings such as the issue 124 `mem-gate.sh` placeholder still exit `0`.)*

---

## Step 1 — Acceptance driver (`tools/acceptance-driver/run.sh`)

Sources: `tools/acceptance-driver/README.md`, `tools/acceptance-driver/run.sh`, `tools/acceptance-driver/Sources/DriverCore/Options.swift`, `AcceptanceTests/Sources/AcceptanceChecks/Framework/Catalog.swift`.

### Scope by slice
- **Slice 1 (on `main`, PR 143):** `A001`, `A003`–`A008`.
- **Slice 2 (on `main`, PR 149):** `A002`, `A009`–`A022` (includes `--accessibility-denied` for `A020`). Hovering opens the section opened last, so press the shortcut once and close the panels before the hover checks: they expect Clipboard.
- **Slice 3 (on `main`, PR 159):** `A023`–`A028`. `A024` and `A025` quit Soltro through its own menu and launch it again; `A025` changes six harmless settings and puts them back (see below).
- All three slices (`A001`–`A028`) are on `main`. The driver never edits `features.json`.
- **Owner note (issue 228):** The panels were 720 pt high (PR 223), and the frozen `HoverPlan.away` landed inside them. Today they are at most 473 pt high, so by reading that point (760 pt under the menu bar) is outside them and `A011` needs no frozen change. Not tried on a real run.

### Prerequisites & hands-off rule
- A **test copy** of Soltro running with Accessibility granted, and your own Soltro, Maccy and every other clipboard manager quit. Quitting them is required: a manager would record the test clips and could push your real ones out. The driver refuses to run on `/Applications/Orbit.app`, and while another Soltro, Maccy or another clipboard manager it knows by name (Raycast, Alfred, Paste and more) runs. macOS's own Universal Clipboard and Spotlight clipboard history can't be quit and may take the test clips too; turn them off for the run if you don't want that. Make the copy with `python3 -B scripts/prepare_test_copy.py --owner-run`; the first run, step by step, is in `tools/acceptance-driver/README.md` ("First run"). Below, "Soltro" means the test copy.
- Terminal app has Accessibility, Input Monitoring, and Automation for TextEdit, Safari, and Terminal.
- Soltro's paste settings as shipped, or pass the matching flags below.
- **Do not touch the keyboard, pointer, or clipboard while it runs** (~35 min with all three slices). `Ctrl-C` stops the run and closes its scratch windows.

### Main run command
From the repository root:
```sh
tools/acceptance-driver/run.sh --owner-run
```

Without `--owner-run` first, it explains what the run does and stops. Driver options go after it.

Supported options (from `tools/acceptance-driver/Sources/DriverCore/Options.swift` and `tools/acceptance-driver/README.md`):

| Option | Default | Meaning |
|---|---|---|
| `--only A001,A004` | all | Run only the listed IDs (`A001`–`A028`); all others report `skipped`. |
| `--trials-per-app N` | `50` | `A004` Return pastes per app (TextEdit, Safari, Terminal). `< 50` reports `skipped`, never `pass`. |
| `--click-trials N` | `50` | `A005` clicks on rows, and again on tiles. `< 50` reports `skipped`. |
| `--latency-trials N` | `10` | `A001` copies timed. |
| `--plain-text-default` | off | Pass if Soltro's "paste as plain text by default" is enabled. |
| `--accessibility-denied` | off | Separate `A020` run; see below. |

### Before the hover checks (`A009`–`A012`, `A021`)
Stop or unfeature any running watch or agent session in Workspace. While one is featured, a hover on the notch shows its page and not Clipboard, and these checks fail. The driver opens Clipboard once by itself before hovering. A Workspace section that opens where nothing should counts as a failure.

If a click trial fails with "did not click: …", the driver didn't find its own clip under the pointer and sent nothing. Leave the Mac alone and run that ID again.

### Hardware & environment conditions that produce `skipped`
`skipped` never counts as `pass`. Expect `skipped` when:
- **No notch screen:** `A009` and `A012` skip.
- **No screen without a notch:** `A012` and `A022` skip (`A012` also skips if you changed "Open on hover" from its default).
- **No second desktop Space or `⌃←`/`⌃→` ("Move left/right a space") off:** `A021` skips.
- **Shortened trial counts (`--trials-per-app < 50` or `--click-trials < 50`):** `A004`/`A005` skip.
- **Normal run (Accessibility on):** `A020` skips until run separately below.
- **No Screen Recording for the terminal:** `A026` skips.
- **Capture paused in Soltro's menu:** `A023` and `A024` skip. `A023` also skips with "Ignore all apps except those listed" on, and its ignored-type or ignored-app part skips if you removed every default entry of that list.
- **"Clear all history when quitting" on:** `A025` and `A024`'s Quit part skip (quitting would erase the history).
- **On the test copy, always:** `A001` and `A023` (the copy stores only clips the driver marks as its own).
- **Always:** `A025` skips, after running, for the settings it never changes (hotkey, launch at login, limits, age limit, clear on quit, Time Machine exclusion, ignored apps). `A028` skips: a Release build has no outside way to count live rows and tiles.
- **Every thumbnail ready before the first look:** `A027`'s placeholder part skips.
- **Excluded by `--only`:** reports `skipped`.

### Slice 3 prerequisites and what it changes
- **Screen Recording** for the terminal app (System Settings → Privacy & Security → Screen & System Audio Recording), for `A026`'s pixel contrast and `A027`'s placeholders. The driver never asks for it.
- Capture running (not paused) and "Clear all history when quitting" off.
- `A025` changes, through Soltro's Settings window: "Paste as plain text by default", both "Open on hover" toggles, the hover dwell (by 10 ms), one synthetic ignored pasteboard type and one synthetic regex rule. It then quits Soltro, writes back exactly what was saved, and relaunches it. The console prints one `A025 setting restored: …` or `A025 setting NOT restored: …` line per setting, with what to set back by hand.
- `A024` pauses and resumes capture, arms Ignore Next Copy, opens Settings and quits Soltro. It opens both Clear confirmations only to press Esc (Cancel); it never accepts a Clear.
- `A027` adds three large synthetic images (~17 MB each) to the history.

### Separate `A020` run (Accessibility off)
Source: `tools/acceptance-driver/README.md` (PR 149).

1. Turn **Orbit Test Copy** off in **System Settings → Privacy & Security → Accessibility**.
2. Run:
   ```sh
   tools/acceptance-driver/run.sh --owner-run --only A020 --accessibility-denied
   ```
3. When the driver prompts you, turn **Orbit Test Copy** back on in Accessibility and press **Return** in the terminal (within 3 minutes). It verifies Return pastes without relaunching Soltro.
   *(If Soltro still posts ⌘V while supposed to be off, Accessibility was still enabled and `A020` reports `skipped`.)*

### What to paste back
- The console summary printed by `tools/acceptance-driver/run.sh` (one line per ID, plus any leftover-pin and `A025 setting …` lines) and the installed build SHA.
- Contents of `run.json` and any relevant `<ID>.json` files from the printed `~/Projects/orbit-work/builds/acceptance-<unique>/results` directory (shape only: counts, timings, statuses, fixed phrases).

---

## Step 2 — Signpost latency trace (`scripts/signpost-report.sh`)

Sources: `scripts/signpost-report.sh`, `scripts/signpost_report.py`, `bench/budgets.json`.

The report ends in `Verdict: PASS` and exits `0` only when `B04`–`B08` each have at least 100 finished samples (`SPEC.md`, "Budgets and measurement method") and a p95 within budget, the store held at least 100,000 rows (`B07`), the export holds one Soltro process and no interval twice, and the build is proven. An empty, short or slow interval is a `FAIL` that says which.

- **Which build:** only `scripts/owner-session.sh --only build,signposts` proves it. The build step records the commit and the code hash of the app it built, and the report compares that hash with the installed app. With `--build-sha SHA` the report prints "build stated by the owner, not proven", its best verdict is `NOT PROVEN` and it exits `3`; `scripts/owner-session.sh --only signposts --skip-build --build-sha SHA` runs steps 1, 3 and 4 for you that way and counts the rows itself.
- **Which intervals are slow:** failed, unfinished and untagged ones always. Superseded, cancelled, capture-wait and copy-only ones when they took longer than that interval's limit; shorter ones are left out. The verdict prints how many of each.

With Accessibility re-enabled after `A020`, quit Soltro and launch the signed Release app on a synthetic 100,000-row store. Use the Step 3 setup and the commands in 3C, with `--scale 100000` added to `scripts/bench-seed.sh`.

1. Start recording in a terminal:
   ```sh
   xcrun xctrace record --instrument os_signpost --attach Orbit --output orbit-signposts.trace
   ```
2. Perform the workload against a scratch TextEdit document. Do a few more than 100 of each: an interval that never finishes counts as a slow one.
   - **100 hotkey opens** (B04, `HotkeyPanelsVisible`, p95 ≤ 50 ms): press Soltro's hotkey from a **closed** state, wait for both panels to appear, press `Esc` to close, repeat ×100. *(Repeat hotkey presses while already open do not emit `HotkeyPanelsVisible`.)*
   - **100 pastes** (B08, `PastePosted`, `outcome=posted`, p95 ≤ 30 ms): open Soltro and commit a paste (Return, click, or context-menu Paste) into the scratch document, repeat ×100. The 50/50 correct pastes come from `A004` and `A005` (Step 1), because Step 3A is off.
   - **100 Clipboard hover opens** (B05, `HoverPanelsVisible`, `outcome=visible`, p95 ≤ 50 ms): open Clipboard with the hotkey once first, then rest on the notch, leave, repeat ×100. A hover that brings back another section, or a featured watch, isn't timed.
   - **100 opens with images in view** (B06, `VisibleThumbnails`, p95 ≤ 100 ms): the opens above count if you leave the panels up until the thumbnails fill.
   - **100 search keystrokes** (B07, `SearchResultsShown`, `outcome=shown`, p95 ≤ 50 ms): type in the search field and let each result show.
3. Press **`Ctrl-C`** in the terminal to stop and save `orbit-signposts.trace`.
4. Export the `os-signpost` table and summarize it:
   ```sh
   xcrun xctrace export --input orbit-signposts.trace \
     --xpath '/trace-toc/run[@number="1"]/data/table[@schema="os-signpost"]' \
     --output orbit-signposts.xml
   scripts/signpost-report.sh orbit-signposts.xml --build-sha SHA --count-rows-of "$(pgrep -x Orbit)"
   ```
   Keep the recorded Soltro open until then: the report counts the rows of its store itself. With `--store-rows N` instead it says the number was "typed by hand, not counted".
5. Delete or keep `orbit-signposts.trace` and `orbit-signposts.xml` strictly local — never commit or upload them.

### What to paste back
- Everything `scripts/signpost-report.sh` prints (the table, the verdict, the installed build, the rows and the counts), plus the power source.

---

## Step 3 — Owner-only scripts

Run the standalone checks from the repository root. Only the owner should pass `--owner-run`. Paste trials and some measurements take focus, move the pointer or replace the clipboard. Save anything you need before starting.

Before running any of Steps 3C through 3H, create a private results folder in the same terminal. Stop if setup fails. Use a fresh folder for each repeat to keep earlier reports.

```sh
umask 077
builds="$HOME/Projects/orbit-work/builds"
mkdir -p "$builds" &&
  results="$(mktemp -d "$builds/owner-results.XXXXXXXX")" &&
  printf 'Reports in %s\n' "$results"
```

The JSON commands below redirect standard output into `$results`. Use the printed directory to find the reports later. The scripts keep temporary work under `$builds`. For Steps 3C, 3F and 3H, repeat the seed and launch commands in 3C each time. Stop if either command fails. The scripts check that the running app holds the benchmark store lock. Quit the test instance before switching stores.

### 3A. Live paste trials (`scripts/paste-trials.sh`, issue 30)
Sources: `scripts/paste-trials.sh`, issue 30.

> **Off for now.** The script and the session's `paste` step refuse until they are moved to the test copy: they put test clips into your real history, and each can push a real clip out when it's full.

1. Leave the keyboard, mouse, and clipboard alone, with Soltro running and Accessibility + Input Monitoring + Automation granted.
2. Run:
   ```sh
   scripts/paste-trials.sh --owner-run
   ```
   *(Default: `17` normal trials per app across TextEdit, Safari, and Terminal, plus `⇧Return` and `⌘Return` in TextEdit = 53 trials. For a different count, put a number from 1 to 9999 after the flag, as in `scripts/paste-trials.sh --owner-run 5`.)*
3. **What to paste back (on issue 30):** the Markdown log whose path is printed at exit (`~/Projects/orbit-work/builds/paste-trials-<unique>/paste-trials.md`), the final result line (or abort line if it aborted), and the installed build SHA. It records counts, types, and trial numbers only.

### 3B. Memory/CPU gate (`scripts/mem-gate.sh --mode full`)
Sources: `scripts/mem-gate.sh`, `scripts/bench-seed.sh`, `scripts/day_steps.py`.

- **What it does:** builds Soltro, installs it, and five times seeds a fresh made-up store, opens Soltro on it, waits 120 s (`B01`), measures the processor for 10 minutes, opens and closes the panels 50 times, waits 90 s and measures again. About 75 minutes plus the build, hands off. PR 352 added the seeding.
- **It asks first.** Without `--owner-run` it says what it would do and stops. It refuses while a Soltro runs or one is in `/Applications`, and it quits only the Soltro it opened. Quit yours and drag it out of `/Applications` first. Start it through `scripts/test-day.sh step 1 --owner-run`, which also records the build and the numbers.
- **A stopped step 1 starts over.** `scripts/mem-gate.sh` can't measure a Soltro that is already installed, not even its own build. If fewer than five rounds are done, drag that Soltro out of `/Applications` and start step 1 again. It makes a new build, and every other step has to be repeated on that one. So start it only when the Mac can be left alone to the end.
- **It never says "pass".** Full mode doesn't compare its numbers with `bench/budgets.json` and always exits `1`. `scripts/test-day.sh table` does the comparison: `B01` passes when the median of five launches is at most 28 MiB and none is over 30.8.
- **It goes first.** It installs its own build. Step 1 checks by code hash that this very build is the installed one and records its commit; all other steps then measure that app and refuse any other. So there is one build, and your own Soltro is moved out of `/Applications` once.
- Use a fresh checkout of the final commit, with `Config/Signing.local.xcconfig` in place. With other changes in the source folder the build can't be named, and step 1 refuses. The one exception is `Packages/ClipCore/Package.resolved`, which every build rewrites: it may differ as long as every package version in it stays.

### 3C. Panel churn and leaks (B02 and B12)

1. Quit Soltro, then seed a fresh synthetic store and launch the signed Release app against it.

   ```sh
   fixture_root="$(mktemp -d "$builds/fixture.XXXXXXXX")" &&
     fixture_store="$fixture_root/store" &&
     scripts/bench-seed.sh --db "$fixture_store" &&
     open -n /Applications/Orbit.app --args -OrbitBenchHooks YES -OrbitStoreDirectory "$fixture_store"
   ```

   The seeder creates `$fixture_store` and removes its own build cache. The synthetic store stays in `$fixture_root` after you quit the test app. Keep the terminal open for the commands that use these variables.

2. Enable Open on Hover for the test display and grant the terminal Accessibility. Close both panels, leave Soltro idle on AC for 120 seconds, and keep the keyboard and pointer free while the script runs.
3. Set `B1_MEDIAN_MIB` to the loaded-fixture idle median from Step 3B for this installed build. Run the following from the repository root.

   ```sh
   scripts/churn-leaks.sh --owner-run --b1-median-mib "$B1_MEDIAN_MIB" > "$results/orbit-b02-b12.json"
   ```

   The script runs 25 hotkey cycles followed by 25 hover cycles, scrolls both panels in each cycle, and samples footprint 90 seconds after the final close. It then records only the process-wide leak count and byte total. If the B1 median is pending, omit `--b1-median-mib "$B1_MEDIAN_MIB"` to collect the absolute comparison. A nonzero leak count requires local attribution to app code before B12 can be judged.
   - **Dec 16 memory changes (PRs 301, 316):** Panels now pack displayed rows into a contiguous `CompactRowBuffer` with lazy `PinSlotBadge`s and purge idle view pools and SQLite page cache after 60 s closed. On macOS 27, `xzone_malloc` can keep freed empty slabs resident (~33 MiB settled even when 0 Soltro panel views remain live), so record both the settled footprint and the `leaks` totals in your report.
4. Share the summary JSON and the installed build SHA. Exit status `0` means `B02` and `B12` are both `within`; `1` means over budget, no B1 median, or leaks still to attribute; `2` means the trial could not complete. The leaks are counted after this churn, in the same process: a `leaks` run on a fresh or bench-toggled app is not B12. Use a new synthetic store and a fresh launch for each repeat.

### 3D. Storage retention (`scripts/retention-check.sh`, issue 116)

1. Install a signed Release build from a commit that includes the B13 check. Record the installed build SHA. The trial needs roughly 1.2 GB of scratch space, plus space for the seeder build if needed.
2. Run the check from the repo root.
   ```sh
   scripts/retention-check.sh --owner-run > "$results/orbit-b13.json"
   ```
   The script seeds a fresh, disposable synthetic store above the B13 budget. It starts the installed app in a mode that runs startup retention without clipboard capture, waits for that instance to quit, compares read-only snapshots, and removes the scratch store.
3. Post the contents of `$results/orbit-b13.json` and the installed build SHA on issue 116. Check `passed` for the overall result and `db_bytes_change` for the database size change after app-side incremental vacuum. An exit status of `1` means the JSON records a budget or retention failure. An exit status of `2` means the trial could not complete, with the reason on stderr.

### 3E. Pointer-moving CPU and active vs idle wakeups (`scripts/cpu-wakeups.sh`, B11)

`scripts/mem-gate.sh` measures pointer-still idle CPU/wakeups only. Run `scripts/cpu-wakeups.sh` to verify all four B11 limits from `bench/budgets.json` (pointer-moving CPU ≤ 1.0%, pointer-still CPU ≤ 0.3%, active wakeups ≤ 2.5/s while `HIDIdleTime < 60 s`, and idle wakeups ≤ 0.6/s after `HIDIdleTime >= 60 s`; DD-26):

1. With the signed Release `/Applications/Orbit.app` opened the ordinary way (the script refuses a launch with `-OrbitBench…` or `-OrbitStoreDirectory`, which skips Workspace discovery and capture) on AC power, both panels closed, Open on Hover enabled, and terminal Accessibility granted, leave the keyboard and pointer alone (~21 min for both 10-minute phases plus the 62 s HID idle wait).
2. Run from the repository root:
   ```sh
   scripts/cpu-wakeups.sh --owner-run > "$results/orbit-b11.json"
   ```
   - Phase 1 moves the pointer smoothly well below the notch hover strip so panels stay closed while keeping `HIDIdleTime < 60 s`, measuring `pointer_moving` CPU% and `active` wakeups/s.
   - Phase 2 stops pointer motion, waits until `HIDIdleTime >= 62 s`, and measures undisturbed `pointer_still` CPU% and `idle` wakeups/s (failing closed as `invalid_hid` if any input resets `HIDIdleTime` mid-window).
   - Optional flags: `--phase both|moving|still`, `--seconds N` (default `600`; any shorter run reports `status: "incomplete"`), `--allow-battery` (recorded; never produces a passing gate verdict).
3. **What to paste back:** the shape-only JSON in `$results/orbit-b11.json` and the installed build SHA. Exit status `0` means `B11.status == "within"`, which proves the processor half only: the wake-up number stays near zero whatever Soltro does. `1` means over budget, invalid HID, or incomplete; `2` means the measurement could not complete.

### 3F. Copy-to-visible latency (`scripts/copy-latency.sh`, B09)

Measures B09 (`B9_copy_to_visible_s` ≤ 1.0 s while active, `HIDIdleTime < 60 s`) independently of the full acceptance driver across alternating synthetic plain-text and PNG image copies without opening panels (which would force a capture):

1. Launch the signed Release `/Applications/Orbit.app` against a fresh disposable synthetic store (`fixture_store` from Step 3C), with both panels closed and terminal Accessibility granted (for pointer nudges that keep `HIDIdleTime < 60 s`; pass `--no-nudge` if keeping active manually).
2. Run from the repository root:
   ```sh
   scripts/copy-latency.sh --owner-run --store-dir "$fixture_store" > "$results/orbit-b09.json"
   ```
   The script writes 20 alternating synthetic text and PNG copies across randomized poll-phase delays, polls `<store>/orbit.sqlite?mode=ro` using shape-only metadata queries (never selecting content), and checks every sample against `bench/budgets.json`.
   - **Dec 16 sealed polls (PR 321):** Each pasteboard poll now seals eligible non-image types off the main thread at poll time (`SealedCapture`), so rapid back-to-back copies made while the capture queue is busy are still preserved in order.
3. **What to paste back:** the shape-only JSON in `$results/orbit-b09.json` and the installed build SHA. Exit status `0` means `B09.status == "within"`; `1` means over budget, missed copy, invalid HID, or incomplete; `2` means the trial could not complete.

### 3G. Scale footprint comparison (`scripts/scale-footprint.sh`, B10, issue 94)

Compares Soltro's idle `phys_footprint` at 1,000 rows vs 100,000 rows against `B10_scale_footprint_delta_mb` (≤ 2.0 MiB delta, `bench/budgets.json`) using interleaved fresh launches (`1k, 100k` × 5) without waiting on issue 124's edit to frozen `scripts/mem-gate.sh`:

1. Quit any running Soltro instance and confirm AC power (`pmset -g batt | head -1`).
2. Run from the repository root (~22 min for 10 interleaved 120-second idle launches plus seeding):
   ```sh
   scripts/scale-footprint.sh --owner-run > "$results/orbit-b10.json"
   ```
   The script verifies signed `/Applications/Orbit.app`, seeds fresh disposable 1,000-row and 100,000-row stores via `scripts/bench-seed.sh`, launches `/Applications/Orbit.app/Contents/MacOS/Orbit` with `-OrbitBenchHooks YES -OrbitStoreDirectory` in interleaved A/B order, samples `footprint`, cleans up the scratch stores, and checks both the median delta (≤ 2.0 MiB) and the 10% single-run ceiling (≤ 2.2 MiB).
   - Optional flags: `--runs N` (default `5`; fewer than `5` reports `status: "incomplete"`), `--idle-seconds S` (default `120`; shorter reports `"incomplete"`), `--allow-battery` (recorded; never produces a passing gate verdict).
   - **Dec 16–17 scale improvements:** PR 301 added fast-path pin/FTS search for `B07` at 100,000 rows, and Library at scale (indexed category/app queries, in-place cell reuse, warm-open prefetch, batched delete/export) keeps warm Library opens and scope switches responsive on 100k-row stores.
3. Pair it with the latencies: on the same installed build, record Step 2 once on a 1,000-row store (`scripts/signpost-report.sh orbit-signposts.xml --table-only`) and once on the 100,000-row store, at least 100 hotkey opens and 100 searches each. B10 needs `B04` and `B07` "unchanged within noise" (`SPEC.md`); the script checks only the footprint, so its exit status `0` alone is not B10.
4. **What to paste back (on issue 94):** both Step 2 tables, the shape-only JSON in `$results/orbit-b10.json` and the installed build SHA. Exit status `0` means the footprint half, `B10.status`, is `within`; `1` means over budget or incomplete; `2` means the trial could not complete.

### 3H. Image capture burst footprint (`scripts/burst-footprint.sh`, B03, issue 84)

Measures peak `phys_footprint` during the frozen `bench/workload/burst-5k-v1.json` 20 × 5K PNG capture burst (1 s apart) against `B3_burst_peak_footprint_mb` (≤ B1 + 120 MiB, absolute ≤ 148 MiB):

1. Quit Soltro, seed a fresh disposable synthetic store (`fixture_store` from Step 3C), launch `/Applications/Orbit.app` with `-OrbitBenchHooks YES -OrbitStoreDirectory "$fixture_store"`, and let Soltro idle for 120 seconds on AC power with both panels closed.
2. Run from the repository root, hands off: the pointer moves by itself, a little before each picture, so that Soltro looks as often as while somebody takes screenshots. The terminal needs Accessibility for that. Leave the keyboard and clipboard alone too (this replaces the general pasteboard with synthetic PNGs and leaves the last one there):
   ```sh
   scripts/burst-footprint.sh --owner-run --b1-median-mib "$B1_MEDIAN_MIB" > "$results/orbit-b03.json"
   ```
   *(Omit `--b1-median-mib "$B1_MEDIAN_MIB"` if the loaded-fixture B1 median from Step 3B is still pending to record the absolute and pre-burst delta comparisons.)*
3. **What to paste back (on issue 84):** the shape-only JSON in `$results/orbit-b03.json` and the installed build SHA. Exit status `0` means `sampling_valid == true` (check `peak_within_limit` and `b1_median_delta_within_limit` in the JSON); `1` means sampling was invalid or the trial failed.

---

## Step 4 — Remaining manual checks across open owner issues

Every item from open `ready-for-human` issues **134, 127, 116, 96, 94, 85, and 84**, mapped to driver coverage or its manual step:

| Issue | Check / Requirement | Status (`covered by driver ID X` or `manual: step`) |
|---|---|---|
| **134** | `A024` — Menu bar items (`Settings…`, `Pause Capture` Until Resumed / 15 Min / 1 Hour, paused symbol + under-notch mark not covering open panels, pause survives relaunch, `Resume`, `Ignore Next Copy` checked & skips 1 copy, `Delete Last Hour…`, `Clear History` & `Clear All` confirmations, `About Soltro` just above `Quit` [PR 298], `Quit`) | **covered by driver ID `A024`** (Slice 3; Quit part needs clear on quit off). **manual:** accept a Clear only on a disposable synthetic store, if wanted; the driver only cancels. Also spot-check `About Soltro` above `Quit`. |
| **134** | `A026` — Text contrast ≥ 4.5:1 on rendered pixels of both panels, plus **Frosted** theme Light/Dark plates (PRs 299, 313, 325) | **covered by driver ID `A026`** (Slice 3; needs Screen Recording; measured in the current appearance). **manual:** switch Library to **Frosted** (follows system Light/Dark) and spot-check header/embedded-Settings title plate and secondary text legibility in both Light and Dark appearances; note Library row Copy flashes a checkmark rather than a toast (PR 296) and row Copy/More buttons announce clip kind only (PR 325). |
| **134** | `A027` — Empty states (`"No images"`, `"No text matches"`) and image placeholders while thumbnails load | **covered by driver ID `A027`** (Slice 3; empty states on a search miss). **manual:** `"No images"` in a fully empty history, on a disposable store only. |
| **134** | `A028` — Rows and tiles deallocate when scrolled away and on close (`CompactRowBuffer` + lazy `PinSlotBadge` + 60 s idle view-pool purge, PRs 301, 316) | Driver ID `A028` reports `skipped` (no outside hook in a Release build). Step 3C records process-wide leak totals. Use Instruments Allocations to inspect row and tile lifetimes locally. Check twice: right after closing, no row or tile may still hold a clip; cached thumbnails and empty pooled views may stay until the purge 60 s after closing, and must be gone after it. |
| **127** | `A025` — Settings window (standard toolbar for sections [PR 285], keyboard-reachable Hover Preview group [PR 325]) & embedded **Library → Settings** section bar (`⌘1`–`⌘5` + **Open in Window** [PRs 309, 313]) + persistence across relaunch (global shortcut recorder + `⌘`/`⌃` modifier rule, app picker for ignore list, default paste mode, limits, filters, regex rules, Time Machine exclusion switch, launch-at-login / Login Items approval, clear-on-quit including pins) | **partly covered by driver ID `A025`** (Slice 3: plain-text default, both hover toggles, dwell, ignored types, regex rules; the rest checked unchanged only, so it reports `skipped`). **manual:** standalone Settings toolbar tabs and `Library → Settings` section bar (`⌘1`–`⌘5`, **Open in Window**), hotkey recorder (verify non-`⌘`/`⌃` shortcuts revert with notice), `Choose App…` app picker, limits, Time Machine switch, launch at login, and clear-on-quit (including pins) only against a disposable/synthetic store. |
| **127** | Independent hover toggles per screen type & configured hover dwell | Default per screen type: **covered by driver ID `A012`** (Slice 2). **manual:** toggle Open on Hover independently on notch and non-notch screens, adjust dwell time, relaunch, and verify persistence. |
| **116** | `B13` — 1 GB storage retention on installed app (DB + WAL + blobs under budget, oldest unpinned evicted first, pins intact, zero orphan blobs, incremental vacuum shrinks DB) | Run `scripts/retention-check.sh --owner-run` in **Step 3D** and attach the JSON report. |
| **96** | `A003` — With 3 pins, hotkey → Return pastes newest unpinned item | **covered by driver ID `A003`** (Slice 1). |
| **96** | All-pinned history opens with no automatic selection | **manual:** in a small synthetic history where every item is pinned, open by hotkey and verify neither panel has an auto-selected item. |
| **96** | `A007` — `⌘1`–`⌘9` badges in recency order, no badge on pins, each chord pastes slot N | **covered by driver ID `A007`** (Slice 1). |
| **96** | `A019` — `⌘P` pin/unpin, `⌥⌘↑`/`⌥⌘↓` pin reorder (without moving other panel's pins), `⌘⌫` delete | **covered by driver ID `A019`** (Slice 2). |
| **96** | Pins appear in one section only; scrolling unpinned history works with pins present | **manual:** with pins present, scroll through unpinned history and verify pinned items do not duplicate in the history section. |
| **96** | `A018` — Hover-mode context menu on row & tile (`Paste`, `Paste as Plain Text`, `Pin`/`Unpin`, `Preview`, `Delete`) | **covered by driver ID `A018`** (Slice 2). **manual:** visually confirm moving the pointer through the context menu in hover mode does not dismiss the panels early. |
| **94** | `A013` — Search query + Return paste into TextEdit, Safari, Terminal keeping target frontmost | **covered by driver ID `A013`** (Slice 2). **manual:** also spot-check one inline editor (e.g. Safari address bar or Notes). |
| **94** | `A014` — `Space` preview (empty query), typed space in query, `⌘Y` preview | **covered by driver ID `A014`** (Slice 2). |
| **94** | `A015` — `Esc` clears query then closes; Return with no matches does nothing | **covered by driver ID `A015`** (Slice 2). |
| **94** | In-panel search bar promotes hover mode to keyboard mode | **manual:** open panels by hover, click the search bar at the top of the text panel, and confirm typing filters results without activating Soltro. |
| **94** | `B07` — Search latency (`SearchResultsShown` p50, p95) | **manual:** collect via Step 2 signpost trace (`scripts/signpost-report.sh` reports `SearchResultsShown` `outcome=shown` against the 50 ms p95 budget). |
| **94** | `B10` footprint and latency at 1,000 and 100,000 items | Run `scripts/scale-footprint.sh --owner-run` in **Step 3G** and attach `$results/orbit-b10.json` for the footprint delta; pair it with `B04` and `B07` from Step 2 traces at both sizes (Step 3G, item 3). |
| **85** | `A009` — Notch hover dwell opens panels; fast pass stays closed | **covered by driver ID `A009`** (Slice 2; requires notch screen). |
| **85** | `A010` — Keystrokes reach active app while hover panels are open | **covered by driver ID `A010`** (Slice 2). |
| **85** | `A011` — Traverse gap stays open, leaving closes after delay, hotkey promotes preserving selection | **covered by driver ID `A011`** (Slice 2). |
| **85** | `A012` — Open on Hover defaults per screen type | **covered by driver ID `A012`** (Slice 2; requires both notch and non-notch screens, default setting unchanged). |
| **85** | `A021` — Panels over a full-screen app and on a second Space | **covered by driver ID `A021`** (Slice 2; requires a second Space and `⌃←`/`⌃→` enabled). |
| **85** | `A022` — Panels hang top-centre on a screen without a notch | **covered by driver ID `A022`** (Slice 2; requires non-notch screen). |
| **85** | `B05` — Hover dwell-to-visible latency (`HoverPanelsVisible` p50, p95) | **manual:** collect via Step 2 signpost trace (`scripts/signpost-report.sh` reports `HoverPanelsVisible` `outcome=visible` against the 50 ms p95 budget). |
| **84** | `B03` peak `phys_footprint` during 20 × 5K PNG capture burst (`bench/workload/burst-5k-v1.json`) | Run `scripts/burst-footprint.sh --owner-run` in **Step 3H** and attach `$results/orbit-b03.json`. |
| **84** | `B06` — `VisibleThumbnails` p50, p95 from panel appearance until visible thumbnails fill | **manual:** open the images panel repeatedly during the Step 2 `os_signpost` trace and paste the `VisibleThumbnails` row printed by `scripts/signpost-report.sh`. |
| **30** | Layout-aware `⌘V` paste on Dvorak and Dvorak–QWERTY ⌘ (story 42, copy-exactly #12, PR 183) | **manual:** switch macOS input source to plain Dvorak and to `Dvorak - QWERTY ⌘`, paste one synthetic text copy in TextEdit under each layout, and confirm the text arrives cleanly. |

### What to paste back for manual checks
Post a short comment on each verified issue (or one combined summary referencing the issue numbers) containing only:
- Installed build SHA (`git rev-parse --short HEAD`), macOS version, machine model, and power source.
- Pass/fail per `A*` / `B*` ID, plus numeric counts, byte sizes, and timings (p50/p95/max ms, footprint MiB).
- **Zero** clipboard content, item titles, or raw trace files.

---

## Step 5 — Deletion, Undo Toast, and Quit Checks on the Installed App

> **Off for now.** The session's `delete-quit` step refuses until it is moved to the test copy. Don't do these checks by hand in the Soltro you use either: they delete its history. Use a separate macOS test account.

Run this step interactively via `scripts/owner-session.sh --only delete-quit` or directly against a normal launch of the signed installed build (includes PRs 277, 281, 306, 320, 321, and 325), with **test-only history and non-sensitive copies** (use a separate macOS test account if your usual history must be kept). Benchmark launches from Step 3C (`-OrbitBenchHooks YES`) skip normal quit handling, so do not use them for this step. Start with Clear on Quit off, a recent unpinned test clip, a pinned test clip, and an older unpinned test clip last copied more than an hour ago. If no older test clip is available, mark that check pending rather than waiting an hour. Replenish test copies between destructive checks; restore your Clear on Quit preference afterwards.

| Check | Expected result |
|---|---|
| Menu bar → Delete Last Hour… → Cancel | Confirmation explains the last-copy window and pin preservation; cancelling changes no history. |
| Delete Last Hour… → confirm | Unpinned clips last copied in the hour ending at confirmation disappear; pins and clips last copied before that hour remain. An older clip copied again within the hour is deleted entirely. Runs in yielding chunks (PR 306) so UI stays responsive on large histories, and resumes remaining IDs across crash/relaunch (`PRAGMA user_version` bit 1). |
| Single delete via panel context-menu Delete and via `⌘⌫` | Each deleted clip disappears immediately from its panel (PR 281). Searching for its unique test text returns no deleted clip immediately, after ~2 s idle (or within the bounded **10 s deleted-terms window** even under continuous copying, PR 306), and after relaunch. Other test clips remain. |
| Library delete (context-menu Delete or `⌘⌫`) and 5 s Undo toast (PRs 320, 325) | Deleted clip disappears from the Library feed immediately and shows a 5-second `"Deleted"` (or `"Deleted N clips"`) toast with an **Undo** button (no dangling `·`). Clicking **Undo** or pressing `⌘Z` within 5 s restores the clip and its search visibility. Letting the 5 s window expire — or starting a second delete, panel delete, or Clear History — commits the staged delete (`pending_delete`, `PRAGMA user_version` bit 2) permanently so it stays gone from search and after relaunch. |
| Rapid back-to-back copies while busy (sealed polls, PR 321) | Copying two or three distinct synthetic snippets rapidly in succession (even right after a delete or large copy) preserves all of them in order without losing an earlier copy. |
| Clear History… → Cancel, then confirm with pinned and unpinned test clips present | Cancel preserves both; confirm removes unpinned history (flushing any staged Library delete) and keeps pins. |
| Clear All… → Cancel, then confirm with both kinds present | Cancel preserves both; confirm removes history including pins. |
| With Clear on Quit off, request a panel, keyboard-chord, or Library delete (including quitting **mid-5 s Undo window**) and immediately Quit; repeat for a confirmed menu deletion | After relaunch, the requested deletion is complete (a mid-window Library undo delete commits cleanly before exit) and its test text yields no deleted clip in search. Quit waits for requested work; items outside the chosen deletion’s scope remain. |
| Settings → “Clear all history when quitting” on; add pinned and unpinned test clips, then Quit normally and relaunch | Both kinds are gone, with no next-launch failure notice after success. |
| Next-launch notice, if a genuine deletion/cleanup failure occurred while quitting | “History Cleanup Did Not Finish” appears once, gives only a storage category (disk full, no permission or unexpected error), and warns that history or clipboard storage may remain. Dismiss it; it does not repeat on the following launch. It contains no clipboard text, item titles, file paths, app identifiers or raw error details. No error dialog appears during termination. A Clear on Quit index-rewrite failure repaired by the final quit drain leaves no notice; other failures retain theirs. |

These are expected results, not recorded passes. Do not induce disk-full or permission failures for this quick check; mark the failure-notice case untested unless it occurs naturally. Report only the installed build SHA, pass/fail/pending per row and counts (or the shape-only `delete-quit-checklist.json` from `scripts/owner-session.sh`), never the test text or clipboard content.
