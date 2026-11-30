# Maccy 2.8.0 baseline: single snapshot

Method: `honest-memory-benchmarking`. This is **one observation (n=1)** of a Maccy instance that was already running. It is not the protocol run, which calls for a fixed workload, ≥5 fresh launches, and a median with range. It records where things stand; it is not a benchmark.

> **Headline (n=1):** `phys_footprint_peak` **1659 MB (≈1.6 GB)** over **2 d 02:28** of uptime. That peak was reached **before the history was cleared**. The current `phys_footprint` of **185 MB** was measured **after the history was cleared**, so the two numbers describe different history states of the same process. Neither one is a steady-state figure, and the history size and item mix behind the peak are unknown.

**Convention:** **F** = fact (command output). **I** = inference.

## Scope

| | |
|---|---|
| Machine | MacBookPro18,3 (Apple silicon, arm64) |
| OS | macOS 27.2.1 (26B131) |
| Xcode | 27.2 (27B52), not involved in the measurement |
| App | Maccy 2.8.0 (63), from `/Applications/Maccy.app`, sandboxed |
| Process | PID 3668, started Sat 2026-11-28 20:19:33 IST; uptime **2 d 02:28:02** at capture (`ps -o etime=`) |
| Captured | 2026-11-30 22:47 IST |
| Workload | **None controlled.** Normal personal use since launch; the panel had been opened an unknown number of times. |
| History state | **Cleared by the owner before capture** (owner-reported; not verifiable without DB access). The peak predates the clear. |
| Other apps | Not frozen: normal desktop session. |

## Memory (F)

`footprint 3668`:

| Metric | Value |
|---|---|
| **phys_footprint** | **185 MB** |
| **phys_footprint_peak** | **1659 MB** (≈1.6 GB) |

Top `footprint` categories (Dirty):

| Category | Dirty | Regions |
|---|---|---|
| Malloc Small | 138 MB | 263 |
| Malloc Large | 12 MB | 1 |
| IOSurface | 9344 KB | 73 |
| Untagged | 4576 KB | 27 |
| __DATA | 3903 KB | 1020 |
| __DATA_DIRTY | 2844 KB | 1003 |
| Malloc Metadata | 2448 KB | 17 |
| Owned physical footprint (unmapped) (graphics) | 2128 KB | 23 |
| IOAccelerator (graphics) | 1552 KB | 473 |
| CG Image | 976 KB | 19 |
| CoreAnimation | 864 KB | 52 |
| **Image IO** | **0 B** (16 KB reclaimable) | 2 |

`vmmap --summary 3668` (selected regions; only summary rows, no paths):

| Region | Virtual | Resident | Dirty | Swapped (compressed) | Count |
|---|---|---|---|---|---|
| Malloc Small | 163.9M | 3680K | 3680K | 103.2M | 363 |
| Malloc Small (empty) | 152.1M | 0K | 0K | 31.4M | 236 |
| Malloc Large | 12.1M | 0K | 0K | 12.0M | 1 |
| IOSurface | 9920K | 9344K | 0K | 9344K | 73 |
| IOAccelerator (graphics) | 56.3M | 1552K | 0K | 1552K | 473 |
| SQLite Page Cache | 8704K | 64K | 0K | 64K | 68 |
| CoreAnimation | 864K | 144K | 16K | 848K | 52 |
| CG Image | 976K | 0K | 0K | 976K | 19 |
| **Image IO** | 1104K | 0K | 0K | 0K | 2 |
| Writable regions total | 817.9M | 37.8M resident | 159.5M written | 169.7M swapped | |

`DefaultMallocZone`: 145.4 MB swapped, 362,670 allocations, 84.5 MB allocated, **44% fragmentation**.

**I:**
- *Right now* most of the footprint is compressed malloc memory (resident only ~38 MB of writable regions), and `Image IO` is empty. That fits a cleared history: `History.clear()` calls `cleanupImages()` on every unpinned item (teardown §4; `History.swift:240`), which releases their decoded images.
- The **1.6 GB peak** shows that while the history was still populated, the process held about 1.5 GB more than it does now. That fits the image-decode retention in teardown §4 and PR #1550 (1.1 GB `Image IO` in a similar 3-day session). This snapshot **can't** show what caused the peak or when it happened.
- The 44% malloc fragmentation and 145 MB of compressed malloc left after the clear suggest that freed memory isn't fully returned to the OS. Not verified.
- Don't quote "Maccy uses 185 MB" or "Maccy uses 1.6 GB" without this scope. The comparable figure will come from the scripted, loaded protocol run in Phase 3.

## Storage: skipped

**Skipped:** Maccy's container is TCC-protected and granting Full Disk Access to the agent terminal isn't worth it. History was cleared, so the DB is near-empty anyway. The data model is covered by `maccy-teardown.md` (from source). Revisit in the Phase 3 loaded baseline with temporary access.

**F:**
- Listing `~/Library/Containers/org.p0deje.Maccy/Data/Library/Application Support/Maccy/` from the agent terminal returns `Operation not permitted`.
- `~/Library/Application Support/Maccy` does not exist (the app is sandboxed; teardown §2).
- The ready-to-run read-only, structure-only query script for that revisit is `scripts/maccy-db-structure.sh`.

## Settings: blocked

**F:**
- `defaults read org.p0deje.Maccy historySize` returns `Domain 'org.p0deje.Maccy' not found`.
- A full `defaults read org.p0deje.Maccy` returns `Domain '~/Library/Containers/org.p0deje.Maccy/Data/Library/Preferences/org.p0deje.Maccy' not found`.
- The sandboxed preferences live in the same TCC-protected container. **No settings were recorded.**
- Source defaults are in `maccy-teardown.md` §7. The owner's actual values (history size, `pasteByDefault`, hotkey, ignore-list counts) are unknown.

## Not measured

- Latency (hotkey → panel visible → first row; click → paste). This needs the scripted protocol.
- Leaks (`leaks`) and heap breakdown (`heap`), deferred to the protocol run.
- Any per-image numbers.
