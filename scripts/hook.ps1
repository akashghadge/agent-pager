# Agent Pager - Claude Code hook.
# Records each session's state in ~/.claude/agent-pager/sessions/<session_id>.json
# so the pager widget can show every session at a glance.
# Must be fast and must never break Claude: all errors are swallowed, exit 0.
# Runs on every event, so it avoids cmdlets from modules that are slow to load
# (files and processes go through .NET instead).
$ErrorActionPreference = 'SilentlyContinue'
$utf8 = New-Object Text.UTF8Encoding $false
function Set-Field($o, [string]$name, $value) {
    if ($o.PSObject.Properties[$name]) { $o.$name = $value } else { $o.PSObject.Properties.Add((New-Object Management.Automation.PSNoteProperty $name, $value)) }
}
function Get-Proc([int]$id) { try { [Diagnostics.Process]::GetProcessById($id) } catch { $null } }

$lock = $null
try {
    # when Claude fired this event: our process start time. Hooks run async, so events
    # for one session can finish out of order; this tells us which one is newer.
    $me = [Diagnostics.Process]::GetCurrentProcess()
    $hookStart = $me.StartTime
    if (-not $hookStart) { $hookStart = [datetime]::Now }
    $hookStartIso = $hookStart.ToString('o')

    # Claude sends UTF-8; [Console]::In would decode it with the PC's legacy code page
    $raw = (New-Object IO.StreamReader([Console]::OpenStandardInput(), $utf8)).ReadToEnd()
    if (-not $raw) { exit 0 }
    $in = $raw | ConvertFrom-Json
    $sid = [string]$in.session_id
    if (-not $sid -or $sid -notmatch '^[A-Za-z0-9_-]{1,100}$') { exit 0 }

    $root    = $env:USERPROFILE + '\.claude\agent-pager'
    $dir     = "$root\sessions"
    [void][IO.Directory]::CreateDirectory($dir)
    $file    = "$dir\$sid.json"
    $muted   = "$dir\$sid.muted"
    $ended   = "$dir\$sid.ended"
    $cfg = $null
    if ([IO.File]::Exists("$root\config.json")) { $cfg = [IO.File]::ReadAllText("$root\config.json") | ConvertFrom-Json }

    $hookEvent = [string]$in.hook_event_name

    # Open the pager window when a session starts. Skipped when it is already running,
    # when "auto_start_pager": false is set in config.json, or when you closed it with X
    # (it then stays closed until you next sign in to Windows, or start it yourself).
    if ($hookEvent -eq 'SessionStart') {
        [IO.File]::Delete($ended)   # a resumed session is live again
        $pager = "$PSScriptRoot\pager.ps1"
        $running = $null
        $isRunning = [Threading.Mutex]::TryOpenExisting('Local\ClaudeAgentPager', [ref]$running)
        if ($running) { $running.Dispose() }
        $auto = -not ($cfg -and $cfg.auto_start_pager -eq $false)
        $closedFile = "$root\closed-until-logon"
        if ($auto -and -not $isRunning -and [IO.File]::Exists($closedFile)) {
            $logon = @([Diagnostics.Process]::GetProcessesByName('explorer') | Where-Object { $_.SessionId -eq $me.SessionId } | ForEach-Object { $_.StartTime } | Sort-Object)[0]
            $closedAt = [datetime]([IO.File]::ReadAllText($closedFile).Trim())
            if ($logon -and $closedAt -gt $logon) { $auto = $false } else { [IO.File]::Delete($closedFile) }
        }
        if ($auto -and -not $isRunning -and [IO.File]::Exists($pager)) {
            try { Start-Process "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -WindowStyle Hidden -ArgumentList @('-NoProfile', '-STA', '-WindowStyle', 'Hidden', '-ExecutionPolicy', 'Bypass', '-File', "`"$pager`"") } catch { }
        }
    }

    # one hook at a time per session, so two events never overwrite each other
    $lock = New-Object Threading.Mutex($false, "Local\ClaudeAgentPager-$sid")
    try { if (-not $lock.WaitOne(8000)) { $lock.Dispose(); $lock = $null; exit 0 } }
    catch [Threading.AbandonedMutexException] { }   # previous holder died; we own it now

    if ($hookEvent -eq 'SessionEnd') {
        # tombstone first, so a late async hook for this session can't bring it back
        [IO.File]::WriteAllText($ended, $hookStartIso, $utf8)
        foreach ($f in $file, $muted, "$dir\$sid.autoreturn") { [IO.File]::Delete($f) }
        exit 0
    }
    if ([IO.File]::Exists($ended)) { exit 0 }

    # stopped tracking this session from the pager?
    if ([IO.File]::Exists($muted)) { exit 0 }
    # or the whole folder (config.json: ignore_folders)
    if ($cfg) {
        $cwdN = ([string]$in.cwd).TrimEnd('\').ToLower()
        foreach ($f in @($cfg.ignore_folders)) {
            if (-not $f) { continue }
            $fN = ([string]$f).TrimEnd('\').ToLower()
            if ($cwdN -eq $fN -or $cwdN.StartsWith("$fN\")) { [IO.File]::Delete($file); exit 0 }
        }
    }

    # Load previous state (keeps the label / first prompt)
    $st = $null
    if ([IO.File]::Exists($file)) { $st = [IO.File]::ReadAllText($file) | ConvertFrom-Json }
    if (-not $st) {
        $st = [pscustomobject]@{ session_id = $sid; label = ''; prompt = ''; state = 'idle'; message = ''; since = ''; updated = ''; event_at = ''; cwd = ''; transcript = ''; source = ''; host_session = '' }
    }
    # a newer event already wrote this file: ours is stale, drop it
    if ($st.event_at -and ([datetime]$st.event_at) -gt $hookStart) { exit 0 }

    $now = [datetime]::Now.ToString('o')
    $st.cwd = [string]$in.cwd
    $st.transcript = [string]$in.transcript_path
    $st.source = if ($env:CLAUDE_CODE_ENTRYPOINT) { $env:CLAUDE_CODE_ENTRYPOINT } else { 'cli' }
    if ($env:CLAUDE_CODE_HOST_SESSION_ID) { $st.host_session = $env:CLAUDE_CODE_HOST_SESSION_ID }

    # Terminal sessions: remember the Claude process (term_pid). The pager asks Windows which
    # terminal window and tab own its console. window_pid is a fallback for terminals inside
    # another app (VS Code, ...): the nearest parent that owns a window. Explorer is never it.
    # Looked up at every start (a resumed session may be in another terminal), else up to 3 times.
    $tries = [int]$st.term_tries
    if ($st.source -ne 'claude-desktop' -and ($hookEvent -eq 'SessionStart' -or (-not [int]$st.term_pid -and $tries -lt 3))) {
        $tp = 0; $ts = ''; $wp = 0
        try {
            $cur = ([wmi]"Win32_Process.Handle='$PID'").ParentProcessId
            for ($i = 0; $i -lt 12 -and $cur; $i++) {
                $gp = Get-Proc $cur
                if (-not $gp -or $gp.ProcessName -eq 'explorer') { break }
                if (-not $tp -and $gp.ProcessName -match '^(claude|node|bun)$') { $tp = $gp.Id; $ts = $gp.StartTime.ToString('o') }
                if ($gp.MainWindowHandle -ne 0) { $wp = $gp.Id; break }
                $cur = ([wmi]"Win32_Process.Handle='$cur'").ParentProcessId
            }
        } catch { }   # never let window lookup stop the state from being saved
        Set-Field $st 'term_pid' $tp
        Set-Field $st 'term_started' $ts
        Set-Field $st 'window_pid' $wp
        Set-Field $st 'term_tries' ($tries + 1)
    }

    function Short([string]$s, [int]$n) {
        $s = ($s -replace '\s+', ' ').Trim()
        if ($s.Length -gt $n) { $s.Substring(0, $n - 1) + [char]0x2026 } else { $s }
    }

    # Claude's last text reply, cut to one readable line
    function Get-LastReply {
        $txt = [string]$in.last_assistant_message
        if (-not $txt -and $in.transcript_path -and [IO.File]::Exists($in.transcript_path)) {
            [Threading.Thread]::Sleep(400)   # let the final message flush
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
                Set-Field $st 'user_prompt_at' $hookStartIso   # you wrote this one yourself
                # first real prompt names the session (replaces the folder-name placeholder)
                $fromCwd = $st.PSObject.Properties['label_from_cwd'] -and $st.label_from_cwd
                if (-not $st.label -or $fromCwd) { $st.label = Short $p 60; Set-Field $st 'label_from_cwd' $false }
            }
            Set-Field $st 'prompt_at' $hookStartIso   # an interrupt after this belongs to this turn
            $newState = 'working'
        }
        'Stop' {
            $newState = 'done'
            $msg = Get-LastReply
            if (-not $msg) { $msg = 'Finished - ready for you' }
            # commands, subagents etc. that keep running after this reply
            Set-Field $st 'background' @($in.background_tasks | Where-Object { $_ }).Count
        }
        'StopFailure' {
            # the turn ended with an error instead of a reply
            $newState = 'error'
            $msg = Get-LastReply
            if (-not $msg) {
                $msg = switch ([string]$in.error) {
                    'rate_limit'            { 'Usage limit reached' }
                    'authentication_failed' { 'Sign-in problem' }
                    'oauth_org_not_allowed' { 'Sign-in problem' }
                    'billing_error'         { 'Billing problem' }
                    'account_on_hold'       { 'Billing problem' }
                    'server_error'          { 'Claude had a server error' }
                    'max_output_tokens'     { 'The reply was too long and got cut off' }
                    'model_not_found'       { 'The selected model is not available' }
                    default                 { 'Stopped by an error' }
                }
            }
        }
        # Esc. Only newer Claude Code versions send this; for others the pager reads the transcript.
        'Interrupt' { $newState = 'stopped'; $msg = 'You stopped it' }
        'Notification' {
            $m = [string]$in.message
            $type = [string]$in.notification_type
            if ($type -eq 'idle_prompt' -or (-not $type -and $m -match 'waiting for your input')) {
                # idle reminder - only matters if we don't already know how the turn ended
                if ($st.state -notin 'done', 'error', 'stopped') { $newState = 'done'; $msg = 'Waiting for your input' }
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
        # known session resumed: keep its state, but save where it lives now
        'SessionStart' { if (-not $st.since) { $newState = 'idle' } else { $newState = $st.state; $msg = $st.message } }
    }
    if (-not $newState) { exit 0 }

    if ($st.state -ne $newState -or -not $st.since) { $st.since = $now }
    $st.state = $newState
    $st.message = $msg
    $st.updated = $now
    Set-Field $st 'event_at' $hookStartIso
    if (-not $st.label) { $st.label = ([string]$in.cwd).TrimEnd('\') -replace '^.*[\\/]', ''; Set-Field $st 'label_from_cwd' $true }

    # atomic write so the widget never reads half a file (temp name unique to this hook)
    $tmp = "$file.$PID.tmp"
    [IO.File]::WriteAllText($tmp, ($st | ConvertTo-Json -Compress), $utf8)
    for ($i = 0; $i -lt 20; $i++) {   # someone may be reading it right now
        try { if ([IO.File]::Exists($file)) { [IO.File]::Replace($tmp, $file, [NullString]::Value) } else { [IO.File]::Move($tmp, $file) }; break } catch { [Threading.Thread]::Sleep(25) }
    }
    [IO.File]::Delete($tmp)
} catch { }
finally {
    if ($lock) { try { $lock.ReleaseMutex() } catch {}; $lock.Dispose() }
}
exit 0
