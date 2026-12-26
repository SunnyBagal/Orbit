# Uninstall Soltro

Dragging the app to the Trash isn't enough: your history and settings stay behind. Do the steps in this order. Steps 1 to 3 need Soltro to still be there.

**Save first what you want to keep.** Step 5 deletes your history, pinned clips included, and nothing brings it back.

## 1. Disconnect coding agents

Skip this if you never connected one.

1. Open Soltro's **Settings → General → Agents**.
2. Press **Disconnect…** beside each Claude Code folder, look at the change, and confirm. **Do this before you delete the app.** Your Claude Code status line runs inside Soltro's helper and would be gone without it.
3. Turn off **Show T3 Code threads** and wait until it says that no key is left in the keychain. If it says that T3 Code still lists Soltro, remove it in T3 Code under Settings, Sharing & access.

Codex needs nothing: Soltro changes no Codex setting.

## 2. Turn off the login item

In **Settings → General → Startup**, turn off **Launch at login**.

## 3. Quit

Choose **Quit Soltro** in its menu-bar menu.

## 4. Delete the app

Move Soltro from the Applications folder to the Trash.

## 5. Delete what it kept

In Finder choose **Go → Go to Folder…**, paste each path, and move the folder to the Trash if it's there:

| Path | What it is |
| --- | --- |
| `~/Library/Application Support/Orbit` | Your clipboard history |
| `~/Library/Application Support/com.sunnybagal.orbit.agents` | Token counts, and the connection to Claude Code |

Only these exact names. Then empty the Trash.

Files you saved from Soltro are yours, so decide yourself. Texts, files and ZIP archives are in `~/Documents/Orbit Secure Texts`, or in a folder `Orbit Secure Texts` inside the one you chose in Settings. Images are in your screenshot folder, on the Desktop or in the folder you chose for them. What you saved to a place you picked is there.

## 6. Delete settings and permissions

Paste these lines into Terminal. They touch Soltro only:

```sh
defaults delete com.sunnybagal.orbit
tccutil reset Accessibility com.sunnybagal.orbit
tccutil reset Calendar com.sunnybagal.orbit
```

The first deletes Soltro's settings, shelves and shortcut. The others take back its permissions. If a line says that it found nothing, there was nothing to remove. If Soltro is still in the list under **System Settings → Privacy & Security → Accessibility**, select it and press **−**.

## 7. What can be left

- **`settings.json.before-orbit`** in each Claude Code folder you connected, perhaps with a number behind it. It's your old settings file. Delete it once you've seen that Claude Code works. Don't delete `settings.json` itself.
- **Rules you added with *Always*.** They belong to Claude Code and Codex and still count. Claude Code shows its rules with `/permissions`. Codex keeps them in `rules/default.rules` in its folder.
- **The key for T3 Code**, if you skipped step 1. Open Keychain Access, search for `Orbit: T3 Code` and delete that entry.
- **The browser extension**, if you loaded it by hand. Remove it on the browser's extensions page.
- **Old backups.** Time Machine skips the history unless you changed that setting.
- **Notes in the macOS log.** They hold no clipboard content, and macOS deletes them in time.

## If the app is already gone

If Claude Code shows errors from `agents-helper` or your status line is missing, the simplest way is to install Soltro again, do step 1, and go on from there.

By hand: quit Claude Code, open `settings.json` in the folder you connected (usually `~/.claude`), and keep a copy of it. Then change only this:

1. **`hooks`**: take out each entry whose `command` ends in `Orbit.app/Contents/MacOS/agents-helper` and whose `args` are `["orbit-hook"]`. Leave all others.
2. **`statusLine`**: if its `command` has `agents-helper' orbit-status`, look at what comes behind that. If there is a quoted command, it's your own old one: put it back without the outer quotes. If nothing follows, take out the whole `statusLine`.
3. **`env`**: only if `OTEL_EXPORTER_OTLP_LOGS_HEADERS` starts with `Authorization=Bearer orbit-`, take out these: `CLAUDE_CODE_ENABLE_TELEMETRY`, `OTEL_LOGS_EXPORTER`, `OTEL_EXPORTER_OTLP_LOGS_PROTOCOL`, `OTEL_EXPORTER_OTLP_LOGS_ENDPOINT` and `OTEL_EXPORTER_OTLP_LOGS_HEADERS`. If you have added other `OTEL_` settings since, keep the first one.

The file has to stay valid JSON, so mind the commas. If nothing else has changed since you connected, `settings.json.before-orbit` is the same file from before, and you can put it back instead.
