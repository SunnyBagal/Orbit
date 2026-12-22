# AI chats extension

A small extension for Ardia and Brave. It tells the Mac app which AI chat sites are open in the browser, and nothing else about them.

- `extension/`: the extension itself, two files, no packages and no build step.
- `try/`: a stand-in for the app's helper, only for trying the extension before the app has one.
- `tests/`: run `node --test tests/*.test.js` in this folder. They use a made-up browser, never a real one.

The name people see is written once, in `extension/manifest.json` under `name`. The lowercase `com.sunnybagal.orbit.chats` is an internal address, not a name people see, and stays when the name changes.

## What it can see

Five sites: ChatGPT, Claude, Gemini, Grok (grok.com) and Higgsfield. Any page on one of them counts as an open chat, a settings page included, because the extension never looks at the page's address.

It asks the browser "which tabs match this site?" once per site and uses only the tab IDs in the answer. It never reads a tab's address, title or page. It is off in private windows.

| Permission | Why |
|---|---|
| Access to the five sites | Without it the browser won't say which tabs are on them. It is wider than the job: the browser words it as reading and changing data on those sites. The code does neither |
| `nativeMessaging` | To talk to the app's helper |
| `storage` | To remember each open tab's random number while the worker sleeps. Kept in memory, gone when the browser quits |

## The message

The extension sends one JSON object for each change, with exactly these four values:

```json
{"site": "claude", "state": "open", "tab": 4503599627370497, "time": 1800000000}
```

| Value | Meaning |
|---|---|
| `site` | `chatgpt`, `claude`, `gemini`, `grok` or `higgsfield` |
| `state` | `open` or `closed` |
| `tab` | A random whole number from 0 to 9007199254740991 (2^53 - 1). It is not the browser's tab ID. A tab that moves to another of the sites gets a new one |
| `time` | Whole seconds since 1970. For `open`, when the extension first saw the chat, so it can be in the past. For `closed`, when it saw it close |

There is no version number. A changed format gets a new helper name instead of `com.sunnybagal.orbit.chats`.

## Rules for the Mac side

The code is in `App/Sources/`: `ChatMessage` (the format), `ChatChannel` (the private channel and the signature checks), `ChatHelper` (the helper's loop), `BrowserChats` (the app's list of open chats) and `ChatRegistration` (the file for each browser). The helper itself is `ChatHelper/main.swift`, built as `chats-helper` beside the app's own program. The socket is `~/Library/Application Support/com.sunnybagal.orbit.chats/app.sock`. The app's pages don't use any of this yet.

**Connection**

1. The browser starts the helper when the first chat opens and keeps it until the last one closes. Each browser profile has its own helper.
2. Each message is a 4-byte length in the Mac's byte order, then that many bytes of UTF-8 JSON.
3. A new connection starts from nothing: the extension sends every open chat again. **When a connection ends, all of its chats are closed.** This covers a browser that quits or crashes, or an extension that is removed.
4. The helper never writes to standard output. The extension doesn't listen, so the app can't steer the browser.

**When the app isn't running**

5. The helper stays, keeps the latest message for each open chat in memory only, and waits for the app without polling: it watches the folder that holds the app's socket. When the app appears, it sends those messages.
6. If the helper is missing or stops, the extension tries again at the next tab event, at most every 30 seconds. It has no timer.

**Who is talking**

7. The registration file lists only this extension's ID, so the browser refuses other extensions. The helper also checks that its first argument is exactly `chrome-extension://knpoejacbomhehgdoejkffgljdofniak/`, and exits if not.
8. The helper checks that the program that started it is Ardia or Brave, by its code signature. This also tells the app which browser it is; the message doesn't.
9. The socket sits in a folder only the user can open. The app accepts a connection only from its own signed helper.
10. This stops other extensions and accidents, not a hostile program that already runs as the user: the ID comes from a public key anyone can copy into an extension of their own. So a message may only ever add or remove an "open" row. It must never start an action.

**Checking a message**

11. Refuse anything over 1,024 bytes, any missing or extra value, an unknown site or state, a number out of range, or a time more than a minute ahead. Close that connection and drop its chats.
12. At most 200 open chats for each connection. A `closed` for an unknown number is ignored. A repeated `open` changes nothing.
13. Keep chats in memory only. Don't log or save them.

**What people see**

14. The only state is "open". Never "working", "waiting", "idle" or "finished": the extension can't know. After closing, the row goes or says "closed".
15. With no connection, say "not connected" or show nothing. Don't say that no chat is open: it may only mean the extension is off.

## Registering the helper

One file for each browser, written when the person turns the feature on:

| Browser | Folder in `~/Library/Application Support/` |
|---|---|
| Ardia | `com.ardia.browser/Chromium/NativeMessagingHosts/` |
| Brave | `Google/Chrome/NativeMessagingHosts/` (Brave looks in Chrome's folder) |

The file is `com.sunnybagal.orbit.chats.json`. `try/setup.js` shows its contents; the app's version has the full path of the helper inside the app. Turning the feature off deletes only that file, and only if it still says exactly what the app wrote. The person removes the extension in the browser.

A web store may give the extension another ID. Then that ID must be added to the file and to rule 7.
