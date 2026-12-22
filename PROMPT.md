# Prompts for Claude Code

Copy one of the prompts below into Claude Code (desktop app or terminal).
Prompt 2 needs a copy of this repository on your PC: replace `<FOLDER>` with where you put it.

---

## 1. Install Agent Pager as a plugin (for yourself)

```
Please install the Agent Pager plugin from https://github.com/akashghadge/agent-pager for me.

1. Check that I'm on Windows. If not, stop and tell me: Agent Pager is Windows-only.
2. Check %USERPROFILE%\.claude\settings.json for hooks whose command contains
   "agent-pager\hook.ps1" or "agent-pager/hook.ps1". Those are from an older manual install.
   If any exist, tell me, and ask before removing them in step 4.
3. Run: claude plugin marketplace add akashghadge/agent-pager
   The files are now in %USERPROFILE%\.claude\plugins\marketplaces\agent-pager.
   Read README.md and hooks\hooks.json there and tell me in two lines what it will do.
4. If step 2 found old hooks and I said yes, run uninstall.ps1 -KeepData from that folder
   with powershell -ExecutionPolicy Bypass -File, so events aren't recorded twice.
   -KeepData keeps my settings.
5. Run: claude plugin install agent-pager@agent-pager
6. Run: claude plugin list   and confirm agent-pager is installed and enabled.
7. Tell me to start a NEW Claude session: the Agent Pager window should open in the bottom-right
   corner by itself, and new sessions will appear in it.
   Remind me of the shortcuts: Ctrl+Alt+J (open the session waiting for me), Ctrl+Alt+K (show/hide),
   Ctrl+Alt+1 to 9 (open the session in that row), Ctrl+Alt+Right / Left (next / previous session).
```

---

## 2. Install without the plugin system (manual)

```
Agent Pager is in <FOLDER>. Please install it manually.
Read <FOLDER>\install.ps1 first and tell me in two lines what it changes. Then run:
powershell -ExecutionPolicy Bypass -File "<FOLDER>\install.ps1"
Show me the output, and tell me to start a new Claude session to see it work.
Ask me whether I also want it to open at Windows login (that's the -Startup switch).
```

---

## 3. Uninstall

```
Please uninstall Agent Pager. If it was installed as a plugin, run:
claude plugin uninstall agent-pager@agent-pager
Then run this, which also closes the Agent Pager window and removes any hooks a manual install
left in %USERPROFILE%\.claude\settings.json:
powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\.claude\plugins\marketplaces\agent-pager\uninstall.ps1"
(for a manual install, use uninstall.ps1 from the folder I installed it from)
Ask me first whether to keep my settings (then add -KeepData).
```
