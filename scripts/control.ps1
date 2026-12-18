# Agent Pager - open or close the window from Claude or from a terminal.
#   control.ps1 open             open the window (or bring it back if hidden)
#   control.ps1 close            close it until the next Windows sign-in, like the X button
#   control.ps1 setup-terminal   let you type "agent-pager open" / "agent-pager close" in any terminal
#   control.ps1 remove-terminal  undo setup-terminal
param(
    [Parameter(Position = 0)][string]$Action,
    [string]$EnvKey = 'Environment'   # registry key under HKCU that holds the user PATH (changed only by tests)
)
$ErrorActionPreference = 'Stop'
if ($Action -notin 'open', 'close', 'setup-terminal', 'remove-terminal') {
    Write-Host 'Usage: agent-pager open | close'
    exit 1
}

$root   = Join-Path $env:USERPROFILE '.claude\agent-pager'
$binDir = Join-Path $root 'bin'
$closed = Join-Path $root 'closed-until-logon'
New-Item -ItemType Directory -Force $root | Out-Null

function Test-Running {
    $m = $null
    $r = [Threading.Mutex]::TryOpenExisting('Local\ClaudeAgentPager', [ref]$m)
    if ($m) { $m.Dispose() }
    return $r
}
function Wait-Until([scriptblock]$test, [int]$seconds) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $seconds) { if (& $test) { return $true }; Start-Sleep -Milliseconds 100 }
    return $false
}

if ($Action -in 'open', 'close') {
    Add-Type @'
using System; using System.Runtime.InteropServices;
public static class PagerControl {
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr FindWindow(string cls, string title);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern uint RegisterWindowMessage(string name);
    [DllImport("user32.dll")] static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    static IntPtr Find() { return FindWindow(null, "Claude Agent Pager"); }
    public static bool Exists()  { return Find() != IntPtr.Zero; }
    public static bool Visible() { IntPtr h = Find(); return h != IntPtr.Zero && IsWindowVisible(h); }
    public static bool Close()   { IntPtr h = Find(); return h != IntPtr.Zero && PostMessage(h, 0x0010, IntPtr.Zero, IntPtr.Zero); }
    public static bool Show()    { IntPtr h = Find(); return h != IntPtr.Zero && PostMessage(h, RegisterWindowMessage("ClaudeAgentPagerShow"), IntPtr.Zero, IntPtr.Zero); }
}
'@
}

# user PATH, read and written without expanding %VARIABLES% other programs put there
function Edit-UserPath([bool]$add) {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($EnvKey, $true)
    try {
        $old  = [string]$key.GetValue('Path', '', 'DoNotExpandEnvironmentNames')
        $kind = if ($key.GetValueNames() -contains 'Path') { $key.GetValueKind('Path') } else { [Microsoft.Win32.RegistryValueKind]::ExpandString }
        $has  = @($old -split ';' | Where-Object { $_.TrimEnd('\') -eq $binDir }).Count -gt 0
        if ($add -eq $has) { return }
        $new = if ($add) { if ($old) { $old.TrimEnd(';') + ';' + $binDir } else { $binDir } }
               else { @($old -split ';' | Where-Object { $_.TrimEnd('\') -ne $binDir }) -join ';' }
        $key.SetValue('Path', $new, $kind)
    } finally { $key.Close() }
    # clearing a variable that doesn't exist makes .NET tell Windows the environment changed
    [Environment]::SetEnvironmentVariable('AGENT_PAGER_REFRESH', $null, 'User')
}

switch ($Action) {
    'open' {
        if (Test-Running) {
            [void](Wait-Until { [PagerControl]::Exists() } 15)
            [void][PagerControl]::Show()
        } else {
            Remove-Item $closed -Force -ErrorAction SilentlyContinue
            $pager = Join-Path $PSScriptRoot 'pager.ps1'
            Start-Process "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -WindowStyle Hidden -ArgumentList @('-NoProfile', '-STA', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', "`"$pager`"")
        }
        if (-not (Wait-Until { [PagerControl]::Visible() } 15)) { Write-Host 'The Agent Pager window did not open.'; exit 1 }
        Write-Host 'Agent Pager is open.'
    }
    'close' {
        (Get-Date).ToString('o') | Set-Content $closed -Encoding UTF8
        if (Test-Running) {
            [void](Wait-Until { [PagerControl]::Exists() } 15)   # it may still be starting
            (Get-Date).ToString('o') | Set-Content $closed -Encoding UTF8
            [void][PagerControl]::Close()
            if (-not (Wait-Until { -not (Test-Running) } 10)) { Write-Host 'The Agent Pager window did not close.'; exit 1 }
        }
        Write-Host 'Agent Pager is closed. It stays closed until you next sign in to Windows, or until you open it.'
    }
    'setup-terminal' {
        New-Item -ItemType Directory -Force $binDir | Out-Null
        $cmd = "@powershell -NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" %*`r`n"
        # cmd.exe reads batch files in the OEM code page
        [IO.File]::WriteAllText((Join-Path $binDir 'agent-pager.cmd'), $cmd, [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage))
        Edit-UserPath $true
        Write-Host 'Done. In a new terminal you can now type: agent-pager open   or   agent-pager close'
    }
    'remove-terminal' {
        Edit-UserPath $false
        if (Test-Path $binDir) { Remove-Item $binDir -Recurse -Force }
        Write-Host 'Removed the agent-pager terminal command.'
    }
}
