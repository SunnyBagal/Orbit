# First run

What a new user sees, in order, read from the code at `3c4dcce`. Nobody has watched it yet on a clean Mac, and that has to happen before a release.

## What happens

1. **macOS asks** whether to open an app from the internet. That's Gatekeeper, for a notarized download.
2. **The icon appears in the menu bar.** Orbit has no Dock icon and opens no window (`App/Info.plist`, `LSUIElement`).
3. **The history opens**, empty (`OrbitApp.swift:410`). If it can't, the menu says why and offers Try Again.
4. **Orbit starts to look for coding agents** (`OrbitApp.swift:523`; the switch is on by default, `OrbitWorkspace.swift:285`). If Herdr runs, Orbit connects to it.
5. **Hovering the notch works**, on a display that has one. On others it's off (`HoverInteraction.swift:7`). The first hover opens Workspace, not the clipboard (`OrbitWorkspace.swift:32`).
6. **Capture starts** (`OrbitApp.swift:570`). What was on the clipboard before isn't saved (`PolledCapture.swift:43`). The next copy is.
7. **The shortcut ⌃⌘V works** (`Hotkey.swift:5`, `OrbitApp.swift:593`).
8. **The only welcome panel appears**, unless Accessibility is already on (`OrbitApp.swift:594`, `AccessibilityWelcome.swift:41`). It says that Orbit keeps what you copy, that you can pause it, and that pasting for you needs Accessibility. Its buttons are *Paste Manually* and *Accessibility Settings…*. It shows once.
9. **The first paste.** Without Accessibility the clip is copied and a hint says "Copied. Press ⌘V to paste" for about 1.5 seconds, with a button to the settings (`AccessibilityPasteHint.swift`).
10. **After a restart Orbit is gone**, because Launch at login is off (`AppSettings.swift:21`).

Later, and only on request: Calendar access, connecting Claude Code or Codex, signing in to T3 Code. Saving a file can make macOS ask about the Documents or Desktop folder (expected, not tried).

## What is confusing, and a proposal

The first four matter most.

| | Problem | Proposal |
| --- | --- | --- |
| 1 | **Nothing says how to open Orbit.** The panel names neither ⌃⌘V nor the notch nor the menu-bar icon. | Add one line: "Press ⌃⌘V or rest the pointer on the notch to see your copies." Leave out the notch on a Mac without one, and show the shortcut that is really set. |
| 2 | **Capture runs before the panel explains it.** | Show the panel first and start capture when it closes, for new users only. Add a *Not now* button that leaves capture paused. |
| 3 | **Someone who already gave Accessibility sees no welcome at all**, for example after a reinstall that kept the permission. They are never told that copies are kept. | Tie the panel to the first launch, not to the permission. Leave out only the paste part. |
| 4 | **The search for agents is on and unmentioned.** A person who doesn't use agents won't expect a clipboard app to go through running programs. | Off until the person opens the Agents page the first time, with one sentence there. Or name it in the panel. |
| 5 | **Orbit is gone after a restart**, and the history has a gap nobody notices. | Offer *Launch at login* as a checkbox in the panel, not ticked. |
| 6 | **Settings says that sending ⌘V is all that Accessibility is used for** (`SettingsWindow.swift:1041`). It isn't: see [Privacy](privacy.md#permissions). | Correct the sentence. |
| 7 | **The first hover opens Workspace**, a page of empty widgets, in an app that people got for their clipboard. | Open Clipboard until the person has chosen a page. |
| 8 | **The hint after the first copy goes after 1.5 seconds**, too soon to read it and press the button. | Keep it for 5 seconds the first three times. |
| 9 | **Running it from the disk image or Downloads isn't noticed.** The login item, Accessibility and the Claude Code helper then point to a place that can go away. | Say so at launch and ask to move the app to Applications. |
| 10 | **Two shortcuts, one letter**: ⌃⌘V opens Orbit, ⌘V pastes. On a Mac with no notch the shortcut is the only quick way in. | Keep it, but let the panel show it and offer to change it. |

Not known: from macOS 15.4 on, Apple's documentation describes an alert when an app reads the clipboard by itself, with a choice in System Settings to allow it always. Whether a new user of Orbit meets it on today's macOS has to be tried on a clean account. If so, it comes with the first copy, before Orbit has explained anything, and the panel has to mention it.
