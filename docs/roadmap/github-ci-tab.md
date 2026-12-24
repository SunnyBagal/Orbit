# GitHub + CI tab

**Planned, not started.** Build first. Shared rules, budgets and today's code: [README.md](README.md).

**Goal:** see which PRs my agents opened, whether CI passed and what needs me, without a browser. The point is the link from each PR to its agent, not another list of PRs.

## V1 (read-only)

A PR stands once, in the first section that fits:

| Section | Rule |
|---|---|
| Needs attention | rollup `FAILURE` or `ERROR`, review `CHANGES_REQUESTED`, or mergeable `CONFLICTING` |
| Running | rollup `PENDING` or `EXPECTED` |
| Ready to merge | not a draft, `MERGEABLE`, rollup `SUCCESS` or none, review `APPROVED` or none needed, `mergeStateStatus` not `BLOCKED` or `BEHIND` |
| Review requested | came from the review search |
| Waiting (closed, at the end) | everything else: drafts, green PRs that wait for a reviewer, mergeability still being calculated |

"Waiting" is an addition: without it such PRs fit none of the four requested sections and would vanish without a word.

- **Row:** repository, number, title, author, CI state, review state, updated time, and the agent's name when matched. A click opens the PR.
- **No checks** reads "No CI", never "Passed", also under Ready to merge. `UNKNOWN` reads "Still calculating", never "Conflict".
- **Expanding a failed PR** lists its failed checks. Each opens its details page, or the PR's checks page when it has none.
- **Closed notch:** a brief red pulse with a cross when CI starts failing, a quiet green check when it recovers. With Reduce Motion the mark stands still for 3 s. VoiceOver speaks both. A permission request always goes first, as it does for the finished card (`AgentDashboardRest.swift:273-276`).
- **Once** for each PR, head commit and state. Nothing on the first load, after a launch, or for a PR seen for the first time. The list of what was announced is in memory only.

**States:** loading, empty, `gh` missing, signed out, permission missing, offline (last data and its age), rate limited (with the time it ends).

**Later, not V1:** re-run failed jobs, merge from the notch, send a failure to its agent (with confirmation), GitLab, webhooks.

## Agent matching

The agent's Git remote and current branch must equal the PR's `headRepository.nameWithOwner` and `headRefName`. Without a sure match no agent is shown.

Facts:
- The scan reads the working folder with `PROC_PIDVNODEPATHINFO`, then keeps only its last part (`AgentDiscovery.swift:173-181`).
- Herdr's front process comes with its folder, cut the same way (`HerdrAdapter.swift:225-226`, `388`). Codex keeps the whole folder inside its adapter (`CodexAdapter.swift:476`). Claude Code's hook message carries whole folders only where it asks for permission (`ClaudeInput.swift:297-298`).
- Sources join by key or process, never by folder (`AgentStore.swift:3-5`). This feature must not change that.

Plan:
1. For a live agent with a process, read the whole folder at the moment of matching. It stays in memory and never enters `AgentSession`.
2. Walk up to `.git`. If it is a file, it is a worktree: follow `gitdir` and `commondir`.
3. Read `HEAD`, and the remotes and upstream from `config`. Never start `git`. Read again only when `HEAD` or `config` changed.
4. Compare the upstream branch when one is set, otherwise the local name.

No agent is shown when: `HEAD` is detached; the remote isn't plainly `github.com` (an SSH alias, `insteadOf`); the PR's `headRepository` is null; two agents stand on the same branch; the session has ended; or "Show project folder names" is off (`OrbitWorkspace.swift:294`).

**Folders macOS protects** (Desktop, Documents, Downloads, iCloud and other disks; the exact list is not checked): Orbit doesn't read there, so no agent is shown and no permission question appears.

**Limit to accept:** this proves that an agent stands on the PR's branch now, not that it opened the PR. The row should say "On this branch: ‹agent›". An agent that moved on or ended no longer matches.

## Accounts and searches

- A list of authors in Settings; default `SunnyBagal` and `sinister2099`, the account that opens the agents' PRs. `author:@me` alone would miss the second.
- One request with one aliased search for each author (`is:pr is:open archived:false author:X`) and one with `review-requested:@me`; results joined by PR `id`.
- **One token is enough.** Authors are only search words, so the token's account decides which repositories can be seen, and what `@me` means. Recommended: the token of the first account.
- A bot may keep its `gh` login in another `GH_CONFIG_DIR`; Orbit, started from Finder, wouldn't see that login. With one token it doesn't need to.

