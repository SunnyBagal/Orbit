# System tab

**Planned, not started.** Build last. Shared rules, budgets and today's code: [README.md](README.md).

**Goal:** see whether this Mac is short of something, and which app is behind it. Read-only. No "free up RAM" button, no temperatures or fans, nothing that needs admin rights, no history or charts.

While the page shows: memory and CPU every 2 s, battery and disk every 10 s. Nothing otherwise.

## Memory

The page leads with **pressure** and **available**, never "free": macOS fills spare memory with files it can drop again.

Formulas, in pages of `host_statistics64` (`HOST_VM_INFO64`, `mach/vm_statistics.h:142-173`) times the page size:

| Shown | Formula |
|---|---|
| Total | `hw.memsize` |
| App memory | `internal_page_count - purgeable_count` |
| Used | app memory + `wire_count` + `compressor_page_count` |
| Available | total - used |
| Swap | `xsu_used` of `vm.swapusage` (`sys/sysctl.h:539`) |

[Activity Monitor's guide](https://support.apple.com/guide/activity-monitor/view-memory-usage-actmntr1004/mac) names App Memory, Wired Memory, Compressed and Cached Files but gives no formula. **Inference:** the ones above are its equivalents. PR 11 compares them side by side: five readings, calm and under load, within 3 % of total or 300 MB, whichever is larger. If they miss, the page's help text says how the number is made.

**Pressure:** `DispatchSource`'s memory-pressure events (`dispatch/source.h:135-256`) tell normal, warning and critical when they **change**. The headers show no documented way to ask for the level **now**. `kern.memorystatus_vm_pressure_level` exists on this system but is in no header that was searched. Plan: read it once when the page opens, accept only 1, 2 and 4, the values of the public constants, and follow the events after that. Anything else reads "Unknown".

## Top 5 apps by memory

- `ri_phys_footprint` from `proc_pid_rusage` (`libproc.h:111`).
- Child processes count with their app. The parent alone isn't enough: an app's helper services are started by `launchd` (**inference**), and the "responsible process" isn't in the public headers searched. So: the outermost `.app` in the program's path first, then the parents.
- Two rows of their own: **Orbit**, and **Containers**, which is the Mac-side memory of Docker's and OrbStack's processes.
- The memory that containers report is measured inside the Linux VM and won't match the Mac's side. The two numbers never stand in one row and are never added. The row says "On the Mac"; the ones per container are in Services.

**Only this user's processes can be read.** On the Mac tried, `proc_pid_rusage` answered for 528 of 815 processes, the same number as this user has. Without admin rights the rest stay unread, so both top lists say "your processes" and one line says that system processes aren't included.

## CPU

- Total: the change in `host_statistics` CPU ticks between two readings.
- Top 5 processes: the change in user and system time from `proc_pid_rusage`. These are Mach time units and need `mach_timebase_info`, as `App/Tests/AgentRestCostAppProbe.swift` does. 100 % is one core, as in Activity Monitor; the page says so.
- The first reading shows "–", not 0 %.

## Battery

What Apple's `IOPowerSources` gave on the one Mac tried (macOS 27.3), by whether the key was there:

| Wanted | Source | Found |
|---|---|---|
| Percent, charging, time left | `Current Capacity`, `Max Capacity`, `Is Charging`, `Time to Empty` | yes; -1 means "still calculating" |
| Health | `BatteryHealth`, `BatteryHealthCondition` | **no**, though the header says Apple's batteries publish it |
| Cycle count | none in `IOPSKeys.h`; `IOPMCopyBatteryInfo` ("supported, but not recommended", `IOPMLib.h:86`) | **no**: it answered "unsupported" |
| Power draw | `Current` and `Voltage` | **no**: current is there, voltage isn't |

The registry entry `AppleSmartBattery` does hold cycle count, capacity, voltage and current, but its keys are no public promise.

- **V1:** percent, charging state and time left. A Mac without a battery has no battery section at all.
- **Cycle count and health:** from the registry only if the owner accepts an unpromised source; hidden when a key is missing.
- **Power draw:** left out.

**Battery use for each app: left out.** No public API gives Activity Monitor's figure, which Apple calls ["a relative measure"](https://support.apple.com/guide/activity-monitor/view-energy-consumption-actmntr43697/mac). `ri_energy_nj` stands in a public header (`sys/resource.h:410`) without a word on what it covers. An estimate from CPU would only repeat the CPU list.

## Disk

Free space on the main volume: `volumeAvailableCapacityForImportantUsage` (`NSURL.h:640`), which can differ from Finder's number. It says "Available".

## No reliable public API

Pressure right now, the responsible app, cycle count and battery health (on the Mac tried), power draw, battery use for each app.

## PRs

### 11. Memory and CPU
- **Files:** new `SystemPage.swift`, `SystemSampler.swift`, `AppGroups.swift`; the tab's registration (see README); uses `ProcessTable.swift` from PR 6.
- **Done when:** the formulas agree with Activity Monitor as above; helpers count with their app; what can't be read is counted in a line, not hidden; the budget holds; nothing runs while closed.
- **Tests:** made-up counters for each formula, a counter that goes backwards, a reused PID, a process that ends between readings; grouping by path and by parent; every pressure level and an unknown one; the cost probe.
- **Risks:** reading every process each 2 s is the main cost. If it misses the budget, read the top list every 4 s.

### 12. Battery and disk
- **Files:** new `BatteryReader.swift`, `DiskSpace.swift`; `SystemPage.swift`.
- **Done when:** each missing key hides its line; a Mac without a battery shows no empty section; charging, full, on battery and "still calculating" read right.
- **Tests:** made-up dictionaries for each case, with wrong types; an unknown volume.
- **Risks:** what is published differs between Macs and macOS versions; only one was tried.

## Open questions

1. **Cycle count and health from the registry?** Recommended: yes, as an extra that hides itself, tried on a second Mac first.
2. **The pressure level from an undocumented `sysctl`?** Recommended: yes, for the first reading only, with "Unknown" as the way out.
3. **Processes of other users in the lists?** Recommended: no; one line says that system processes aren't included.
4. **CPU as 100 % for one core?** Recommended: yes, like Activity Monitor; the total is 0–100 % of the whole Mac.
