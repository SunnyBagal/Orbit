# Soltro Owner Cutover Guide (Maccy → Soltro)

Step-by-step owner guide for moving from Maccy 2.8.0 to Soltro across the three cutover phases defined in `SPEC.md:458–464` (user stories 75–78, `SPEC.md:154–157`) and `.claude/skills/replacement-parity-testing/SKILL.md`.

> **Ownership & privacy rules:**
> - **Maccy is owner-only.** Agents never modify, quit, or reconfigure Maccy (`CLAUDE.md`). Every change to Maccy's shortcut, login item, or app removal below is performed by the owner.
> - **Shape only, never content.** Parity diff logs and bug reports record counts, types, byte sizes, timings, and hashes only — never clipboard text, image bytes, or item titles (`SPEC.md:464`, `CLAUDE.md`).

---

## Preconditions for Phase 1

Do not start the shadow week until all of the following are complete on the signed Release build installed in `/Applications/Orbit.app` (`SPEC.md:371`):

1. **Complete the [owner runbook](owner-runbook.md).** Require zero preflight failures. Run the acceptance driver, the separate A020 check, the signpost report, Steps 3A through 3H and the remaining manual checks. Use the runbook commands for live trials. `scripts/paste-trials.sh` and the session's `paste` and `delete-quit` steps refuse until they are moved to the test copy. Quit Maccy before the acceptance driver and open it again afterwards. The standalone measurements in Steps 3C through 3H also require `--owner-run`. Keep test stores and summaries under `~/Projects/orbit-work/builds/`. Step 3B explains the separate prerequisite for the full memory gate.
2. **Accessibility permission granted** to `/Applications/Orbit.app` in **System Settings → Privacy & Security → Accessibility** (`SPEC.md:251–255`).
3. **All frozen budgets B1–B13 within limits** (`SPEC.md:368–393`, `bench/budgets.json`). Pass rule: **median across n ≥ 5 fresh launches on AC power ≤ budget, with no single run more than 10 % over** (`SPEC.md:370–372`, `bench/budgets.json`):

| Budget | Metric | Frozen Limit | Spec Citation |
|---|---|---|---|
| **B1** | Idle `phys_footprint` 120 s after launch (fixture-v1) | ≤ shell + 15 MiB (`28.0 MiB`) | `SPEC.md:380` |
| **B2** | After 50 opens/closes (25 hotkey / 25 hover) + scrolling both panels, 90 s after last close | ≤ B1 + 5 MiB (`33.0 MiB`) | `SPEC.md:381` |
| **B3** | Peak during 20 × 5K screenshot burst (1 s apart) | ≤ B1 + 120 MiB (`148.0 MiB`) | `SPEC.md:382` |
| **B4** | Hotkey → panels visible (`HotkeyPanelsVisible`, ≥ 100 trials) | p95 ≤ `50 ms` | `SPEC.md:383` |
| **B5** | Hover dwell finished → panels visible (`HoverPanelsVisible`, ≥ 100 trials) | p95 ≤ `50 ms` | `SPEC.md:384` |
| **B6** | Visible thumbnails filled (`VisibleThumbnails`) | p95 ≤ `100 ms` after appear | `SPEC.md:385` |
| **B7** | Keystroke → results at 100,000 rows (`SearchResultsShown`) | p95 ≤ `50 ms` | `SPEC.md:386` |
| **B8** | Return/click → ⌘V posted (`PastePosted`, `outcome=posted`) | p95 ≤ `30 ms`, 0 focus delay, 50/50 in TextEdit, Safari, Terminal | `SPEC.md:387` |
| **B9** | Copy → visible in Soltro while user is active (`HIDIdleTime < 60 s`) | ≤ `1 s` | `SPEC.md:388` |
| **B10** | 100,000 vs 1,000 rows | footprint + ≤ `2 MiB`; B4 & B7 unchanged within noise | `SPEC.md:389` |
| **B11** | CPU over 10 min & idle wakeups/sec (`top -stats idlew`) | CPU ≤ `0.3 %` still / ≤ `1 %` moving; wakeups ≤ `2.5/s` active, ≤ `0.6/s` idle | `SPEC.md:390` |
| **B12** | `leaks` after B2 workload | `0` in app code | `SPEC.md:391` |
| **B13** | Seed past 1 GB disk budget; eviction | DB + WAL + blobs < `1 GB`; oldest unpinned first; pins untouched; `0` orphan blobs | `SPEC.md:392` |

