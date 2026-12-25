# Agent sessions in Soltro

Start a supported agent in a terminal and it shows up by itself, with nothing to set up. While one runs, the closed notch shows its badge and how many run. Open **Agents** in the notch or **Library → Agents** for the list. Each session shows its title, what it does now, a state, and how long its turn or that state has lasted. Those that need you come first, then those at work, then those whose turn is over. **Open app** brings the owning app forward when Soltro can identify it. Elapsed time starts at process launch and includes idle time. Soltro cannot pause or stop a session it detected. **Ended** means the agent stopped appearing as a terminal session. If its process ended while the screen was locked, the row still has the time it ended. When nobody saw the end, its time has a ~ in front. Only an explicit report can establish an outcome.

In **Settings → General → Agents**, two switches start on. Turn off **Show project folder names** to skip working directory lookups and clear the names already displayed, including those from Herdr. Turn off **Show running agents automatically** to stop discovery, close the connections to Herdr and T3 Code and clear the rows. Manual timers and connected watches remain.

## States

| State | Meaning |
| --- | --- |
| Running | The agent runs and nobody reports more. It may be working, waiting or idle. Soltro never guesses. |
| Working | It is on your task. |
| Needs you | It asks for something, or it reports an error. The closed notch counts it until the state changes. |
| Your turn | Its turn is over and it waits for your next message. |
| Ended | Its process is gone. |

Working, Needs you and Your turn come only from a program that knows. Today those are Herdr, T3 Code, and Claude Code and Codex themselves once you connect them.

## Agents in Herdr

If Herdr runs on this Mac, its agents show their state here with nothing to set up, and the row names Herdr as the app. **Open pane** brings Herdr forward on that agent’s own pane. If Herdr can’t show the pane, Soltro brings Herdr forward as it is and says so. If Herdr has no window, Soltro says that. When Herdr quits or stops answering a new connection, its agents go back to Running until it speaks again. **Likely** in front of a state means that Herdr didn’t say since when.

### What Soltro reads from Herdr

Soltro listens on Herdr’s own local socket, for this user only, and never starts Herdr. For each terminal it uses the terminal’s address, the process ID of its program and of the one in front, the agent’s name, the agent’s state and since when, when the terminal finished, and the last part of the working folder if folder names are on. Terminals on other machines are skipped.

It also uses the words the agent gives Herdr for a person to read: the pane’s name, the session’s title, the agent’s newest line about what it does, whether it asks for permission, a question or a sign-in, its progress in percent, and the state and title of the background jobs it started. Soltro cuts each text to one line of at most 120 characters, takes out control characters and those that change the direction of text, keeps only the newest in memory, and never saves or logs them. **Privacy mode** hides them on every page, in tooltips and from VoiceOver.

A row’s title is the session’s own title, else the pane’s name, else the folder. When several rows would show the same bare folder, each adds its Herdr address, such as `Orbit · t7`. The second line is what the agent does now. Once its turn is over it’s the last thing it did, or how many of its jobs still run.

**Times.** Soltro never shows how long a process has run, because people clear a session and start another in the same pane. *Turn*, *Asked* and *Finished* count from the moment Herdr says the state began, or the turn’s start that Claude Code gives. *Session* appears only when the agent itself told Soltro when this session began; for Claude Code that is its SessionStart event, and `/clear` starts it again. When nobody knows a time, its place stays empty.

Herdr’s messages also carry window titles and command arguments. Soltro drops those without decoding, showing or keeping them. Everything else stays in memory and is never saved. Soltro sends only the request to listen, which pane to show when you press Open pane, and a reply when you press Send.

Herdr’s agent and the one Soltro found are the same session when the process ID and its start time match. Soltro finds Herdr only at its usual place, not on a custom socket.

### What Soltro sends to Herdr

A reply goes out only when you press Send: one text, to one agent, once. Soltro never queues it, repeats it, sends it later, logs it or saves it.

First Soltro asks Herdr about that one terminal. It sends nothing unless the same process, with the same start time, is still in front, its turn is over and it hasn’t had another turn since. It sends nothing to an agent that is working, reports an error or asks for something, or whose helper does. Then it sends Herdr the terminal’s address and your text. If the agent says `idle`, Soltro adds the condition that it still does. Just before it types, Herdr checks that condition and refuses any agent that is asking something. Soltro never tells it to type anyway. Then Herdr pastes the text and presses Return. If Herdr is still holding the text after ten seconds, for example because someone is typing in that pane, Soltro hangs up and Herdr drops it. Soltro then says that it doesn’t know whether the text went in.

