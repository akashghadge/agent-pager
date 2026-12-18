# Agent Pager - a small always-on-top window that shows every Claude Code session
# (desktop app and terminal) and pings you when one finishes or needs you.
# Run:  powershell -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File pager.ps1
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms

$root     = Join-Path $env:USERPROFILE '.claude\agent-pager'
$sessDir  = Join-Path $root 'sessions'
$cfgFile  = Join-Path $root 'config.json'
New-Item -ItemType Directory -Force $sessDir | Out-Null

# ---------- single instance ----------
# Local\ = per Windows logon session, so other users on the same PC get their own pager
$created = $false
try { $mutex = New-Object System.Threading.Mutex($true, 'Local\ClaudeAgentPager', [ref]$created) } catch { exit 0 }
if (-not $created) { exit 0 }
# started (by hand or by a new session): forget an earlier "closed until logon"
Remove-Item (Join-Path $root 'closed-until-logon') -Force -ErrorAction SilentlyContinue

# ---------- config ----------
$cfg = [pscustomobject]@{
    toast_desktop_sessions = $false   # the Claude desktop app already shows its own banners
    toast_cli_sessions     = $true    # terminal sessions have no banners of their own
    sound                  = $true
    hide_after_hours       = 12       # hide sessions untouched this long
    start_collapsed        = $false
    auto_start_pager       = $true    # plugin: open this window whenever a Claude session starts
    ignore_folders         = @()      # sessions in these folders (and below) are never tracked
    hotkey_jump            = 'Ctrl+Alt+J'   # open the session that has waited longest for you
    hotkey_toggle          = 'Ctrl+Alt+K'   # show / hide the pager
    auto_return_all        = $false   # "bring me back" for every session, not just the ones you mark
    auto_return_delay_seconds = 5     # countdown (with Cancel) before switching you; 0 = switch at once
}
if (Test-Path $cfgFile) {
    try { $u = Get-Content $cfgFile -Raw | ConvertFrom-Json; foreach ($p in $u.PSObject.Properties) { $cfg | Add-Member -Force NoteProperty $p.Name $p.Value } } catch {}
} else { $cfg | ConvertTo-Json | Set-Content $cfgFile -Encoding UTF8 }