---

## Phase 1 — The Shadow Week (≥ 7 Days)

Goal: run Soltro alongside Maccy on real daily copies to verify capture, dedup, ordering, and privacy parity before changing your primary hotkey (`SPEC.md:18, 154, 459`, `.claude/skills/replacement-parity-testing/SKILL.md`).

### Setup
1. Leave **Maccy running with its default `⇧⌘C` hotkey** (`SPEC.md:459`, `docs/research/maccy-teardown.md:133`).
2. Launch `/Applications/Orbit.app` with its shipped shadow-week hotkey **`⌃⌘V`** (`SPEC.md:85, 250, 459`; default in `App/Sources/Hotkey.swift:5`).
   - Shadow **read-only capture only**: both apps poll the same pasteboard `changeCount`, while only one app owns `⇧⌘C` (`replacement-parity-testing` §2).
3. **Re-pin by hand:** Soltro starts with an empty history (no Maccy importer in v1, `SPEC.md:450`). Copy any Maccy pins you want to keep in Soltro and press `⌘P` in Soltro to pin them (`SPEC.md:157`, story 78).

### Run the parity recorder
Only the owner runs `tools/parity-recorder` (`tools/parity-recorder/README.md:15–17`). It opens both Soltro's and Maccy's SQLite stores read-only (`file:<path>?mode=ro` with `SQLITE_OPEN_READONLY`), reads Soltro's blob files read-only, and never writes to, quits, or reconfigures Maccy (`tools/parity-recorder/README.md:47–49`).

