# Services tab

**Planned, not started.** Build second. Shared rules, budgets and today's code: [README.md](README.md).

**Goal:** see everything that runs locally, and stop what I don't need.

Three sections: Dev servers, Containers, Databases. Lists refresh about every 3 s while the page shows, and never otherwise.

**States:** loading, nothing running, engine off, engine not installed, permission denied, partial data (what is missing is named).

## A. Dev servers

- TCP ports in the `LISTEN` state that belong to my user: port, process, project folder, PID, uptime. A click opens `http://localhost:<port>`.
- One row for each process and port, so IPv4 and IPv6 become one. A port bound to all interfaces says "Visible on network".
- The agent's name shows if the port's process descends from the agent's process, checked by PID **and** start time. Otherwise only if exactly one agent works in the same project folder. Never a guess.
- A process whose parent has gone belongs to nobody (its parent is then `launchd`), so only the folder rule can still name an agent.

### libproc or lsof

Measured once with a small C program on a working Mac (macOS 27.3, load about 8, not quiet), reading this user's 528 processes:

| | CPU for one reading | Time for one reading | Found |
|---|---|---|---|
| libproc, mean of 50 | 1.4 ms | 1.5 ms | 23 listening sockets, 20 pairs of process and port |
| `lsof` with `-u` for this user, median of 20 | 32 ms | 34 ms | the same counts |

Every 3 s that is about 0.05 % CPU against 1.1 %, before Orbit does anything with the result. Only the counts were compared, not each socket.

**Recommendation: libproc.**

| | libproc | `lsof -nP -iTCP -sTCP:LISTEN` |
|---|---|---|
| In Orbit today | yes: `T3CodeSocket.swift:34-80` lists this user's processes and reads their listening sockets | no; Orbit starts no child process |
| Gives start time, parent, folder | from the same library (`AgentDiscovery.swift:100-119`, `173-181`) | needs more calls |
| Reliability | typed structs; a process that ends midway is one failed call | text to take apart; a process of its own that can hang |
| Sandbox | doesn't matter today, Orbit has none. Not checked for a sandboxed build | the same |

The calls are in the public SDK headers (`libproc.h`, `sys/proc_info.h`), but Apple gives no promise of stability there. A struct of an unexpected size must read as "can't tell", as `T3CodeSocket.swift:45` does.

### What it shares with the Agents page

The code, not the sweep. `AgentSnapshot.read` already reads this user's whole process table (`AgentDiscovery.swift:125-149`), then keeps only the agents; it runs every 5, 10 or 30 s (`AgentDiscovery.swift:221-223`), also while the notch is closed. PR 6 splits out one table reader and one listener reader. Agents, T3 Code and Services all use them; each keeps its own pace. The listener part must never run in the background sweep.

## B. Containers (Docker and OrbStack)

