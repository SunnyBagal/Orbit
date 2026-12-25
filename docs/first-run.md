# First run

What a new user sees, in order, read from the code. Line numbers are those of `1a058183`. Nobody has watched it yet on a clean Mac, and that has to happen before a release.

## What happens

1. **macOS asks** whether to open an app from the internet. That's Gatekeeper, for a notarized download.
2. **The icon appears in the menu bar**: a planet with a ring, in the menu bar's own colour (`StatusIndicator.swift`). Soltro opens no main window. Its icon is also in the Dock from the start, without a window and without taking the focus (`AppPresence.swift`; `LSUIElement` in `App/Info.plist` only keeps the launch itself quiet). A click on it opens the Library, and closing the Library leaves it there. Settings, General, *Keep in Dock* turns that off: then the icon is there only while the Library is open. The app's icon is the planet in Dusk. Settings, Appearance offers ten colours, and a switch to show the colour in the menu bar too (`LogoChoice.swift`).
3. **The history opens**, empty (`OrbitApp.swift:430`). If it can't, the menu says why and offers Try Again.
4. **Soltro starts to look for coding agents** (`OrbitApp.swift:546`; the switch is on by default, `OrbitWorkspace.swift:299`). If Herdr runs, Soltro connects to it.
5. **Hovering the notch works**, on a display that has one. On others it's off (`HoverInteraction.swift:7`). The first hover opens Workspace, not the clipboard (`OrbitWorkspace.swift:32`).
6. **Capture starts** (`OrbitApp.swift:598`). What was on the clipboard before isn't saved (`PolledCapture.swift:48`). The next copy is.
7. **The shortcut ⌃⌘V works** (`Hotkey.swift:5`, `OrbitApp.swift:621`).
8. **The welcome appears**, once (`AccessibilityWelcome.swift`). It says:
   - how to open Soltro: the shortcut that is really set, and the notch only if the screen it appears on has one and hover is on;
   - that copies are kept on this Mac, and that you can pause it;
   - that Soltro looks for running coding agents, and where to turn that off;
   - without the Accessibility permission, that Soltro can press ⌘V for you, with *Paste Manually* and *Accessibility Settings…*. With the permission this part is left out, and the button is *OK*.

   Every new user sees it. New means: no history, no saved settings and no capture before this launch (`AppSettings.noteIfNew`), decided before the history opens. If that first launch fails, the person still counts as new. Someone who already used Soltro with the permission never sees it. Someone without the permission who has never seen it does, history or not.
9. **The first paste.** Without Accessibility the clip is copied and a hint says "Copied. Press ⌘V to paste", with a button to the settings. It stays 5 seconds the first three times, then about 1.5 (`AccessibilityHintPanel.swift`).
10. **After a restart Soltro is gone**, because Launch at login is off (`AppSettings.swift:21`), and its Dock icon with it.

Later, and only on request: Calendar access, connecting Claude Code or Codex, signing in to T3 Code. Saving a file can make macOS ask about the Documents or Desktop folder (expected, not tried).

## What is confusing, and a proposal

Numbers 1, 3, 6 and 8 are done, and so is the honest half of 4. Numbers 2, 4, 5 and 7 change what Soltro does by default, so they wait for the owner.

| | Problem | Proposal |
| --- | --- | --- |
| 1 | ~~Nothing says how to open Soltro.~~ | **Done.** The welcome names the shortcut that is set, and the notch where there is one. |
| 2 | **Capture runs before the panel explains it.** | Show the panel first and start capture when it closes, for new users only. Add a *Not now* button that leaves capture paused. |
| 3 | ~~Someone who already gave Accessibility sees no welcome at all.~~ | **Done.** The welcome belongs to the first launch. Only the paste part depends on the permission. |
| 4 | **The search for agents is on.** A person who doesn't use agents won't expect a clipboard app to go through running programs. | **Half done:** the welcome says so, and where to turn it off. Open: see below. |
| 5 | **Soltro is gone after a restart**, and the history has a gap nobody notices. | Offer *Launch at login* as a checkbox in the panel, not ticked. |
| 6 | ~~Settings says that sending ⌘V is all that Accessibility is used for.~~ | **Done.** Settings names all four uses. |
| 7 | **The first hover opens Workspace**, a page of empty widgets, in an app that people got for their clipboard. | Open Clipboard until the person has chosen a page. |
| 8 | ~~The hint after the first copy goes after 1.5 seconds.~~ | **Done.** 5 seconds the first three times. |
| 9 | **Running it from the disk image or Downloads isn't noticed.** The login item, Accessibility and the Claude Code helper then point to a place that can go away. | Say so at launch and ask to move the app to Applications. |
| 10 | **Two shortcuts, one letter**: ⌃⌘V opens Soltro, ⌘V pastes. On a Mac with no notch the shortcut is the only quick way in. | Keep it, but let the panel show it and offer to change it. |

### Waiting for the owner

- **2, capture before the welcome.** Start capture for new users when the welcome closes, with a *Not now* button that leaves it paused.
  Price: copies made before the person answers are missing, and someone who overlooks the panel has an app that seems to do nothing.
- **4, the search for agents.** Leave it off for new users until they open the Agents page, which then asks once.
  Price: agents no longer show beside the notch by themselves, so fewer people find that part. Old users must keep it on.
- **5, start at login.** Put an unticked *Start Soltro when I log in* checkbox in the welcome.
  Price: one more thing to read in a panel that has to stay short, and macOS shows its own note about a new login item.
- **7, the first hover.** Open Clipboard on hover until the person has chosen another page.
  Price: new users meet Workspace later, and the stored page needs a way to say "not chosen yet", so that old users keep theirs.

Not known: from macOS 15.4 on, Apple's documentation describes an alert when an app reads the clipboard by itself, with a choice in System Settings to allow it always. Whether a new user of Soltro meets it on today's macOS has to be tried on a clean account. If so, it comes with the first copy, before Soltro has explained anything, and the panel has to mention it.
