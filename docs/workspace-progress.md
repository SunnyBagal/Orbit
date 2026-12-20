# Orbit Classic · progress record

Orbit Classic is the approved interactive study, built natively: the Classic design, a Library with checkboxes and bulk actions, Collections, Pins & Queue, Live Activity, Agents and Calendar, and the notch's own pages. The user guide is `docs/orbit-workspace.md`.

## How it was checked

- Every App probe ran off-screen with the window guard and the mute guard, on synthetic clips, private stores and private pasteboards. A probe counts as passed only if it exits 0 and prints its own closing line. Nothing read or wrote the real clipboard.
- Main's accessibility audit runs in full: 149 checks.
- `ClipActionsAppProbe` covers what bulk actions, shelves and the queue must never do. Each check there was shown failing with the bug planted on purpose.
- `LibraryActionPathsAppProbe` checks that Copy, Save, Save As, Plain Text, Export .txt, Reveal, Change and Pin each stay reachable by mouse, keyboard and VoiceOver.

## Where the study and main disagreed

Main's keyboard, VoiceOver, Tab and Escape behaviour won every conflict. So did its data-loss fixes and its search fix. Existing tests changed only where the study replaces what they describe, with the owner's approval, and each changed check is at least as strict. The report for this work lists every changed check with its old and new text.

Kept from main against the study, as differences too small to matter:

- A 200 ms hover delay, not the study's 175 ms.
- An 8 pt corner on the clipboard panel's selected row, not 9 pt.
- Darker small text in two places, so it reaches 4.5:1 over any desktop: on the selected row, and in the light sidebar.

## Not checked off-screen

Real blur and transparency over the desktop, the blur entrance, trackpad and drag feel, hover timing at the physical notch, and VoiceOver speech. These need a check by hand.