- **A question can open while Herdr types.** Herdr presses Return about 0.2 seconds after the paste, without looking again. If a permission question opens in that moment, the Return can answer it. Herdr has no setting that prevents this. An agent that waits for you rarely asks something by itself, but a task it left in the background could cause it.
- **An agent that says `done` has one check less.** `done` is the other word for a finished turn, and Herdr can’t make it a condition. Soltro doesn’t send if one of that agent’s helpers is still working. If the agent itself starts working again just before Herdr types, it gets your text while it works.
- **Only Claude Code, for now.** Real Claude Code ignored a Return for about 0.175 seconds after a question opened, which leaves little room for the case above: none of 76 texts sent right around such a question answered it. That was tried with 2.1.355 and 2.1.356. Nobody has tried it with Codex or the other agents, so Soltro refuses to send them a reply.
- **No commands.** Claude Code runs a text that starts with `/` or `!` instead of reading it, and ends the session at `exit`, `quit`, `:q`, `:q!`, `:wq` or `:wq!` alone. Soltro refuses such a reply. Type it in the terminal.
- **Nothing that would stay unsent.** Claude Code keeps a text in its input line when it ends with `\`, or when a character that can't be seen stands before a command. The next text would join it. Soltro refuses a reply that ends with `\` or starts with any character that can't be seen. A word such as `:bug` at the end opens a menu of emoji, and the Return would only pick from it. So Soltro puts one space behind every reply, which closes the menu and which Claude Code takes off again.
- **Text only.** A reply has at most 4,000 characters. Soltro refuses control characters, including tabs, and characters that change the reading direction. Line breaks go in as part of the text, not as separate Return presses, as long as the agent accepts pasted text the usual way.

## Threads in T3 Code

Turn on **Show T3 Code threads** in **Settings → General → Agents** to see T3 Code’s threads as rows too. It’s off until you do. Soltro then asks T3 Code for **Read only** access, which you approve in your browser. A row names T3 Code as its app and shows Working, Needs you or Your turn. A thread that failed or was stopped shows as Your turn.

**Open thread** brings T3 Code’s app forward on that thread. The app must be open already: Soltro never starts it. If it isn’t open, or macOS doesn’t pass the link on, Soltro says so. Soltro can’t see what T3 Code does with the link. In T3 Code 0.1.17 a thread that is gone leads to its start page, and a thread from an environment the app isn’t connected to shows “Thread unavailable”.

### What Soltro reads from T3 Code

Read only access could read all your T3 Code conversations. Soltro asks only for the list of threads and for a signal when one needs an answer or got it. From these it uses each thread’s ID, its state, whether it waits for you, when it was created, and its agent and model. The list also carries titles, which Soltro drops without showing or keeping them. The rows stay in memory and are never saved.

The key is in this Mac’s keychain, and turning the switch off removes it. Soltro talks only to T3 Code on this Mac, and sends nothing unless T3 Code’s own process holds the address. Soltro isn’t made by T3.

### What Soltro sends to T3 Code

**Open thread** sends T3 Code’s server nothing. Soltro gives the link `t3code://threads/<environment>/<thread>` to the running app with the bundle ID `com.t3tools.t3code`, never to another app that claims such links. Only IDs in a form that T3 Code itself makes go into it. For any other, Soltro brings T3 Code forward as it is and says that it couldn’t open the thread. Soltro can’t allow, deny or answer anything in T3 Code.

## Claude Code, connected

Without this, Soltro sees only that Claude Code runs. **Connect** adds a small helper of Soltro's to the `settings.json` of one Claude Code folder. Soltro shows the exact change first, writes it only after you agree, and keeps the file as it was beside it, as `settings.json.before-orbit`. If a file with that name is there already, it stays, and the copy gets a number. Only your account can open the copy. The changed `settings.json` holds a secret word for the telemetry, so other accounts can't open that either from then on. If Soltro adds no telemetry, the file's rights stay as they were. Your other hooks and your status line stay in place and keep working.