1. **Start the recorder** from the repository root while both Soltro and Maccy are running (`tools/parity-recorder/README.md:19–29`):
   ```sh
   swift run -c release --package-path tools/parity-recorder parity-recorder --owner-run
   ```
   - Records copies made after start, polls every 5 s (`--interval`, default `5`), and runs until `Ctrl-C`; leave it running in a terminal for the week (`tools/parity-recorder/README.md:27–29, 36`).
   - Without `--owner-run` it stops before it opens a store. It prints a record count when it stops (`tools/parity-recorder/README.md:28–29`).
   - On first run, macOS may ask whether your terminal may access data from other apps to read Maccy's container (`~/Library/Containers/org.p0deje.Maccy/Data/Library/Application Support/Maccy/Storage.sqlite`); allow it, or the recorder stops with `"Maccy's store could not be read"` (`tools/parity-recorder/README.md:34, 42–43`).
   - Default store paths (`~/Library/Application Support/Orbit` and Maccy's `Storage.sqlite`) and flags (`--log`, `--interval`, `--once`, `--since`, `--max-log-bytes`, `--keep-logs`) are listed in `tools/parity-recorder/README.md:31–40`.
2. **Where the log goes:** by default, shape-only JSON-lines records are written to `~/Projects/orbit-work/parity/parity.jsonl` (`--log FILE`, mode `0600`, new folders `0700`), rotated at `5000000` bytes (`--max-log-bytes`) while keeping up to `5` rotated files (`parity.jsonl.1` … `.5`, `--keep-logs`) (`tools/parity-recorder/README.md:35, 39–40, 50–51`).
   - If you omit `--log` and a log is still at the old default, `~/Library/Logs/OrbitParity/parity.jsonl`, the recorder and `summarize` say so and leave it alone. Add `--log ~/Library/Logs/OrbitParity/parity.jsonl` to use that one.
   - Deliberate differences visible from stored shape (`DD-14`, `DD-8`, `DD-6`, `DD-5`, and Soltro's capture markers) are filtered out automatically (`tools/parity-recorder/README.md:88–99`). Differences whose reason is not stored (`DD-18`, `DD-21`, `DD-19`, `DD-16`) still appear for human triage (`tools/parity-recorder/README.md:101–113`).
3. **What to paste back (grouped counts only, never the log):**
   - **Never paste `parity.jsonl` (or any rotated `parity.jsonl.*`) into a GitHub issue or commit.** Even shape-only records carry an 8-hex `sha256_prefix`, which can be matched by guessing for very short content (such as a 4-digit code), so the log stays local at `0600` (`tools/parity-recorder/README.md:64–66`).
   - Run `summarize` locally and paste back its output only (`tools/parity-recorder/README.md:66, 115–156`):
     ```sh
     swift run -c release --package-path tools/parity-recorder parity-recorder summarize
     ```
   - `summarize` reads `parity.jsonl` and its rotated files (`parity.jsonl.1` … `.N`; pass `--log FILE` to override the default `~/Projects/orbit-work/parity/parity.jsonl`), opens neither store, skips malformed lines without echoing them, replaces unknown type names with `unknown`, buckets `len_delta` (`0`, `±1..3`, `±4..15`, `±16..255`, `±256..`), and prints only grouped `(stage, uti, ours, theirs, len_delta)` counts, stage totals, record count, and the first and last day (UTC) — never `event_id`, `sha256_prefix`, `first_diff_byte`, or exact lengths (`tools/parity-recorder/README.md:117–124, 144–156`).

### What to Watch During the Shadow Week
1. **`⌃⌘V` shortcut conflicts (`SPEC.md:459`):** note any app where `⌃⌘V` conflicts with an existing binding. (If an app conflicts, you can temporarily pick another `⌘`/`⌃` combo in Soltro's **Settings… → General → Keyboard → Open history** without touching Maccy.)
2. **Per-type read times (`SPEC.md:218, 459`):** Soltro logs shape-only per-type read durations (`read type=<UTI> ms=<duration>`, only for stored/merged copies) at `.debug` level under subsystem `com.sunnybagal.orbit` / category `capture` (PR 187). Summarize the past week's unified logs into paste-safe per-UTI `p50_ms`/`p95_ms`/`max_ms` and `slow_candidates` (default threshold `50 ms`) to evaluate slow types for the deny-list (`SPEC.md:195`):
   ```sh
   scripts/read-timings-report.sh --last 7d
   ```
   The command prints JSON to the terminal. For a saved log, use `scripts/read-timings-report.sh --input "$HOME/Projects/orbit-work/orbit-capture.ndjson"` with your local export. Keep the raw export private and share only the summary JSON.
3. **Parity diff records (`SPEC.md:464`, `replacement-parity-testing` §3–§6):**
   - Compare Soltro against Maccy (the oracle for capture, dedup, ordering, and skipped types, `SPEC.md:49, 309–330`) across the five capture stages: (1) types offered, (2) skip/keep decision and reason, (3) stored representation, (4) dedup decision, (5) position in the list.
   - Store any parity diff records as **shape only** in a `0600`-permission rotating log (`SPEC.md:464`):
     ```json
     {"event_id": "...", "stage": "...", "uti": "...", "ours": "...", "theirs": "...", "len_ours": 0, "len_theirs": 0, "first_diff_byte": null, "sha256_prefix": "..."}
     ```
   - Differences listed in **Deliberate Differences** (`SPEC.md:332–361` — e.g. 50 MB / 1 MB / 4 MB caps, notch panels, paste-by-default, newest type set replacing stored on hash match, adaptive polling) are expected. Anything else that diverges from the **Copy exactly** list (`SPEC.md:309–330`) is a bug (`SPEC.md:361`): group by fingerprint, reproduce with a synthetic fixture, and fix before Phase 2.

### Phase 1 Exit Criteria
- At least **7 consecutive days** of normal use (`SPEC.md:459`).
- 100 % parity on oracle-scoped behaviours (excluding Deliberate Differences), with no unresolved `⌃⌘V` conflicts, slow-type stalls, or memory/latency regressions.

---

## Phase 2 — Hotkey Swap (`⇧⌘C` to Soltro, ≥ 7 Days)

Goal: make Soltro your primary clipboard manager on `⇧⌘C` while keeping Maccy running passively as a capture fallback with its data untouched (`SPEC.md:155–156, 250, 460, 463`).

Perform the swap in one step so `⇧⌘C` is never bound to both apps at once (`SPEC.md:460`):

1. **In Maccy (owner only):**
   - Click Maccy's menu-bar icon → **Preferences… → General**.
   - Clear / remove the **`⇧⌘C`** shortcut from Maccy's popup hotkey recorder so Maccy stops intercepting `⇧⌘C`.
   - Leave Maccy running and capturing in the background as a fallback; do **not** delete or modify Maccy's history or preferences beyond clearing the shortcut (`SPEC.md:156, 463`).
2. **In Soltro:**
   - Click Soltro's menu-bar icon (the planet) → **Settings… → General → Keyboard → Open history** (`App/Sources/SettingsWindow.swift`).
   - Click the shortcut recorder and press **`⇧⌘C`** (`SPEC.md:250, 460`).
   - *(Optional)* Enable **Launch at login** under **Settings… → General → Startup** (`App/Sources/SettingsWindow.swift`, `SPEC.md:279, 282`).
3. **Smoke-check the swap:**
   - Focus a scratch document and press **`⇧⌘C`**: Soltro's two panels must open side by side under the notch (not Maccy), and pressing **Return** must paste a synthetic copy into the document.
4. **Run Phase 2 for at least one full week** before starting Phase 3 (`SPEC.md:156, 463`).

---

## Rollback (Single Step)

Available at any time during Phase 2 and throughout the first week of Phase 3 (`SPEC.md:155–156, 463`, story 76–77):

1. **In Soltro:** open **Settings… → General → Keyboard → Open history** (`App/Sources/SettingsWindow.swift`) and set the shortcut back to **`⌃⌘V`** (or clear it if you want to quit Soltro).
2. **In Maccy (owner only):** open Maccy's **Preferences… → General** and re-bind **`⇧⌘C`**.
3. Press **`⇧⌘C`** in a scratch window to confirm Maccy opens with its untouched history.
4. Open a GitHub issue noting what triggered the rollback (behaviour and shape only — never clipboard content).

---

## Phase 3 — Remove Maccy

Start Phase 3 only **after Phase 2 has run cleanly for a full week** (`SPEC.md:461`). Keep Maccy's data untouched until **Phase 3 itself has run for a week** (`SPEC.md:156, 463`, story 77).

### Start of Phase 3 (stop & remove the Maccy app; keep its data for 1 week)
1. In Maccy (owner only), disable **Launch at login** and **Quit Maccy**.
2. Move `/Applications/Maccy.app` to the Trash (or keep it quit without launching) while leaving Maccy's data container (`~/Library/Containers/org.p0deje.Maccy/`) **untouched**.
3. Run Soltro solo for **7 days** to confirm nothing relied on Maccy running in the background.

### End of Phase 3 (after 1 clean week without Maccy)
1. Optionally remove Maccy's data container (`~/Library/Containers/org.p0deje.Maccy/`) once you no longer need rollback (`SPEC.md:156, 463`).
2. Optionally remove Maccy from **System Settings → Privacy & Security → Accessibility**.
3. Cutover to Soltro v1 is complete. Drop-to-notch (`D001–D004`, `SPEC.md:453`, mockups in `docs/design/drop-card/`) is unlocked for v1.1.
