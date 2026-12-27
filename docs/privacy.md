# Privacy

Soltro keeps what you copy, on this Mac. It has no account, no ads, no analytics and no server of its own. It sends nothing over the internet.

This page describes the app as it is in this repository. If the app changes, the page has to change with it.

## What Soltro keeps

**Your copies.** Text, images and links to files. A file clip holds the file's address, not the file. With each clip Soltro keeps when you copied it, how often, and which app it came from.

**What comes with a copy.** Apps often put extra formats beside the text, and Soltro keeps those too: formatted text like the text itself, up to 50 MB, and anything else up to 1 MB each and 4 MB for one copy. Browsers based on Chromium add the address of the page you copied from, so Soltro can hold web addresses you never copied yourself.

A normal paste gives the app everything that came with the copy, such as that address, and tells it which app the copy came from. *Paste as plain text* leaves the extra formats out if the clip has text, but not the name of the app. A picture without text goes out with everything that came with it.

When you drag a clip out of Soltro, it is read only when an app asks for it, which some apps do while you are still over their window. The app gets the same extra formats as from a paste, but not the name of the app. For a file clip, Soltro itself looks when the drag starts whether the file is still there. After a drop in another app, that clip can still be asked for during 30 seconds; after a cancelled drag or a drop inside Soltro it can't. While a new copy is still being checked against your privacy rules, no clip is handed over, and a note asks you to try again. Soltro makes no temporary file.

**Your setup.** Settings, with the apps, types and text rules you ignore. Shelf names, the paste queue and the timers you start, with the name of the app you timed. For a connected coding agent, the path of its folder, and the port and the secret word for its token counts.

**Token counts.** If you connect a coding agent, the number of tokens for each day and agent, and for each hour, for 30 days. Soltro removes older ones from the files when it starts, when it counts and when it shows them.

## Where

| What | Place |
| --- | --- |
| History | `~/Library/Application Support/Orbit` |
| Settings, shelves, queue, timers | Soltro's preferences, `com.sunnybagal.orbit` |
| Token counts | `~/Library/Application Support/com.sunnybagal.orbit.agents/usage.json` and `usage-hours.json` |
| Texts, files and ZIP archives you save | `~/Documents/Orbit Secure Texts`. If you choose another folder in Settings, a folder `Orbit Secure Texts` inside it. Or the place you pick when Soltro asks where to save |
| Images you save | Your screenshot folder, else the Desktop, or a folder you choose |
| The key for T3 Code, if you sign in | This Mac's login keychain, never synced |

The history folder is open to your account only. Besides the clips it holds a small file, `.last-time`, with the last time Soltro knew, about once an hour, and nothing else. Soltro uses it to notice a wrong clock, so that no clips expire because of one. It stays when you clear the history. Once less than 5 GB of the disk is free, there is also an empty file of up to 16 MB, `orbit.sqlite-reserve`: Soltro gives its room up when the disk is full, so that you can still delete clips. Soltro puts a file there that asks Spotlight to leave it out; we haven't checked that macOS always does. Time Machine skips it unless you change that in Settings. The `Orbit Secure Texts` folder is set up the same way, but there you can't change it: **Time Machine doesn't back up what you save there.**

**Soltro doesn't encrypt the history.** Any program that runs as you can read it, and so can someone with your unlocked Mac. Turn on FileVault to protect it when the Mac is off.

## How long

- Soltro keeps the newest 1,000 clips, pinned ones not counted, and about 1 GB in all, pinned ones included. Older ones go first. You can change both numbers in Settings, History.
- If pinned clips fill that space, the others still get a tenth of it on top.
- There is no time limit unless you set one. Until a limit is reached, a clip stays. After your Mac was off for more than a day, or its clock was wrong, old clips go with the first copy after another hour.
- If Soltro can't read its saved settings, no limit deletes clips until you confirm the limits in Settings, History. The menu says so. Check the app list in Settings, Filters too: "only the listed apps" may be off again.
- **Pinned clips stay until you delete them.** A shelf or the paste queue doesn't keep a clip: it goes with the limits and with *Clear History* unless it's pinned.
- *Delete Last Hour* and *Clear History* keep pinned clips. *Clear All* deletes them too. Soltro can also clear everything each time you quit.
- When you delete a clip of up to 4 KB, it is overwritten in the database file. Larger ones and all pictures are files of their own, and those are deleted the ordinary way. Either way a disk can still hold old traces for a while.
- When Soltro removes old clips by itself, because of a limit, pieces of their text can stay in its search index until the index is rewritten. Deleting clips yourself starts that rewrite.
- Files you saved from Soltro stay until you delete them.
- While Soltro saves a file into a folder of yours, it notes the path of the unfinished file in its own data, and takes the note out when the save ends. If Soltro is stopped in between, its next start removes that one file. It doesn't look at what else is in the folder. If the disk isn't connected then, the note stays until a start when it is.

## What Soltro doesn't save

- Copies that an app marks as secret, temporary or made by a program. Many password managers mark theirs. **One that doesn't is saved like any other text**, so add it to the ignored apps.
- Copies made in Apple's Passwords app or Keychain Access.
- Copies from apps you ignore, of types you ignore, or whose plain text matches a rule of yours. Soltro checks the first 64 KB of a text; **a match further on isn't found.** If your rules take too long on a copy, it stays out. If you change apps right after a copy and one of the two is ignored, Soltro may leave the copy out to be safe.
- Anything you copy while capture is paused. What you copied just before you paused is still saved.
- A text or picture of more than 50 MB. Soltro doesn't tell you when it leaves one out of a copy.
- Whatever was on the clipboard before Soltro started for the first time.

**When Soltro starts again, it looks at the clipboard once.** If the last copy there is one it hasn't dealt with, it saves it, also when you made it while Soltro wasn't running. Soltro can't know which app you made such a copy in, so it doesn't guess:

