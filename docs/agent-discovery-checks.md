# Checking automatic agent discovery

## Offscreen checks

In the assigned build slot run AgentDiscoveryAppProbe with both Soltro guards loaded. Use synthetic trees and an isolated defaults suite. The probe makes no real process sweep or host activation. Repeat with one deliberate change at a time in a disposable checkout. Each change below should fail its check. Restore the candidate between runs.

| Check | Deliberate change |
| --- | --- |
| Terminal ancestry and tmux | Suppress descendants even on a different terminal |
| Spare and detached terminal workers | Drop the terminal-less agent ancestor check and count those workers as sessions |
| Lost parent | Drop sessions with unknown hosts |
| Reused parent or host | Skip the parent birth ordering or host identity comparison |
| Grok, Aider, Amp, Goose | Match helper suffixes by prefix instead of the exact program name |
| Detached processes | Count each owner-backed helper as a session |
| Folder privacy | Accept a control character or keep the parent path |
| Cadence | Use the power interval on battery, or the open-page interval after a minute without input |
| Locked or sleeping screen | Sweep on an app event anyway |
| Stable identity and exit | Reuse a UUID on PID alone or send an outcome callback on exit |
| Persistence and capacity | Encode the display list or count automatic rows toward the manual limit |
| Switches | Restore a stale folder on a later snapshot or accept a snapshot while off |
| Library | Offer Pause on an automatic row or include background groups in the session count |

`AgentNotchAppProbe` and `AgentDashboardHostAppProbe` cover the notch the same way, with synthetic sessions and no window on screen.

| Check | Deliberate change |
| --- | --- |
| Sessions only | Label the session panel “Live details are off” |
| Open app | Offer it when the app is unknown |
| Watch page | Offer Stop on a detected session |
| Ended | Call an ended row Completed |
| Background agents | Count them in the resting badge |
| Resting badges | Show a clock for a detected agent |
| Resting clock | Tick each second while a detected agent runs |
| Empty text | Promise “any terminal or editor” |

`AgentClosedNotchAppProbe` covers what the closed notch keeps showing, with one guarded child process that only waits.

| Check | Deliberate change |
| --- | --- |
| Attention | Show no badge while a session needs attention |
| Timer beside a request | Take the clock from the session that asks |
| Other Soltro windows | Hide the badges for whatever holds back the finished card |
| Finished card | Show it beside a floating panel or a request |
| Locked exit | Close the row at the time of the next sweep |
| Agents menu | Offer Connect Interactive Session |

For the host integration, check the badge, elapsed time, host icon, Open app, VoiceOver, empty copy and the More menu at both Library sizes and both notch sizes. Include an unknown host and a background-only host. A folder name must never appear at rest. Use synthetic hosts and leave real agent settings alone.

## CPU and wakeups

Use the same signed Release candidate from /Applications. Record hardware, macOS build, Xcode, revision, history fixture, power source and synthetic process counts. Use the ordinary launch path in a dedicated test account. The isolated bench launch skips discovery, so its numbers alone cannot establish this cost. Run the frozen gates separately.

1. Interleave discovery off and on for at least five fresh launches each. Keep other applications and activity fixed. Repeat with no matches and with the same synthetic agent tree. Include a matched manual timer control to distinguish the existing badge clock from scanning.
2. Measure separately with the Library Agents page visible, closed on AC and closed on battery. Wait 120 seconds after launch, then sample for 600 seconds without changing focus. Separately replay the same sequence of app launches, activations and exits to check event bursts. Target intervals are 5, 10 and 30 seconds respectively, and 30 seconds in every case after a minute without input. Regular sweeps have no timer: a clipboard poll starts one when the last is old enough, so none runs while the screen is locked or asleep. A sweep uses a size query and one process snapshot. Exit notifications and app events can request earlier sweeps. With detected agents alone the closed notch schedules nothing. A started timer wakes Soltro each second for its first hour, then once a minute.
3. Match the counters in `scripts/mem-gate.sh`. For Soltro’s PID alone, record `ps -o time= -p "$pid"` and `top -l 1 -pid "$pid" -stats idlew` at each end of the interval. Convert cumulative CPU time to seconds. Divide each counter’s increase by elapsed wall seconds, multiplying the CPU ratio by 100 for percent of one core. Retain only CPU and idle wakeups per second. Reject missing or decreasing counters and process restarts, and record why. Never source the gate script to run the helper functions.
4. Report median, range, sample count, exclusions and paired differences for each condition. Compare against the unchanged idle CPU and memory budgets. If needed lengthen the intervals and repeat. Verify the disabled case has no discovery timer, subscriptions or new reads.
