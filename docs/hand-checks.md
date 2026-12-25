# Checks by hand: A001, A023, A025, A028

About 25 minutes (a guess). The automatic run can't finish these four, so you do them, with made-up text only.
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

## Afterwards
1. **Settings → Filters**: switch **Ignore all apps except those listed** on again, with `com.sunnybagal.orbit.testcopy.clips` as the only app. Or make a fresh test copy before the next automatic run.
2. Quit the test copy, close the TextEdit document without saving, and copy any word.