# ---------- toast ----------
$toastOk = $false
try {
    [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
    [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null
    $toastOk = $true
} catch {}
$appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
function Show-Toast([string]$title, [string]$body) {
    if (-not $toastOk) { return }
    try {
        $esc = { param($s) [System.Security.SecurityElement]::Escape($s) }
        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
        $xml.LoadXml("<toast><visual><binding template='ToastGeneric'><text>$(& $esc $title)</text><text>$(& $esc $body)</text></binding></visual></toast>")
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show([Windows.UI.Notifications.ToastNotification]::new($xml))
    } catch {}
}

# ---------- UI ----------
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Claude Agent Pager" Width="360" SizeToContent="Height"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        Topmost="True" ShowInTaskbar="False" ResizeMode="NoResize" FontFamily="Segoe UI">
  <Border x:Name="Shell" CornerRadius="10" Background="#F21E1F24" BorderBrush="#33FFFFFF" BorderThickness="1" Padding="10,8,10,10">
    <StackPanel>
      <Grid x:Name="Header" Background="Transparent" Cursor="SizeAll">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <TextBlock Text="Claude agents" Foreground="#EEE" FontWeight="SemiBold" FontSize="13" Margin="0,0,10,0"/>
          <TextBlock x:Name="Summary" Foreground="#999" FontSize="12" VerticalAlignment="Center"/>
        </StackPanel>
        <Button x:Name="BtnMin" Grid.Column="1" Content="&#x2013;" Width="22" Height="20" Margin="4,0,0,0" Background="Transparent" Foreground="#AAA" BorderThickness="0" Cursor="Hand" ToolTip="Collapse / expand"/>
        <Button x:Name="BtnClose" Grid.Column="2" Content="&#x2715;" Width="22" Height="20" Background="Transparent" Foreground="#AAA" BorderThickness="0" Cursor="Hand" ToolTip="Quit (stays closed until you next sign in to Windows; type /agent-pager:open in Claude to reopen)"/>
      </Grid>
      <Border x:Name="ReturnBar" Visibility="Collapsed" CornerRadius="7" Background="#404C9AFF" Padding="8,5,5,5" Margin="0,8,0,0">
        <Grid>
          <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
          <TextBlock x:Name="ReturnText" Foreground="#EEE" FontSize="12" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
          <Button x:Name="BtnGoNow" Grid.Column="1" Content="Go now" Margin="6,0,0,0" Padding="8,1" Background="#4C9AFF" Foreground="White" BorderThickness="0" Cursor="Hand"/>
          <Button x:Name="BtnCancelReturn" Grid.Column="2" Content="Cancel" Margin="4,0,0,0" Padding="8,1" Background="#33FFFFFF" Foreground="#EEE" BorderThickness="0" Cursor="Hand"/>
        </Grid>
      </Border>
      <StackPanel x:Name="List" Margin="0,8,0,0"/>
      <TextBlock x:Name="Empty" Text="No active sessions. Give Claude a task and go do something else." Foreground="#777" FontSize="11.5" TextWrapping="Wrap" Margin="0,8,0,0"/>
    </StackPanel>
  </Border>
</Window>
'@
$win = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
$Header  = $win.FindName('Header');  $List = $win.FindName('List');  $Empty = $win.FindName('Empty')
$Summary = $win.FindName('Summary'); $BtnMin = $win.FindName('BtnMin'); $BtnClose = $win.FindName('BtnClose')
$Shell   = $win.FindName('Shell')
$ReturnBar = $win.FindName('ReturnBar'); $ReturnText = $win.FindName('ReturnText')
$win.FindName('BtnGoNow').Add_Click({ if ($script:pending) { Complete-Return $script:pending.s; Update-View } })
$win.FindName('BtnCancelReturn').Add_Click({ $script:pending = $null; Update-ReturnBar })

$script:collapsed = [bool]$cfg.start_collapsed
$Header.Add_MouseLeftButtonDown({ try { $win.DragMove() } catch {} })
# X = quit, and stay closed until the next Windows sign-in (or until started by hand)
$BtnClose.Add_Click({
    try { (Get-Date).ToString('o') | Set-Content (Join-Path $root 'closed-until-logon') -Encoding UTF8 } catch {}
    $win.Close() })
$BtnMin.Add_Click({ $script:collapsed = -not $script:collapsed; Update-View })

$win.Add_Loaded({
    $wa = [System.Windows.SystemParameters]::WorkArea
    $win.Left = $wa.Right - $win.ActualWidth - 16
    $win.Top  = $wa.Bottom - $win.ActualHeight - 16
})
# keep it anchored to the bottom when height changes (unless the user dragged it up)
$win.Add_SizeChanged({ param($s, $e)
    if ($e.HeightChanged -and $e.PreviousSize.Height -gt 0) { $win.Top -= ($e.NewSize.Height - $e.PreviousSize.Height) }
})

$bc = New-Object System.Windows.Media.BrushConverter
function Brush($hex) { $bc.ConvertFromString($hex) }
$colors = @{ needs = '#FFB020'; done = '#3DDC84'; working = '#4C9AFF'; idle = '#777777' }
$labels = @{ needs = 'Needs you'; done = 'Done'; working = 'Working'; idle = 'Idle' }
$order  = @{ needs = 0; done = 1; working = 2; idle = 3 }

$script:prev = @{}       # session_id -> last effective state
$script:seen = @{}       # session_id -> 'since' value the user acknowledged
$script:first = $true
$script:lastSig = $null

function Format-Age([datetime]$t) {
    $d = (Get-Date) - $t
    if ($d.TotalSeconds -lt 60) { return 'now' }
    if ($d.TotalMinutes -lt 60) { return '{0}m' -f [int][math]::Floor($d.TotalMinutes) }
    if ($d.TotalHours -lt 24)   { return '{0}h' -f [int][math]::Floor($d.TotalHours) }
    return '{0}d' -f [int][math]::Floor($d.TotalDays)
}

Add-Type -ErrorAction SilentlyContinue @'
using System; using System.Runtime.InteropServices;
public static class PagerWin {
    [DllImport("user32.dll")] static extern bool ShowWindowAsync(IntPtr h, int cmd);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, IntPtr pid);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] static extern bool AttachThreadInput(uint a, uint b, bool attach);
    [DllImport("user32.dll")] static extern bool AllowSetForegroundWindow(int pid);
    [DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr h);
    // Windows only lets the foreground app hand out focus: borrow the foreground thread's input
    // state for a moment so we may bring another window forward (and let the Claude app do so too).
    public static void Bring(IntPtr h) {
        uint fg = GetWindowThreadProcessId(GetForegroundWindow(), IntPtr.Zero), me = GetCurrentThreadId();
        bool att = fg != 0 && fg != me && AttachThreadInput(fg, me, true);
        try {
            AllowSetForegroundWindow(-1);
            if (h != IntPtr.Zero) { if (IsIconic(h)) ShowWindowAsync(h, 9); BringWindowToTop(h); SetForegroundWindow(h); }
        } finally { if (att) AttachThreadInput(fg, me, false); }
    }
}
'@

