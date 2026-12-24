<!-- Draft of the public README. It replaces README.md only when there is a download. Text in [square brackets] is still open. -->

# Orbit

Orbit remembers what you copy. Rest the pointer on your Mac's notch, or press ⌃⌘V, and your last texts, images and files are there. Click one to paste it.

It's free, open source, and keeps everything on your Mac.

[Picture 1]

## What it does

- **Finds what you copied.** Search as you type, or look through by kind or by app.
- **Pastes with one click.** Or press Return. Hold ⇧ for plain text, or ⌘ to copy only.
- **Keeps the good ones.** Pin a clip, or collect clips on shelves.
- **Pastes several in a row.** Queue clips, and each ⌘V pastes the next one.
- **Takes what you drop.** Drag a file, an image or text onto the notch.
- **Shows your coding agents.** See when Claude Code or Codex needs you, and answer from the notch once you connect them.

## Install

You need macOS 15 or later and [a Mac with Apple silicon].

1. Download [Orbit-VERSION.dmg] from [Releases].
2. Open it and drag Orbit to Applications.
3. Open Orbit from Applications. Its icon appears in the menu bar. There is no window and no Dock icon.
4. Copy something, then press ⌃⌘V.

Orbit starts to keep copies as soon as it runs. Pause it from the menu-bar menu.

To check the download, compare the output of `shasum -a 256` with the `.sha256` file beside it.

## Permissions

Orbit works without any.

- **Accessibility** lets Orbit press ⌘V for you. Without it, choosing a clip copies it and you press ⌘V. macOS gives this permission as a whole, so read [what Orbit does with it](../privacy.md#permissions) first.
- **Calendar** is only for the Calendar page.

## Your data

Copies stay on your Mac, in a folder only your account can open. There is no account, no tracking and no server. Orbit doesn't encrypt the history, so turn on FileVault.

Copies that password managers mark as secret aren't kept. A password that you copy from an ordinary page is. [The privacy page](../privacy.md) has all of it.

## What to know before you start

- **This is an early version.** Expect rough edges.
- **No sync.** Your iPhone and other Macs don't share the history.
- **No import.** You start empty, also when you come from Maccy or another app.
- **No automatic updates.** New versions are on the Releases page.
- **Up to 1,000 clips** or about 1 GB, and you can change both. Pinned clips always stay.
- **Best with a notch.** On other displays hovering is off until you turn it on, and the shortcut works everywhere.
- **Agents:** you can answer requests for a few tested versions of Claude Code and Codex. For others Orbit shows the request, and you answer in the terminal.

## Remove it

[Uninstall](../uninstall.md) lists every trace and how to delete it. If you connected Claude Code, disconnect it first.

## Build it yourself

[The building section of today's README stays here, without the parts for the owner.]

## Licence

MIT. Orbit uses [GRDB](https://github.com/groue/GRDB.swift) and [KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts); their notices are in [THIRD_PARTY_NOTICES](../../THIRD_PARTY_NOTICES.md). Product logos belong to their owners, who don't endorse Orbit.

---

## Not part of the README: pictures wanted

Use made-up clips only, never a real history. No names, mail, or real project folders.

1. **The open notch**, wide, with the image and the text panel. It goes at the top.
2. **Search**, with a word typed and a few results.
3. **The Library**, light and dark side by side.
4. **The queue**, with the count beside the closed notch.
5. **An agent's request** with Deny and Allow, on a sample session.
6. **A short clip, 5 to 8 seconds:** copy, hover, click, pasted. No sound.

## Not part of the README: before it goes live

- Fill in the brackets, and change the links: they are written for this folder.
- Apple silicon only, or Intel too? Nobody has tried Intel.
- Claims about speed and memory are left out on purpose. Add them when the checks on the installed app have passed.
