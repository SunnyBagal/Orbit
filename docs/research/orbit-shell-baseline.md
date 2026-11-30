# Orbit empty-shell baseline

- Method: `honest-memory-benchmarking`, run with `scripts/mem-gate.sh --mode shell --runs 5 --cpu-seconds 600`.
- Summary: `bench/results/aa9010b-shell.json`. Raw per-run files stay local (git-ignored).
- **Convention:** **F** = fact (command output). **I** = inference.

## Scope (F)

| | |
|---|---|
| Build | `aa9010b`, Release, Apple Development–signed, hardened runtime, run from `/Applications/Orbit.app` |
| What the shell contains | Status item + menu, transparent notch hover window with an `NSTrackingArea`, two empty 440×360 panels (created lazily on first open). No database, capture, hotkey or content. |
| Machine | MacBookPro18,3, macOS 27.2.1 (26B131), Xcode 27.2 (27B52) |
| Power | **On battery** (`pmset -g batt`) |
| Runs | n = 5 fresh launches, 2026-12-01 00:49–01:59, run one after another (no Maccy interleave; the shell has no comparable Maccy workload) |
| Per run | Launch → 120 s idle → footprint (**idle**) → 600 s CPU% and idle wakeups → 50 open/close cycles of both panels (bench toggle hook) → 90 s settle → footprint (**after use**, **peak**) → quit |

## Results (F)

Memory is in MiB, from `footprint --format bytes`.

| Metric | Median | Min–max | n |
|---|---|---|---|
| Idle `phys_footprint` (120 s) | **13.09** | 13.03–13.31 | 5 |
| After 50 cycles + 90 s | **14.47** | 14.36–14.70 | 5 |
| `phys_footprint_peak` | **15.64** | 15.27–15.74 | 5 |
| CPU % over 600 s | **0.020** | 0.000–0.135 | 5 |
| Idle wakeups / s over 600 s | **0.0** | 0.0–0.0 | 5 |

Per run (idle / after / peak MiB; CPU %; HID idle seconds at the end of the CPU window):

| Run | Idle | After | Peak | CPU % | HID idle at end |
|---|---|---|---|---|---|
| 1 | 13.31 | 14.70 | 15.64 | 0.113 | 34 |
| 2 | 13.03 | 14.36 | 15.49 | 0.018 | 0 |
| 3 | 13.03 | 14.44 | 15.27 | 0.000 | 0 |
| 4 | 13.28 | 14.58 | 15.74 | 0.020 | 0 |
| 5 | 13.09 | 14.47 | 15.67 | 0.135 | 0 |

**Instrument check (F):** `top -stats idlew` does register wakeups: WindowServer went 414,785 → 414,806 in 5 s. So the shell's 0.0/s is a reading, not a broken counter.

## Confounders and exclusions

- **"Pointer still" was not true.** In runs 2–5, the last keyboard or mouse input was less than 1 s before the end of the CPU window (`HIDIdleTime` = 0), so the CPU column is "normal desktop use", not "pointer still". The shell has no global event monitors, so input should barely affect it. It would only matter if the pointer crossed the notch tracking area.
- **On battery.** This affects CPU frequency and scheduling, not footprint.
- Other apps weren't closed. No runs were excluded.
- Sampling: idle wakeups and CPU are deltas between two samples 600 s apart. CPU% is cumulative CPU time from `ps`.

## Inferences (I)

- The shell's own cost is about **13 MiB idle**. Opening the panels for the first time adds about **1.4 MiB** (windows and layers created lazily) and doesn't grow over 50 cycles: after-use minus idle is 1.33–1.39 MiB in every run.
- Idle wakeups are 0/s because the shell has no timers. **The real app's 0.5 s `changeCount` poll (copy-exactly #15) adds about 2 wakeups/s by itself.** Timer tolerance coalesces them with other wakeups, but in an otherwise idle process each fire is still a wakeup. The B11 wakeups budget has to allow for that.

## Proposed frozen budgets (for the owner to decide)

| Budget | Spec rule | Proposed frozen value | Note |
|---|---|---|---|
| B1 idle | shell + 15 MB | **≤ 28.0 MiB** median | 13.09 + 15, rounded down |
| B2 after use | ≤ B1 measured + 5 MB | **≤ B1 median + 5 MiB, and ≤ 33.0 MiB absolute** | The shell already shows +1.4 MiB from first panel creation, so about 3.6 MiB is left for content |
| B3 burst peak | ≤ B1 + 120 MB | **≤ B1 median + 120 MiB, and ≤ 148 MiB absolute** | |
| B10 scale | footprint + ≤ 2 MB | **+ ≤ 2.0 MiB** (1,000 → 100,000 rows) | Unchanged |
| B11 CPU | ≤ 0.3 % still / ≤ 1 % moving | **Keep 0.3 % / 1 %** | The shell measured 0.02 % median (max 0.13 %) even with input activity |
| B11 wakeups | calibrated from the shell | **≤ 2.5 idle wakeups/s** median over 10 min | The shell is 0; the 0.5 s poll needs ~2; 0.5 margin. If this feels high, the lever is the poll interval, which is a copy-exactly behaviour, so it would need your decision |
| B4–B9, B12, B13 | as specced | **Unchanged** | Not calibrated by the shell |

The pass rule is unchanged: median ≤ budget, no single run more than 10 % over. "MB" in the spec is read as MiB.