## Sign-in

**V1: `gh auth token --user <login>`.**
- Fact: `--user` and `--hostname` exist (`gh auth token --help`, version 2.102.0).
- Look for `/opt/homebrew/bin/gh`, then `/usr/local/bin/gh`. Never through a shell. Always pass `--hostname github.com`.
- Orbit isn't sandboxed, so nothing in its build blocks starting `gh`. Not checked: whether macOS shows a keychain question when Orbit starts it.
- The token stays in memory. Never logged, never on disk, never in an error text. Drop it on a 401, on sign-out and when the tab is switched off, and ask `gh` once more after a 401.

**Public release: a GitHub App with device flow** ([generating](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-a-user-access-token-for-a-github-app), [refreshing](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/refreshing-user-access-tokens)).
- Read-only Metadata, Pull requests, Checks and Commit statuses. No client secret in the app: device flow needs none, and neither does refreshing a token that came from it.
- `authorization_pending`: keep asking at `interval`. `slow_down`: 5 s longer each time. `expired_token` (15 minutes by default): offer a new code. `access_denied`: stop and say so.
- User tokens last 8 hours, refresh tokens 6 months. Save the new pair in the Keychain before using it, with one refresh at a time.
- Inference: such a token sees only repositories where the App is installed, so review requests elsewhere would be missing. Check before release and say it in the tab.
- Needs Developer ID signing first (ADR-0002).

**No fine-grained personal access tokens.** GitHub's [list of their permissions](https://docs.github.com/en/rest/authentication/permissions-required-for-fine-grained-personal-access-tokens) has "Commit statuses" and "Pull requests" but no "Checks".

## Data

