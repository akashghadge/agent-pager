# Agent Pager - manual installer (use this OR the plugin, not both).
#   powershell -ExecutionPolicy Bypass -File install.ps1            install + start the window
#   powershell -ExecutionPolicy Bypass -File install.ps1 -Startup   also open it at Windows login
param([switch]$Startup)
$ErrorActionPreference = 'Stop'

$src    = Join-Path $PSScriptRoot 'scripts'
$target = Join-Path $env:USERPROFILE '.claude\agent-pager'
$settingsFile = Join-Path $env:USERPROFILE '.claude\settings.json'

Write-Host "Installing Agent Pager to $target"
New-Item -ItemType Directory -Force $target | Out-Null
Copy-Item (Join-Path $src '*') $target -Force

# ---- add the hooks to ~/.claude/settings.json (backup first) ----
if (Test-Path $settingsFile) {
    $backup = "$settingsFile.before-agent-pager.bak"
    Copy-Item $settingsFile $backup -Force
    Write-Host "Backed up settings to $backup"
    $s = Get-Content $settingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
} else {
    New-Item -ItemType Directory -Force (Split-Path $settingsFile) | Out-Null
    $s = [pscustomobject]@{}
}
if (-not $s.PSObject.Properties['hooks']) { $s | Add-Member NoteProperty hooks ([pscustomobject]@{}) }

$hookPath = (Join-Path $target 'hook.ps1') -replace '\\', '/'
$cmd = "powershell -NoProfile -ExecutionPolicy Bypass -File `"$hookPath`""
# The same hook groups without Agent Pager's own hook; other hooks in a group are kept.
function Remove-OurHooks($groups) {
    foreach ($g in @($groups)) {
        if (-not $g) { continue }
        $others = @($g.hooks | Where-Object { $_ -and $_.command -notmatch 'agent-pager[\\/]+(scripts[\\/]+)?hook\.ps1' })
        if ($others.Count -eq @($g.hooks).Count) { $g }
        elseif ($others.Count) { $g.hooks = $others; $g }
    }
}

$events = [ordered]@{
    SessionStart = $null; UserPromptSubmit = $null; Stop = $null; StopFailure = $null; Notification = $null; SessionEnd = $null
    PreToolUse = 'AskUserQuestion|ExitPlanMode'
}
foreach ($ev in $events.Keys) {
    $existing = @()
    if ($s.hooks.PSObject.Properties[$ev]) { $existing = @(Remove-OurHooks $s.hooks.$ev) }
    $entry = [ordered]@{}
    if ($events[$ev]) { $entry.matcher = $events[$ev] }
    $entry.hooks = @([ordered]@{ type = 'command'; command = $cmd; timeout = 10; async = $true })
    $list = @($existing) + @([pscustomobject]$entry)
    $s.hooks | Add-Member -Force NoteProperty $ev $list
}
# UTF-8 without a BOM (Set-Content -Encoding UTF8 on Windows PowerShell 5.1 adds one)
[IO.File]::WriteAllText($settingsFile, ($s | ConvertTo-Json -Depth 30), (New-Object Text.UTF8Encoding $false))
Write-Host "Added Agent Pager hooks to $settingsFile"

# ---- optional: open at Windows login ----
if ($Startup -and [Environment]::GetFolderPath('Startup')) {
    $lnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'Claude Agent Pager.lnk'
    $sh = New-Object -ComObject WScript.Shell
    $sc = $sh.CreateShortcut($lnk)
    $sc.TargetPath = 'wscript.exe'
    $sc.Arguments = "`"$(Join-Path $target 'start-pager.vbs')`""
    $sc.Save()
    Write-Host "Added to Windows startup: $lnk"
}

# ---- start it now ----
Start-Process wscript.exe -ArgumentList "`"$(Join-Path $target 'start-pager.vbs')`""
Write-Host ""
Write-Host "Done. The Agent Pager window is in the bottom-right corner."
Write-Host "Claude sessions you start from now on will appear in it (already-open sessions won't)."
Write-Host "Shortcuts: Ctrl+Alt+J = open the session waiting for you, Ctrl+Alt+K = show/hide."
