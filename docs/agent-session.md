# Agent sessions in Orbit

Start a supported agent in a terminal and it shows up by itself, with nothing to set up. While one runs, the closed notch shows its badge and how many run. Open **Agents** in the notch or **Library → Agents** for the list. Each session shows its agent, the app it runs in, its folder, the elapsed time and a state. **Open app** brings the owning app forward when Orbit can identify it. Elapsed time starts at process launch and includes idle time. Orbit cannot pause or stop a session it detected. **Ended** means the agent stopped appearing as a terminal session. If its process ended while the screen was locked, the row still has the time it ended. When nobody saw the end, its time has a ~ in front. Only an explicit report can establish an outcome.

In **Settings → General → Agents**, both switches start on. Turn off **Show project folder names** to skip working directory lookups and clear the names already displayed, including those from Herdr. Turn off **Show running agents automatically** to stop discovery, close the connections to Herdr and T3 Code and clear the rows. Manual timers and connected watches remain.

## States

| State | Meaning |
| --- | --- |
| Running | The agent runs and nobody reports more. It may be working, waiting or idle. Orbit never guesses. |
| Working | It is on your task. |
| Needs you | It asks for something, or it reports an error. The closed notch counts it until the state changes. |
| Your turn | Its turn is over and it waits for your next message. |
| Ended | Its process is gone. |

Working, Needs you and Your turn come only from a program that knows, which today is Herdr or T3 Code.

## Agents in Herdr

If Herdr runs on this Mac, its agents show their state here with nothing to set up, and the row names Herdr as the app. **Open pane** brings Herdr forward on that agent’s own pane. If Herdr can’t show the pane, Orbit brings Herdr forward as it is and says so. If Herdr has no window, Orbit says that. When Herdr quits or stops answering a new connection, its agents go back to Running until it speaks again. **Likely** in front of a state means that Herdr didn’t say since when.

### What Orbit reads from Herdr

Orbit listens on Herdr’s own local socket, for this user only, and never starts Herdr. For each terminal it uses the terminal’s address, the process ID of its program and of the one in front, the agent’s name, the agent’s state and since when, when the terminal finished, and the last part of the working folder if folder names are on. Terminals on other machines are skipped.

Herdr’s messages also carry titles, the agent’s last message and command arguments. They reach Orbit with the rest, and Orbit drops them without decoding, showing or keeping them. Everything else stays in memory and is never saved. The only thing Orbit sends is the request to listen and, when you press Open pane, which pane to show.

Herdr’s agent and the one Orbit found are the same session when the process ID and its start time match. Orbit finds Herdr only at its usual place, not on a custom socket.

## Threads in T3 Code

Turn on **Show T3 Code threads** in **Settings → General → Agents** to see T3 Code’s threads as rows too. It’s off until you do. Orbit then asks T3 Code for **Read only** access, which you approve in your browser. A row names T3 Code as its app and shows Working, Needs you or Your turn. A thread that failed or was stopped shows as Your turn. The rows have no Open button yet.

### What Orbit reads from T3 Code

Read only access could read all your T3 Code conversations. Orbit asks only for the list of threads and for a signal when one needs an answer or got it. From these it uses each thread’s ID, its state, whether it waits for you, when it was created, and its agent and model. The list also carries titles, which Orbit drops without showing or keeping them. The rows stay in memory and are never saved.

The key is in this Mac’s keychain, and turning the switch off removes it. Orbit talks only to T3 Code on this Mac, and sends nothing unless T3 Code’s own process holds the address. Orbit isn’t made by T3.

## What Orbit can detect

Orbit matches exact local program names for Claude, Codex, Gemini, Cursor, Copilot, OpenCode, Antigravity, Rex, Grok, Aider, Amp and Goose. A matching process with a controlling terminal appears once unless another agent is its ancestor on that terminal. Separate tmux panes can have different terminals. If Orbit encounters an agent without a terminal before it reaches the owning app, it groups that agent’s terminal workers by provider as background activity. Spare workers and detached agents look alike, so the group has no timer, session count or Open app action. In the notch, every background group is one plain line. Without a terminal, Orbit groups matching processes by agent and owning app, outside session counts. Without either a terminal or an owner, nothing appears.

