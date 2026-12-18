' Starts the Claude Agent Pager with no console window
CreateObject("WScript.Shell").Run "powershell -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & CreateObject("Scripting.FileSystemObject").GetParentFolderName(WScript.ScriptFullName) & "\pager.ps1""", 0, False