function Focus-Claude($s) {
    try {
        if ($s.source -eq 'claude-desktop' -and $s.host_session -match '^local_[A-Za-z0-9-]{1,64}$') {
            # bring the Claude window forward, then use the app's own deep link to open exactly this session
            $cw = Get-Process -Name 'claude' -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
            [PagerWin]::Bring($(if ($cw) { $cw.MainWindowHandle } else { [IntPtr]::Zero }))
            Start-Process "claude://code/continue?session=$($s.host_session)"
            return
        }
        if ($s.window_pid) {
            # terminal session: bring its terminal window to the front
            $p = Get-Process -Id ([int]$s.window_pid) -ErrorAction SilentlyContinue
            if ($p -and $p.MainWindowHandle -ne 0) { [PagerWin]::Bring($p.MainWindowHandle); return }
        }
    } catch {}
}

function Write-PagerLog($m) { try { "$((Get-Date).ToString('HH:mm:ss')) $m" | Add-Content (Join-Path $root 'events.log') -Encoding UTF8 } catch {} }

# ---------- "bring me back" ----------
function Test-AutoReturn($s) { [bool]$cfg.auto_return_all -or (Test-Path (Join-Path $sessDir "$($s.session_id).autoreturn")) }
function Set-AutoReturn($s, [bool]$on) {
    $f = Join-Path $sessDir "$($s.session_id).autoreturn"
    if ($on) { Set-Content $f '' -Encoding UTF8 } else { Remove-Item $f -Force -ErrorAction SilentlyContinue }
}
$script:pending = $null   # @{ s = session; at = time to switch }
function Start-Return($s) {
    if ($script:pending) { return }   # one at a time; the rest stay highlighted in the list
    $delay = [double]$cfg.auto_return_delay_seconds
    if ($delay -le 0) { Complete-Return $s; return }
    $script:pending = @{ s = $s; at = (Get-Date).AddSeconds($delay) }
    Write-PagerLog "countdown started for $($s.session_id)"
    $script:collapsed = $false
    if (-not $win.IsVisible) { $win.Show() }
    Update-ReturnBar
}
function Complete-Return($s) {
    $script:pending = $null
    $ReturnBar.Visibility = 'Collapsed'
    Write-PagerLog "returning to $($s.session_id)"
    $script:seen[$s.session_id] = $s.since
    Focus-Claude $s
}
function Update-ReturnBar {
    if (-not $script:pending) { $ReturnBar.Visibility = 'Collapsed'; return }
    $left = [math]::Ceiling(($script:pending.at - (Get-Date)).TotalSeconds)
    if ($left -le 0) { Complete-Return $script:pending.s; Update-View; return }
    $what = if ($script:pending.s.eff -eq 'needs') { 'needs you' } else { 'is done' }
    $ReturnText.Text = "$([char]0x21A9) '$($script:pending.s.label)' $what - opening in ${left}s"
    $ReturnBar.Visibility = 'Visible'
}

function Save-Config { $cfg | ConvertTo-Json | Set-Content $cfgFile -Encoding UTF8 }