A helper with its own terminal or an unrelated program with the same name can look like a session. A nested session sharing its parent’s terminal can be missed. A detached tmux server or lost parent can leave the host unknown. Generic interpreters, embedded extensions, remote SSH or cloud sessions, and programs that start and exit between scans may be invisible. A working folder can change and need not be the project root.

The scan uses this user’s process metadata and local app identities. Some terminals start each shell through a process of another user, such as Terminal’s `login`, which runs as root. When an agent’s chain of parents leads to one, Orbit looks up that single process by its ID, up to four per agent, to find the app above it. It uses only that process’s parent and start time, and never lists it. When enabled, only the final working folder name reaches the display. Discovery reads no arguments, environment, prompts, replies, transcripts, logs or agent settings. Automatic sessions live in memory, including up to 100 ended entries. Manual watches have their own 100 slots. A manual watch can duplicate an automatic row, because a folder or a time doesn’t prove a match. Only a status file that [names the agent’s process](#read-only-status) does.

## Manual watches

Choose **Agents → …**, an assistant and the app it runs in. A timer only measures elapsed time. **Watch Status File** follows one JSON file without granting permission to send anything. This release has no way to connect a session that Orbit can reply to.

Missing data stays unavailable. A host app can be brought forward even if it cannot focus a specific session. Review permissions in the original app. Orbit does not install hooks, inspect transcripts, query accounts, type into terminals or grant permissions.

## Read-only status

Existing small status files and the [event hook](orbit-workspace.md#local-agent-events) still work. The full Agents page in the notch shows what the file reports. Orbit keeps no usage history and has no usage or limits page. An integration may replace the file atomically with a complete snapshot. An example using synthetic labels follows.

```json
{
  "state": "Watching",
  "progress": 25,
  "details": {
    "title": "Fixture validation",
    "project": "Demo",
    "model": "Local",
    "action": "Checking samples",
    "input": 120,
    "output": 80,
    "cache": 500,
    "context": 8000,
    "contextUsed": 420,
    "rate": 12.5,
    "plan": ["Prepare samples", "Check samples", "Compare totals", "Report"],
    "completed": 1
  }
}
```

Only `state` is required. Allowed values are `Watching`, `Needs attention`, `Stopped`, `Succeeded` and `Failed`. Only a reported success represents completion with success. Progress and quota remaining are distinct integer percentages. A stopped watch, lost signal or closed host does not establish success. Use one watch per source session. A new session needs a fresh file.

- Write at most 4 KiB to a regular file. Orbit observes changes and may coalesce rapid updates. Send cumulative values and the entire current plan. Omitted fields remove previous details.
- If anything in `details` is invalid, Orbit drops all of `details` and still uses `state` and `progress`. Any other fault makes the file unreadable: the last state and progress stay, and the watch is marked unavailable.
- `title`, `project`, `model`, `action`, `summary` and `period` are short display labels. Each has a 160-character limit. Only supply display-safe metadata, never prompts, replies, private paths, credentials, command arguments or transcripts. `plan` contains up to 24 labels, with `completed` denoting the length of its finished prefix.
- `turnStarted`, `periodStarted` and `resets` are Unix seconds. `period` describes the provider quota window. `remaining` is the provider's actual percentage left. Send a start and a later reset time when available. While `remaining` is current, it appears beside the closed notch if that watch is the first one running. Orbit drops it once `resets` has passed.
- `process` and `processStarted` name the agent’s own process: its ID, and when it started in whole Unix seconds. With both, and the same assistant chosen for the watch, Orbit shows one row instead of two. The file’s own requests and results come first; while it says `Watching`, the row shows the state Herdr reports. Orbit never saves that state. If the watch ends before the agent does, the agent gets its own row back.
- `input` and `output` are cumulative token counts for this watch. Both are needed for a total. `cache` is shown separately. `context` is the capacity, `contextUsed` the current occupancy, and `rate` a reported tokens-per-second value. `estimatedCostUSD` is accepted, so older files stay valid, but not shown. Omit unknown values.

## Local adapters

A client that already owns the counters can start `python3 -B scripts/orbit-agent-session.py PROVIDER NEW_FOLDER` with standard input piped from the client. Use a fresh, absolute, physical folder path under an existing private local parent. The helper creates the folder with mode 0700. It reads one UTF-8 JSON object per newline, up to 8192 bytes before normalization, and publishes only the current `status.json` with mode 0600. Select that file in Orbit. The client should stay connected for the duration of the session and end with an explicit terminal snapshot. Disconnect without one yields `Stopped`. The client owns removal of its status directory when no longer needed.

All modes accept the common `details` format above. An optional top-level `usage` object maps explicit counters into those fields. These names are the adapter input contract. No raw provider event, provider software or credential is required.

| PROVIDER | Input | Output | Cached |
| --- | --- | --- | --- |
| `claude` | `input_tokens` | `output_tokens` | `cache_read_input_tokens` |
| `codex` | `input_tokens` | `output_tokens` | `cached_input_tokens` |
| `gemini` | `promptTokenCount` | `candidatesTokenCount` | `cachedContentTokenCount` |
| `antigravity`, `copilot`, `cursor`, `other` | `input` | `output` | `cache` |

Do not repeat the same metric under `details` and `usage`. Unknown fields are rejected. The adapter receives metadata from the calling integration. It cannot discover running accounts or recover history. For example, a Codex-mode input line can be

```json
{"state":"Watching","details":{"action":"Validating fixtures"},"usage":{"input_tokens":80,"output_tokens":20}}
```

## Interactive client contract

Not offered in this release: no menu item connects a session. This describes the bridge for a later one.

A trusted parent may add `--interactive` with private pipes for both stdin and stdout. Keep the folder path short enough that the full `orbit.sock` path is under 104 UTF-8 bytes. Never redirect message output to a file, a terminal, a shell or a logger. The parent must handle JSON messages as data, validate its current session and turn again, and route only to its own supported client API.

1. Supply a stable UUID in `details.session` on every snapshot. Set `details.open` to true only when exact navigation is supported. For a normal conversation turn accepting free text, include a fresh UUID in `details.reply`. This UUID is a one-use capability for the current turn. Remove it as soon as the turn changes or is cancelled. Do not supply it for permission or decision requests. Never recycle IDs.
2. The user explicitly connects the session by choosing the bridge's `status.json`. Orbit checks the private directory, session and local endpoint. The ordinary file watcher remains read-only even if the same fields are present.
3. Only an explicit user action should call the contact API. The app re-reads the selected signal and checks the endpoint before queueing a datagram. The bridge cross-checks the current snapshot and forwards a newline-delimited object to its parent. `action` is `open` with `session`, or `reply` with `session`, the one-time `reply` UUID and `text`. The UUID strings use uppercase hex. A reply is limited to 1024 UTF-8 bytes and its encoded envelope to 2048 bytes. The bridge consumes the nonce before forwarding. A queued request does not prove that the host acted on it.
4. A bridge retires up to 4096 consumed or superseded reply IDs in one lifetime. Start a fresh session to reconnect. A terminal event, pause, unavailable status or mismatched session prevents new replies. Changes of activity, termination or loss of the selected app must leave permission decisions in the source.

## Verification with a build slot

Run `python3 -B scripts/orbit-agent-session.py --self-test` to check the mappings and admission rules with synthetic data. Run `AgentDashboardAppProbe` only through the reviewed guarded host. Also check the interactive boundary with a private synthetic parent and two distinct directories. Verify exact routing, empty and oversized rejection, nonce replay, session replacement, disconnection, pause, read-only selection and terminal events. Check no reply text appears in status files, saved defaults or logs. Do not connect a real client for the gate.
