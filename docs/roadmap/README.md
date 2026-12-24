# Roadmap: three planned tabs

**Status of all three: Planned, not started.** Nothing here is built, and no work starts before the owner says so.

| Order | Tab | What it answers | PRs |
|---|---|---|---|
| 1 | [GitHub + CI](github-ci-tab.md) | Which PRs did my agents open, did CI pass, what needs me? | 1–5 |
| 2 | [Services](services-tab.md) | What runs locally, and what can I stop? | 6–10 |
| 3 | [System](system-tab.md) | Is this Mac short of memory, CPU, battery or disk, and why? | 11–12 |

## When

After the first version: the 41 checks on the real app and the switch from Maccy come first.

Recommendation: take no part of this earlier. Every part adds either background work or a page, and both would change what those checks measure. Idle CPU has little room: with 14 busy agents, two 600 s runs of a change that isn't merged yet measured 0.261 % and 0.227 % against a limit of 0.3 % (0.437 % and 0.344 % without it, in the same setting). PR 2 depends on that room, so measure again on `main` when the work starts.

## How this was written

- Code references are `file:line` at commit `9b5e7d4`.
- **Fact** means it was read in the code, a header, a linked page or a command's output on 24 December 2026. **Inference** and **not checked** are marked.
- Recheck the outside facts when the work starts.

## What the code looks like today

- **Language and UI:** Swift 6, macOS 15 (`project.yml:12-13`), AppKit. The notch pages are `NSView`s that follow `NotchPage` (`App/Sources/NotchPages.swift:6`).
- **Sandbox:** off (`project.yml`, `ENABLE_APP_SANDBOX: NO`, line 58); hardened runtime on; the only entitlement is Calendar (`App/Orbit.entitlements`).
- **Registering a tab:** there is no registry. A tab is a case of `WorkspaceTool` (`WorkspaceRecord.swift:4`) and touches:
  - `Destination`: saved name, name, icon and width (`WorkspaceNotch.swift:31-84`);
  - the rail's list `pages` (`WorkspaceNotch.swift:153`) and `makePage` (`WorkspaceNotch.swift:265`);
  - the status-item menu, which takes every case by itself (`OrbitApp.swift:369`);
  - the Library's sidebar, which has its own list (`LibraryWindow.swift:5614`).
- **Rendering:** a page is made when it is shown and let go when it is left (`WorkspaceNotch.swift:333-347`, `420-433`). Clipboard uses `NotchHomePage`, Calendar `NotchCalendarPage`, Agents `AgentDashboard` (`WorkspaceNotch.swift:265-305`).
- **Background work:** one repeating timer, the clipboard check: 0.5 s while active and about 2 s after 60 s without input (`Packages/ClipCore/Sources/ClipCore/PollScheduler.swift:5`). Agent sweeps run on its wakes (`OrbitApp.swift:561`, `OrbitWorkspace.swift:332-336`). It stops on lock, display sleep and system sleep (`CaptureService.swift:177-217`). An open notch page also has a 1 s clock (`WorkspaceNotch.swift:113-122`).
- **Settings:** `UserDefaults` (`AppSettings.swift:91`, `297-300`); the agent switches have keys of their own (`OrbitWorkspace.swift:284-307`).
- **Secrets:** one user of the login keychain, `T3CodeKeychain`: this device only, never synced (`T3CodeSignIn.swift:20-55`).
- **Notifications:** no use of `UNUserNotificationCenter` in `App/Sources`. Orbit shows its own cards at the closed notch (`AgentDashboardRest.swift`) and speaks them through VoiceOver (`AgentDashboardRest.swift:301`).
- **Network:** the only `URLSession` is T3 Code's, to this Mac's own loopback addresses (`T3CodeServer.swift:122`, `T3CodeSocket.swift:10`).
- **Child processes:** the app starts none (no `Process()` or `posix_spawn` in `App/Sources`; the one `execv`, `ClaudeHelper.swift:124`, belongs to the helper that Claude Code starts).

## Where the request and the code differ

