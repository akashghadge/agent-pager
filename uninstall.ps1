# Agent Pager - removes the manual install (for the plugin: /plugin uninstall agent-pager).
#   powershell -ExecutionPolicy Bypass -File uninstall.ps1             remove hooks, window, startup entry and files
#   powershell -ExecutionPolicy Bypass -File uninstall.ps1 -KeepData   keep ~/.claude/agent-pager (settings, scripts)
param([switch]$KeepData)
$ErrorActionPreference = 'Stop'

$target = Join-Path $env:USERPROFILE '.claude\agent-pager'
$settingsFile = Join-Path $env:USERPROFILE '.claude\settings.json'

# ---- stop the window ----
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
    Where-Object { $_.CommandLine -match 'agent-pager.*pager\.ps1|-File\s+"?pager\.ps1' -and $_.ProcessId -ne $PID } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue; Write-Host "Stopped pager window (pid $($_.ProcessId))" }

# The same hook groups without Agent Pager's own hook; other hooks in a group are kept.
function Remove-OurHooks($groups) {
    foreach ($g in @($groups)) {
        if (-not $g) { continue }
        $others = @($g.hooks | Where-Object { $_ -and $_.command -notmatch 'agent-pager[\\/]+(scripts[\\/]+)?hook\.ps1' })
        if ($others.Count -eq @($g.hooks).Count) { $g }
        elseif ($others.Count) { $g.hooks = $others; $g }
    }
}

# ---- remove our hooks from settings.json (backup first) ----
if (Test-Path $settingsFile) {
    Copy-Item $settingsFile "$settingsFile.before-agent-pager-uninstall.bak" -Force
    $s = Get-Content $settingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($s.PSObject.Properties['hooks']) {
        foreach ($p in @($s.hooks.PSObject.Properties)) {
            $keep = @(Remove-OurHooks $p.Value)
            if ($keep.Count) { $s.hooks | Add-Member -Force NoteProperty $p.Name $keep } else { $s.hooks.PSObject.Properties.Remove($p.Name) }
        }
        if (-not @($s.hooks.PSObject.Properties).Count) { $s.PSObject.Properties.Remove('hooks') }
        # UTF-8 without a BOM (Set-Content -Encoding UTF8 on Windows PowerShell 5.1 adds one)
        [IO.File]::WriteAllText($settingsFile, ($s | ConvertTo-Json -Depth 30), (New-Object Text.UTF8Encoding $false))
        Write-Host "Removed Agent Pager hooks from $settingsFile"
    }
}

# ---- startup shortcut ----
$sf = [Environment]::GetFolderPath('Startup')
$lnk = if ($sf) { Join-Path $sf 'Claude Agent Pager.lnk' } else { $null }
if ($lnk -and (Test-Path $lnk)) { Remove-Item $lnk -Force; Write-Host "Removed from Windows startup" }

# ---- "agent-pager" terminal command ----
$control = Join-Path $PSScriptRoot 'scripts\control.ps1'
if ((Test-Path (Join-Path $target 'bin')) -and (Test-Path $control)) { & $control remove-terminal }

# ---- files ----
if (-not $KeepData -and (Test-Path $target)) {
    Start-Sleep -Milliseconds 500
    Remove-Item $target -Recurse -Force
    Write-Host "Deleted $target"
}
Write-Host "Agent Pager removed. Restart open Claude sessions to drop the hooks there too."