- Running containers: name, image, status and health, published ports, uptime, CPU, memory. Grouped by the label [`com.docker.compose.project`](https://github.com/docker/compose/blob/main/pkg/api/labels.go).
- One small client for the Docker Engine API over the local Unix socket.

**Finding engines**
1. Docker contexts: `meta.json` files below [`~/.docker/contexts/`](https://docs.docker.com/engine/manage-resources/contexts/). Only `unix://` endpoints count; any other context is ignored and never contacted.
2. `~/.orbstack/run/docker.sock`, `~/.docker/run/docker.sock`, `/var/run/docker.sock`.
3. Resolve links and drop doubles. Docker Desktop makes the last one [a link to its own socket](https://docs.docker.com/desktop/setup/install/mac-permission-requirements/), and [OrbStack can make it too](https://docs.orbstack.dev/docker/).
4. Label each engine by where its real socket lives; "Docker engine" when that says nothing.

**Never start an engine to check it.** Fact: on a Mac with both apps installed and both off, none of the three sockets existed. So no socket and the app installed means "Not running"; no app means "Not installed". Orbit never runs `docker` or `orb`. Not checked: whether connecting to a socket that was left behind can start an engine.

**The only calls allowed** (one enum; no code can build another path):

| Call | For |
|---|---|
| `GET /_ping` | the engine answers, and its newest API version |
| `GET /containers/json` | the list |
| `GET /containers/{id}/stats?stream=false&one-shot=true` | CPU and memory, visible rows only |
| `GET /containers/{id}/json` | only before a Stop or Restart: the restart policy and the state |
| `POST /containers/{id}/stop`, `POST /containers/{id}/restart` | the two actions |

Facts from the [API description, v1.52](https://docs.docker.com/reference/api/engine/version/v1.52.yaml) and the [version table](https://docs.docker.com/reference/api/engine/):
- `Health` is in the list only from v1.52. Before that, health is at most part of the text in `Status`.
- Current engines accept versions from 1.40 on. Use the lower of the engine's newest and the newest one tested.
- One-shot stats have no earlier sample to compare with, so CPU comes from two of Orbit's own readings; the first shows "–".
- Used memory is `usage` minus `inactive_file` on cgroup v2, minus `cache` on v1.
- The inspect answer also holds the container's environment, which can contain passwords. Decode only the needed fields and let the rest go unread. Never log an answer.

`URLSession` has no public way to use a Unix socket (**inference**), so this needs a small HTTP/1.1 reader with chunked bodies, a size limit and a time limit, on the kind of socket `HerdrAdapter.swift:640-657` opens.

**OrbStack's Linux machines: not in V1.** `orb list --format json` exists (`orb list --help`), but OrbStack's pages say nothing about its fields staying the same, and it wasn't run because it might start OrbStack.

## C. Databases

- Postgres, MySQL or MariaDB, MongoDB and Redis, native or in a container: engine, version, port, source, memory, uptime.
- Told by process name (`postgres`, `mysqld`, `mariadbd`, `mongod`, `redis-server`) or image name, **and** a listening or published port. Never by port alone. Not checked against real installs of each.
- Never connect, read data or ask for credentials. The version comes from the image tag or a Homebrew path such as `postgresql@16`; otherwise the row has none.
- Memory of a native database is the sum of its process and that process's children.

**Each service once.** A database container stands under Databases with a "container" badge and nowhere else. A published port belongs to its container, never to the engine's helper process that holds it on the Mac: match by port and address against the containers' `Ports`, then drop the helper's row.

## Stopping things

**No Stop button** for system processes, other users' processes, Docker's or OrbStack's helpers, or Orbit and its own helpers. Never `sudo`.

**Dev servers**
1. Ask inside the row, with the process and the port.
2. Just before the signal, check PID, start time, owner and port again. Any difference: nothing is sent, and the row says why. A tiny gap stays between check and signal; macOS has no public call that closes it (**inference**).
3. `SIGTERM`, then wait about 3 s.
4. Still there: offer "Force kill" as a new, separate press, with the same checks. Never by itself.
5. Say "Stopped" only when the process has gone **and** the port is free. If another process now holds the port, say "Started again by ‹parent›" when the parent is known, or else "Something started it again".

**Containers**
- Through the Engine API only, with confirmation.
- **Correction 1:** a restart policy doesn't bring back a container that was stopped by hand, [until the engine restarts](https://docs.docker.com/engine/containers/start-containers-automatically/). For `always`: "Comes back when Docker restarts." `unless-stopped` stays stopped, and `on-failure` needs no note.
- **Correction 2:** the engine's own stop kills the container after a waiting time (`t`, "seconds to wait before killing"). The API has no gentle stop alone. The question must say it: "Docker asks it to stop, then forces it."

**Databases**
- A stronger question: open connections drop and running work may be lost.
- Homebrew services: no Stop button. Show `brew services stop ‹name›` with Copy. It stops the service and [takes it out of login](https://docs.brew.sh/Manpage); `--keep` leaves it registered. Killing the process instead can make `launchd` start it again.
- Recognise them by the program's path below Homebrew's folder and `launchd` as parent.

## PRs

No test touches a real engine, database or process that it didn't start itself.

### 6. Shared process and port discovery
- **Files:** new `ProcessTable.swift`, `PortListeners.swift`; `AgentDiscovery.swift` and `T3CodeSocket.swift` use them.
- **Done when:** agents and T3 Code behave exactly as before (their probes stay green, unedited); IPv4 and IPv6 merge; "Visible on network" is right; the closed cost of the agent sweep hasn't grown.
- **Tests:** listeners the probe opens itself on 127.0.0.1, ::1, 0.0.0.0 and ::; a process that ends midway; a full list of files; comparison with `lsof` by count.
- **Risks:** `T3CodeSocket` guards a sign-in, so its strict rule must not loosen.

### 7. Dev servers page
- **Files:** new `ServicesPage.swift`, `ServicesSampler.swift`; the tab's registration (see README); the switch.
- **Done when:** the rows, states and agent names above show; sampling ends when the page goes; the budget holds.
- **Tests:** 0, 1 and 60 ports; an agent's child, an orphan, two agents in one folder; the cost probe, with zero calls while closed.
- **Risks:** folder names are private: Privacy mode hides them.

### 8. Safe stop
- **Files:** new `ServiceStop.swift`; the row's question in `ServicesPage.swift`.
- **Done when:** every step above holds and "Force kill" can't be reached without a first attempt.
- **Tests:** helpers the probe starts: one that obeys, one that ignores `SIGTERM`, one that a parent restarts; a reused PID and a changed port (made up); each kind that must have no button. Each check removed once must make a test fail.
- **Risks:** the only destructive part of the plan. It needs its own review.

### 9. Containers
- **Files:** new `DockerSocket.swift`, `DockerClient.swift`, `ContainerRows.swift`.
- **Done when:** both engines show side by side, doubles are gone, stats run for visible rows only, and no call outside the table can be made.
- **Tests:** a fake engine on a socket in a temporary folder: old and new API versions, chunked, cut, huge and slow answers, permission denied, a link to the same socket, a remote context that must never be contacted; environment text that must appear nowhere.
- **Risks:** the socket gives full power over the engine, so the allowed list is the safety. A real engine needs one check by hand, when the owner agrees.

### 10. Databases and "once only"
- **Files:** new `DatabaseKind.swift`, `ServiceMerge.swift`.
- **Done when:** each engine is recognised native and in a container, each service stands once, and Homebrew services show the command in place of a button.
- **Tests:** made-up tables: a web server on 5432, a database on an unusual port, a custom image name, a helper that holds a container's port.
- **Risks:** a custom image without the engine's name stays under Containers. That is right: never guess.

## Open questions

1. **How long may a container take to stop?** Recommended: leave out `t`, so the container's own setting counts.
2. **Show OrbStack's machines?** Recommended: not in V1; look again with OrbStack running and its maker's word on the format.
3. **Stop all containers of a Compose project at once?** Recommended: not in V1.
4. **A dev server started by an agent: warn before stopping?** Recommended: yes, name the agent in the question.
5. **Open every port as `http`?** Recommended: yes, but no link for databases.