function Test-IgnoredFolder([string]$cwd) {
    $c = $cwd.TrimEnd('\').ToLower()
    foreach ($f in @($cfg.ignore_folders)) {
        if (-not $f) { continue }
        $n = ([string]$f).TrimEnd('\').ToLower()
        if ($c -eq $n -or $c.StartsWith("$n\")) { return $true }
    }
    return $false
}

# menu item that runs $action with the session object, then refreshes
function New-MenuItem([string]$text, $sess, [scriptblock]$action) {
    $mi = New-Object System.Windows.Controls.MenuItem
    $mi.Header = $text
    $mi.Tag = @{ s = $sess; a = $action }
    $mi.Add_Click({ param($sender, $e) try { & $sender.Tag.a $sender.Tag.s } catch {}; $script:menuOpen = $false; Update-View })
    return $mi
}
$script:menuOpen = $false

# ---------- "what is it doing right now" from the transcript tail ----------
$script:stepCache = @{}   # transcript path -> @{ t = mtime; step = text }
function Describe-Block($b) {
    $leaf = { param($p) if ($p) { Split-Path ([string]$p) -Leaf } else { 'a file' } }
    switch ($b.type) {
        'thinking' { return 'Thinking' + [char]0x2026 }
        'text'     { return 'Writing a reply' + [char]0x2026 }
        'tool_use' {
            $n = [string]$b.name; $i = $b.input
            switch -regex ($n) {
                '^(Bash|PowerShell)$'      { if ($i.description) { return [string]$i.description } else { return 'Running a command' } }
                '^(Edit|Write|MultiEdit|NotebookEdit)$' { return "Editing $(& $leaf $i.file_path)" }
                '^Read$'                   { return "Reading $(& $leaf $i.file_path)" }
                '^(Grep|Glob)$'            { return 'Searching the code' }
                '^WebSearch$'              { return 'Searching the web' }
                '^WebFetch$'               { return 'Reading a web page' }
                '^(Agent|Task)$'           { if ($i.description) { return "Subagent: $($i.description)" } else { return 'Running a subagent' } }
                '^AskUserQuestion$'        { return 'Asking you a question' }
                'update_plan$'             { return 'Updating its plan' }
                'wrap_up$'                 { return 'Wrapping up' }
                'Claude_Browser|claude-in-chrome|playwright' { return 'Using the browser' }
                '^mcp__.+__(.+)$'          { return 'Using ' + ($Matches[1] -replace '_', ' ') }
                default                    { return "Using $n" }
            }
        }
    }
    return $null
}
function Get-CurrentStep([string]$path) {
    if (-not $path -or -not (Test-Path $path)) { return $null }
    $t = (Get-Item $path).LastWriteTime
    $c = $script:stepCache[$path]
    if ($c -and $c.t -eq $t) { return $c.step }
    # the transcript changes constantly while Claude works; re-parse at most every 4 s
    if ($c -and ((Get-Date) - $c.at).TotalSeconds -lt 4) { return $c.step }
    $step = $null
    try {
        $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite,Delete')
        try { $n = [Math]::Min($fs.Length, 262144); [void]$fs.Seek(-$n, 'End'); $buf = New-Object byte[] $n; [void]$fs.Read($buf, 0, $n) } finally { $fs.Close() }
        $lines = [Text.Encoding]::UTF8.GetString($buf) -split "`n"; $k = 0
        for ($i = $lines.Count - 1; $i -ge 1 -and $k -lt 15; $i--) {
            if ($lines[$i] -notmatch '"role":"assistant"') { continue }
            if ($lines[$i].Length -gt 131072) { continue }   # huge lines (big file writes) are slow to parse
            $k++
            try { $d = $lines[$i] | ConvertFrom-Json } catch { continue }
            if ($d.isSidechain) { continue }
            foreach ($b in @($d.message.content)[-1..-100]) { if ($b) { $step = Describe-Block $b; if ($step) { break } } }
            if ($step) { break }
        }
    } catch {}
    if ($step -and $step.Length -gt 80) { $step = $step.Substring(0, 79) + [char]0x2026 }
    $script:stepCache[$path] = @{ t = $t; at = Get-Date; step = $step }
    return $step
}

function Read-Sessions {
    $out = @()
    $cut = (Get-Date).AddHours(-[double]$cfg.hide_after_hours)
    Get-ChildItem -Path "$sessDir\*" -Include *.muted, *.autoreturn, *.ended, *.tmp -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-7) } | Remove-Item -Force
    foreach ($f in Get-ChildItem $sessDir -Filter *.json -ErrorAction SilentlyContinue) {
        try {
            if ($f.LastWriteTime -lt (Get-Date).AddDays(-3)) { Remove-Item $f.FullName -Force; continue }
            if (Test-Path ($f.FullName -replace '\.json$', '.muted')) { continue }
            $s = Get-Content $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            if (Test-IgnoredFolder $s.cwd) { continue }
            $upd = [datetime]$s.updated
            $eff = $s.state
            # transcript activity tells us more than the hooks do:
            if ($s.transcript -and (Test-Path $s.transcript)) {
                $tw = (Get-Item $s.transcript).LastWriteTime
                # user answered the prompt/permission and Claude carried on
                if ($eff -eq 'needs' -and $tw -gt $upd.AddSeconds(4)) { $eff = 'working' }
                if ($tw -gt $upd) { $upd = $tw }
            }
            if ($upd -lt $cut -and $eff -ne 'needs') { continue }
            $s | Add-Member -Force NoteProperty eff $eff
            $s | Add-Member -Force NoteProperty step $(if ($eff -eq 'working') { Get-CurrentStep $s.transcript } else { $null })
            $s | Add-Member -Force NoteProperty sinceDt ([datetime]$s.since)
            $out += $s
        } catch {}
    }
    $out | Sort-Object @{ e = { $order[$_.eff] } }, @{ e = { $_.sinceDt }; Descending = $true }
}

function New-Row($s) {
    $c = $colors[$s.eff]
    $acked = ($script:seen[$s.session_id] -eq $s.since)
    $row = New-Object System.Windows.Controls.Border
    $row.CornerRadius = 7; $row.Padding = '8,6,6,6'; $row.Margin = '0,0,0,5'; $row.Cursor = 'Hand'
    $row.Background = Brush ($(if ($s.eff -eq 'needs' -and -not $acked) { '#33FFB020' } elseif ($s.eff -eq 'done' -and -not $acked) { '#223DDC84' } else { '#14FFFFFF' }))
    $row.ToolTip = "$($s.prompt)`n$($s.cwd)`nClick: open session  -  Right-click: more options"

    $g = New-Object System.Windows.Controls.Grid
    foreach ($w in 'Auto', '*', 'Auto') { $cd = New-Object System.Windows.Controls.ColumnDefinition; $cd.Width = $w; $g.ColumnDefinitions.Add($cd) }

    $dot = New-Object System.Windows.Shapes.Ellipse
    $dot.Width = 9; $dot.Height = 9; $dot.Fill = Brush $c; $dot.Margin = '0,5,9,0'; $dot.VerticalAlignment = 'Top'
    if ($s.eff -eq 'working') {
        $a = New-Object System.Windows.Media.Animation.DoubleAnimation(1, 0.25, [TimeSpan]::FromMilliseconds(800))
        $a.AutoReverse = $true; $a.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
        $dot.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $a)
    }
    [System.Windows.Controls.Grid]::SetColumn($dot, 0); $g.Children.Add($dot) | Out-Null

    $sp = New-Object System.Windows.Controls.StackPanel
    $t1 = New-Object System.Windows.Controls.TextBlock
    $t1.Text = $s.label; $t1.Foreground = Brush '#EEEEEE'; $t1.FontSize = 12.5; $t1.TextTrimming = 'CharacterEllipsis'
    if (-not $acked -and $s.eff -in 'needs', 'done') { $t1.FontWeight = 'SemiBold' }
    $t2 = New-Object System.Windows.Controls.TextBlock
    $where = if ($s.source -eq 'claude-desktop') { 'app' } else { 'terminal' }
    $detail = if ($s.eff -in 'needs', 'done' -and $s.message) { $s.message } elseif ($s.eff -eq 'working' -and $s.step) { $s.step } else { $labels[$s.eff] }
    # detail: the result / question / current step, up to two lines
    $t2.Text = $detail
    $t2.Foreground = Brush $(if ($s.eff -eq 'needs') { $c } elseif ($s.eff -eq 'done') { '#C8C8C8' } else { '#9A9A9A' })
    $t2.FontSize = 11; $t2.TextWrapping = 'Wrap'; $t2.TextTrimming = 'CharacterEllipsis'; $t2.MaxHeight = 30; $t2.Margin = '0,1,0,0'
    $t3 = New-Object System.Windows.Controls.TextBlock
    $t3.Text = "$(Split-Path $s.cwd -Leaf)  $([char]0x00B7)  $where"; $t3.Foreground = Brush '#6E6E6E'; $t3.FontSize = 10; $t3.TextTrimming = 'CharacterEllipsis'
    $sp.Children.Add($t1) | Out-Null; $sp.Children.Add($t2) | Out-Null; $sp.Children.Add($t3) | Out-Null
    [System.Windows.Controls.Grid]::SetColumn($sp, 1); $g.Children.Add($sp) | Out-Null

    $right = New-Object System.Windows.Controls.StackPanel
    $right.Margin = '8,0,0,0'; $right.HorizontalAlignment = 'Right'
    $age = New-Object System.Windows.Controls.TextBlock
    $age.Text = Format-Age $s.sinceDt; $age.Foreground = Brush '#888'; $age.FontSize = 11; $age.HorizontalAlignment = 'Right'; $age.Margin = '0,1,0,0'
    # "bring me back" toggle: when on, the pager opens this session for you when it finishes or needs you
    $on = Test-AutoReturn $s
    $ret = New-Object System.Windows.Controls.Border
    $ret.CornerRadius = 4; $ret.Padding = '4,0,4,1'; $ret.Margin = '0,3,0,0'; $ret.HorizontalAlignment = 'Right'; $ret.Cursor = 'Hand'
    $ret.Background = Brush $(if ($on) { '#334C9AFF' } else { '#00000000' })
    $ret.ToolTip = if ($on) { 'Bring me back: ON - opens this session when it finishes or needs you. Click to turn off.' } else { 'Bring me back: off. Click so this session opens for you when it finishes or needs you.' }
    $rt = New-Object System.Windows.Controls.TextBlock
    $rt.Text = [string][char]0x21A9; $rt.FontSize = 13; $rt.Foreground = Brush $(if ($on) { '#4C9AFF' } else { '#555555' })
    $ret.Child = $rt; $ret.Tag = $s
    $ret.Add_MouseLeftButtonUp({ param($sender, $e)
        $e.Handled = $true   # don't also open the session
        Set-AutoReturn $sender.Tag (-not (Test-AutoReturn $sender.Tag)); Update-View })
    $right.Children.Add($age) | Out-Null; $right.Children.Add($ret) | Out-Null
    [System.Windows.Controls.Grid]::SetColumn($right, 2); $g.Children.Add($right) | Out-Null

    $row.Child = $g
    $row.Tag = $s
    $row.Add_MouseLeftButtonUp({ param($sender, $e)
        $t = $sender.Tag; $script:seen[$t.session_id] = $t.since; Focus-Claude $t; Update-View })
    $menu = New-Object System.Windows.Controls.ContextMenu
    $menu.Items.Add((New-MenuItem 'Open session'        $s { param($t) $script:seen[$t.session_id] = $t.since; Focus-Claude $t })) | Out-Null
    $menu.Items.Add((New-MenuItem 'Mark as seen'        $s { param($t) $script:seen[$t.session_id] = $t.since })) | Out-Null
    $menu.Items.Add((New-MenuItem $(if ($on) { 'Bring me back: turn off' } else { 'Bring me back when it finishes or needs me' }) $s { param($t)
        Set-AutoReturn $t (-not (Test-AutoReturn $t)) })) | Out-Null
    $menu.Items.Add((New-MenuItem 'Hide for now (comes back on next update)' $s { param($t)
        Remove-Item (Join-Path $sessDir "$($t.session_id).json") -Force -ErrorAction SilentlyContinue })) | Out-Null
    $menu.Items.Add((New-Object System.Windows.Controls.Separator)) | Out-Null
    $menu.Items.Add((New-MenuItem 'Stop tracking this session' $s { param($t)
        Set-Content (Join-Path $sessDir "$($t.session_id).muted") '' -Encoding UTF8 })) | Out-Null
    $menu.Items.Add((New-MenuItem "Stop tracking folder '$(Split-Path $s.cwd -Leaf)'" $s { param($t)
        $cfg.ignore_folders = @(@($cfg.ignore_folders) + $t.cwd | Where-Object { $_ } | Select-Object -Unique); Save-Config })) | Out-Null
    # don't rebuild the list (and close the menu) while it's open
    $menu.Add_Opened({ $script:menuOpen = $true })
    $menu.Add_Closed({ $script:menuOpen = $false })
    $row.ContextMenu = $menu
    return $row
}

function Update-View {
    $all = @(Read-Sessions)
    $script:lastAll = $all

    # notify on transitions into done / needs
    foreach ($s in $all) {
        $p = $script:prev[$s.session_id]
        if (-not $script:first -and $p -ne $s.eff -and $s.eff -in 'needs', 'done') {
            $isDesk = $s.source -eq 'claude-desktop'
            if (($isDesk -and $cfg.toast_desktop_sessions) -or (-not $isDesk -and $cfg.toast_cli_sessions)) {
                $title = if ($s.eff -eq 'needs') { "Claude needs you: $($s.label)" } else { "Claude finished: $($s.label)" }
                Show-Toast $title "$($s.message)  ($(Split-Path $s.cwd -Leaf))"
            }
            if ($cfg.sound) { if ($s.eff -eq 'needs') { [System.Media.SystemSounds]::Exclamation.Play() } else { [System.Media.SystemSounds]::Asterisk.Play() } }
            if ($s.eff -eq 'needs') { $script:collapsed = $false }   # pop open when you're needed
            if (Test-AutoReturn $s) { Start-Return $s }
        }
        $script:prev[$s.session_id] = $s.eff
    }
    $script:first = $false

    $n = @{ needs = 0; done = 0; working = 0; idle = 0 }
    foreach ($s in $all) { $n[$s.eff]++ }
    $parts = @()
    if ($n.needs)   { $parts += "$($n.needs) need you" }
    if ($n.working) { $parts += "$($n.working) working" }
    if ($n.done)    { $parts += "$($n.done) done" }
    $Summary.Text = ($parts -join '  -  ')
    $Summary.Foreground = Brush $(if ($n.needs) { $colors.needs } else { '#999999' })
    $Shell.BorderBrush = Brush $(if ($n.needs) { '#AAFFB020' } else { '#33FFFFFF' })

    # Rebuild the rows only when something visible changed: a rebuild every tick closes
    # tooltips you're hovering and restarts the pulsing dots.
    $sig = [string]$script:collapsed + '|' + (@($all | ForEach-Object {
        $on = Test-AutoReturn $_
        $acked = $script:seen[$_.session_id] -eq $_.since
        '{0}~{1}~{2}~{3}~{4}~{5}~{6}~{7}~{8}' -f $_.session_id, $_.eff, $_.label, $_.message, $_.step, (Format-Age $_.sinceDt), $acked, $on, $_.prompt
    }) -join "`n")
    if ($sig -eq $script:lastSig) { return }
    $script:lastSig = $sig

    $List.Children.Clear()
    if ($script:collapsed) {
        $List.Visibility = 'Collapsed'; $Empty.Visibility = 'Collapsed'; $BtnMin.Content = [string][char]0x25A1
    } else {
        $BtnMin.Content = [string][char]0x2013
        foreach ($s in $all) { $List.Children.Add((New-Row $s)) | Out-Null }
        $List.Visibility = if ($all.Count) { 'Visible' } else { 'Collapsed' }
        $Empty.Visibility = if ($all.Count) { 'Collapsed' } else { 'Visible' }
    }
}

# ---------- follow you across virtual desktops ----------
# Uses Windows' documented IVirtualDesktopManager: when you switch desktops, move the
# pager onto the desktop of whatever window you're now looking at.
Add-Type -ErrorAction SilentlyContinue @'
using System; using System.Runtime.InteropServices;
[ComImport, Guid("a5cd92ff-29be-454c-8d04-d82879fb3f1b"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IVirtualDesktopManager {
    [PreserveSig] int IsWindowOnCurrentVirtualDesktop(IntPtr hwnd, out int onCurrent);
    [PreserveSig] int GetWindowDesktopId(IntPtr hwnd, out Guid desktopId);
    [PreserveSig] int MoveWindowToDesktop(IntPtr hwnd, ref Guid desktopId);
}
public static class PagerDesk {
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    static IVirtualDesktopManager m;
    public static void Follow(IntPtr me) {
        try {
            if (m == null) m = (IVirtualDesktopManager)Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("aa509086-5ca9-4c25-8f95-589d3c07b48a")));
            int on; if (m.IsWindowOnCurrentVirtualDesktop(me, out on) != 0 || on != 0) return;
            IntPtr fg = GetForegroundWindow(); if (fg == IntPtr.Zero || fg == me) return;
            Guid id; if (m.GetWindowDesktopId(fg, out id) != 0 || id == Guid.Empty) return;
            m.MoveWindowToDesktop(me, ref id);
        } catch { }
    }
}
'@
$script:hwnd = [IntPtr]::Zero
$win.Add_SourceInitialized({ $script:hwnd = (New-Object System.Windows.Interop.WindowInteropHelper $win).Handle })
$deskTimer = New-Object System.Windows.Threading.DispatcherTimer
$deskTimer.Interval = [TimeSpan]::FromMilliseconds(400)
$deskTimer.Add_Tick({ if ($script:hwnd -ne [IntPtr]::Zero) { [PagerDesk]::Follow($script:hwnd) } })
$deskTimer.Start()

# ---------- global shortcut keys ----------
Add-Type -ErrorAction SilentlyContinue @'
using System; using System.Runtime.InteropServices;
public static class PagerKeys {
    [DllImport("user32.dll")] public static extern bool RegisterHotKey(IntPtr h, int id, uint mods, uint vk);
    [DllImport("user32.dll")] public static extern bool UnregisterHotKey(IntPtr h, int id);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern uint RegisterWindowMessage(string name);
}
'@
function ConvertTo-HotKey([string]$spec) {
    $mods = 0x4000  # MOD_NOREPEAT
    $vk = 0
    foreach ($part in ($spec -split '\+') | ForEach-Object { $_.Trim() }) {
        switch -regex ($part) {
            '^(ctrl|control)$' { $mods = $mods -bor 0x2 }
            '^alt$'            { $mods = $mods -bor 0x1 }
            '^shift$'          { $mods = $mods -bor 0x4 }
            '^win$'            { $mods = $mods -bor 0x8 }
            default {
                try { $vk = [int][System.Windows.Input.KeyInterop]::VirtualKeyFromKey([System.Windows.Input.Key]$part) } catch {}
            }
        }
    }
    if ($vk -eq 0) { return $null }
    return @{ mods = [uint32]$mods; vk = [uint32]$vk }
}
$script:lastAll = @()
function Invoke-Jump {
    $now = @($script:lastAll)
    $target = $now | Where-Object { $_.eff -eq 'needs' } | Sort-Object sinceDt | Select-Object -First 1
    if (-not $target) {
        $target = $now | Where-Object { $_.eff -eq 'done' -and $script:seen[$_.session_id] -ne $_.since } | Sort-Object sinceDt | Select-Object -First 1
    }
    if (-not $target) { [System.Media.SystemSounds]::Beep.Play(); return }
    $script:seen[$target.session_id] = $target.since
    Focus-Claude $target
    Update-View
}
function Invoke-Toggle {
    if ($win.IsVisible) { $win.Hide() } else { $win.Show(); $win.Topmost = $true }
}
# sent by control.ps1 ("agent-pager open") when the window is already running
$script:showMsg = [int][PagerKeys]::RegisterWindowMessage('ClaudeAgentPagerShow')
$script:hkStatus = @()
$win.Add_SourceInitialized({
    $h = (New-Object System.Windows.Interop.WindowInteropHelper $win).Handle
    $keys = @{ 1 = $cfg.hotkey_jump; 2 = $cfg.hotkey_toggle }
    foreach ($id in $keys.Keys) {
        $k = ConvertTo-HotKey $keys[$id]
        $ok = $k -and [PagerKeys]::RegisterHotKey($h, $id, $k.mods, $k.vk)
        $script:hkStatus += "$($keys[$id]): $(if ($ok) { 'ok' } else { 'FAILED (in use by another app?)' })"
    }
    $script:hkStatus | Set-Content (Join-Path $root 'hotkeys.log') -Encoding UTF8
    $src = [System.Windows.Interop.HwndSource]::FromHwnd($h)
    $src.AddHook([System.Windows.Interop.HwndSourceHook]{
        param([IntPtr]$hwnd, [int]$msg, [IntPtr]$wParam, [IntPtr]$lParam, [ref]$handled)
        if ($msg -eq 0x0312) {   # WM_HOTKEY
            $handled.Value = $true
            try { if ($wParam.ToInt32() -eq 1) { Invoke-Jump } elseif ($wParam.ToInt32() -eq 2) { Invoke-Toggle } } catch {}
        } elseif ($msg -eq $script:showMsg) {
            $handled.Value = $true
            try { $script:collapsed = $false; $win.Show(); $win.Topmost = $true; Update-View } catch {}
        }
        return [IntPtr]::Zero
    })
})

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(2)
$timer.Add_Tick({ if (-not $script:menuOpen) { try { Update-View } catch {} } })

# header right-click: undo all muting / edit settings
$hm = New-Object System.Windows.Controls.ContextMenu
$hm.Items.Add((New-MenuItem 'Track everything again (clear stopped sessions and folders)' $null {
    Remove-Item (Join-Path $sessDir '*.muted') -Force -ErrorAction SilentlyContinue
    $cfg.ignore_folders = @(); Save-Config })) | Out-Null
$hm.Items.Add((New-MenuItem 'Open settings file' $null { Start-Process notepad.exe $cfgFile })) | Out-Null
$script:allItem = New-MenuItem 'Bring me back for every session' $null {
    $cfg.auto_return_all = -not [bool]$cfg.auto_return_all; Save-Config
    $script:allItem.IsChecked = [bool]$cfg.auto_return_all }
$script:allItem.IsCheckable = $false; $script:allItem.IsChecked = [bool]$cfg.auto_return_all
$hm.Items.Insert(0, $script:allItem)

# countdown bar ticks faster than the list refresh
$returnTimer = New-Object System.Windows.Threading.DispatcherTimer
$returnTimer.Interval = [TimeSpan]::FromMilliseconds(250)
$returnTimer.Add_Tick({ if ($script:pending) { try { Update-ReturnBar } catch {} } })
$returnTimer.Start()
$hm.Add_Opened({ $script:menuOpen = $true }); $hm.Add_Closed({ $script:menuOpen = $false })
$Header.ContextMenu = $hm
$Header.ToolTip = "$($cfg.hotkey_jump): open the session waiting longest for you`n$($cfg.hotkey_toggle): show / hide this window`nRight-click: options"
Update-View
$timer.Start()
$win.Add_Closed({ $timer.Stop(); $mutex.ReleaseMutex() })
$app = New-Object System.Windows.Application
$app.ShutdownMode = 'OnMainWindowClose'
[void]$app.Run($win)