Checked against [GitHub's public schema file](https://docs.github.com/public/fpt/schema.docs.graphql) on 24 December 2026:

| Field of `PullRequest` | Type | Note |
|---|---|---|
| `id`, `number`, `title`, `url`, `isDraft`, `updatedAt` | not null | |
| `author` | `Actor`, may be null | show "Unknown" |
| `repository.nameWithOwner` | not null | |
| `headRepository` | may be null | then no agent |
| `headRefName`, `headRefOid` | not null | the name stays when the branch is deleted |
| `mergeable` | `MERGEABLE`, `CONFLICTING`, `UNKNOWN` | |
| `mergeStateStatus` | enum | addition: tells `BLOCKED` and `BEHIND` |
| `reviewDecision` | may be null | null, `APPROVED`, `CHANGES_REQUESTED`, `REVIEW_REQUIRED` |
| `statusCheckRollup.state` | rollup may be null | `SUCCESS`, `FAILURE`, `ERROR`, `PENDING`, `EXPECTED` |

**One change from the request:** `PullRequest` has `statusCheckRollup` of its own ("for the PR's head ref"), so the detour through the last commit isn't needed. If it ever disagrees with `headRefOid`, fall back to the last commit.

- Individual checks (`statusCheckRollup.contexts`, first 50) only for a PR that is expanded or has just failed. `CheckRun`: `name`, `status`, `conclusion`, `detailsUrl` (may be null; `permalink` is not). `StatusContext`: `context`, `state`, `targetUrl` (may be null).
- Failed conclusions: `FAILURE`, `TIMED_OUT`, `STARTUP_FAILURE`, `ACTION_REQUIRED`, `CANCELLED`. An unknown new value shows by its name and never counts as passed.
- At most 30 PRs for each search. When `issueCount` is larger, say "30 of N". No avatars and no logs.

## Polling

- Every 60 s; every 20 s while the tab is open and shows a PR with pending checks; every 5 min after 60 s without input.
- On the clipboard check's wake, never a timer of its own. It pauses with it on lock and sleep. Offline comes from `NWPathMonitor` or a failed request.
- Refresh on wake, and when the tab opens with data older than 30 s. One request at a time; a second wish waits for the first.
- [Rate limits](https://docs.github.com/en/graphql/overview/rate-limits-and-query-limits-for-the-graphql-api): 5,000 points an hour for a user. By GitHub's formula this query costs the minimum of 1, so 20 s checks use about 180 an hour. Agents that use `gh` with the same account share those points.
- A used-up limit still answers with HTTP 200, `x-ratelimit-remaining: 0` and an error; a secondary limit answers 200 or 403. So read `errors` every time, then `retry-after`, then `x-ratelimit-reset`, otherwise wait a minute and double it, up to 15 minutes.
- `errors` beside `data` is a partial answer: keep the good part, mark the rest, and never raise an alert from it.

## PRs

All tests use made-up answers. No test talks to GitHub.

### 1. Client, sign-in and models
- **Files:** new `GitHubClient.swift`, `GitHubModels.swift`, `GitHubAuth.swift`; new `App/Tests/GitHubClientAppProbe.swift` with fixtures; an ADR for internet traffic and starting `gh`.
- **Done when:** fixtures become the right rows, sections and texts; every null in the table above has a case; no token appears in any log, error or description.
- **Tests:** both check types, null rollup, `UNKNOWN`, partial `errors`, 200 with an error, 401, 403, a cut body, a new enum value; a stand-in `gh` that is missing, signed out, slow or prints rubbish.
- **Risks:** `gh` may hang (5 s limit, off the main thread); a keychain question.

### 2. Polling, limits and changes
- **Files:** new `GitHubPoller.swift`, `GitHubChanges.swift`; one line at `OrbitApp.swift:561`.
- **Done when:** the times above hold on a made-up clock; never two requests at once; no alert on first load; one alert for each PR, commit and state; the closed budget holds.
- **Tests:** wake, lock, offline, tab opened at 29 and 31 s; `retry-after`, reset, doubling; failing, passing, failing again on the same and on a new commit; the cost probe.
- **Risks:** idle CPU has little room, so measure again on `main` when the work starts; the first use of `URLSession` adds memory.

### 3. Tab and its states
- **Files:** new `GitHubPage.swift`; `WorkspaceRecord.swift`, `WorkspaceNotch.swift`, `OrbitApp.swift`, `LibraryWindow.swift` for the case; the switch in `SettingsWindow.swift`.
- **Done when:** all sections and all seven states show; the tab is off by default; everything works by keyboard and VoiceOver; no state is told by colour alone.
- **Tests:** a look probe for each state at the widest and the narrowest size; 0, 1 and 90 PRs; very long titles; hidden characters in titles; only `https://github.com` PR links open, and details links only as `https`.
- **Risks:** titles and check names are text from strangers and must go through the same cleaning as agents' words (`AgentSession.swift:38-43`).

### 4. Agent matching
- **Files:** new `GitPlace.swift` (folder to remote and branch), `GitHubMatch.swift`; the folder reader in `AgentDiscovery.swift` split so that it can return the whole path.
- **Done when:** the right agent shows for a clone, a worktree and a fork; each case in the list above shows none; no file in a protected folder is opened.
- **Tests:** made-up repositories in a temporary folder for each case; branch names with slashes; a planted wrong match.
- **Risks:** a wrong name is worse than none; macOS permission questions.

### 5. Pulse and settings
- **Files:** new `GitHubPulse.swift`; `AgentDashboardRest.swift`; `SettingsWindow.swift` (authors, account, pulse on or off).
- **Done when:** the pulse shows once, waits for requests, never takes the keyboard, and the closed notch is asleep again afterwards.
- **Tests:** the closed-notch probe with a request, a finished card and a pulse at once; Reduce Motion; an author added and removed; the wake count at rest.
- **Risks:** the closed notch already carries several badges; this one must not cover them.

## Open questions

1. **Add a "Waiting" section for PRs that fit none of the four?** Recommended: yes, closed by default.
2. **Is "On this branch" enough, or must it be "Opened by"?** Recommended: "On this branch". GitHub only knows the account, so nothing proves which agent opened a PR.
3. **Two agents on one branch?** Recommended: show none.
4. **Is a green PR without a required review "Ready to merge"?** Recommended: yes, with its real words, such as "No review".
5. **May Orbit read `.git` in Documents or Desktop?** Recommended: no in V1.
6. **Which account's token?** Recommended: `SunnyBagal`, for all searches.