1. **Agents don't carry a folder or a branch.** Orbit keeps only the last part of the folder's name (`AgentDiscovery.swift:173-181`, `AgentSession.swift:59`) and reads no branch. Matching needs a new reader (PR 4).
2. **Reading a project folder can make macOS ask for permission.** The code avoids it for that reason (`ClaudeHelper.swift:45`).
3. **GitHub is Orbit's first internet traffic, and `gh` its first child process.** Both deserve an ADR before PR 1.
4. **Every tool gets "Open in Library" in its rail menu** (`WorkspaceNotch.swift:239-247`). The new tabs live only in the notch in V1, so they must leave that item, the Library's sidebar and the Library's handling of the case out on purpose.

`SPEC.md` and `docs/adr/` hold no earlier version of these tabs and don't rule them out by name. `SPEC.md:451` and ADR-0002 defer Developer ID signing and notarization; the GitHub tab's public sign-in waits for that. A `features.json` entry for any of this needs a `ready-for-human` issue.

## Rules for all three

- **Off by default.** Each tab has its own switch. Off means no rail button, no objects, no wakes and no requests.
- **Services and System work only while their page shows.** The page owns its sampler, so leaving the page ends it. GitHub is the one exception: the pulse at the closed notch needs checks in the background.
- **No new repeating timer while the notch is closed.** Background work runs on the clipboard check's wakes, as agent sweeps do.
- **Nothing to disk** except settings (and, later, tokens in the Keychain). No history or charts in V1.
- **Privacy.** Repository names, titles, branches, folders, ports, process names and container names are never logged. Privacy mode (`AgentDashboard.swift:58-69`) hides them on these pages too.
- **Look.** `NotchPage`, `NotchInk`, `StudyIcon` and `NotchHit`, as the other pages. State is always an icon or a word plus a colour. With Reduce Motion (`OrbitMotion.reduceMotion`) nothing pulses or slides.
- **Real controls.** Every row and button works by keyboard and VoiceOver.

## Budgets

These are new, proposed limits (**inference**, until PR 1 measures a base). They add to the frozen ones in `bench/budgets.json` and never replace them: idle footprint 28 MB, after use at most 5 MB over idle, idle CPU 0.3 %, wakeups 2.5 a second active and 0.6 idle.

For scale, the Agents page with 14 busy made-up agents (Debug build, loaded Mac) cost 0.16–0.18 % CPU closed and 2.71–2.84 % open. Its first open took 62–83 ms in a Release build.

| State | CPU, mean | Footprint over the same build with the tabs off | Wakeups |
|---|---|---|---|
| All three off | +0 | +0.1 MB | +0 |
| GitHub on, notch closed, 60 s checks | +0.02 % (12 ms a check) | +1.5 MB | none of Orbit's own timers |
| GitHub open | 0.5 % | +4 MB | 2 a second over the closed notch |
| Services on, closed | +0 | +0.1 MB | +0 |
| Services open, without containers | 1.0 % | +4 MB | 2 a second |
| Services open, 10 visible containers | 1.5 % | +5 MB | 3 a second |
| System on, closed | +0 | +0.1 MB | +0 |
| System open | 1.0 % | +3 MB | 2 a second |

Each tab first shows within 100 ms (its loading state counts), and 90 s after it closes the footprint is within 1 MB of what it was before.

**How a test checks them:** one new offscreen probe for each tab, `App/Tests/<Tab>CostAppProbe.swift`, built like `AgentHerdrCostAppProbe` and `AgentRestCostAppProbe`:

- made-up data only: a local stand-in server, a made-up process table, a fake Docker socket;
- CPU, wakeups and `phys_footprint` from `proc_pid_rusage`, over 60 s for each state, after a 10 s settle;
- five fresh launches each with the tab off and on, in both orders; the median must meet the limit and no run may be more than 10 % over, the rule `bench/budgets.json` uses;
- a Release build (`-Osize`) on a quiet Mac. A run on a loaded Mac is reported as such and decides nothing.

`scripts/mem-gate.sh` must still pass unchanged with every tab off, and once with all three on.

## Open questions

Each entry lists its own. These concern all three.

1. **Are the tabs off by default?** Recommended: yes. Low memory is the promise, and not everyone uses GitHub or Docker.
2. **Notch only, or the Library too?** Recommended: notch only in V1.
3. **Ten rail buttons?** Recommended: show only the tabs that are on. Seven today would become ten with everything on; check that look on a narrow screen in PR 3.
