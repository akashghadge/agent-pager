---
description: Close the Agent Pager window until you next sign in to Windows
allowed-tools: Bash(powershell:*)
disable-model-invocation: true
---

!`powershell -NoProfile -ExecutionPolicy Bypass -File "${CLAUDE_PLUGIN_ROOT}/scripts/control.ps1" close`

The command above has already run. Repeat its result to the user in one short sentence. Don't run anything else.
