# Two fast ⌘V presses with the paste queue

An app reads the clipboard some time after ⌘V reaches it. If Orbit writes the queue's second clip before that, the first press pastes the second clip. This is what was tried to prevent it, on 2026-12-22.

## Set-up

A private named pasteboard and synthetic text. One process writes the clips, a second stands in for the app: for each press it waits, then reads two formats 15 ms apart. In some runs a third process stands in for another clipboard manager and reads every new clip as soon as it sees it, either honouring `org.nspasteboard.TransientType` or ignoring it. Four presses per run, one run per combination. "Wrong" means that at least one format came from another clip.

## Facts

Wrong pastes out of those that were let through, presses 30 ms apart, no clipboard manager:

| Wait before the next clip is written | App reads after 0 ms | 40 ms | 120 ms | 300 ms | 700 ms |
| --- | --- | --- | --- | --- | --- |
| None | 0/4 | 3/4 | 3/4 | 3/4 | 3/4 |
| 150 ms after the last write | 0/4 | 0/4 | 3/4 | 3/4 | 3/4 |
| Until the first read | 0/4 | 3/4 | 3/4 | 3/4 | 2/3, 1 refused |
| Until 60 ms after the last read | 0/4 | 0/4 | 0/4 | 0/4 | 0/2, 2 refused |
| Both: 60 ms after the last read and 150 ms after the write | 0/4 | 0/4 | 0/4 | 0/4 | 0/2, 2 refused |

- A press waited 0.4 s at most and was then refused. The longest wait that was let through was 388 ms, for the app that reads after 300 ms.
- With a manager that honours the marker, the last two rows were also never wrong (apps at 40, 120 and 300 ms).
- With a manager that ignores the marker and polls every 20 ms, both had 3 of 4 wrong for apps at 120 and 300 ms, and none at 40 ms. Polling every 500 ms: none wrong at 40 and 120 ms; at 300 ms 1 of 4 and 2 of 4.
- Maccy ignores clips with the marker before it reads them (`docs/research/maccy-teardown.md`).
- Writing one large clip took 1.6, 66.6 and 154.4 ms at once, and 0.8, 2.9 and 4.1 ms as a promise, for 1, 50 and 200 MB. Promises are served on the main thread.

## Choice

A clip is promised, file links included, and the next one is written only 60 ms after the last read and at least 350 ms after the write. A press that would wait longer than 0.45 s is taken away with a note.

## Inferences and limits

- Orbit can't tell who read a clip. A manager that ignores the marker looks like the app, so with one of those and an app that takes longer than about a quarter of a second, a fast second press can still go wrong. The 350 ms floor helps there. It is longer than the 150 ms measured here and wasn't itself measured with such a manager.
- Orbit is told about the first read of each format only. The floor was 250 ms at first: an app that read the same format again after 300 ms got the next clip, and so did one that read a second format 100 ms after a slow first one. At 350 ms both get the first clip whole. An app that takes longer than that between reads can still get the next clip.
- That happened in 3 of 123 bursts of three presses with 2 or 5 busy threads for each core, and in none of 293 without added load. One burst of 560 failed in an earlier run whose log doesn't say how. The stand-in app's two reads were then 146 to 879 ms apart, and it shared Orbit's main thread, so a real app may do better or worse.
- No small way was found to keep the formats together there without making ordinary pasting worse, so it stays as it is. Orbit isn't told when an app has finished. Waiting until every format is read would hold up most second presses, because many apps read only one. A longer floor would have to pass the 0.45 s a press may wait, so fast presses would be refused. Orbit's own lateness could stand for a busy Mac, but it doesn't show what the other app is doing. These were weighed, not measured.
- An app that reads later than 1.5 s after ⌘V can get the clip twice: by then Orbit offers it again.
- A promised file link gave a sandboxed test reader access to the file, just as a link written at once did, one run each. Real sandboxed apps weren't tried. Orbit has to be running when the link is read.
- One run per combination, on a synthetic app. Real apps weren't tried. How long macOS lets an event tap wait wasn't measured.
