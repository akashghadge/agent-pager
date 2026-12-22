# Agent Pager

**[Website, demo video and guide: agent-pager.akashghadge.com](https://agent-pager.akashghadge.com)**

Give Claude a task, go do something else. Agent Pager is a small always-on-top window
(bottom-right of your screen) that shows **every Claude Code session**, in the Claude desktop
app and in terminals, and tells you when one **finishes** or **needs you**.

**Windows 10/11 only.** No installs needed: it uses the PowerShell that ships with Windows.

## What it does

| | |
|---|---|
| 🟠 **Needs you** | Claude is waiting for a permission, an answer or a plan approval. Sorted to the top. |
| 🟢 **Done** | Shows the first line of Claude's answer, so you can decide whether to switch now. |
| 🔴 **Failed** | Claude stopped because of an error, such as a usage limit. |
| 🔵 **Working** | Shows the current step: "Editing api.py", "Searching the web", "Running tests"... |
| ⚪ **Stopped** | You pressed Esc. No alert, just so you know it isn't working. |

- **Same names as in Claude:** each row shows the session's own title, and follows when you rename it.
  Until Claude has named a session, you see the start of your first message.
- **Click a row** to open that exact session (desktop app), or its terminal window and tab.
- **↩ "Bring me back"**: turn it on for a session and, when that session finishes or needs you,
  a 5-second countdown (with **Go now** / **Cancel**) appears, then the pager switches you to it.
- **Take me back:** after you reply, the window you were in before comes back, with the same countdown. It waits while you
  type, and stops if you click Cancel, carry on working in Claude or switch windows yourself.
- **Shortcuts** (they work from any app):

  | Keys | Does |
  |---|---|
  | `Ctrl+Alt+J` | Opens the session that has waited longest for you |
  | `Ctrl+Alt+K` | Shows / hides the window |
  | `Ctrl+Alt+1` to `9` | Opens the session in that row (number row or number pad). Each row shows its number. |
  | `Ctrl+Alt+Right` / `Ctrl+Alt+Left` | Opens the next / previous session in the list, starting from the one you opened last |

  You hear a beep if there is no session for that key. On keyboard layouts where `Ctrl+Alt+` a number types a
  symbol (such as `@` or `{`), turn off *number shortcuts* in the settings so you can still type it.
- **Fades when unused:** after 30 seconds without use the window becomes see-through, so it doesn't cover your work.
  It turns solid again when you point at it, use a shortcut, or a session finishes, fails or needs you.
- **Right-click a row:** mark seen, hide, stop tracking this session, or stop tracking its folder.
- **Right-click the header:** quiet times, bring-me-back for every session, track everything again, settings.
- **Quiet time:** click the bell for 30 minutes without sounds, pop-ups or bring-me-back. Right-click the header
  for 1 hour or until you turn alerts back on. The list keeps updating meanwhile.
- **Old sessions leave by themselves:** 2 hours after you saw or stopped them, 12 hours if you never looked. One that
  needs you stays up to 3 days. Right-click the header to clear finished ones now. They come back when used again.
- **Settings:** click the gear.
- **The cat** shows how things are going: it taps along while Claude works, waves when a session needs you, hops when one
  finishes and sleeps when nothing is going on. Click to pet it. You can turn it off in the settings.
- **Background work:** a finished session also shows how many tasks were still running in the background when Claude replied.
- Follows you across Windows virtual desktops and remembers where you dragged it. Plays a sound on changes. Collapse it to a thin bar with **–**.
- **✕ quits** the window, and it stays closed until you next sign in to Windows or open it yourself (see below).

## Open and close it

**In Claude** (terminal or desktop app, plugin install):

| Type | Does |
|---|---|
| `/agent-pager:open` | Opens the window, or brings it back if it's hidden |
| `/agent-pager:close` | Closes it until you next sign in to Windows, like **✕** |

**In a plain terminal:** run this once (plugin install), then open a new terminal:

```powershell
powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\.claude\plugins\marketplaces\agent-pager\scripts\control.ps1" setup-terminal
```

From then on, `agent-pager open` and `agent-pager close` work in any terminal. This adds one folder to
your user PATH; `uninstall.ps1` removes it, or run the same command with `remove-terminal`.
For a manual install, use `$env:USERPROFILE\.claude\agent-pager\control.ps1` as the path.

## Install: option A, as a Claude Code plugin (recommended)

In a terminal:

```powershell
claude plugin marketplace add akashghadge/agent-pager
claude plugin install agent-pager@agent-pager
```

Or paste the prompt from [PROMPT.md](PROMPT.md) into Claude Code and let Claude do it.
Start a new Claude session and the window opens by itself.

**Update:** run the three commands below one after the other (your settings are kept), then start a new Claude session and type
`/agent-pager:close` and `/agent-pager:open`, because an open window keeps running the old version.

```powershell
claude plugin marketplace update agent-pager
claude plugin uninstall agent-pager@agent-pager
claude plugin install agent-pager@agent-pager
```

The plugin's files, including `uninstall.ps1`, are in
`%USERPROFILE%\.claude\plugins\marketplaces\agent-pager`.

## Install: option B, manual

Download or clone this repository, then in its folder:

```powershell
powershell -ExecutionPolicy Bypass -File install.ps1            # install and start
powershell -ExecutionPolicy Bypass -File install.ps1 -Startup   # also open at Windows login
```

This copies the scripts to `%USERPROFILE%\.claude\agent-pager\` and adds hooks to
`%USERPROFILE%\.claude\settings.json` (a backup is saved next to it).

**Use A or B, not both,** or every event is recorded twice.

## Settings

Click the gear in the window. Everything is stored in `%USERPROFILE%\.claude\agent-pager\config.json`
(right-click the header → *Open settings file*). Changes in the file are picked up within a few seconds.

| Setting | Default | Meaning |
|---|---|---|
| `toast_cli_sessions` | `true` | Windows pop-up for terminal sessions |
| `toast_desktop_sessions` | `false` | Pop-up for desktop-app sessions (the app already shows its own banners) |
| `sound` | `true` | Sound when a session finishes or needs you |
| `snooze_until` | empty | Set by quiet time: a date and time, or `off` until you turn alerts back on |
| `start_collapsed` | `false` | Start as a thin bar |
| `show_cat` | `true` | The cat on top of the window (it stays still if Windows animations are off) |
| `hide_after_hours` | `12` | Hide sessions untouched this long |
| `hide_seen_after_hours` | `2` | The same, for sessions you have seen or stopped |
| `ignore_folders` | `[]` | Never track sessions in these folders |
| `hotkey_jump` / `hotkey_toggle` | `Ctrl+Alt+J` / `Ctrl+Alt+K` | Shortcut keys |
| `hotkey_next` / `hotkey_prev` | `Ctrl+Alt+Right` / `Ctrl+Alt+Left` | Open the next / previous session (empty = off) |
| `number_hotkeys` | `true` | `Ctrl+Alt+1` to `9` open the session in that row. Turn off if those keys type symbols on your keyboard |
| `fade_after_seconds` | `30` | Fade the window when it hasn't been used this long (whole seconds, 0 = never, up to 3600) |
| `fade_opacity` | `35` | How visible it stays when faded, in percent (10 to 100) |
| `auto_return_all` | `false` | Bring me back for every session |
| `auto_return_delay_seconds` | `5` | Countdown before switching (0 = immediately; going back always waits 1 second) |
| `take_me_back` | `true` | After you reply, go back to the window you were in before |
| `auto_start_pager` | `true` | Plugin: open the window when a Claude session starts |

## Uninstall

- Plugin: `claude plugin uninstall agent-pager@agent-pager`. This removes the hooks only: the window
  keeps running and your settings stay in `%USERPROFILE%\.claude\agent-pager\`. To close the window and
  delete that folder too, also run `uninstall.ps1` from the plugin's files (path above):
  `powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\.claude\plugins\marketplaces\agent-pager\uninstall.ps1"`
- Manual: `powershell -ExecutionPolicy Bypass -File uninstall.ps1` (add `-KeepData` to keep your settings)

## Good to know

- Only sessions started **after** installing show up. Restart sessions that were already open.
- Opening the exact desktop-app session uses the Claude app's `claude://code/continue` link, which
  is not officially documented and could change in a future app update.
- Terminal sessions open the exact window and tab in Windows Terminal. If you renamed the tab yourself,
  or split it into panes, you get the right window but may have to pick the tab or pane.
- **VS Code and Cursor:** for Claude in the editor's terminal you get the right editor window, but have to pick
  the terminal yourself. For the Claude extension, the pager also opens the session's tab (the editor may ask
  once whether to allow the link).
- If no window can be found for a session, you hear a beep.
- Hooks run in the background (`async`), so they never slow Claude down. All state stays on your PC
  in `%USERPROFILE%\.claude\agent-pager\sessions\`; nothing is sent anywhere.
  Stored per session: its folder, the start of your last message and one line of Claude's reply. Deleted when the
  session ends, or after 3 days.

## Files

```
.claude-plugin/plugin.json       plugin manifest
.claude-plugin/marketplace.json  lets "claude plugin marketplace add" find it
hooks/hooks.json                 the Claude Code hooks (plugin install)
commands/open.md, close.md        the /agent-pager:open and /agent-pager:close commands
scripts/control.ps1              opens and closes the window, sets up the terminal command
scripts/hook.ps1                 records each session's state
scripts/pager.ps1                the window
scripts/start-pager.vbs          opens the window without a console
install.ps1 / uninstall.ps1      manual install
PROMPT.md                        prompts to paste into Claude Code
.claude-plugin/icon.png          plugin icon
```

## License

[MIT](LICENSE)
