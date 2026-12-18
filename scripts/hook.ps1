# Agent Pager - Claude Code hook.
# Records each session's state in ~/.claude/agent-pager/sessions/<session_id>.json
# so the pager widget can show every session at a glance.
# Must be fast and must never break Claude: all errors are swallowed, exit 0.
$ErrorActionPreference = 'SilentlyContinue'
$lock = $null
try {
    # when Claude fired this event: our process start time. Hooks run async, so events
    # for one session can finish out of order; this tells us which one is newer.
    $hookStart = (Get-Process -Id $PID).StartTime
    if (-not $hookStart) { $hookStart = Get-Date }
    $hookStartIso = $hookStart.ToString('o')

    # Claude sends UTF-8; [Console]::In would decode it with the PC's legacy code page
    $raw = (New-Object IO.StreamReader([Console]::OpenStandardInput(), (New-Object Text.UTF8Encoding $false))).ReadToEnd()
    if (-not $raw) { exit 0 }
    $in = $raw | ConvertFrom-Json
    $sid = [string]$in.session_id
    if (-not $sid -or $sid -notmatch '^[A-Za-z0-9_-]{1,100}$') { exit 0 }

    $root    = Join-Path $env:USERPROFILE '.claude\agent-pager'
    $dir     = Join-Path $root 'sessions'
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
    $file    = Join-Path $dir "$sid.json"
    $muted   = Join-Path $dir "$sid.muted"
    $ended   = Join-Path $dir "$sid.ended"
    $cfgFile = Join-Path $root 'config.json'
    $cfg = $null
    if (Test-Path $cfgFile) { $cfg = Get-Content $cfgFile -Raw -Encoding UTF8 | ConvertFrom-Json }

    $hookEvent = [string]$in.hook_event_name

    # Open the pager window when a session starts. Skipped when it is already running,
    # when "auto_start_pager": false is set in config.json, or when you closed it with X
    # (it then stays closed until you next sign in to Windows, or start it yourself).
    if ($hookEvent -eq 'SessionStart') {
        Remove-Item $ended -Force   # a resumed session is live again
        $pager = Join-Path $PSScriptRoot 'pager.ps1'
        $running = $null
        $isRunning = [Threading.Mutex]::TryOpenExisting('Local\ClaudeAgentPager', [ref]$running)
        if ($running) { $running.Dispose() }
        $auto = -not ($cfg -and $cfg.auto_start_pager -eq $false)
        $closedFile = Join-Path $root 'closed-until-logon'
        if ($auto -and -not $isRunning -and (Test-Path $closedFile)) {
            $mySession = (Get-Process -Id $PID).SessionId
            $logon = (Get-Process -Name explorer | Where-Object { $_.SessionId -eq $mySession } | Sort-Object StartTime | Select-Object -First 1).StartTime
            $closedAt = [datetime]((Get-Content $closedFile -Raw).Trim())
            if ($logon -and $closedAt -gt $logon) { $auto = $false } else { Remove-Item $closedFile -Force }
        }
        if ($auto -and -not $isRunning -and (Test-Path $pager)) {
            try { Start-Process powershell.exe -WindowStyle Hidden -ArgumentList @('-NoProfile', '-STA', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', "`"$pager`"") } catch { }
        }
    }

    # one hook at a time per session, so two events never overwrite each other
    $lock = New-Object Threading.Mutex($false, "Local\ClaudeAgentPager-$sid")
    try { if (-not $lock.WaitOne(8000)) { $lock.Dispose(); $lock = $null; exit 0 } }
    catch [Threading.AbandonedMutexException] { }   # previous holder died; we own it now

    if ($hookEvent -eq 'SessionEnd') {
        Remove-Item $file, $muted, (Join-Path $dir "$sid.autoreturn") -Force
        # tombstone, so a late async hook for this session can't bring it back
        Set-Content -Path $ended -Value $hookStartIso -Encoding UTF8
        exit 0
    }
    if (Test-Path $ended) { exit 0 }

    # stopped tracking this session from the pager?
    if (Test-Path $muted) { exit 0 }
    # or the whole folder (config.json: ignore_folders)
    if ($cfg) {
        $cwdN = ([string]$in.cwd).TrimEnd('\').ToLower()
        foreach ($f in @($cfg.ignore_folders)) {
            if (-not $f) { continue }
            $fN = ([string]$f).TrimEnd('\').ToLower()
            if ($cwdN -eq $fN -or $cwdN.StartsWith("$fN\")) { Remove-Item $file -Force; exit 0 }
        }
    }

    # Load previous state (keeps the label / first prompt)
    $st = $null
    if (Test-Path $file) { $st = Get-Content $file -Raw -Encoding UTF8 | ConvertFrom-Json }
    if (-not $st) {
        $st = [pscustomobject]@{ session_id = $sid; label = ''; prompt = ''; state = 'idle'; message = ''; since = ''; updated = ''; event_at = ''; cwd = ''; transcript = ''; source = ''; host_session = '' }
    }
    # a newer event already wrote this file: ours is stale, drop it
    if ($st.PSObject.Properties['event_at'] -and $st.event_at -and ([datetime]$st.event_at) -gt $hookStart) { exit 0 }

    $now = (Get-Date).ToString('o')
    $st.cwd = [string]$in.cwd
    $st.transcript = [string]$in.transcript_path
    $st.source = if ($env:CLAUDE_CODE_ENTRYPOINT) { $env:CLAUDE_CODE_ENTRYPOINT } else { 'cli' }
    if ($env:CLAUDE_CODE_HOST_SESSION_ID) { $st.host_session = $env:CLAUDE_CODE_HOST_SESSION_ID }

    # Terminal sessions: remember which window they live in (first process up the tree
    # that owns a window). Tried again on later events, up to 3 times, if none was found.
    $tries   = if ($st.PSObject.Properties['window_tries']) { [int]$st.window_tries } else { 0 }
    $haveWin = $st.PSObject.Properties['window_pid'] -and [int]$st.window_pid -ne 0
    if ($st.source -ne 'claude-desktop' -and -not $haveWin -and $tries -lt 3) {
        $wp = 0; $cur = $PID
        try {
            for ($i = 0; $i -lt 12 -and $cur; $i++) {
                $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$cur"
                if (-not $proc) { break }
                $gp = Get-Process -Id $cur -ErrorAction SilentlyContinue
                if ($gp -and $gp.MainWindowHandle -ne 0) { $wp = $cur; break }
                $cur = $proc.ParentProcessId
            }
        } catch { }   # never let window lookup stop the state from being saved
        $st | Add-Member -Force NoteProperty window_pid $wp
        $st | Add-Member -Force NoteProperty window_tries ($tries + 1)
    }

    function Short([string]$s, [int]$n) {
        $s = ($s -replace '\s+', ' ').Trim()
        if ($s.Length -gt $n) { $s.Substring(0, $n - 1) + [char]0x2026 } else { $s }
    }

    # Claude's last text reply, cut to one readable line
    function Get-LastReply {
        $txt = [string]$in.last_assistant_message
        if (-not $txt -and $in.transcript_path -and (Test-Path $in.transcript_path)) {
            Start-Sleep -Milliseconds 400   # let the final message flush
            $fs = [IO.File]::Open($in.transcript_path, 'Open', 'Read', 'ReadWrite,Delete')
            try {
                $n = [Math]::Min($fs.Length, 524288); [void]$fs.Seek(-$n, 'End')
                $buf = New-Object byte[] $n; [void]$fs.Read($buf, 0, $n)
            } finally { $fs.Close() }
            $lines = [Text.Encoding]::UTF8.GetString($buf) -split "`n"; $parsed = 0
            for ($i = $lines.Count - 1; $i -ge 1; $i--) {
                if ($lines[$i] -notmatch '"role":"(assistant|user)"') { continue }
                if ((++$parsed) -gt 80) { break }
                try { $d = $lines[$i] | ConvertFrom-Json } catch { continue }
                if ($d.isSidechain) { continue }
                if ($d.type -eq 'user') {
                    # a real prompt (not a tool result) marks the start of this turn
                    if (-not @($d.message.content | Where-Object { $_.type -eq 'tool_result' }).Count) { break }
                    continue
                }
                if ($d.type -ne 'assistant') { continue }
                $t = @($d.message.content | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text }) -join ' '
                if ($t.Trim()) { $txt = $t; break }
            }
        }
        if (-not $txt) { return '' }
        $txt = $txt -replace '\[([^\]]+)\]\([^)]*\)', '$1' -replace '[`*_#>|]', '' -replace '\s+', ' '
        $txt = $txt.Trim()
        # first sentence, or the first ~110 characters
        if ($txt -match '^(.{25,140}?[.!?])(\s|$)') { $txt = $Matches[1] }
        return (Short $txt 110)
    }

    $newState = $null; $msg = ''
    switch ($hookEvent) {
        'UserPromptSubmit' {
            $p = [string]$in.prompt
            # Wake-ups the app sends itself (side-session events etc.) start with a known tag
            # or a dashed tag name. A prompt that just begins with pasted HTML/XML still counts.
            $isWake = $p -match '^\s*<(wake|relay|task-notification|system-reminder|command-[\w-]+|local-command-[\w-]+|[a-z]+(-[a-z0-9]+)+)[\s>/]'
            if (-not $isWake) {
                $st.prompt = Short $p 140
                # first real prompt names the session (replaces the folder-name placeholder)
                $fromCwd = $st.PSObject.Properties['label_from_cwd'] -and $st.label_from_cwd
                if (-not $st.label -or $fromCwd) { $st.label = Short $p 60; $st | Add-Member -Force NoteProperty label_from_cwd $false }
            }
            $newState = 'working'
        }
        'Stop' {
            $newState = 'done'
            $msg = Get-LastReply
            if (-not $msg) { $msg = 'Finished - ready for you' }
        }
        'Notification' {
            $m = [string]$in.message
            $type = [string]$in.notification_type
            if ($type -eq 'idle_prompt' -or (-not $type -and $m -match 'waiting for your input')) {
                # idle reminder - only matters if we were not already done
                if ($st.state -ne 'done') { $newState = 'done'; $msg = 'Waiting for your input' }
            } elseif (-not $type -or $type -in 'permission_prompt', 'elicitation_dialog') {
                $newState = 'needs'; $msg = Short $m 120
            }
            # other types (auth_success, ...) don't need you: ignored
        }
        'PreToolUse' {
            # tools that stop and ask the user something
            $newState = 'needs'
            $msg = if ($in.tool_name -eq 'ExitPlanMode') { 'Plan ready - needs your approval' } else { 'Has a question for you' }
        }
        'SessionStart' { if (-not $st.since) { $newState = 'idle' } }
    }
    if (-not $newState) { exit 0 }

    if ($st.state -ne $newState -or -not $st.since) { $st.since = $now }
    $st.state = $newState
    $st.message = $msg
    $st.updated = $now
    $st | Add-Member -Force NoteProperty event_at $hookStartIso
    if (-not $st.label) { $st.label = Split-Path ([string]$in.cwd) -Leaf; $st | Add-Member -Force NoteProperty label_from_cwd $true }

    # atomic write so the widget never reads half a file (temp name unique to this hook)
    $tmp = "$file.$PID.tmp"
    $st | ConvertTo-Json -Compress | Set-Content -Path $tmp -Encoding UTF8
    Move-Item -Force $tmp $file
    if (Test-Path $tmp) { Remove-Item $tmp -Force }
} catch { }
finally {
    if ($lock) { try { $lock.ReleaseMutex() } catch {}; $lock.Dispose() }
}
exit 0
