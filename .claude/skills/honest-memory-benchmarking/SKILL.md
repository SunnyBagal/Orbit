---
name: honest-memory-benchmarking
description: Use when measuring or reporting memory and latency of a macOS app, or comparing two builds or apps — phys_footprint method, fixed workloads, baseline vs candidate, reproducible honest reports.
---

# Honest memory and latency benchmarking (macOS)

## Which number to use
- **Primary metric:** `phys_footprint` from `footprint <pid>`, which is what Activity Monitor's "Memory" column is based on. It includes compressed memory and leaves out clean file-backed pages.
- **Don't report RSS** (`ps`) as memory use. It double-counts shared pages and misses compressed memory.
- **Breakdown tools:**
  - `vmmap --summary <pid>` for regions; look at `Image IO`, `CoreAnimation` and `MALLOC_*`.
  - `heap <pid>` for object counts.
  - `leaks <pid>` for leaks.
- **Deep dive:** Instruments Allocations/Leaks, or `xcrun xctrace record --template 'Allocations' --attach <pid> --time-limit 60s --output run.trace`. Check `xctrace help record` first, because flags change between Xcode versions.
- **Record the peak too** (`phys_footprint_peak`). A low idle number can hide a big spike.

## Protocol
1. **Freeze the environment.** Note machine model, macOS build, Xcode version and git SHA. Use a Release configuration, signed, running from /Applications. Close other heavy apps.
2. **Use a fixed, scripted workload** that is versioned in the repo:
   - seed fixture: N text items, M images of known pixel dimensions, K files
   - launch-to-idle wait (e.g. 120 s)
   - scripted interaction: open/close the panel ×50, scroll the full list, run 20 search queries
   - settle wait (60 s)
3. **Sample at fixed points:** after launch idle, the peak during the workload, after settling, and the long-run trend (a `launchd` agent sampling every 10 min for ≥ 24 h).
4. **Repeat each condition ≥ 5 times**, with a fresh launch each time. Report the median and min–max range, never the single best run.
5. **Baseline vs candidate:** run the same script on both (e.g. Maccy vs yours, or build A vs build B), interleaved A B A B… to cancel drift. Compare like with like: same uptime, same history size, same item mix.
6. **Latency:** put `os_signpost` intervals around hotkey received → panel ordered front → first row drawn. Report p50 and p95 over ≥ 100 trials.

## Reporting template
State scope and exclusions, the way Anthropic did in its Rust-migration write-up:
- What was measured, on which machine, with which build and workload.
- Results table: median, range, n.
- Exclusions and why (e.g. "run 3 dropped: Spotlight indexing spiked CPU").
- Known confounders, and anything that changed between runs.
- Claims no stronger than the data supports. Write "lower idle footprint on this workload", not "uses 90% less RAM".

## Gate script outline
`scripts/mem-gate.sh`:
1. Build and install to /Applications.
2. Launch, seed the fixture and run the workload.
3. Read and parse `footprint -p $PID`.
4. Write `bench/results/<sha>.json`.
5. Exit non-zero if over budget.

Agents may not edit the gate, the workload or the budgets. Any change to them needs human approval.

## Pitfalls
- Measuring right after launch, before the panel has ever opened, hides the cost of decoding images.
- Glancing at Activity Monitor once is not a measurement.
- Comparing a fresh build with another app that has been running for days is not a fair comparison.
- Verifier gaming: a smaller workload, fewer images or images turned off. The workload stays fixed and versioned.