**Disconnect** gives the file back byte for byte if nobody has changed it since. Otherwise it takes out Soltro's own lines and nothing else. The copy stays; delete it when you like. If there was no file before, an empty one (`{}`) is left. When two connected folders use one linked file, disconnecting one disconnects both, and Soltro says so first. Soltro leaves a file alone if it isn't valid JSON, if it's read-only, or if it changed after you saw the change.

**Disconnect before you delete Soltro.** Your status line runs inside Soltro's helper, so without Soltro it would be gone until you take Soltro's lines out of `settings.json`. Permission questions in the terminal work either way.
 A session that is already open may need a restart before all of it counts.

### What Soltro gets

| Fact | Where it comes from |
| --- | --- |
| State | Claude Code's hooks: a session starts, you send a prompt, a tool starts or ends, a turn ends, a session ends. |
| Title | The session's own name. Without one, the folder's name. |
| Action | The current tool in short words, such as "Run npm test" or "Edit PaymentStep.tsx". Files by name only, without their folder. |
| Commands | The whole shell commands of the main session: those that run, up to 8, and the last 3 that ended, with ok or failed, and how long each ran. The wait for your answer doesn’t count. If you answered in the terminal, a running one has no time. Long ones are cut and marked. |
| Model, context, limits | Claude Code's hooks and status line. The context is what it holds now, not a total. Limits are only what Claude Code reports. |
| Tokens and rate | Claude Code's own telemetry, one report per request, sent to Soltro on this Mac. |

Input is what the model read new, including what it wrote to its cache. Cache is what it read from there. Tokens are counted from when Soltro first hears of a session, and only while Soltro runs and the screen isn't locked, so they can be less than the session's whole. The rate is the session's last request: its output over the whole time that request took.

The helper passes each event on and ends. Claude Code doesn't wait for it, except for a permission request and for a moment when a session ends. If Soltro isn't running, nothing waits. Ordinary events never wake Soltro: it reads them on the clipboard check it makes anyway.

### Permission requests

When Claude Code asks for permission in its main session, and a person can answer in its terminal, Soltro can show the request with **Deny** and **Allow**. A run that nobody can answer, such as `claude -p` or the Agent SDK, never waits for Soltro: the helper ends at once. Soltro says **Sent**, not approved, because only Claude Code knows what it did with the answer. The question also stays in the terminal. Answer in one place: a key pressed there just after Soltro's answer can reach the next question. If Soltro is slow, closed or gone, it gives no answer, and the terminal's question works as always.

**Always** appears only when Claude Code itself suggests exactly one rule for a named command or file. Soltro shows that rule and exactly how far it reaches, and sends back that rule only. A rule for the project counts in the whole Git repository, with every folder and worktree of it. Without Git it counts for sessions started in that folder. When Soltro can't tell, as in a Git submodule, there is no Always.

An edit's card names the file, not what changes in it. A command that Claude Code would leave running says *Runs in the background.* **Where it lands** and **What a card shows** below hold for Claude Code and Codex alike.

Some requests can only be opened, not answered:

- one from a subagent, or two open at once in one session
- a question or a plan
- a command that is very long or cut, has characters that [could mislead](#what-a-card-shows), or has a value Soltro doesn't know
- a command that runs, or an edit that lands, [outside the project](#where-it-lands)
- anything while the screen is locked
- a version of Claude Code that Soltro's late answers weren't tested with. The card says so. The list ships with the app, today 2.1.355, 2.1.356, 2.1.357 and 2.1.358. Soltro reads the version from the part of the running program that Anthropic signed, so another program can't pass for Claude Code. An install through npm runs in Node and has no such part.

A request leaves Soltro when it's answered, when Claude Code stops waiting, on the session's next event and when Soltro quits.

### Where it lands

A link in a project can lead anywhere, and an agent asks about the name, not about the place. Soltro follows every link and compares the real place with the real project folder. If that's another place inside the project, the card names it. If it's outside, the card says so with the real place, and there is no Allow. A disk that is mounted inside the project counts as another place too: the card says so, and there is no Allow. The same goes when Soltro can't tell: `..` in a path, a circle of links, a folder without rights, a disk that isn't in this Mac. Soltro looks again when you press Allow and sends nothing if the place has changed, or if the project's own folder is another one than when the request came. In the moment after that, the agent itself decides, as it does in the terminal. For a command Soltro knows only the folder it starts in, not what the command does from there.

### What a card shows

A command has to read like what runs. A character that could be taken for another one stands there as its number, such as `⟨U+202E⟩`, and a long gap as its size, such as `⟨47 spaces⟩`. Then there is no Allow. The rule:

- Hidden characters, and letters from right to left, which turn the words around them around: always marked. That includes Arabic and Hebrew file names.
- One word mixes no alphabets. In a word that mixes Latin letters with Cyrillic, Greek or Armenian ones, the others are marked. So is a Cyrillic, Greek or Armenian word whose letters all look Latin. Chinese, Japanese and Korean may stand beside Latin letters.
- Full-width and mathematical letters, and marks that strike a letter through or don't belong to it: marked.
- Any other sign from outside ASCII is marked unless Soltro knows it can be read and can't be taken for one of the shell's. Emoji and a short list, such as `€`, `→`, `✓` and `、`, stay. Quotes, strokes, dots and dashes don't, and neither do spaces that aren't the plain one.
- Two or more upright strokes side by side, such as `丨丨`, and two or more level ones at the start of a word, such as `ーー`: marked, because they look like `||` and `--`.
- Characters that no font of the system has, mostly rare Han from U+20000 on: marked. They would all show as the same box.
- More than 16 spaces inside a line, 40 in front of one, or more than one empty line: shown as their size.

Accents, emoji, and names such as `会議メモ.txt`, `отчёт.txt` or `हिन्दी.txt` stay as they are. Some ordinary commands lose their Allow by this: those with curly quotes, a no-break space, or the narrow one (U+202F) that macOS puts into the names of screenshots. Answer them in the terminal.

The words of the card itself are Soltro's. The names of files and folders, rules, and what the agent gives as its reason stand in quotes there, such as *Runs in “src”* or *Claude says: “Builds it”*. Nothing in them can end those quotes: in a name a quote or a line break shows as its number, and then there is no Allow. In a reason, quotes become single ones. A rule with a double quote in it has no Always.

The card and the grown notch name the agent as its row on the Agents page does, with a title in quotes, so you know which of two panes in one folder asks. Privacy mode leaves that out.

**Allow** stands only where you can read everything that comes with a request. The grown notch shows a note of up to two lines whole, under the command. When the command or the note is longer, or Privacy mode covers them, it offers **View** and **Deny**, and **Allow** is on the card. If a note is too long even for the card, the card offers **Deny** and **Open**.

### When a new version comes

Soltro's answers to a new Claude Code version stay off until these were tried with it, in a made-up home:

1. `CLAUDE_CODE_SESSION_ATTENDED` is `1` in a hook of a session at a terminal, and isn't in `claude -p`, `claude -p` started in a terminal, and the Agent SDK. This word isn't documented. It was found by trying. If it goes, no session asks Soltro.
2. An answer that comes late, twice or after the terminal's own does no harm.
3. A rule for the project reaches the folders that the card names.
4. The running program has the signature and the version Soltro expects.

One command tries all of this, and the same for Codex as far as it applies:

```
scripts/try_agent_version.py
```

It says which installed versions Soltro doesn't know and tries each. When Soltro knows them all, it says nothing. `--check` only says which they are. `--again claude` or `--again codex` tries the installed ones once more.

A trial starts the real program in a throwaway folder, with a home and a configuration of its own and a pretend model on this Mac. So it needs no sign-in, reads nothing of yours, and the agents' own downloads and app registrations are switched off. The model asks for one harmless command. Soltro's own adapter, store and helper answer it: right, for no request, for another session, twice, and after Yes or No in the terminal, also so soon after Yes that Soltro may still pass it on. The build has a list with the tried version alone, so an Allow also proves that Soltro reads that version from the program.

The script writes a short record without paths or names to `~/Projects/orbit-work/agent-versions` and prints the line for the list. It never changes the list. One case that went wrong or didn't finish is enough for no line.

It doesn't try edits, subagents, how the terminal looks, or the check of Soltro's signature between the app and its helper. In a trial of Codex, a second client of its server gives the terminal's answers.

### What stays private

The helper gets all that Claude Code gives a hook. It steps over your prompts, Claude's replies and the contents of files without decoding them, and passes on only the facts above. The telemetry also holds your account's email and IDs, which Soltro skips. Of a shell command it passes on the text and whether it worked, never what it printed. Commands go when the session ends or is cleared, and when Soltro disconnects. Titles, commands and file names stay in memory: never in Soltro's saved record, a log, a file or a notification. Soltro saves only the number of tokens for each day and agent, and for each hour, for 30 days, in `usage.json` and `usage-hours.json` in `~/Library/Application Support/com.sunnybagal.orbit.agents`. Its settings also hold the paths of the folders you connected, where the copy of each `settings.json` is, a checksum of both files, and the port and the secret word that telemetry comes with.

Both sides check each other's code signature before a request is shown or answered. Another program of yours could still leave a false note about a state, but no note can answer a request. It could also start Soltro's helper itself and put a made-up question in Soltro. Its answer goes back to that program only, so nothing runs that it couldn't run anyway. Without Claude Code's signature the question has no buttons. From a command that Claude Code itself runs, it can have buttons, and the answer still goes to that command only. While Soltro isn't running, another program on this Mac could take its port and get the telemetry. That holds your account's email and IDs and the names of tools, but no prompts or replies unless you turned those on in Claude Code yourself.

A session that is already open when you connect its folder takes up the hooks and the status line at once, so its row, its commands and its requests work without a restart. Claude Code reads its telemetry settings only when it starts, so that session's tokens stay "not available" until you quit it and start it again, for example with `claude --continue`. `/clear` isn't enough.

If one of your own hooks answers `ask`, the question reaches Soltro like any other, also in auto mode, and you can answer it in Soltro or in the terminal. Claude Code suggests no rule for it, so there is no Always.

If a `settings.json` already sends telemetry somewhere, Soltro leaves that alone and shows no tokens. It can't see telemetry you set up in your shell, whose logs would then come to Soltro instead.

## Codex, connected

Codex runs one server for each Codex folder (`CODEX_HOME`), and its terminal sessions share it. Once you switch a folder on, Soltro connects to that server and listens. It's off until you do. Soltro changes no setting, file or hook of Codex, and never starts, stops, updates or restarts the server. A session started with `--no-daemon` is outside the server: Soltro then knows only what the scan or a host such as Herdr says, and can't answer for it. To answer a session from Soltro, start it without `--no-daemon`.

Herdr's own guide says Codex must run with `--no-daemon`, "or its commands execute outside hc" (0.1.23). Without it, the server runs the commands and not the terminal in Herdr. So they aren't part of that Herdr terminal. Soltro changes neither setting.

### What Soltro gets

| Fact | Where it comes from |
| --- | --- |
| State | The server's own state for each session. Codex unloads a session about a minute after its last window closes, and only then does it show Ended. |
| Title | The session's name. Without one, the folder's name. Your first message is never used. |
| Action | The current tool in short words, such as "Run cargo test" or "Edit limiter.rs". Files by name only, without their folder. |
| Commands | The shell commands Codex itself runs, whole: the newest eight at work and the last three that ended. The time of one you were asked about counts from Soltro’s Allow. Answered elsewhere, it has none. Failed only when Codex says so. Left out: those you type into Codex, a helper's, one that was refused or interrupted, and one that outlives its turn, because Soltro has left the session by then. |
| Tokens, context | Codex's count after each request to the model. Input leaves out what came from the cache, which stands apart. |
| Rate | The last request's output over the time from its start to its last word or tool. Without a sure start there is no rate. |
| Limits | What Codex itself reports. Soltro asks once for each connection, and Codex asks with its own sign-in. Soltro never sees that. |

Soltro makes two connections. Facts come on the first and wait until the clipboard check that Soltro makes anyway. The second refuses everything except permission requests, so only a request wakes Soltro. It joins a session while that works and leaves when it rests, so Soltro doesn't keep a finished session loaded. When the screen locks or sleeps Soltro hangs up, because the server would otherwise store all that Soltro doesn't read. Tokens used in that time aren't in the day's count.

Each connected session shows once. At the scan, the kernel says which Codex terminals hold a connection to a server Soltro is connected to, and that server lists their sessions itself, so the scan's own rows for them are left out. If the server lists fewer sessions than it has terminals, they stay, because one could be missing.

Neither side says which terminal shows which session, and nothing around it proves it. `codex -C` works in another folder than its terminal's, a program that is no terminal can hold a session, and a terminal can stand at a menu without one. So a session's row never opens a terminal or a pane, and a row that Herdr reports shows beside the session's own.

### Permission requests

A request shows with **Deny** and **Allow**, and stays in the terminal too. The first answer counts, and Soltro says **Sent** because Codex doesn't confirm whose it was. Soltro sends only answers that the server offers with that request. For a command, Codex's own no also ends the turn, as in the terminal. **Always** appears only when the server offers a rule. It lets every command that starts with those words run without asking and outside Codex's sandbox, in every project that uses this Codex folder. The card says so. Codex keeps it in `rules/default.rules` there.

Some requests can only be opened, not answered:

- one from a helper agent, or two open at once in one session
- a question, a form, network access or extra rights
- a command that is very long or cut or has characters that [could mislead](#what-a-card-shows), and anything Soltro can't show whole
- a command that runs, or an edit that lands, [outside the project](#where-it-lands)
- anything while the screen is locked
- a version of Codex whose late answers weren't tested with Soltro. The card says so. The list ships with the app, today 0.179.0 and 0.180.0.
- one whose number stood for another request that was still open: the first card goes, and nothing is sent for it

Codex runs a command in a shell. The card leaves that out only for the system's own `zsh`, `bash` and `sh`. Any other program in its place is shown.

A request leaves Soltro when it's answered anywhere, when its turn ends and when the connection closes. Codex numbers its requests from 0 again after a restart, so an answer goes out only on the connection its request came on, never after reconnecting.

### What stays private

Codex sends its replies, the output of commands and the changes in files to whoever has joined a session. Soltro refuses the streams the server lets it refuse, and steps over the rest without decoding it. Titles, commands and file names stay in memory: never in Soltro's saved record, a log, a file or a notification.

## What Soltro can detect

Soltro matches exact local program names for Claude, Codex, Gemini, Cursor, Copilot, OpenCode, Antigravity, Rex, Grok, Aider, Amp and Goose. A matching process with a controlling terminal appears once unless another agent is its ancestor on that terminal. Separate tmux panes can have different terminals. If Soltro encounters an agent without a terminal before it reaches the owning app, it groups that agent’s terminal workers by provider as background activity. Spare workers and detached agents look alike, so the group has no timer, session count or Open app action. In the notch, every background group is one plain line. Without a terminal, Soltro groups matching processes by agent and owning app, outside session counts. Without either a terminal or an owner, nothing appears.

A helper with its own terminal or an unrelated program with the same name can look like a session. A nested session sharing its parent’s terminal can be missed. A detached tmux server or lost parent can leave the host unknown. Generic interpreters, embedded extensions, remote SSH or cloud sessions, and programs that start and exit between scans may be invisible. A working folder can change and need not be the project root.

The scan uses this user’s process metadata and local app identities. Some terminals start each shell through a process of another user, such as Terminal’s `login`, which runs as root. When an agent’s chain of parents leads to one, Soltro looks up that single process by its ID, up to four per agent, to find the app above it. It uses only that process’s parent and start time, and never lists it. When enabled, only the final working folder name reaches the display. Discovery reads no arguments, environment, prompts, replies, transcripts, logs or agent settings. Automatic sessions live in memory, including up to 100 ended entries. Manual watches have their own 100 slots. A manual watch can duplicate an automatic row, because a folder or a time doesn’t prove a match. Only a status file that [names the agent’s process](#read-only-status) does.

## When an agent asks and isn't connected

Herdr says that an agent asks for permission, but not what it asks. The closed notch then grows for 12 seconds with what is known, and after that the badge counts it. The banner and the card on the Agents page offer **Open pane** and, for permission questions of Claude Code and Codex, **Turn on Allow**, which opens the Connect sheet. Soltro never types an answer into a terminal.

The sheet has one row for each Claude Code folder: the usual `~/.claude`, and every other folder in your home folder whose name starts with `.claude-` or `.claude_` and that holds a `settings.json`. To list them Soltro looks at names only. It reads a folder's `settings.json` after you press **Connect…** on its row, and writes nothing before you have seen the exact change and pressed **Connect**. Soltro can't tell which folder a running agent uses. While none is connected, a line inside each Claude Code session on the Agents page offers this; once closed, it stays away.

While an agent asks, its session has no reply field, because the text would go into the question. **Open pane** and **Turn on Allow** stand there instead.

## Manual watches

Choose **Agents → …**, an assistant and the app it runs in. A timer only measures elapsed time. **Watch Status File** follows one JSON file without granting permission to send anything. A session watched this way can't be answered from Soltro.

Missing data stays unavailable. A host app can be brought forward even if it cannot focus a specific session. Soltro does not inspect transcripts or query accounts. It adds hooks only to a Claude Code folder you [connect](#claude-code-connected), and answers a permission request only when you press the button. The only text it puts into a terminal is a reply that you send through Herdr. Review all other permissions in the original app.

## Read-only status

Existing small status files and the [event hook](orbit-workspace.md#local-agent-events) still work. The full Agents page in the notch shows what the file reports. A status file adds nothing to the usage Soltro keeps. An integration may replace the file atomically with a complete snapshot. An example using synthetic labels follows.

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

- Write at most 4 KiB to a regular file. Soltro observes changes and may coalesce rapid updates. Send cumulative values and the entire current plan. Omitted fields remove previous details.
- If anything in `details` is invalid, Soltro drops all of `details` and still uses `state` and `progress`. Any other fault makes the file unreadable: the last state and progress stay, and the watch is marked unavailable.
- `title`, `project`, `model`, `action`, `summary` and `period` are short display labels. Each has a 160-character limit. Only supply display-safe metadata, never prompts, replies, private paths, credentials, command arguments or transcripts. `plan` contains up to 24 labels, with `completed` denoting the length of its finished prefix.
- `turnStarted`, `periodStarted` and `resets` are Unix seconds. `period` describes the provider quota window. `remaining` is the provider's actual percentage left. Send a start and a later reset time when available. While `remaining` is current, it appears beside the closed notch if that watch is the first one running. Soltro drops it once `resets` has passed.
- `process` and `processStarted` name the agent’s own process: its ID, and when it started in whole Unix seconds. With both, and the same assistant chosen for the watch, Soltro shows one row instead of two. The file’s own requests and results come first; while it says `Watching`, the row shows the state Herdr reports. Soltro never saves that state. If the watch ends before the agent does, the agent gets its own row back.
- `input` and `output` are cumulative token counts for this watch. Both are needed for a total. `cache` is shown separately. `context` is the capacity, `contextUsed` the current occupancy, and `rate` a reported tokens-per-second value. `estimatedCostUSD` is accepted, so older files stay valid, but not shown. Omit unknown values.

## Local adapters

A client that already owns the counters can start `python3 -B scripts/orbit-agent-session.py PROVIDER NEW_FOLDER` with standard input piped from the client. Use a fresh, absolute, physical folder path under an existing private local parent. The helper creates the folder with mode 0700. It reads one UTF-8 JSON object per newline, up to 8192 bytes before normalization, and publishes only the current `status.json` with mode 0600. Select that file in Soltro. The client should stay connected for the duration of the session and end with an explicit terminal snapshot. Disconnect without one yields `Stopped`. The client owns removal of its status directory when no longer needed.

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
2. The user explicitly connects the session by choosing the bridge's `status.json`. Soltro checks the private directory, session and local endpoint. The ordinary file watcher remains read-only even if the same fields are present.
3. Only an explicit user action should call the contact API. The app re-reads the selected signal and checks the endpoint before queueing a datagram. The bridge cross-checks the current snapshot and forwards a newline-delimited object to its parent. `action` is `open` with `session`, or `reply` with `session`, the one-time `reply` UUID and `text`. The UUID strings use uppercase hex. A reply is limited to 1024 UTF-8 bytes and its encoded envelope to 2048 bytes. The bridge consumes the nonce before forwarding. A queued request does not prove that the host acted on it.
4. A bridge retires up to 4096 consumed or superseded reply IDs in one lifetime. Start a fresh session to reconnect. A terminal event, pause, unavailable status or mismatched session prevents new replies. Changes of activity, termination or loss of the selected app must leave permission decisions in the source.

## Verification with a build slot

Run `python3 -B scripts/orbit-agent-session.py --self-test` to check the mappings and admission rules with synthetic data. Run `AgentDashboardAppProbe` only through the reviewed guarded host. Also check the interactive boundary with a private synthetic parent and two distinct directories. Verify exact routing, empty and oversized rejection, nonce replay, session replacement, disconnection, pause, read-only selection and terminal events. Check no reply text appears in status files, saved defaults or logs. Do not connect a real client for the gate.
