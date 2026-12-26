<!-- Draft of the public README. It replaces README.md only when there is a download. Text in [square brackets] is still open. -->

# Soltro

Soltro is a clipboard history for the Mac. Press ⌃⌘V, and the texts, images and files you copied are there, at the top of the screen. Click one to paste it.

It's free, open source, and keeps your history on your Mac.

[Picture 1]

## What it does

- **Finds what you copied.** Search as you type. In the Library, Soltro's big window, you can also look through by kind or by app.
- **Pastes with one click.** Or press Return. Hold ⇧ for plain text, or ⌘ to copy only.
- **Keeps the good ones.** Pin a clip, or collect clips on shelves. A shelf can float on the screen, and you can drop things on it.
- **Pastes several in a row.** Queue clips and turn on *Paste with ⌘V*. Then each ⌘V pastes the next one, until the queue is empty.
- **Takes what you drop.** Drag text, an image, a link or a file onto the notch.
- **Shows your coding agents.** See which ones run on this Mac. Connect Claude Code or Codex, and you can answer permission requests from the notch.
- **Comes in ten colours.** Choose one for the icon in Settings, Appearance.

## Install

You need macOS 15 or later and a Mac with Apple silicon.

1. Download [Soltro-VERSION.dmg] from [Releases].
2. Open it and drag Soltro to Applications.
3. Open Soltro from Applications. A planet appears in the menu bar, and a short welcome says how to open Soltro. Soltro also has a Dock icon; a click on it opens the Library. To see it only while the Library is open, turn off *Keep in Dock* in Settings.
4. Copy something, then press ⌃⌘V.

Soltro starts to keep copies as soon as it runs. To stop for a while, choose Pause Capture in the menu-bar menu.

It doesn't start with your Mac until you turn on *Launch at login* in Settings.

To check the download, compare the output of `shasum -a 256` with the `.sha256` file beside it.

## Open it from the notch

Rest the pointer on the notch, and Soltro opens the page you used last. The first time that's Workspace, an overview with your clipboard, shelf, agents and calendar.

On a display with no notch this is off until you turn on *Open on Hover* in the menu-bar menu. The shortcut works on every display.

## Permissions

You can use the history without giving any.

- **Accessibility** lets Soltro press ⌘V for you. Without it, choosing a clip copies it and you press ⌘V. *Paste with ⌘V* needs it too. macOS gives this permission as a whole, so read [what Soltro does with it](../privacy.md#permissions) first.
- **Calendar** is only for showing your events in Soltro. It asks when you press Connect Calendar.

## Your data

Your history stays on your Mac, in a folder only your account can open. There is no account, no tracking and no server of ours. Soltro doesn't encrypt the history, so turn on FileVault.

- **Secrets.** Copies that an app marks as secret aren't kept, and many password managers mark theirs. A password that you copy from an ordinary page is kept like any other text. Choose *Ignore Next Copy* in the menu first, or delete the clip after.
- **Apps you don't want in it.** Add them to the ignored apps in Settings, Filters.
- **When Soltro starts,** it can save the last thing you copied while it was closed. It can't know which app that came from. So if you added an app to the ignored ones, it leaves such a copy out, unless the copy itself names an app you allow.
- **If it was paused when it closed,** it also leaves out a copy it hadn't seen before, even if the pause has ended since.
- **Coding agents.** Soltro looks for running agents from the start. You can turn that off in Settings, General, Agents.

[The privacy page](../privacy.md) has all of it.

## What to know before you start

- **This is an early version.** Expect rough edges.
- **No sync.** Soltro doesn't share its history with your iPhone or other Macs.
- **No import.** You start empty, also when you come from Maccy or another app.
- **No automatic updates.** Soltro doesn't look for new versions. They are on the Releases page.
- **It has limits.** Soltro keeps 1,000 clips and about 1 GB until you change that, and the oldest go first. Pinned clips stay until you delete them. A clip on a shelf goes like any other unless you pin it.
- **A file clip is a link.** Soltro keeps where the file is, not the file. If you delete the file, the clip can't bring it back.
- **In English only.**
- **Agents have limits too.** You can answer only for the versions of Claude Code and Codex that Soltro was tried with. For others, and for some requests, Soltro shows the request and you answer in the agent itself. Other agents can only be seen, not allowed or denied.

## Remove it

[Uninstall](../uninstall.md) lists what Soltro leaves behind and how to delete it. If you connected Claude Code, disconnect it before you delete the app.

## Build it yourself

[The building section of today's README stays here, without the parts for the owner.]

## Licence

MIT. Soltro uses [GRDB](https://github.com/groue/GRDB.swift) and [KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts); their notices are in [THIRD_PARTY_NOTICES](../../THIRD_PARTY_NOTICES.md). Product logos belong to their owners. Showing them doesn't mean that the owners endorse Soltro.

---

## Not part of the README: pictures wanted

None are made yet. Use made-up clips only, never a real history. No names, mail, or real project folders.

1. **The open history**, wide, with images on one side of the notch and texts on the other. It goes at the top.
2. **Search**, with a word typed and a few results.
3. **The Library**, light and dark side by side.
4. **Shelves**, a few folders in the Library and one floating.
5. **The queue**, with *Paste with ⌘V* on and the count beside the closed notch.
6. **An agent's request** with Deny and Allow, on a sample session.
7. **The ten icon colours**, in one row.
8. **A short clip:** copy, press ⌃⌘V, click, pasted. No sound.

## Not part of the README: before it goes live

- Fill in the brackets, and change the links: they are written for this folder.
- The release script builds for Apple silicon only. If Intel Macs are to be included, change that and the Install section, and try it on one.
- Claims about speed and memory are left out on purpose. Add them when the checks on the installed app have passed.