- If you ignore any app of your own choice, or save only from listed apps, the copy stays out, unless it names its app itself and you allow that app.
- If you don't, it is saved with no app shown. Passwords and Keychain Access, which Soltro ignores from the start, can't be recognised here either.
- If Soltro saw the copy before it stopped, it knows the app and goes by your rules. For that it keeps the app's identifier in its preferences until the copy is dealt with, never what you copied.

If capture was paused or *Ignore Next Copy* was on when Soltro stopped, the last copy stays out unless Soltro saw it before that. This holds even if the pause has ended since: Soltro can't know which of the two came first.

If a copy can't be saved, for example because the disk is full, Soltro tries again now and then while that copy is on the clipboard. Each time your rules decide anew. If you pause capture, turn on *Ignore Next Copy* or clear the history meanwhile, that copy stays out for good.

A copy that is marked as secret stays out in every case, and your rules for types and text apply as always.

Some apps add the mark, or the text that a rule of yours matches, a moment after the rest of the copy. Soltro looks at each copy once more a moment later, and takes such a clip out of the history again. It shows no notice for that; only the paste queue says that it skipped a clip. If the history can't be written at that moment, Soltro hides the clip everywhere and deletes it as soon as it can, also after a restart. Until then it notes the clip's random ID, never what is in it. If even that note can't be written, a restart before then shows the clip again. If the copy had joined a clip you already had, that clip stays and gives back what the copy added; after a restart it can lose its own extra formats too, but not its text or picture. With the mark it does so even if you have already pinned the clip, put it on a shelf or queued it. If only a rule for text matches, such a clip stays as it was before the text came.

A password you copy from a web page or a note is ordinary text to Soltro. Use *Ignore Next Copy* before you copy it, or delete the clip after.

## What leaves this Mac

Soltro itself sends nothing. Two things that macOS does can carry a clip further:

- If you use Apple's Universal Clipboard, a clip you paste from Soltro is on the clipboard like any other copy, so your other devices may get it. What you copy on them can reach Soltro's history too.
- If iCloud syncs your Documents or Desktop folder, what you save there goes to iCloud.

## Permissions

| Permission | What for | Without it |
| --- | --- | --- |
| **Accessibility** (optional) | See below | A clip is copied, and you press ⌘V yourself |
| **Calendar** (optional) | To show your events on the Calendar page. Soltro asks when you press Connect Calendar. It doesn't change or save them | The page shows dates only |
| **Login item** (off) | To start when you sign in | You start Soltro yourself |

Accessibility is a strong permission, so here is all that Soltro does with it:

1. It presses ⌘V for you when you choose a clip.
2. While **Paste with ⌘V** is on, it looks at each key you press to see whether it is ⌘V. It keeps, counts and logs no other key. The mode is off until you turn it on, and off again after a restart.
3. While a preview is open, it notices trackpad pinches and two-finger double taps, to zoom the preview. It sees no keys or clicks for this.
4. It brings the app of a coding agent to the front when you ask for that and macOS ignored the first try.

## Coding agents

Soltro shows which coding agents run on this Mac. **This is on from the start.** To turn it off, open Settings, General, Agents and switch off *Show running agents automatically*.

**Without connecting anything**, Soltro goes through the names of your running programs and looks for a fixed list, such as `claude`, `codex` and `gemini`. For those it uses the start time, the app they run in and the last part of their folder. It doesn't read their arguments or their files.

**Herdr**, if it runs, is read from the start too, over its own connection on this Mac. Soltro takes each terminal's agent, state and folder name, and the short texts the agent shows: its title, its newest line about what it does, and the titles of its background jobs.

**Claude Code** only after you connect a folder. Soltro then adds its helper to that folder's `settings.json`, after it showed you the exact change.

- Everything Claude Code tells its hooks passes through the helper, your prompts and file contents included. The helper skips those without reading them.
- Soltro uses the session's name, folder, model, limits and current tool, and the whole text of shell commands. It skips what a command printed.
- To count tokens, Soltro turns on Claude Code's telemetry and has it sent to Soltro on this Mac. It also holds your account's email and IDs, which Soltro skips. **While Soltro isn't running, another program on this Mac could take its place and receive that telemetry.**
- Soltro leaves a copy of your old `settings.json` beside the new one. It stays after you disconnect. If your settings hold keys, so does the copy. Only your account can open it.

**Codex** only after you connect it. Soltro listens to the server that Codex runs on this Mac and changes nothing in Codex's settings. It uses the same facts as for Claude Code. Codex also sends its replies and the output of commands. Soltro refuses what it can and skips the rest. When Soltro asks Codex for your plan's limits, Codex may ask its own maker over the internet.

**T3 Code** only after you turn it on and sign in. The access is called Read only, and **it could read all your T3 Code conversations**. Soltro asks only for the list of threads and for a signal when one waits for you. The list carries titles, which Soltro drops.

Titles, commands and file names from agents stay in memory. Soltro doesn't save or log them. *Privacy mode* hides them on screen.

**What Soltro sends to agents.** Only what you press: Allow, Always or Deny for a request, a reply you typed, or the wish to see a pane or thread. *Always* makes the agent save a rule in its own settings, and the card says how far it reaches.

## Browser extension

This repository holds a small extension for Ardia and Brave. **The app doesn't use it yet, and nothing installs it for you.** It can see on which open tabs five AI chat sites are, not their address, title or content. The browser's own warning is wider than that: it says the extension can read and change data on those sites.

## Logs

Soltro writes short notes to the macOS log: that a copy was skipped and why, the types of a copy and how long reading took, and errors. Never what you copied, and not which app you used, though the name of a type can hint at it.
