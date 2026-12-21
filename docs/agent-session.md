# Agent sessions in Orbit

Choose **Agents → New session**, an assistant and the app it runs in. A timer only measures elapsed time. **Watch Status File** follows one JSON file without granting permission to send anything. **Connect Interactive Session** explicitly enables a trusted local client to receive actions for one session. Only use that last option for an integration you trust.

Missing data stays unavailable. A host app can be brought forward even if it cannot focus a specific session. An interactive client must advertise exact session opening separately. Review permissions in the original app. Orbit does not install hooks, inspect transcripts, query accounts, type into terminals or grant permissions.

## Read-only status

Existing small status files and the [event hook](orbit-workspace.md#local-agent-events) still work. An integration may replace the file atomically with a complete snapshot. An example using synthetic labels follows.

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
- `title`, `project`, `model`, `action`, `summary` and `period` are short display labels. Each has a 160-character limit. Only supply display-safe metadata, never prompts, replies, private paths, credentials, command arguments or transcripts. `plan` contains up to 24 labels, with `completed` denoting the length of its finished prefix.
- `turnStarted`, `periodStarted` and `resets` are Unix seconds. `period` describes the provider quota window. `remaining` is the provider's actual percentage left. Send a start and a later reset time when available. A projected pace is an estimate. The helper never resets a quota.
- `input` and `output` are cumulative token counts for this watch. Both are needed for a total. `cache` is shown separately. `context` is the capacity, `contextUsed` the current occupancy, and `rate` a reported tokens-per-second value. `estimatedCostUSD` is a cumulative provider estimate in US dollars. Omit unknown values, including cost. Orbit has no fallback price list.

## What the charts measure

The ledger lives in memory. It attributes the first observed total to the time it was first seen. Later it counts only increases above that watch's highest total, independently for tokens and estimated cost. A counter reset needs a new watch. Duplicate snapshots contribute nothing. Two separately created watches count separately. This is observed usage, not an account statement or a reconstruction of activity before connecting.

The day, week, month and year views use 24 hours, 7 days, 30 days and 12 calendar months respectively, including the current bucket. A prior period is available only where observations exist. Each metric retains at most 48 hourly, 60 daily and 24 monthly buckets per watch. Clearing a finished entry removes its samples. Relaunch clears telemetry while preserving the existing basic watch record. Orbit never adds rich metadata, client paths or messages to that record.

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

A trusted parent may add `--interactive` with private pipes for both stdin and stdout. Keep the folder path short enough that the full `orbit.sock` path is under 104 UTF-8 bytes. Never redirect message output to a file, a terminal, a shell or a logger. The parent must handle JSON messages as data, validate its current session and turn again, and route only to its own supported client API.

1. Supply a stable UUID in `details.session` on every snapshot. Set `details.open` to true only when exact navigation is supported. For a normal conversation turn accepting free text, include a fresh UUID in `details.reply`. This UUID is a one-use capability for the current turn. Remove it as soon as the turn changes or is cancelled. Do not supply it for permission or decision requests. Never recycle IDs.
2. The user explicitly selects **Connect Interactive Session** and the bridge's `status.json`. Orbit checks the private directory, session and local endpoint. The ordinary file watcher remains read-only even if the same fields are present.
3. Only an explicit user action should call the contact API. The app re-reads the selected signal and checks the endpoint before queueing a datagram. The bridge cross-checks the current snapshot and forwards a newline-delimited object to its parent. `action` is `open` with `session`, or `reply` with `session`, the one-time `reply` UUID and `text`. The UUID strings use uppercase hex. A reply is limited to 1024 UTF-8 bytes and its encoded envelope to 2048 bytes. The bridge consumes the nonce before forwarding. A queued request does not prove that the host acted on it.
4. A bridge retires up to 4096 consumed or superseded reply IDs in one lifetime. Start a fresh session to reconnect. A terminal event, pause, unavailable status or mismatched session prevents new replies. Changes of activity, termination or loss of the selected app must leave permission decisions in the source.

## Verification with a build slot

Run `python3 -B scripts/orbit-agent-session.py --self-test` to check the mappings and admission rules with synthetic data. Run `AgentDashboardAppProbe` only through the reviewed guarded host. Also check the interactive boundary with a private synthetic parent and two distinct directories. Verify exact routing, empty and oversized rejection, nonce replay, session replacement, disconnection, pause, read-only selection and terminal events. Check no reply text appears in status files, saved defaults or logs. Do not connect a real client for the gate.
