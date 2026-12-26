# Checks by hand: A001, A023, A025, A028 and D001 to D004

About 40 minutes (a guess). The automatic run can't finish the first four and has no part for the last four, so you do them, with made-up text only.
Write down **pass** or **fail** and the numbers, nothing else. If a step can't be done, write "not checked", never "pass".

## Before
1. Do this after the automatic run, on **Orbit Test Copy**, made from the Soltro that `scripts/test-day.sh step 1` installed. Your own Soltro, Maccy and every other clipboard manager are quit.
2. In the test copy: **Settings → Filters**, switch **Ignore all apps except those listed** off. Until you switch it on again, the test copy keeps whatever you copy: copy only the made-up words below.
3. Open TextEdit with an empty document, and Terminal in Soltro's source folder.

## A001: a copy in any app shows up within a second
1. Open the test copy's **Library** window and leave it visible beside the other windows. Don't open the notch panels: opening them fetches the copy early.
2. In TextEdit type `orbit hand one`, select it, press ⌘C and count "twenty-one". The clip must be at the top of the Library by then.
3. Repeat with `two`, `three`, `four`, `five` in place of `one`.
4. The same five in the address bar of Safari, with `orbit web one` to `orbit web five`. Don't press Return there.

**Passed:** 10 of 10 there within the second. One missing or late: fail. (B09 measures the exact time; this only shows that other apps' copies arrive.)

## A023: private copies leave nothing
1. In Terminal: `scripts/hand-check.sh private --owner-run`. Hands off for a minute. It writes five marked made-up texts, each followed by a normal one, and counts the clips and files of the test copy. The fifth is marked as coming from the one app on the test copy's list, so leave that list as it is until A025. At the end it empties the clipboard, unless you copied something meanwhile.
2. In the Library search for the six digits it prints.

**Passed:** the command says **pass** five times, and the search finds exactly five clips, all with the word "normal". "No result" is not a pass: look at step 2 of "Before" and run it again.

## A025: settings survive a restart
Write down each old value first. Then change all ten in the test copy's Settings:

| | Setting | Where | Change to |
|---|---|---|---|
| 1 | Open history (the shortcut) | General | ⌃⌥⌘O |
| 2 | Open on hover, for your screen | General | the other state |
| 3 | Hover dwell (ms) | General | 300 |
| 4 | Paste as plain text by default | General | the other state |
| 5 | Launch at login | General | on |
| 6 | Clips to keep, without pinned (100 to 100,000), and Space on disk in MB (100 or more) | History | 900 and 800 |
| 7 | Exclude clipboard history from Time Machine | History | the other state |
| 8 | Ignored Applications | Filters | add `com.example.orbit-hand` |
| 9 | Ignored Pasteboard Types | Filters | add `com.example.orbit-type` |
| 10 | Regex Rules | Filters | add `^orbit-skip` |

1. Quit the test copy from its menu. Open it again: `~/Projects/orbit-work/test-copy/Orbit Test Copy.app`.
2. Look at all ten. Then ⌃⌥⌘O must open the panels, and the old shortcut must not.
3. In TextEdit copy `orbit-skip 1`, then `orbit keep 1`. Only the second may appear in the Library.
4. Last, **Clear all history when quitting** (History): switch it on, quit, open again. The switch is still on and the history is empty. This empties only the test copy. Switch it off.
5. Put the old values back. **Launch at login must be off**, or the test copy opens at every login.

**Passed:** all ten and the switch in step 4 came back as you set them, and steps 2 to 4 behaved as described. Anything else: fail, with the number of the setting.

## A028: closed panels let go of their rows and pictures
Do this before step 4 of A025 or after a new automatic run: the test copy needs clips and pictures to show.
1. Open the panels with the shortcut. In Terminal: `scripts/hand-check.sh views`. Write down both numbers; neither may be 0. If the panels close when you click Terminal, type the command first as `sleep 5; scripts/hand-check.sh views`, press Return, and open the panels with the shortcut within the 5 seconds.
2. The same while you scroll both panels to the end and back.
3. Close the panels, wait 90 seconds, and run it once more.
4. Do all three steps three times.

**Passed:** in step 2 neither number is more than twice that of step 1, and in step 3 both are 0, all three times.
If the command says macOS doesn't let it look, write "not checked".
Honestly: the automatic rule wants the rows gone 2 seconds after closing. Soltro keeps some ready for a minute on purpose, so this looks after 90 seconds. "Twice" is a judgement, not a measured limit.

## D001 to D004: dropping something on the notch
All four on the test copy, with **Ignore all apps except those listed** still off and capture not paused. The card is the small black panel that comes out under the notch. On a screen without a notch it comes out at the top in the middle.
Get ready: a TextEdit document made plain with **Format → Make Plain Text**, with the line `orbit hand drop` in it, and Safari with any harmless picture on a web page. Copy nothing else meanwhile.

### D001: the notch shows that you can drop there
1. Select the line in TextEdit, press on it and drag it a little. Stay in the lower half of the screen and keep the button down.
2. Look at the notch. Then press Escape, or let go over the empty desktop.
3. The same with a file from Finder and with the picture in Safari.

**Passed:** all three times a soft light edge appears round the notch as soon as you drag, nothing opens, and it is gone when you let go.
You can't see that Soltro doesn't look inside before the drop. An automatic test with stand-ins checks that part (`DropToNotchAppProbe`).

### D002: the card says what it will save
1. Drag the line up to the notch until the card appears, and keep it on the card. The card says **Drop to save text**, its border is one solid line in pale gold, and the small picture on it has grown a little.
2. Still dragging, move just past the edge of the card. The border turns grey and dashed and the small picture shrinks back. Further away the card goes.
3. Let go far away from it. Nothing is saved.
4. The same with the picture (**Drop to save image**) and with a file from Finder (**Drop to save file**).

**Passed:** the right words for all three, and the solid line and the bigger picture each time. If the picture gives "link" or "file", Safari handed it over that way: take one from another app. If none gives "image", write "not checked" for it.
The written rule still says red and blue borders. Until its wording is decided, write what you saw next to your result.

### D003: a drop is saved, and your clipboard stays as it was
1. Copy the word `before` in TextEdit.
2. Drag the line `orbit hand drop` onto the card and let go. A check mark shows for a bit more than half a second, then the card goes away.
3. Press ⌘V in TextEdit. It must paste `before`.
4. Do steps 2 and 3 with the picture.
5. Open the panels with the shortcut.

**Passed:** both check marks, `before` both times, the line at the top of the text panel on the right, and the picture at the top of the image panel on the left.

### D004: what can't be saved says why
1. In the Library, note the number beside **All Clips**. In the plain TextEdit document type five spaces on a line of their own, select only those and drop them on the card. It must say **Unsupported item type**.
2. In Terminal: `yes "orbit hand big" | head -c 51000000 > ~/Desktop/orbit-hand-big.txt`. Open that file in TextEdit and press ⌘A.
3. Drag the selection onto the card and let go. TextEdit can stand still for 15 seconds or more before the drag starts. The card must say **Too large: max 50 MB**.
4. Look at the Library again.
5. Close the big file and put it in the Trash.

**Passed:** both reasons in red, and the Library has as many clips as before. If the big drag never starts, write "not checked" for it.
Don't use a big file from Finder for this: of a file Soltro keeps only where it is, so a file of any size is saved, and that is right.

## Afterwards
1. **Settings → Filters**: switch **Ignore all apps except those listed** on again, with `com.sunnybagal.orbit.testcopy.clips` as the only app. Or make a fresh test copy before the next automatic run.
2. Quit the test copy, close the TextEdit document without saving, and copy any word.
