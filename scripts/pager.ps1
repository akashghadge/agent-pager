# Agent Pager - a small always-on-top window that shows every Claude Code session
# (desktop app and terminal) and pings you when one finishes or needs you.
# Run:  powershell -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File pager.ps1

# Finding a terminal's tab means leaving our own console for good (see ConsoleOwner), and the normal
# PowerShell host crashes if anything is printed after that. So run in a host that has no console.
if ($Host.Name -eq 'ConsoleHost') {
    $rs = [runspacefactory]::CreateRunspace([initialsessionstate]::CreateDefault2())
    $rs.ApartmentState = 'STA'; $rs.ThreadOptions = 'UseCurrentThread'
    $rs.Open()
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    $code = 0
    try { [void]$ps.AddCommand($PSCommandPath, $false).Invoke() }
    catch { $code = 1; try { "$((Get-Date).ToString('HH:mm:ss')) pager stopped: $_" | Add-Content (Join-Path $env:USERPROFILE '.claude\agent-pager\events.log') -Encoding UTF8 } catch {} }
    [Environment]::Exit($code)
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
# a small, mostly still window: drawing it without the graphics card saves memory
[System.Windows.Media.RenderOptions]::ProcessRenderMode = 'SoftwareOnly'

$root     = Join-Path $env:USERPROFILE '.claude\agent-pager'
$sessDir  = Join-Path $root 'sessions'
$cfgFile  = Join-Path $root 'config.json'
New-Item -ItemType Directory -Force $sessDir | Out-Null
# started from a project's folder: step out of it, so you can still move or delete it
[Environment]::CurrentDirectory = $env:USERPROFILE; Set-Location -LiteralPath $env:USERPROFILE

# ---------- single instance ----------
# Local\ = per Windows logon session, so other users on the same PC get their own pager
$created = $false
try { $mutex = New-Object System.Threading.Mutex($true, 'Local\ClaudeAgentPager', [ref]$created) } catch { exit 0 }
if (-not $created) { exit 0 }
# started (by hand or by a new session): forget an earlier "closed until logon"
Remove-Item (Join-Path $root 'closed-until-logon') -Force -ErrorAction SilentlyContinue

# ---------- Windows calls (one compile for all of them) ----------
Add-Type @'
using System; using System.Text; using System.Collections.Generic; using System.Runtime.InteropServices;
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
    [DllImport("kernel32.dll")] static extern bool AttachConsole(uint pid);
    [DllImport("kernel32.dll")] static extern bool FreeConsole();
    [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern uint GetConsoleTitle(StringBuilder b, uint n);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool SetConsoleTitle(string s);
    [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr h, uint flags);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    static string Title() { var b = new StringBuilder(2048); GetConsoleTitle(b, 2048); return b.ToString(); }
    // The visible window showing this process's console (zero if there is none) and the console's
    // title. We join that console only for the moment it takes to ask.
    public static IntPtr ConsoleOwner(int pid, out string title) {
        title = "";
        FreeConsole();
        if (!AttachConsole((uint)pid)) return IntPtr.Zero;
        try {
            title = Title();
            IntPtr c = GetConsoleWindow();
            if (c == IntPtr.Zero) return c;
            IntPtr h = GetAncestor(c, 3);   // GA_ROOTOWNER: Windows Terminal owns the console's hidden window
            return IsWindowVisible(h) ? h : IntPtr.Zero;
        } finally { FreeConsole(); }
    }
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc e, IntPtr l);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder b, int n);
    public static bool IsForeground(IntPtr h) { return GetForegroundWindow() == h; }
    public static IntPtr Foreground() { return GetForegroundWindow(); }
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder b, int n);
    public static int PidOf(IntPtr h) { uint p; GetWindowThreadProcessId(h, out p); return (int)p; }
    public static string TitleOf(IntPtr h) { var b = new StringBuilder(1024); GetWindowText(h, b, 1024); return b.ToString(); }
    // the desktop and the taskbar: not something to go back to
    public static bool IsShell(IntPtr h) {
        var b = new StringBuilder(256); GetClassName(h, b, 256); string c = b.ToString();
        return c == "Progman" || c == "WorkerW" || c == "Shell_TrayWnd" || c == "Shell_SecondaryTrayWnd";
    }
    [StructLayout(LayoutKind.Sequential)] struct LastInput { public uint size; public uint time; }
    [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LastInput i);
    // how long ago the keyboard or mouse was last used (not what was pressed)
    public static double IdleSeconds() {
        var i = new LastInput(); i.size = 8;
        return GetLastInputInfo(ref i) ? unchecked((uint)Environment.TickCount - i.time) / 1000.0 : 0;
    }
    // visible windows of a process, frontmost first, with their titles
    public static List<KeyValuePair<IntPtr, string>> Windows(int pid) {
        var r = new List<KeyValuePair<IntPtr, string>>();
        EnumWindows((h, l) => {
            uint p; GetWindowThreadProcessId(h, out p);
            if (p == (uint)pid && IsWindowVisible(h)) {
                var b = new StringBuilder(1024); GetWindowText(h, b, 1024);
                if (b.Length > 0) r.Add(new KeyValuePair<IntPtr, string>(h, b.ToString()));
            }
            return true;
        }, IntPtr.Zero);
        return r;
    }
    // Change the console title, but only if it is still onlyIf (empty = always).
    public static void Retitle(int pid, string title, string onlyIf) {
        FreeConsole();
        if (!AttachConsole((uint)pid)) return;
        try { if (string.IsNullOrEmpty(onlyIf) || Title() == onlyIf) SetConsoleTitle(title); } finally { FreeConsole(); }
    }
}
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
public static class PagerKeys {
    [DllImport("user32.dll")] public static extern bool RegisterHotKey(IntPtr h, int id, uint mods, uint vk);
    [DllImport("user32.dll")] public static extern bool UnregisterHotKey(IntPtr h, int id);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern uint RegisterWindowMessage(string name);
}
'@

# ---------- settings ----------
function Read-Text([string]$path) {   # never blocks a hook that is replacing the file
    $fs = New-Object IO.FileStream($path, 'Open', 'Read', 'ReadWrite,Delete')
    try { (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
}
function Write-Text([string]$path, [string]$text) {   # whole file or nothing
    $tmp = "$path.$PID.tmp"
    [IO.File]::WriteAllText($tmp, $text, (New-Object Text.UTF8Encoding $false))
    if ([IO.File]::Exists($path)) { [IO.File]::Replace($tmp, $path, [NullString]::Value) } else { [IO.File]::Move($tmp, $path) }
}
function New-DefaultConfig {
    [pscustomobject]@{
        toast_desktop_sessions = $false   # the Claude desktop app already shows its own banners
        toast_cli_sessions     = $true    # terminal sessions have no banners of their own
        sound                  = $true
        snooze_until           = ''       # no sounds, pop-ups or bring-me-back until then; 'off' = until turned back on
        hide_after_hours       = 12       # hide sessions untouched this long
        hide_seen_after_hours  = 2        # the same, for ones you have seen or stopped
        start_collapsed        = $false
        show_cat               = $true    # the cat on top of the window
        auto_start_pager       = $true    # plugin: open this window whenever a Claude session starts
        ignore_folders         = @()      # sessions in these folders (and below) are never tracked
        hotkey_jump            = 'Ctrl+Alt+J'   # open the session that has waited longest for you
        hotkey_toggle          = 'Ctrl+Alt+K'   # show / hide the pager
        hotkey_next            = 'Ctrl+Alt+Right'   # open the next session in the list ('' = off)
        hotkey_prev            = 'Ctrl+Alt+Left'    # open the previous session ('' = off)
        number_hotkeys         = $true    # Ctrl+Alt+1 to 9 open the session in that row
        fade_after_seconds     = 30       # fade when not used for this long (0 = never)
        fade_opacity           = 35       # how much is left when faded (percent)
        auto_return_all        = $false   # "bring me back" for every session, not just the ones you mark
        auto_return_delay_seconds = 5     # countdown (with Cancel) before switching you; 0 = switch at once
        take_me_back           = $true    # after you reply, go back to the window you were in before
    }
}
$cfg = New-DefaultConfig
$script:cfgStamp = $null
# Load config.json over the defaults. False if the file is missing or isn't valid JSON.
function Import-Config {
    $script:cfgStamp = [IO.File]::GetLastWriteTimeUtc($cfgFile)
    try { $u = Read-Text $cfgFile | ConvertFrom-Json } catch { return $false }
    if (-not $u) { return $false }
    $new = New-DefaultConfig
    foreach ($p in $u.PSObject.Properties) { $new | Add-Member -Force NoteProperty $p.Name $p.Value }
    $new.ignore_folders = @($new.ignore_folders | Where-Object { $_ })
    $global:cfg = $new
    return $true
}
# Change some settings on top of what is in the file now, so edits made by hand are kept.
function Save-Config([hashtable]$changes) {
    if ([IO.File]::Exists($cfgFile) -and -not (Import-Config)) { Copy-Item $cfgFile "$cfgFile.broken" -Force }
    foreach ($k in $changes.Keys) { $cfg | Add-Member -Force NoteProperty $k $changes[$k] }
    Write-Text $cfgFile ($cfg | ConvertTo-Json)
    $script:cfgStamp = [IO.File]::GetLastWriteTimeUtc($cfgFile)
}
if ([IO.File]::Exists($cfgFile)) { [void](Import-Config) } else { Save-Config @{} }

# ---------- snooze ----------
function Test-Snoozed {
    $v = [string]$cfg.snooze_until
    if (-not $v) { return $false }
    if ($v -eq 'off') { return $true }
    try { return ([datetime]$v) -gt (Get-Date) } catch { return $false }
}
function Set-Snooze([string]$until) {
    Save-Config @{ snooze_until = $until }
    if ($until) { $script:pending = $null; $script:came = $null; Update-ReturnBar }
    Update-Bell
}
function Update-Bell {
    $on = Test-Snoozed
    $text = if (-not $on) { '' } elseif ($cfg.snooze_until -eq 'off') { 'Alerts are off' } else { 'Alerts are quiet until ' + ([datetime]$cfg.snooze_until).ToString('t') }
    if ($SnoozeText.Text -eq $text -and $BtnBell.Tag -eq $on) { return }
    $SnoozeText.Text = $text
    $SnoozeText.Visibility = if ($on) { 'Visible' } else { 'Collapsed' }
    $BtnBell.Tag = $on
    $BtnBell.Content = [string][char]$(if ($on) { 0xE7ED } else { 0xEA8F })
    $BtnBell.Foreground = Brush $(if ($on) { '#FFB61E' } else { '#C5CBEA' })
    $BtnBell.ToolTip = if ($on) { 'Alerts are quiet. Click to turn them back on.' } else { 'Quiet for 30 minutes (right-click the header for more choices)' }
}

# ---------- toast ----------
$script:toastOk = $null   # loaded with the first pop-up
$appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
function Show-Toast([string]$title, [string]$body) {
    if ($null -eq $script:toastOk) {
        try {
            [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
            [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null
            $script:toastOk = $true
        } catch { $script:toastOk = $false }
    }
    if (-not $script:toastOk) { return }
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
        Title="Claude Agent Pager" Width="300" SizeToContent="Height"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        Topmost="True" ShowActivated="False" ShowInTaskbar="False" ResizeMode="NoResize" FontFamily="Segoe UI Variable Display, Segoe UI">
  <Window.Resources>
    <Style TargetType="Button"><Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
      <Grid><Border Background="{TemplateBinding Background}" CornerRadius="6"/><Border x:Name="Glow" Background="White" CornerRadius="6" Opacity="0"/>
        <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center" RecognizesAccessKey="True"/></Grid>
      <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Glow" Property="Opacity" Value="0.16"/></Trigger></ControlTemplate.Triggers>
    </ControlTemplate></Setter.Value></Setter></Style>
    <Style TargetType="ScrollBar"><Setter Property="Width" Value="7"/><Setter Property="MinWidth" Value="7"/><Setter Property="Opacity" Value="0.45"/></Style>
  </Window.Resources>
  <StackPanel>
  <Canvas x:Name="Cat" Width="68" Height="37" HorizontalAlignment="Left" Margin="12,0,0,-2.5" Panel.ZIndex="1" Cursor="Hand" ToolTip="Click to pet">
    <Canvas.LayoutTransform><ScaleTransform ScaleX="0.8" ScaleY="0.8"/></Canvas.LayoutTransform>
    <Canvas.RenderTransform><TranslateTransform x:Name="CatHop"/></Canvas.RenderTransform>
    <Canvas Canvas.Top="5">
      <Path Data="M53,29 C63,29 65,20 59,13" Stroke="#E08A3C" StrokeThickness="5" StrokeStartLineCap="Round" StrokeEndLineCap="Round">
        <Path.RenderTransform><RotateTransform x:Name="CatTail" CenterX="54" CenterY="29"/></Path.RenderTransform>
      </Path>
      <Path Data="M15,32 C15,16 27,11 38,11 C50,11 57,20 57,32 Z" Fill="#F4A259"/>
      <Path Data="M41,11.5 L40,17 M47,14 L45,19.5 M52,18.5 L49,23" Stroke="#D9823B" StrokeThickness="2.2" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
      <Canvas>
        <Canvas.RenderTransform><TranslateTransform x:Name="CatHead"/></Canvas.RenderTransform>
        <Polygon Points="7,14 8.5,1 18,7" Fill="#F4A259"/><Polygon Points="33,14 31.5,1 22,7" Fill="#F4A259"/>
        <Polygon Points="10,9 10.5,4.5 14.5,7.5" Fill="#F7B8B0"/><Polygon Points="30,9 29.5,4.5 25.5,7.5" Fill="#F7B8B0"/>
        <Ellipse Canvas.Left="5" Canvas.Top="5" Width="30" Height="23" Fill="#F7AE69"/>
        <Path Data="M20,5.5 L20,9.5 M16,6.2 L16.6,9 M24,6.2 L23.4,9" Stroke="#D9823B" StrokeThickness="1.8" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
        <Ellipse Canvas.Left="14" Canvas.Top="17" Width="12" Height="8.5" Fill="#FFE9D2"/>
        <Path x:Name="CatEyes" Stroke="#2B2D34" StrokeThickness="1.7" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
        <Path Data="M18.6,18 L21.4,18 L20,19.8 Z" Fill="#E0736B"/>
        <Path Data="M20,19.8 Q18.6,22.4 17,21 M20,19.8 Q21.4,22.4 23,21" Stroke="#8A5A44" StrokeThickness="1"/>
        <Path Data="M9.5,19 L3.5,18 M9.5,21 L4,22 M30.5,19 L36.5,18 M30.5,21 L36,22" Stroke="#B8FFFFFF" StrokeThickness="0.8"/>
      </Canvas>
      <Ellipse Canvas.Left="9" Canvas.Top="26.5" Width="9" Height="6.5" Fill="#FFE9D2"><Ellipse.RenderTransform><TranslateTransform x:Name="CatPawL"/></Ellipse.RenderTransform></Ellipse>
      <Ellipse Canvas.Left="22" Canvas.Top="26.5" Width="9" Height="6.5" Fill="#FFE9D2"><Ellipse.RenderTransform><TranslateTransform x:Name="CatPawR"/></Ellipse.RenderTransform></Ellipse>
      <TextBlock x:Name="CatMark" Canvas.Left="41" Canvas.Top="-4" FontSize="12" FontWeight="Bold"/>
    </Canvas>
  </Canvas>
  <Border x:Name="Shell" CornerRadius="11" BorderBrush="#33FFFFFF" BorderThickness="1.5" Padding="7,6,7,3">
    <Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="0.6,1"><GradientStop Color="#FB323B78" Offset="0"/><GradientStop Color="#FB1D2350" Offset="0.45"/><GradientStop Color="#FB141832" Offset="1"/></LinearGradientBrush></Border.Background>
    <StackPanel>
      <Grid x:Name="Header" Background="Transparent" Cursor="SizeAll">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <TextBlock x:Name="Caption" Text="Agent Pager" Foreground="White" FontWeight="Bold" FontSize="12.5" VerticalAlignment="Center" Margin="2,0,7,0"/>
          <StackPanel x:Name="Summary" Orientation="Horizontal" VerticalAlignment="Center"/>
        </StackPanel>
        <Button x:Name="BtnBell" Grid.Column="1" FontFamily="Segoe MDL2 Assets" FontSize="11" Margin="4,0,0,0" Width="20" Height="19" Background="Transparent" Foreground="#C5CBEA" BorderThickness="0" Cursor="Hand"/>
        <Button x:Name="BtnGear" Grid.Column="2" Content="&#xE713;" FontFamily="Segoe MDL2 Assets" FontSize="11" Width="20" Height="19" Background="Transparent" Foreground="#C5CBEA" BorderThickness="0" Cursor="Hand" ToolTip="Settings"/>
        <Button x:Name="BtnMin" Grid.Column="3" Content="&#x2013;" Width="20" Height="19" Background="Transparent" Foreground="#C5CBEA" BorderThickness="0" Cursor="Hand" ToolTip="Collapse / expand"/>
        <Button x:Name="BtnClose" Grid.Column="4" Content="&#x2715;" Width="20" Height="19" Background="Transparent" Foreground="#C5CBEA" BorderThickness="0" Cursor="Hand" ToolTip="Quit (stays closed until you next sign in to Windows; type /agent-pager:open in Claude to reopen)"/>
      </Grid>
      <TextBlock x:Name="SnoozeText" Visibility="Collapsed" Foreground="#FFD27A" FontSize="10.5" Margin="2,3,0,0"/>
      <Border x:Name="ReturnBar" Visibility="Collapsed" CornerRadius="8" Background="#FF3D6BFF" Padding="8,4,4,4" Margin="0,5,0,0">
        <Grid>
          <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
          <TextBlock x:Name="ReturnText" Foreground="White" FontWeight="SemiBold" FontSize="12" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
          <Button x:Name="BtnGoNow" Grid.Column="1" Content="Go now" Margin="6,0,0,0" Padding="7,2" FontSize="11" Background="White" Foreground="#2443B8" FontWeight="SemiBold" BorderThickness="0" Cursor="Hand"/>
          <Button x:Name="BtnCancelReturn" Grid.Column="2" Content="Cancel" Margin="4,0,0,0" Padding="7,2" FontSize="11" Background="#33FFFFFF" Foreground="White" BorderThickness="0" Cursor="Hand"/>
        </Grid>
      </Border>
      <ScrollViewer MaxHeight="290" Margin="0,6,0,0" VerticalScrollBarVisibility="Auto" Focusable="False"><StackPanel x:Name="List"/></ScrollViewer>
      <TextBlock x:Name="Empty" Text="No active sessions" Foreground="#B4BCE3" FontSize="11.5" Margin="2,0,0,4"/>
    </StackPanel>
  </Border>
  </StackPanel>
</Window>
'@
$win = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
$Header  = $win.FindName('Header');  $List = $win.FindName('List');  $Empty = $win.FindName('Empty')
$Summary = $win.FindName('Summary'); $BtnMin = $win.FindName('BtnMin'); $BtnClose = $win.FindName('BtnClose')
$Shell   = $win.FindName('Shell')
$BtnBell = $win.FindName('BtnBell'); $BtnGear = $win.FindName('BtnGear'); $SnoozeText = $win.FindName('SnoozeText'); $Caption = $win.FindName('Caption')
$BtnBell.Add_Click({ Set-Snooze $(if (Test-Snoozed) { '' } else { (Get-Date).AddMinutes(30).ToString('o') }) })
$BtnGear.Add_Click({ Show-Settings })
$ReturnBar = $win.FindName('ReturnBar'); $ReturnText = $win.FindName('ReturnText')
$win.FindName('BtnGoNow').Add_Click({ if ($script:pending) { if ($script:pending.back) { Complete-Back } else { Complete-Return $script:pending.s }; Update-View } })
$win.FindName('BtnCancelReturn').Add_Click({ if ($script:pending.back) { $script:came = $null }; $script:pending = $null; Update-ReturnBar })

$script:collapsed = [bool]$cfg.start_collapsed
$posFile = Join-Path $root 'position.json'
$Header.Add_MouseLeftButtonDown({
    try {
        $x = $win.Left; $y = $win.Top
        $win.DragMove()   # returns when the mouse is released
        if ($win.Left -ne $x -or $win.Top -ne $y) {
            # bottom-right corner: the window grows upwards from there
            Write-Text $posFile (@{ right = $win.Left + $win.ActualWidth; bottom = $win.Top + $win.ActualHeight } | ConvertTo-Json)
        }
    } catch {}
})
# X = quit, and stay closed until the next Windows sign-in (or until started by hand)
$BtnClose.Add_Click({
    try { (Get-Date).ToString('o') | Set-Content (Join-Path $root 'closed-until-logon') -Encoding UTF8 } catch {}
    $win.Close() })
$BtnMin.Add_Click({ $script:collapsed = -not $script:collapsed; Update-View })

$win.Add_Loaded({
    $wa = [System.Windows.SystemParameters]::WorkArea
    $right = $wa.Right - 16; $bottom = $wa.Bottom - 16
    try {
        # where you last dragged it, unless that screen is gone
        $p = Read-Text $posFile | ConvertFrom-Json
        $sp = [System.Windows.SystemParameters]
        if ($p.right -le $sp::VirtualScreenLeft + $sp::VirtualScreenWidth + 1 -and $p.right - $win.ActualWidth -ge $sp::VirtualScreenLeft - 1 -and
            $p.bottom -le $sp::VirtualScreenTop + $sp::VirtualScreenHeight + 1 -and $p.bottom - 40 -ge $sp::VirtualScreenTop) { $right = $p.right; $bottom = $p.bottom }
    } catch {}
    $win.Left = $right - $win.ActualWidth
    $win.Top  = $bottom - $win.ActualHeight
})
# keep it anchored to the bottom when height changes (unless the user dragged it up)
$win.Add_SizeChanged({ param($s, $e)
    if ($e.HeightChanged -and $e.PreviousSize.Height -gt 0) { $win.Top -= ($e.NewSize.Height - $e.PreviousSize.Height) }
})

$bc = New-Object System.Windows.Media.BrushConverter
$brushes = @{}
function Grad([string]$from, [string]$to, [double]$angle) {
    $k = "$from>$to@$angle"
    if (-not $brushes[$k]) {
        $cc = [System.Windows.Media.ColorConverter]
        $b = New-Object System.Windows.Media.LinearGradientBrush($cc::ConvertFromString($from), $cc::ConvertFromString($to), $angle); $b.Freeze(); $brushes[$k] = $b
    }
    return $brushes[$k]
}
function Brush([string]$hex) {
    if (-not $brushes[$hex]) { $b = $bc.ConvertFromString($hex); $b.Freeze(); $brushes[$hex] = $b }
    return $brushes[$hex]
}
$colors = @{ needs = '#FFB61E'; error = '#FF5470'; done = '#2FE39B'; working = '#57A8FF'; stopped = '#A9B0D3'; idle = '#8C94C0' }
# lighter versions for text on a row tinted with the same colour
$textOn = @{ needs = '#FFDB8F'; error = '#FFB3C0'; done = '#C9F7E3'; working = '#BFDDFF'; stopped = '#B4BCE3'; idle = '#B4BCE3' }
# symbols from the Windows icon font
$icons  = @{ needs = 0xE8BD; error = 0xE711; done = 0xE73E; working = 0xE712; stopped = 0xE71A; idle = 0xE708 }
$labels = @{ needs = 'Needs you'; error = 'Stopped by an error'; done = 'Done'; working = 'Working'; stopped = 'You stopped it'; idle = 'Idle' }
$order  = @{ needs = 0; error = 1; done = 2; working = 3; stopped = 4; idle = 5 }
$alerting = 'needs', 'error', 'done'   # states that call you back

$script:prev = @{}       # session_id -> last effective state and its start, so a turn shorter than our 2 s is noticed too
$script:seen = @{}       # session_id -> 'since' value the user acknowledged
$script:seenAt = @{}     # session_id -> when
function Set-Seen($s) { $script:seen[$s.session_id] = $s.since; $script:seenAt[$s.session_id] = Get-Date }
$script:first = $true
$script:lastSig = $null

function Format-Age([datetime]$t) {
    $d = (Get-Date) - $t
    if ($d.TotalSeconds -lt 60) { return 'now' }
    if ($d.TotalMinutes -lt 60) { return '{0}m' -f [int][math]::Floor($d.TotalMinutes) }
    if ($d.TotalHours -lt 24)   { return '{0}h' -f [int][math]::Floor($d.TotalHours) }
    return '{0}d' -f [int][math]::Floor($d.TotalDays)
}


# ---------- pick the right tab in Windows Terminal ----------
function Get-TerminalTabs([IntPtr]$h) {
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes   # loaded with the first use
    $type = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::TabItem)
    @([System.Windows.Automation.AutomationElement]::FromHandle($h).FindAll('Descendants', $type))
}
# titles start with a symbol that animates while Claude works: compare without it
function Get-PlainTitle([string]$t) { ($t -replace '^[^\p{L}\p{N}]+', '').Trim() }
function Select-TerminalTab([IntPtr]$h, [int]$procId, [string]$title) {
    $tabs = @(Get-TerminalTabs $h)
    if ($tabs.Count -lt 2) { return }
    $plain = Get-PlainTitle $title
    $hit = @($tabs | Where-Object { $plain -and (Get-PlainTitle $_.Current.Name) -eq $plain })
    if ($hit.Count -ne 1) {
        # several tabs share the title: give ours a unique one for a moment to see which it is
        $mark = 'Agent Pager ' + [guid]::NewGuid().ToString('N').Substring(0, 8)
        [PagerWin]::Retitle($procId, $mark, '')
        try {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            do { Start-Sleep -Milliseconds 40; $hit = @($tabs | Where-Object { $_.Current.Name -eq $mark }) } while (-not $hit.Count -and $sw.ElapsedMilliseconds -lt 800)
        } finally { [PagerWin]::Retitle($procId, $title, $mark) }
    }
    if ($hit.Count -eq 1) { $hit[0].GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select() }
}

# An editor has one process for all its windows. Their titles contain the open folder
# ("app.py - my-project - Visual Studio Code"): pick the one for this session's folder,
# or for the closest parent folder.
function Find-AppWindow($p, [string]$cwd) {
    $wins = [PagerWin]::Windows($p.Id)
    for ($d = $cwd; $d; $d = Split-Path $d -Parent) {
        $name = Split-Path $d -Leaf
        if (-not $name) { break }
        $re = '(^| - )' + [regex]::Escape($name) + '( \(Workspace\))?( - |$)'
        foreach ($w in $wins) { if ($w.Value -match $re) { return $w.Key } }
    }
    return $p.MainWindowHandle
}

function Focus-Claude($s) {
    try {
        if ($s.source -eq 'claude-desktop' -and $s.host_session -match '^local_[A-Za-z0-9-]{1,64}$') {
            # bring the Claude window forward, then use the app's own deep link to open exactly this session
            $cw = Get-Process -Name 'claude' -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
            if ($cw) { $script:claudeWin = $cw.MainWindowHandle }
            [PagerWin]::Bring($(if ($cw) { $cw.MainWindowHandle } else { [IntPtr]::Zero }))
            Start-Process "claude://code/continue?session=$($s.host_session)"
            return
        }
        # terminal session: find the window and tab that show its console
        if ($s.term_pid -and $s.source -ne 'claude-vscode') {
            $c = Get-Process -Id ([int]$s.term_pid) -ErrorAction SilentlyContinue
            # same process, not a new one that was given the same id
            if ($c -and [math]::Abs(($c.StartTime - [datetime]$s.term_started).TotalSeconds) -lt 2) {
                $title = ''
                $h = [PagerWin]::ConsoleOwner($c.Id, [ref]$title)
                if ($h -ne [IntPtr]::Zero) {
                    try { Select-TerminalTab $h $c.Id $title } catch { Write-PagerLog "tab not selected: $_" }
                    $script:claudeWin = $h
                    [PagerWin]::Bring($h)
                    return
                }
            }
        }
        if ($s.window_pid) {
            # terminal inside another app (VS Code, ...): bring that app forward
            $p = Get-Process -Id ([int]$s.window_pid) -ErrorAction SilentlyContinue
            if ($p -and $p.ProcessName -ne 'explorer' -and $p.MainWindowHandle -ne 0) {
                $h = Find-AppWindow $p $s.cwd
                $script:claudeWin = $h
                [PagerWin]::Bring($h)
                # Claude's VS Code extension: its own link opens this session's tab. The editor gives
                # the link to its frontmost window, so wait until that is the right one.
                $scheme = @{ 'Code' = 'vscode'; 'Code - Insiders' = 'vscode-insiders'; 'Cursor' = 'cursor' }[$p.ProcessName]
                if ($s.source -eq 'claude-vscode' -and $scheme) {
                    $sw = [Diagnostics.Stopwatch]::StartNew()
                    while (-not [PagerWin]::IsForeground($h) -and $sw.ElapsedMilliseconds -lt 600) { Start-Sleep -Milliseconds 20 }
                    Start-Process "${scheme}://anthropic.claude-code/open?session=$($s.session_id)"
                }
                return
            }
        }
        Write-PagerLog "no window found for $($s.session_id)"
        [System.Media.SystemSounds]::Beep.Play()
    } catch { Write-PagerLog "could not open $($s.session_id): $_" }
}

function Write-PagerLog($m) { try { "$((Get-Date).ToString('HH:mm:ss')) $m" | Add-Content (Join-Path $root 'events.log') -Encoding UTF8 } catch {} }

# ---------- "bring me back" ----------
function Test-AutoReturn($s) { [bool]$cfg.auto_return_all -or [bool]$script:returns[$s.session_id] }
function Set-AutoReturn($s, [bool]$on) {
    $f = Join-Path $sessDir "$($s.session_id).autoreturn"
    if ($on) { [IO.File]::WriteAllText($f, ''); $script:returns[$s.session_id] = $true } else { [IO.File]::Delete($f); $script:returns.Remove($s.session_id) }
}
$script:pending = $null   # @{ s = session; at = time to switch }, or @{ back = $true; s = session; from = start time; hide }

# ---------- "take me back to what I was doing" ----------
# The pager remembers the window you were in when it opened a session. Once you have replied there
# (a new message, or an answer Claude was waiting for) it brings that window back.
$script:came = $null               # @{ from, to = windows; toPid; id = session; at; eff; away }
$script:claudeWin = [IntPtr]::Zero  # set by Focus-Claude: the window it brought forward
$script:otherWin = [IntPtr]::Zero   # last window in front that isn't ours
function Note-OtherWindow {
    $h = [PagerWin]::Foreground()
    if ($h -eq [IntPtr]::Zero -or [PagerWin]::PidOf($h) -eq $PID) { return }
    $script:otherWin = if ([PagerWin]::IsShell($h)) { [IntPtr]::Zero } else { $h }
}
# the desktop app can have several windows: any of them counts as being at that session
function Test-SameWindow([IntPtr]$h, $c) { $h -eq $c.to -or ($c.toPid -and [PagerWin]::PidOf($h) -eq $c.toPid) }
$script:lastOpened = ''   # session id: where next / previous start from
function Open-Session($s) {
    Set-Seen $s
    $script:lastOpened = $s.session_id
    Note-OtherWindow
    $from = $script:otherWin; $old = $script:came
    $script:came = $null; $script:claudeWin = [IntPtr]::Zero
    Focus-Claude $s
    if (-not $cfg.take_me_back -or $script:claudeWin -eq [IntPtr]::Zero) { return }
    $new = @{ to = $script:claudeWin; toPid = $(if ($s.source -eq 'claude-desktop') { [PagerWin]::PidOf($script:claudeWin) } else { 0 }); id = $s.session_id; at = Get-Date; eff = $s.eff; away = $null }
    # going from one session to the next: your own work is still where you first came from
    if ($old -and (Test-SameWindow $from $old)) { $from = $old.from }
    if ($from -eq [IntPtr]::Zero -or (Test-SameWindow $from $new)) { return }
    $new.from = $from
    $script:came = $new
}
function Test-AtClaude {
    $h = [PagerWin]::Foreground()
    $h -eq [IntPtr]::Zero -or [PagerWin]::PidOf($h) -eq $PID -or (Test-SameWindow $h $script:came)
}
function Get-IdleSeconds { [PagerWin]::IdleSeconds() }
# every 2 s while we remember a window: have you replied?
function Watch-Back {
    $c = $script:came
    if (-not $c -or $script:pending -or ((Get-Date) - $c.at).TotalSeconds -lt 2) { return }
    if (-not $cfg.take_me_back -or -not [PagerWin]::IsWindow($c.from)) { $script:came = $null; return }
    $here = Test-AtClaude
    # a quick look elsewhere is fine; if you stay away you have moved on by yourself
    if ($here) { $c.away = $null } elseif (-not $c.away) { $c.away = Get-Date } elseif (((Get-Date) - $c.away).TotalSeconds -gt 30) { $script:came = $null; return }
    $s = $script:lastAll | Where-Object { $_.session_id -eq $c.id } | Select-Object -First 1
    if (-not $s -or $s.eff -ne 'working' -or -not ($c.eff -eq 'needs' -or $s.userDt -gt $c.at)) { return }
    if (-not $here) { $script:came = $null; return }
    $script:pending = @{ back = $true; s = $s; from = Get-Date; hide = -not $win.IsVisible }
    Wake-Pager
    $returnTimer.Start()
    if (-not $win.IsVisible) { $win.Show() }
    Update-ReturnBar
}
function Stop-Back([bool]$forget) {
    if ($script:pending.hide) { $win.Hide() }
    $script:pending = $null
    if ($forget) { $script:came = $null }
    Update-ReturnBar
}
function Complete-Back {
    $h = $script:came.from
    Stop-Back $true
    Write-PagerLog 'back to your own window'
    if ([PagerWin]::IsWindow($h)) { [PagerWin]::Bring($h) }
}
function Update-BackBar {
    $c = $script:came; $for = ((Get-Date) - $script:pending.from).TotalSeconds
    if (-not $c -or -not [PagerWin]::IsWindow($c.from) -or -not (Test-AtClaude)) { Stop-Back $true; return }
    $s = $script:lastAll | Where-Object { $_.session_id -eq $c.id } | Select-Object -First 1
    if (-not $s -or $s.eff -ne 'working') { Stop-Back $false; return }   # it needs you again, or is done already
    # counts down only while your hands are still, so it never interrupts your typing
    $delay = [math]::Max(1, [double]$cfg.auto_return_delay_seconds)
    $left = [math]::Ceiling($delay - [math]::Min($for, (Get-IdleSeconds)))
    if ($left -le 0) { Complete-Back; return }
    if ($for -gt $delay + 30) { Stop-Back $true; return }   # still busy here: you want to stay
    $ReturnText.Text = "${left}s  Back to $([PagerWin]::TitleOf($c.from))"
    $ReturnBar.Visibility = 'Visible'
}

function Start-Return($s) {
    if ($script:pending -and -not $script:pending.back) { return }   # one at a time; the rest stay highlighted in the list
    $delay = [double]$cfg.auto_return_delay_seconds
    if ($delay -le 0) { Complete-Return $s; return }
    $script:pending = @{ s = $s; at = (Get-Date).AddSeconds($delay) }
    Wake-Pager
    Write-PagerLog "countdown started for $($s.session_id)"
    $returnTimer.Start()
    $script:collapsed = $false
    if (-not $win.IsVisible) { $win.Show() }
    Update-ReturnBar
}
function Complete-Return($s) {
    $script:pending = $null
    $ReturnBar.Visibility = 'Collapsed'
    Write-PagerLog "returning to $($s.session_id)"
    Open-Session $s
}
function Update-ReturnBar {
    if (-not $script:pending) { $returnTimer.Stop(); $ReturnBar.Visibility = 'Collapsed'; return }
    if ($script:pending.back) { Update-BackBar; return }
    # you already replied there yourself: nothing to bring you back for
    $now = $script:lastAll | Where-Object { $_.session_id -eq $script:pending.s.session_id } | Select-Object -First 1
    if ($now -and $now.eff -notin $alerting) { $script:pending = $null; Update-ReturnBar; return }
    $left = [math]::Ceiling(($script:pending.at - (Get-Date)).TotalSeconds)
    if ($left -le 0) { Complete-Return $script:pending.s; Update-View; return }
    $what = switch ($script:pending.s.eff) { 'needs' { 'needs you' } 'error' { 'stopped' } default { 'is done' } }
    $ReturnText.Text = "${left}s  $($script:pending.s.label) $what"
    $ReturnBar.Visibility = 'Visible'
}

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
function Get-TailLines([string]$path, [int]$bytes) {
    $fs = New-Object IO.FileStream($path, 'Open', 'Read', 'ReadWrite,Delete')
    try {
        $n = [int][Math]::Min($fs.Length, $bytes); [void]$fs.Seek(-$n, 'End')
        $buf = New-Object byte[] $n; $got = $fs.Read($buf, 0, $n)
        $lines = [Text.Encoding]::UTF8.GetString($buf, 0, $got).Split("`n")
        if ($n -lt $fs.Length -and $lines.Count) { $lines[0] = '' }   # probably cut in half
        return , $lines
    } finally { $fs.Dispose() }
}
# Latest thing in the transcript: @{ step = what Claude is doing; stop = when you interrupted it, or null }
function Get-Activity([string]$path, [datetime]$mtime) {
    $c = $script:stepCache[$path]
    if ($c) {
        if ($c.t -eq $mtime) { return $c }
        # the transcript changes constantly while Claude works; read it at most every 4 s
        if (([datetime]::UtcNow - $c.at).TotalSeconds -lt 4) { return $c }
    }
    $step = if ($c) { $c.step } else { $null }; $stop = $null
    try {
        $lines = Get-TailLines $path 65536; $k = 0
        :scan for ($i = $lines.Count - 1; $i -ge 0 -and $k -lt 15; $i--) {
            $l = $lines[$i]
            if ($l -notmatch '"role":"(assistant|user)"') { continue }
            $k++
            $isUser = $Matches[1] -eq 'user'
            # a tool's result says nothing new, and can be long: skip it without parsing
            if ($isUser -and $l.Contains('"type":"tool_result"') -and -not $l.Contains('[Request interrupted')) { continue }
            try { $d = $l | ConvertFrom-Json } catch { continue }
            if ($d.isSidechain) { continue }
            if ($d.type -eq 'user') {
                $txt = if ($d.message.content -is [string]) { $d.message.content } else { [string]@($d.message.content | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text })[0] }
                if ($txt.StartsWith('[Request interrupted by user')) { $stop = ([datetime]$d.timestamp).ToLocalTime() } else { $step = $null }
                break
            }
            if ($d.type -ne 'assistant') { continue }
            $blocks = @($d.message.content)
            for ($b = $blocks.Count - 1; $b -ge 0; $b--) { $x = Describe-Block $blocks[$b]; if ($x) { $step = $x; break scan } }
        }
    } catch {}
    if ($step -and $step.Length -gt 80) { $step = $step.Substring(0, 79) + [char]0x2026 }
    $c = @{ t = $mtime; at = [datetime]::UtcNow; step = $step; stop = $stop }
    $script:stepCache[$path] = $c
    return $c
}

# The session's own title, as Claude shows it. Claude adds it to the transcript again and again:
# "custom-title" (the app's title, or one you typed) wins over "ai-title". The first look reads the
# end of the file; after that only what was added, at most every 4 s.
$script:titles = @{}   # transcript path -> @{ t = mtime; at = when read; pos = read up to here; custom; ai }
function Get-Title([string]$path, [datetime]$mtime) {
    $c = $script:titles[$path]
    if (-not $c) { $c = @{ t = [datetime]::MinValue; at = [datetime]::MinValue; pos = [long]-1; custom = $null; ai = $null }; $script:titles[$path] = $c }
    if ($c.t -ne $mtime -and ([datetime]::UtcNow - $c.at).TotalSeconds -ge 4) {
        $c.at = [datetime]::UtcNow
        try {
            $fs = New-Object IO.FileStream($path, 'Open', 'Read', 'ReadWrite,Delete')
            try {
                $len = $fs.Length
                if ($c.pos -gt $len) { $c.pos = [long]-1 }   # file was replaced
                $sizes = if ($c.pos -ge 0) { , [Math]::Min($len - $c.pos, 4194304) } else { 65536, 4194304 }
                foreach ($size in $sizes) {
                    $n = [int][Math]::Min($len, $size)
                    [void]$fs.Seek($len - $n, 'Begin')
                    $buf = New-Object byte[] $n; $got = $fs.Read($buf, 0, $n)
                    $end = if ($got) { [Array]::LastIndexOf($buf, [byte]10, $got - 1) + 1 } else { 0 }   # whole lines only
                    $text = [Text.Encoding]::UTF8.GetString($buf, 0, $end)
                    foreach ($kind in 'custom', 'ai') {
                        $mark = "{`"type`":`"$kind-title`""
                        $i = $text.LastIndexOf($mark, [StringComparison]::Ordinal)
                        while ($i -gt 0 -and $text[$i - 1] -ne "`n") { $i = $text.LastIndexOf($mark, $i - 1, [StringComparison]::Ordinal) }
                        if ($i -lt 0) { continue }
                        $d = $text.Substring($i, $text.IndexOf("`n", $i) - $i) | ConvertFrom-Json
                        $v = (([string]$d."${kind}Title") -replace '\s+', ' ').Trim()
                        $c[$kind] = if ($v.Length -gt 80) { $v.Substring(0, 79) + [char]0x2026 } else { $v }
                    }
                    if ($c.custom -or $n -eq $len) { break }
                }
                $c.pos = $len - $n + $end
                $c.t = $mtime
            } finally { $fs.Dispose() }
        } catch {}
    }
    if ($c.custom) { $c.custom } else { $c.ai }
}

$script:files = @{}      # state file name -> @{ t = write time; s = session }
$script:returns = @{}    # sessions marked "bring me back"
$script:nextSweep = [datetime]::MinValue
# Terminal closed without Claude saying goodbye? Then its process is gone.
function Test-Gone($s) {
    if (-not $s.term_pid -or -not $s.term_started) { return $false }
    try { $p = [Diagnostics.Process]::GetProcessById([int]$s.term_pid) } catch { return $true }
    try { return [math]::Abs(($p.StartTime - [datetime]$s.term_started).TotalSeconds) -ge 2 } catch { return $false } finally { $p.Dispose() }
}
# Runs every 2 seconds: one directory listing, and only files that changed are read again.
function Read-Sessions {
    $now = Get-Date; $out = @()
    $cut = $now.AddHours(-[double]$cfg.hide_after_hours); $cutSeen = $now.AddHours(-[double]$cfg.hide_seen_after_hours)
    $sweep = $now -gt $script:nextSweep
    if ($sweep) { $script:nextSweep = $now.AddSeconds(30) }
    $muted = @{}; $marked = @{}; $json = @()
    foreach ($f in (New-Object IO.DirectoryInfo $sessDir).GetFiles()) {
        switch ($f.Extension) {
            '.json'       { $json += $f }
            '.muted'      { $muted[$f.Name.Substring(0, $f.Name.Length - 6)] = $true }
            '.autoreturn' { $marked[$f.Name.Substring(0, $f.Name.Length - 11)] = $true }
        }
        if ($sweep -and $f.LastWriteTime -lt $now.AddDays($(if ($f.Extension -eq '.json') { -3 } else { -7 }))) { try { $f.Delete() } catch {} }
    }
    $script:returns = $marked
    $live = @{}; $paths = @{}
    foreach ($f in $json) {
        try {
            $id = $f.Name.Substring(0, $f.Name.Length - 5)
            if ($muted[$id] -or $id -notmatch '^[A-Za-z0-9_-]{1,100}$') { continue }
            $c = $script:files[$f.Name]
            if (-not $c -or $c.t -ne $f.LastWriteTimeUtc) {
                $s = Read-Text $f.FullName | ConvertFrom-Json
                $s.session_id = $id   # used in file names and links: only ever the checked name
                $from = if ($s.prompt_at) { $s.prompt_at } else { $s.updated }
                $s | Add-Member -Force -NotePropertyMembers @{ eff = $s.state; step = $null; firstLabel = $s.label; sinceDt = [datetime]$s.since; updatedDt = [datetime]$s.updated; promptDt = [datetime]$from; userDt = $(if ($s.user_prompt_at) { [datetime]$s.user_prompt_at } else { [datetime]::MinValue }) }
                $c = @{ t = $f.LastWriteTimeUtc; s = $s }
            }
            $live[$f.Name] = $c
            $s = $c.s
            if (Test-IgnoredFolder $s.cwd) { continue }
            if ($sweep -and (Test-Gone $s)) { $f.Delete(); $live.Remove($f.Name); continue }
            $upd = $s.updatedDt; $eff = $s.state; $step = $null
            # the transcript tells us more than the hooks do
            if ($s.transcript) {
                $mt = [IO.File]::GetLastWriteTimeUtc($s.transcript)   # year 1601 if there is none
                $tw = $mt.ToLocalTime()
                $paths[$s.transcript] = $true
                $idle = $eff -eq 'done' -and $s.message -eq 'Waiting for your input'
                if ($eff -eq 'working' -or $idle -or ($eff -eq 'needs' -and $tw -gt $upd)) {
                    $a = if ($mt.Year -gt 1601) { Get-Activity $s.transcript $mt } else { $null }
                    if ($a -and $a.stop -and $a.stop -gt $s.promptDt) { $eff = 'stopped' }
                    # you answered the question / permission and Claude carried on
                    elseif ($eff -eq 'needs' -and $tw -gt $upd.AddSeconds(4)) { $eff = 'working' }
                    if ($a -and $eff -eq 'working') { $step = $a.step }
                }
                if ($tw -gt $upd) { $upd = $tw }
            }
            if ($upd -lt $cut -and $eff -ne 'needs') { continue }
            # nothing left to do there: leaves the list sooner
            $wasSeen = $script:seen[$s.session_id] -eq $s.since
            if ($upd -lt $cutSeen -and ($eff -in 'stopped', 'idle' -or ($eff -ne 'needs' -and $wasSeen)) -and -not ($wasSeen -and $script:seenAt[$s.session_id] -gt $cutSeen)) { continue }
            $s.eff = $eff; $s.step = $step
            # same name as in Claude; until it has one, the start of your first message
            $title = if ($s.transcript -and $mt.Year -gt 1601) { Get-Title $s.transcript $mt } else { $null }
            $s.label = if ($title) { $title } else { $s.firstLabel }
            $out += $s
        } catch {}
    }
    $script:files = $live
    if ($sweep) { foreach ($k in @($script:stepCache.Keys)) { if (-not $paths[$k]) { $script:stepCache.Remove($k) } }; foreach ($k in @($script:titles.Keys)) { if (-not $paths[$k]) { $script:titles.Remove($k) } } }
    $out | Sort-Object @{ e = { $order[$_.eff] } }, @{ e = { $_.sinceDt }; Descending = $true }
}

# built when you right-click, not for every row on every refresh
function Show-RowMenu($s) {
    $on = Test-AutoReturn $s
    $menu = New-Object System.Windows.Controls.ContextMenu
    $menu.Items.Add((New-MenuItem 'Open session'        $s { param($t) Open-Session $t })) | Out-Null
    $menu.Items.Add((New-MenuItem 'Mark as seen'        $s { param($t) Set-Seen $t })) | Out-Null
    $menu.Items.Add((New-MenuItem $(if ($on) { 'Bring me back: turn off' } else { 'Bring me back when it finishes or needs me' }) $s { param($t)
        Set-AutoReturn $t (-not (Test-AutoReturn $t)) })) | Out-Null
    $menu.Items.Add((New-MenuItem 'Hide for now (comes back on next update)' $s { param($t)
        Remove-Item (Join-Path $sessDir "$($t.session_id).json") -Force -ErrorAction SilentlyContinue })) | Out-Null
    $menu.Items.Add((New-Object System.Windows.Controls.Separator)) | Out-Null
    $menu.Items.Add((New-MenuItem 'Stop tracking this session' $s { param($t)
        Set-Content (Join-Path $sessDir "$($t.session_id).muted") '' -Encoding UTF8 })) | Out-Null
    $menu.Items.Add((New-MenuItem "Stop tracking folder '$(Split-Path $s.cwd -Leaf)'" $s { param($t)
        Save-Config @{ ignore_folders = @(@($cfg.ignore_folders) + $t.cwd | Where-Object { $_ } | Select-Object -Unique) } })) | Out-Null
    # don't rebuild the list (and close the menu) while it's open
    $menu.Add_Opened({ $script:menuOpen = $true })
    $menu.Add_Closed({ $script:menuOpen = $false })
    $menu.IsOpen = $true
}

function New-Row($s, [int]$num) {
    $c = $colors[$s.eff]
    $acked = ($script:seen[$s.session_id] -eq $s.since)
    $row = New-Object System.Windows.Controls.Border
    $row.CornerRadius = 8; $row.Margin = '0,0,0,3'; $row.Cursor = 'Hand'; $row.BorderThickness = 1
    $hex = $c.Substring(1)
    $loud = -not $acked -and $s.eff -in $alerting   # something new for you: strong colour
    $slim = -not $loud -and $s.eff -notin 'working', 'needs'   # nothing to do here: one line is enough
    $row.Padding = if ($slim) { '6,2,6,3' } else { '6,4,6,5' }
    $edge = Brush $(if ($loud) { "#99$hex" } else { '#1FFFFFFF' })
    $row.BorderBrush = $edge
    $row.Add_MouseEnter({ param($sender, $e) $sender.BorderBrush = Brush '#B3FFFFFF' })
    $row.Add_MouseLeave({ param($sender, $e) $sender.BorderBrush = $sender.Child.Tag })
    $row.Background = if ($loud) { Grad "#70$hex" "#26$hex" 0 } elseif ($s.eff -eq 'working') { Grad "#40$hex" "#14$hex" 0 } else { Brush '#17FFFFFF' }
    $where = switch ($s.source) { 'claude-desktop' { 'app' } 'claude-vscode' { 'editor' } default { 'terminal' } }
    $detail = if ($s.eff -in $alerting -and $s.message) { $s.message } elseif ($s.eff -eq 'working' -and $s.step) { $s.step } else { $labels[$s.eff] }
    if ($s.eff -eq 'done' -and [int]$s.background -gt 0) { $detail = "$([int]$s.background) still running $([char]0x00B7) $detail" }
    $keys = if ($num) { "  -  Ctrl+Alt+${num}: open" } else { '' }
    $row.ToolTip = "$($s.prompt)`n$detail`n$($s.cwd) ($where)`nClick: open session  -  Right-click: more options$keys"

    $g = New-Object System.Windows.Controls.Grid
    $g.Tag = $edge
    foreach ($w in 'Auto', 'Auto', '*', 'Auto') { $cd = New-Object System.Windows.Controls.ColumnDefinition; $cd.Width = $w; $g.ColumnDefinitions.Add($cd) }

    # its number shortcut: Ctrl+Alt+1 opens the top row
    if ($num) {
        $nt = New-Object System.Windows.Controls.TextBlock
        $nt.Text = [string]$num; $nt.FontSize = 9.5; $nt.Foreground = Brush '#9AA2CF'; $nt.Width = 8; $nt.Margin = '0,0,3,0'
        $nt.VerticalAlignment = 'Center'; $nt.TextAlignment = 'Center'
        [System.Windows.Automation.AutomationProperties]::SetName($nt, "Ctrl+Alt+$num")
        $g.Children.Add($nt) | Out-Null
    }

    $dot = New-Object System.Windows.Controls.Border
    $size = if ($slim) { 16 } else { 24 }
    $dot.Width = $size; $dot.Height = $size; $dot.CornerRadius = $size / 2; $dot.VerticalAlignment = 'Center'
    $dot.Margin = if ($slim) { '4,0,12,0' } else { '0,0,8,0' }
    $dot.Background = if ($s.eff -in 'stopped', 'idle') { Brush "#40$hex" } else { Brush $c }
    $ic = New-Object System.Windows.Controls.TextBlock
    $ic.Text = [string][char]$icons[$s.eff]; $ic.FontFamily = 'Segoe MDL2 Assets'; $ic.FontSize = if ($slim) { 8 } else { 11 }
    $ic.Foreground = Brush $(if ($s.eff -in 'stopped', 'idle') { '#D5DAF5' } else { '#141832' })
    $ic.HorizontalAlignment = 'Center'; $ic.VerticalAlignment = 'Center'
    $dot.Child = $ic
    [System.Windows.Controls.Grid]::SetColumn($dot, 1); $g.Children.Add($dot) | Out-Null

    $sp = New-Object System.Windows.Controls.StackPanel
    $t1 = New-Object System.Windows.Controls.TextBlock
    $t1.Text = $s.label; $t1.Foreground = Brush $(if ($slim) { '#C5CBEA' } else { '#FFFFFF' }); $t1.FontSize = if ($slim) { 11.5 } else { 12.5 }; $t1.VerticalAlignment = 'Center'; $t1.TextTrimming = 'CharacterEllipsis'
    $t1.FontWeight = if ($loud) { 'Bold' } elseif ($slim) { 'Normal' } else { 'SemiBold' }
    $t2 = New-Object System.Windows.Controls.TextBlock
    # the result / question / current step; the rest is in the tooltip
    $t2.Text = $detail
    $t2.Foreground = Brush $textOn[$s.eff]
    $t2.FontSize = 11; $t2.TextTrimming = 'CharacterEllipsis'
    $sp.VerticalAlignment = 'Center'
    [void]$sp.Children.Add($t1)
    if (-not $slim) { [void]$sp.Children.Add($t2) }
    [System.Windows.Controls.Grid]::SetColumn($sp, 2); $g.Children.Add($sp) | Out-Null

    $right = New-Object System.Windows.Controls.StackPanel
    $right.Margin = '6,0,0,0'; $right.HorizontalAlignment = 'Right'; $right.VerticalAlignment = 'Center'; $right.Orientation = 'Horizontal'
    $age = New-Object System.Windows.Controls.TextBlock
    $age.Text = Format-Age $s.sinceDt; $age.Foreground = Brush '#C5CBEA'; $age.FontSize = 10.5; $age.VerticalAlignment = 'Center'; $age.Margin = '0,0,5,0'
    # "bring me back" toggle: when on, the pager opens this session for you when it finishes or needs you
    $on = Test-AutoReturn $s
    $ret = New-Object System.Windows.Controls.Border
    $ret.CornerRadius = 6; $ret.Padding = '5,0,5,1'; $ret.VerticalAlignment = 'Center'; $ret.Cursor = 'Hand'
    $ret.Background = Brush $(if ($on) { '#FF3D6BFF' } else { '#1FFFFFFF' })
    $ret.ToolTip = if ($on) { 'Bring me back: ON - opens this session when it finishes or needs you. Click to turn off.' } else { 'Bring me back: off. Click so this session opens for you when it finishes or needs you.' }
    $rt = New-Object System.Windows.Controls.TextBlock
    $rt.Text = [string][char]0x21A9; $rt.FontSize = 11; $rt.Foreground = Brush $(if ($on) { '#FFFFFF' } else { '#A7AFD8' })
    $ret.Child = $rt; $ret.Tag = $s
    $ret.Add_MouseLeftButtonUp({ param($sender, $e)
        $e.Handled = $true   # don't also open the session
        Set-AutoReturn $sender.Tag (-not (Test-AutoReturn $sender.Tag)); Update-View })
    $right.Children.Add($age) | Out-Null; $right.Children.Add($ret) | Out-Null
    [System.Windows.Controls.Grid]::SetColumn($right, 3); $g.Children.Add($right) | Out-Null

    $row.Child = $g
    $row.Tag = $s
    $row.Add_MouseLeftButtonUp({ param($sender, $e)
        Open-Session $sender.Tag; Update-View })
    $row.Add_MouseRightButtonUp({ param($sender, $e) $e.Handled = $true; Show-RowMenu $sender.Tag })
    return $row
}

# ---------- the cat ----------
# It moves in short bursts and then sits still: every frame makes Windows redraw the whole
# see-through window, so constant motion would cost a lot of CPU.
$Cat = $win.FindName('Cat'); $CatMark = $win.FindName('CatMark'); $CatEyes = $win.FindName('CatEyes')
$catPart = @{}; foreach ($n in 'Hop', 'Tail', 'Head', 'PawL', 'PawR') { $catPart[$n] = $win.FindName("Cat$n") }
$catEyeShapes = @{
    open  = 'M14,14 L14,15.6 M26,14 L26,15.6'
    shut  = 'M12,15 Q14,17 16,15 M24,15 Q26,17 28,15'
    happy = 'M12,16 Q14,12.6 16,16 M24,16 Q26,12.6 28,16'
    cross = 'M12.4,13 L15.6,16.6 M15.6,13 L12.4,16.6 M24.4,13 L27.6,16.6 M27.6,13 L24.4,16.6'
}
foreach ($k in @($catEyeShapes.Keys)) { $g = [System.Windows.Media.Geometry]::Parse($catEyeShapes[$k]); $g.Freeze(); $catEyeShapes[$k] = $g }
$heart = [string][char]0x2665
# one frame: milliseconds, eyes, mark, head down, tail angle, left paw up, right paw up, hop
$catFrames = @{
    sleep   = @( (2400, 'shut', 'z', 3, 12, 0, 0, 0), (2400, 'shut', 'Z', 3.6, 12, 0, 0, 0) )
    working = @( (150, 'open', '', 1, 0, 3, 0, 0), (150, 'open', '', 1, -6, 0, 3, 0), (150, 'open', '', 1, 0, 3, 0, 0), (150, 'open', '', 1, -6, 0, 3, 0),
                 (150, 'open', '', 1, 0, 3, 0, 0), (2600, 'open', '', 0, 0, 0, 0, 0), (130, 'shut', '', 0, 0, 0, 0, 0), (1800, 'open', '', 0, 0, 0, 0, 0) )
    needs   = @( (170, 'open', '!', 0, -8, 0, 16, 0), (170, 'open', '!', 0, 4, 0, 11, 0), (170, 'open', '!', 0, -8, 0, 16, 0), (170, 'open', '!', 0, 4, 0, 11, 0), (2200, 'open', '!', 0, 0, 0, 16, 0) )
    error   = @( (120, 'cross', '!', 1, -14, 0, 0, 0), (120, 'cross', '!', 1, 6, 0, 0, 0), (120, 'cross', '!', 1, -14, 0, 0, 0), (3500, 'cross', '!', 2, 0, 0, 0, 0) )
    done    = @( (160, 'happy', '', 0, -12, 0, 0, 0), (160, 'happy', '', 0, 6, 0, 0, 0), (160, 'happy', '', 0, -12, 0, 0, 0), (3800, 'happy', '', 0, 0, 0, 0, 0) )
    joy     = @( (120, 'happy', $heart, 0, -14, 4, 4, 5), (120, 'happy', $heart, 0, 4, 0, 0, 0), (120, 'happy', $heart, 0, -14, 4, 4, 5), (120, 'happy', $heart, 0, 4, 0, 0, 0),
                 (120, 'happy', $heart, 0, -14, 4, 4, 5), (900, 'happy', $heart, 0, 0, 0, 0, 0) )
}
$catColor = @{ '!' = '#FFB61E'; 'z' = '#B4BCE3'; $heart = '#FF6B81'; '' = '#FFFFFF' }
$script:catMood = ''; $script:catStep = 0; $script:catJoy = $false
$catTimer = New-Object System.Windows.Threading.DispatcherTimer
function Show-CatFrame {
    $set = $catFrames[$(if ($script:catJoy) { 'joy' } else { $script:catMood })]
    $f = $set[$script:catStep % $set.Count]
    $CatEyes.Data = $catEyeShapes[$f[1]]
    $CatMark.Text = $f[2]
    $CatMark.Foreground = Brush $(if ($script:catMood -eq 'error' -and -not $script:catJoy) { $colors.error } else { $catColor[$f[2]] })
    $catPart.Head.Y = $f[3]; $catPart.Tail.Angle = $f[4]; $catPart.PawL.Y = -$f[5]; $catPart.PawR.Y = -$f[6]; $catPart.Hop.Y = -$f[7]
    $catTimer.Interval = [TimeSpan]::FromMilliseconds($f[0])
}
# runs only while the cat can be seen and Windows animations are on
function Sync-CatTimer {
    $run = $cfg.show_cat -and $win.IsVisible -and $script:catMood -and [System.Windows.SystemParameters]::ClientAreaAnimation
    if ($run -and -not $catTimer.IsEnabled) { $catTimer.Start() } elseif (-not $run -and $catTimer.IsEnabled) { $catTimer.Stop() }
}
$catTimer.Add_Tick({
    try {
        $script:catStep++
        if ($script:catJoy -and $script:catStep -ge $catFrames.joy.Count) { $script:catJoy = $false; $script:catStep = 0 }
        Show-CatFrame
    } catch { $catTimer.Stop() }
})
function Start-CatJoy {
    if (-not [System.Windows.SystemParameters]::ClientAreaAnimation) { return }
    $script:catJoy = $true; $script:catStep = 0; Show-CatFrame
}
function Update-Cat($all) {
    $show = if ($cfg.show_cat) { 'Visible' } else { 'Collapsed' }
    if ([string]$Cat.Visibility -ne $show) { $Cat.Visibility = $show }
    $new = @($all | Where-Object { $script:seen[$_.session_id] -ne $_.since } | ForEach-Object { $_.eff })
    $mood = if (@($all | Where-Object { $_.eff -eq 'needs' }).Count) { 'needs' } elseif ($new -contains 'error') { 'error' }
            elseif (@($all | Where-Object { $_.eff -eq 'working' }).Count) { 'working' } elseif ($new -contains 'done') { 'done' } else { 'sleep' }
    if ($mood -ne $script:catMood) { $script:catMood = $mood; if (-not $script:catJoy) { $script:catStep = 0; Show-CatFrame } }
    Sync-CatTimer
}
$Cat.Add_MouseLeftButtonUp({ param($sender, $e) $e.Handled = $true; Start-CatJoy })
$win.Add_IsVisibleChanged({ Sync-CatTimer })

# ---------- fade when unused ----------
# One timer that is restarted whenever the window is used; it fades the window when it runs out.
$fadeTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:faded = $false
function Get-WholeSetting([string]$name, [int]$min, [int]$max, [int]$default) {
    $v = 0
    if (-not [int]::TryParse([string]$cfg.$name, [ref]$v)) { return $default }
    return [math]::Min($max, [math]::Max($min, $v))
}
function Set-PagerOpacity([double]$to, [int]$ms) {
    $prop = [System.Windows.UIElement]::OpacityProperty
    if ($ms -le 0 -or -not [System.Windows.SystemParameters]::ClientAreaAnimation) { $win.BeginAnimation($prop, $null); $win.Opacity = $to; return }
    $a = New-Object System.Windows.Media.Animation.DoubleAnimation($to, [TimeSpan]::FromMilliseconds($ms))
    [System.Windows.Media.Animation.Timeline]::SetDesiredFrameRate($a, 30)
    $win.BeginAnimation($prop, $a)
}
# solid again, and start waiting from now
function Wake-Pager {
    if ($script:faded) { $script:faded = $false; Set-PagerOpacity 1 150 }
    $fadeTimer.Stop()
    $secs = Get-WholeSetting 'fade_after_seconds' 0 3600 30
    if ($secs -gt 0) { $fadeTimer.Interval = [TimeSpan]::FromSeconds($secs); $fadeTimer.Start() }
}
# never while you are using it, or while it is counting down to switch you
function Test-FadeBlocked { [bool]($win.IsMouseOver -or $script:menuOpen -or $script:setWin -or $script:pending -or -not $win.IsVisible) }
$fadeTimer.Add_Tick({
    try {
        $fadeTimer.Stop()
        if (Test-FadeBlocked) { Wake-Pager; return }
        $script:faded = $true
        Set-PagerOpacity ((Get-WholeSetting 'fade_opacity' 10 100 35) / 100) 600
    } catch { Write-PagerLog "fade failed: $_" }
})
$win.Add_MouseEnter({ try { Wake-Pager } catch { Write-PagerLog "fade failed: $_" } })
$win.Add_MouseLeave({ try { Wake-Pager } catch { Write-PagerLog "fade failed: $_" } })
$win.Add_IsVisibleChanged({ if ($win.IsVisible) { try { Wake-Pager } catch { Write-PagerLog "fade failed: $_" } } })

function Update-View {
    $all = @(Read-Sessions)
    $script:lastAll = $all

    # alert when a session starts to need you, finishes or fails
    $quiet = Test-Snoozed
    $changed = @{}
    foreach ($s in $all) {
        $p = $script:prev[$s.session_id]
        $state = "$($s.eff)|$($s.since)"
        if (-not $script:first -and $p -ne $state) {
            $changed[$s.session_id] = $true
            if ($s.eff -eq 'done') { Start-CatJoy }
            if ($s.eff -in $alerting) { Wake-Pager }   # solid again, even during quiet time
        }
        $script:prev[$s.session_id] = $state
        if ($script:first -or $quiet -or $p -eq $state -or $s.eff -notin $alerting) { continue }
        $isDesk = $s.source -eq 'claude-desktop'
        if (($isDesk -and $cfg.toast_desktop_sessions) -or (-not $isDesk -and $cfg.toast_cli_sessions)) {
            $title = switch ($s.eff) { 'needs' { 'Claude needs you' } 'error' { 'Claude stopped' } default { if ([int]$s.background -gt 0) { 'Claude replied, still running in background' } else { 'Claude finished' } } }
            Show-Toast "${title}: $($s.label)" "$($s.message)  ($(Split-Path $s.cwd -Leaf))"
        }
        if ($cfg.sound) { if ($s.eff -eq 'done') { [System.Media.SystemSounds]::Asterisk.Play() } else { [System.Media.SystemSounds]::Exclamation.Play() } }
        if ($s.eff -eq 'needs') { $script:collapsed = $false }   # pop open when you're needed
        if (Test-AutoReturn $s) { Start-Return $s }
    }
    Watch-Back
    Update-Bell
    Update-Cat $all
    $script:first = $false

    $n = @{ needs = 0; error = 0; done = 0; working = 0; stopped = 0; idle = 0 }
    foreach ($s in $all) { $n[$s.eff]++ }
    $parts = @()
    foreach ($k in 'needs', 'error', 'working', 'done') { if ($n[$k]) { $parts += "$k|$($n[$k]) $(@{ needs = 'need you'; error = 'failed'; working = 'working'; done = 'done' }[$k])" } }
    $key = $parts -join ','
    if ($Summary.Tag -ne $key) {
        $Summary.Tag = $key
        $Summary.Children.Clear()
        foreach ($p in $parts) {
            $state, $text = $p -split '\|'
            $chip = New-Object System.Windows.Controls.Border
            $chip.CornerRadius = 8; $chip.Padding = '6,0,6,1'; $chip.Margin = '0,0,3,0'; $chip.ToolTip = $text; $chip.Background = Brush $colors[$state]
            $ct = New-Object System.Windows.Controls.TextBlock
            $ct.Text = if ($parts.Count -gt 2) { ($text -split ' ')[0] } else { $text }
            [System.Windows.Automation.AutomationProperties]::SetName($ct, $text)
            $ct.FontSize = 10.5; $ct.FontWeight = 'SemiBold'; $ct.Foreground = Brush '#141832'
            $chip.Child = $ct; [void]$Summary.Children.Add($chip)
        }
    }
    $Caption.Visibility = if ($parts.Count -gt 1) { 'Collapsed' } else { 'Visible' }   # make room
    $Shell.BorderBrush = if ($n.needs) { Grad '#FFFFB61E' '#66FF7A3D' 45 } elseif ($n.error) { Grad '#FFFF5470' '#66B03DFF' 45 } else { Grad '#B37C8CFF' '#402FE3C8' 45 }

    # Rebuild the rows only when something visible changed: a rebuild every tick closes
    # tooltips you're hovering.
    $sig = [string]$script:collapsed + '|' + [string][bool]$cfg.number_hotkeys + '|' + (@($all | ForEach-Object {
        $on = Test-AutoReturn $_
        $acked = $script:seen[$_.session_id] -eq $_.since
        '{0}~{1}~{2}~{3}~{4}~{5}~{6}~{7}~{8}~{9}' -f $_.session_id, $_.eff, $_.label, $_.message, $_.step, (Format-Age $_.sinceDt), $acked, $on, $_.prompt, $_.background
    }) -join "`n")
    if ($sig -eq $script:lastSig) { return }
    $script:lastSig = $sig

    $List.Children.Clear()
    if ($script:collapsed) {
        $List.Visibility = 'Collapsed'; $Empty.Visibility = 'Collapsed'; $BtnMin.Content = [string][char]0x25A1
    } else {
        $BtnMin.Content = [string][char]0x2013
        $i = 0
        foreach ($s in $all) {
            $i++
            $row = New-Row $s $(if ($cfg.number_hotkeys -and $i -le 9) { $i } else { 0 })
            if ($changed[$s.session_id] -and [System.Windows.SystemParameters]::ClientAreaAnimation) {
                # a quick fade-in, once, for a session whose state just changed
                $fade = New-Object System.Windows.Media.Animation.DoubleAnimation(0.25, 1, [TimeSpan]::FromMilliseconds(300))
                $fade.FillBehavior = 'Stop'
                [System.Windows.Media.Animation.Timeline]::SetDesiredFrameRate($fade, 20)
                $row.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)
            }
            $List.Children.Add($row) | Out-Null
        }
        $List.Visibility = if ($all.Count) { 'Visible' } else { 'Collapsed' }
        $Empty.Visibility = if ($all.Count) { 'Collapsed' } else { 'Visible' }
    }
}

# ---------- follow you across virtual desktops ----------
# Uses Windows' documented IVirtualDesktopManager: when you switch desktops, move the
# pager onto the desktop of whatever window you're now looking at.
$script:hwnd = [IntPtr]::Zero
$win.Add_SourceInitialized({ $script:hwnd = (New-Object System.Windows.Interop.WindowInteropHelper $win).Handle })
$deskTimer = New-Object System.Windows.Threading.DispatcherTimer
$deskTimer.Interval = [TimeSpan]::FromSeconds(1)
$deskTimer.Add_Tick({ if ($script:hwnd -ne [IntPtr]::Zero) { [PagerDesk]::Follow($script:hwnd) } })
$deskTimer.Start()

# ---------- global shortcut keys ----------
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
                if ($part -match '^\d$') { $part = "D$part" }   # digit keys are called D0-D9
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
    $target = $now | Where-Object { $_.eff -eq 'needs' -or ($_.eff -eq 'error' -and $script:seen[$_.session_id] -ne $_.since) } | Sort-Object { $order[$_.eff] }, sinceDt | Select-Object -First 1
    if (-not $target) {
        $target = $now | Where-Object { $_.eff -eq 'done' -and $script:seen[$_.session_id] -ne $_.since } | Sort-Object sinceDt | Select-Object -First 1
    }
    if (-not $target) { [System.Media.SystemSounds]::Beep.Play(); return }
    Open-Session $target
    Update-View
}
function Invoke-Toggle {
    if ($win.IsVisible) { $win.Hide() } else { $win.Show(); $win.Topmost = $true }
}
# Ctrl+Alt+1 to 9: the session in that row, in the order shown
function Invoke-Row([int]$n) {
    $rows = @($script:lastAll)
    if ($n -lt 1 -or $n -gt $rows.Count) { [System.Media.SystemSounds]::Beep.Play(); return }
    Open-Session $rows[$n - 1]
    Update-View
}
# next (+1) / previous (-1) from the last session you opened, round and round
function Invoke-Step([int]$dir) {
    $rows = @($script:lastAll)
    if (-not $rows.Count) { [System.Media.SystemSounds]::Beep.Play(); return }
    $at = -1
    for ($j = 0; $j -lt $rows.Count; $j++) { if ($rows[$j].session_id -eq $script:lastOpened) { $at = $j; break } }
    $to = if ($at -lt 0) { if ($dir -gt 0) { 0 } else { $rows.Count - 1 } } else { ($at + $dir + $rows.Count) % $rows.Count }
    Open-Session $rows[$to]
    Update-View
}
# Plain hashtable, id -> shortcut ('' = off). 1-4 named ones, 11-19 number row, 21-29 number pad.
function Get-HotKeyList {
    $keys = @{ 1 = [string]$cfg.hotkey_jump; 2 = [string]$cfg.hotkey_toggle; 3 = [string]$cfg.hotkey_next; 4 = [string]$cfg.hotkey_prev }
    if ($cfg.number_hotkeys) { foreach ($n in 1..9) { $keys[10 + $n] = "Ctrl+Alt+$n"; $keys[20 + $n] = "Ctrl+Alt+NumPad$n" } }
    return $keys
}
function Get-HotKeySpecs { "$($cfg.hotkey_jump)|$($cfg.hotkey_toggle)|$($cfg.hotkey_next)|$($cfg.hotkey_prev)|$([bool]$cfg.number_hotkeys)" }
function Get-HotKeyName([int]$id) {
    switch ($id) { 1 { 'jump' } 2 { 'toggle' } 3 { 'next' } 4 { 'previous' } default { if ($id -gt 20) { "numpad $($id - 20)" } else { "row $($id - 10)" } } }
}
# a moment later, one line: which shortcut, where it took you, which app is in front (its name only)
function Start-HotKeyLog([int]$id) {
    $t = New-Object System.Windows.Threading.DispatcherTimer
    $t.Interval = [TimeSpan]::FromMilliseconds(1500)
    $t.Tag = Get-HotKeyName $id
    $t.Add_Tick({ param($sender, $e)
        $sender.Stop()
        try {
            $fg = [PagerWin]::Foreground(); $app = 'none'
            if ($fg -ne [IntPtr]::Zero) { $p = Get-Process -Id ([PagerWin]::PidOf($fg)) -ErrorAction SilentlyContinue; $app = if ($p) { $p.ProcessName } else { 'unknown' } }
            Write-PagerLog "shortcut $($sender.Tag): last opened $(if ($script:lastOpened) { $script:lastOpened } else { 'none' }), in front $app"
        } catch { Write-PagerLog "shortcut log failed: $_" }
    })
    $t.Start()
}
function Invoke-HotKey([int]$id) {
    Wake-Pager
    switch ($id) {
        1 { Invoke-Jump }
        2 { Invoke-Toggle }
        3 { Invoke-Step 1 }
        4 { Invoke-Step -1 }
        default { if ($id -gt 10 -and $id -lt 30) { Invoke-Row ($id % 10) } }
    }
    Start-HotKeyLog $id
}
# sent by control.ps1 ("agent-pager open") when the window is already running
$script:showMsg = [int][PagerKeys]::RegisterWindowMessage('ClaudeAgentPagerShow')
$script:hkStatus = @()
# returns the shortcuts another program already uses
function Register-HotKeys {
    $script:hkStatus = @(); $failed = @()
    $script:hkSpecs = Get-HotKeySpecs
    foreach ($id in @(1, 2, 3, 4) + (11..19) + (21..29)) { [void][PagerKeys]::UnregisterHotKey($script:hwnd, $id) }
    $keys = Get-HotKeyList
    foreach ($id in ($keys.Keys | Sort-Object)) {
        if (-not $keys[$id]) { continue }   # turned off
        $k = ConvertTo-HotKey $keys[$id]
        $ok = $k -and [PagerKeys]::RegisterHotKey($script:hwnd, $id, $k.mods, $k.vk)
        if (-not $ok) { $failed += $keys[$id] }
        $script:hkStatus += "$($keys[$id]): $(if ($ok) { 'ok' } else { 'FAILED (in use by another app?)' })"
    }
    $script:hkStatus | Set-Content (Join-Path $root 'hotkeys.log') -Encoding UTF8
    $tip = @("$($cfg.hotkey_jump): open the session waiting longest for you", "$($cfg.hotkey_toggle): show / hide this window")
    if ($cfg.hotkey_next) { $tip += "$($cfg.hotkey_next): open the next session" }
    if ($cfg.hotkey_prev) { $tip += "$($cfg.hotkey_prev): open the previous session" }
    if ($cfg.number_hotkeys) { $tip += 'Ctrl+Alt+1 to 9: open the session in that row' }
    $Header.ToolTip = ($tip + 'Right-click: options') -join "`n"
    return , $failed
}
$win.Add_SourceInitialized({
    [void](Register-HotKeys)
    $h = $script:hwnd
    $src = [System.Windows.Interop.HwndSource]::FromHwnd($h)
    $src.AddHook([System.Windows.Interop.HwndSourceHook]{
        param([IntPtr]$hwnd, [int]$msg, [IntPtr]$wParam, [IntPtr]$lParam, [ref]$handled)
        if ($msg -eq 0x0021) { try { Note-OtherWindow } catch {} }   # WM_MOUSEACTIVATE: a click is about to put us in front
        elseif ($msg -eq 0x0312) {   # WM_HOTKEY
            $handled.Value = $true
            $id = $wParam.ToInt32()
            try { Invoke-HotKey $id } catch { Write-PagerLog "shortcut $(Get-HotKeyName $id) failed: $_" }
        } elseif ($msg -eq $script:showMsg) {
            $handled.Value = $true
            try { $script:collapsed = $false; $win.Show(); $win.Topmost = $true; Wake-Pager; Update-View } catch {}
        }
        return [IntPtr]::Zero
    })
})

# settings changed in the file, by hand or by the settings window: use them right away
function Sync-Config {
    if ([IO.File]::GetLastWriteTimeUtc($cfgFile) -eq $script:cfgStamp) { return }
    if (-not (Import-Config)) { return }   # half-typed: keep what we have until it is valid again
    if ($script:hkSpecs -ne (Get-HotKeySpecs)) { [void](Register-HotKeys) }
    Wake-Pager   # the fade settings may have changed
    $script:lastSig = $null
}

# ---------- settings window ----------
$script:setWin = $null
function Show-Settings {
    if ($script:setWin) { [void]$script:setWin.Activate(); return }
    [void](Import-Config)
    [xml]$x = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Agent Pager settings" Width="430" SizeToContent="Height" ResizeMode="NoResize" Topmost="True"
        WindowStartupLocation="CenterScreen" FontFamily="Segoe UI Variable Text, Segoe UI" FontSize="12.5" TextElement.Foreground="#FFFFFF">
  <Window.Background><LinearGradientBrush StartPoint="0,0" EndPoint="0.6,1"><GradientStop Color="#FF323B78" Offset="0"/><GradientStop Color="#FF1D2350" Offset="0.45"/><GradientStop Color="#FF141832" Offset="1"/></LinearGradientBrush></Window.Background>
  <Window.Resources>
    <Style TargetType="Button"><Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
      <Grid><Border Background="{TemplateBinding Background}" CornerRadius="6"/><Border x:Name="Glow" Background="White" CornerRadius="6" Opacity="0"/>
        <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center" RecognizesAccessKey="True"/></Grid>
      <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Glow" Property="Opacity" Value="0.16"/></Trigger></ControlTemplate.Triggers>
    </ControlTemplate></Setter.Value></Setter></Style>
    <Style TargetType="CheckBox"><Setter Property="Foreground" Value="#EEEEEE"/><Setter Property="Margin" Value="0,3"/></Style>
    <Style TargetType="TextBox"><Setter Property="Background" Value="#141832"/><Setter Property="Foreground" Value="#FFFFFF"/><Setter Property="CaretBrush" Value="#EEEEEE"/><Setter Property="BorderBrush" Value="#55FFFFFF"/><Setter Property="Padding" Value="4,2"/></Style>
    <Style x:Key="Head" TargetType="TextBlock"><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Foreground" Value="#FFC861"/><Setter Property="FontSize" Value="13"/><Setter Property="Margin" Value="0,8,0,2"/></Style>
    <Style x:Key="Lab" TargetType="TextBlock"><Setter Property="VerticalAlignment" Value="Center"/></Style>
  </Window.Resources>
  <StackPanel Margin="18,8,18,16">
    <TextBlock Style="{StaticResource Head}" Text="Alerts"/>
    <CheckBox x:Name="sound" Content="_Play a sound"/>
    <CheckBox x:Name="toast_cli_sessions" Content="Pop-up for _terminal and editor sessions"/>
    <CheckBox x:Name="toast_desktop_sessions" Content="Pop-up for _desktop app sessions (the app has its own too)"/>
    <TextBlock Style="{StaticResource Head}" Text="Bring me back"/>
    <CheckBox x:Name="auto_return_all" Content="_Bring me back for every session"/>
    <CheckBox x:Name="take_me_back" Content="Take me back to what I was _doing after I reply"/>
    <DockPanel Margin="0,4"><TextBox x:Name="auto_return_delay_seconds" DockPanel.Dock="Right" Width="110" AutomationProperties.Name="Seconds before switching"/><TextBlock Style="{StaticResource Lab}" Text="Seconds before switching (0 = at once)"/></DockPanel>
    <TextBlock Style="{StaticResource Head}" Text="Window"/>
    <CheckBox x:Name="auto_start_pager" Content="_Open when a Claude session starts (plugin)"/>
    <CheckBox x:Name="start_collapsed" Content="Start as a t_hin bar"/>
    <CheckBox x:Name="show_cat" Content="Show the _cat"/>
    <Grid Margin="0,3">
      <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <TextBlock Style="{StaticResource Lab}" Text="Fade after (seconds, 0 = never)"/>
      <TextBox x:Name="fade_after_seconds" Grid.Column="1" Width="54" AutomationProperties.Name="Fade after seconds"/>
      <TextBlock Grid.Column="2" Style="{StaticResource Lab}" Text="to (%)" Margin="8,0,6,0"/>
      <TextBox x:Name="fade_opacity" Grid.Column="3" Width="44" AutomationProperties.Name="Faded opacity in percent"/>
    </Grid>
    <DockPanel Margin="0,4"><TextBox x:Name="hide_after_hours" DockPanel.Dock="Right" Width="110" AutomationProperties.Name="Hide sessions after hours"/><TextBlock Style="{StaticResource Lab}" Text="Hide sessions untouched for (hours)"/></DockPanel>
    <DockPanel Margin="0,4"><TextBox x:Name="hide_seen_after_hours" DockPanel.Dock="Right" Width="110" AutomationProperties.Name="Hide seen or stopped sessions after hours"/><TextBlock Style="{StaticResource Lab}" Text="The same, once seen or stopped (hours)"/></DockPanel>
    <TextBlock Style="{StaticResource Head}" Text="Shortcuts"/>
    <DockPanel Margin="0,4"><TextBox x:Name="hotkey_jump" DockPanel.Dock="Right" Width="160" AutomationProperties.Name="Shortcut: open the session waiting for you"/><TextBlock Style="{StaticResource Lab}" Text="Open the session waiting for you"/></DockPanel>
    <DockPanel Margin="0,4"><TextBox x:Name="hotkey_toggle" DockPanel.Dock="Right" Width="160" AutomationProperties.Name="Shortcut: show or hide the window"/><TextBlock Style="{StaticResource Lab}" Text="Show or hide the window"/></DockPanel>
    <DockPanel Margin="0,4"><TextBox x:Name="hotkey_next" DockPanel.Dock="Right" Width="160" AutomationProperties.Name="Shortcut: open the next session"/><TextBlock Style="{StaticResource Lab}" Text="Next session (empty = off)"/></DockPanel>
    <DockPanel Margin="0,4"><TextBox x:Name="hotkey_prev" DockPanel.Dock="Right" Width="160" AutomationProperties.Name="Shortcut: open the previous session"/><TextBlock Style="{StaticResource Lab}" Text="Previous session (empty = off)"/></DockPanel>
    <CheckBox x:Name="number_hotkeys" Content="Ctrl+Alt+1 to 9 open the session in that row (_numbers)"/>
    <TextBlock Style="{StaticResource Head}" Text="Folders to ignore (one per line)"/>
    <TextBox x:Name="ignore_folders" AcceptsReturn="True" Height="52" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto" AutomationProperties.Name="Folders to ignore"/>
    <TextBlock x:Name="Problem" Foreground="#FFB3C0" TextWrapping="Wrap" Margin="0,8,0,0"/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,8,0,0">
      <Button x:Name="Save" Content="Save" IsDefault="True" Width="80" Padding="0,6" Background="#3D6BFF" Foreground="White" FontWeight="SemiBold" BorderThickness="0"/>
      <Button x:Name="Cancel" Content="Cancel" IsCancel="True" Width="80" Padding="0,6" Margin="8,0,0,0" Background="#33FFFFFF" Foreground="#FFFFFF" BorderThickness="0"/>
    </StackPanel>
  </StackPanel>
</Window>
"@
    $w = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $x))
    $script:setWin = $w
    foreach ($n in 'sound', 'toast_cli_sessions', 'toast_desktop_sessions', 'auto_return_all', 'take_me_back', 'auto_start_pager', 'start_collapsed', 'show_cat', 'number_hotkeys') { $w.FindName($n).IsChecked = [bool]$cfg.$n }
    foreach ($n in 'auto_return_delay_seconds', 'hide_after_hours', 'hide_seen_after_hours', 'hotkey_jump', 'hotkey_toggle', 'hotkey_next', 'hotkey_prev', 'fade_after_seconds', 'fade_opacity') { $w.FindName($n).Text = [string]$cfg.$n }
    $w.FindName('ignore_folders').Text = @($cfg.ignore_folders) -join "`r`n"
    $w.FindName('Save').Add_Click({ try { Save-Settings } catch { $script:setWin.FindName('Problem').Text = "Could not save: $_" } })
    $w.FindName('Cancel').Add_Click({ $script:setWin.Close() })
    $w.Add_Closed({ $script:setWin = $null; try { Wake-Pager } catch {} })
    $w.Show(); [void]$w.Activate()
    Wake-Pager   # solid while you change settings
}
function Save-Settings {
    $w = $script:setWin; $problem = $w.FindName('Problem'); $problem.Text = ''
    $new = @{}
    foreach ($n in 'sound', 'toast_cli_sessions', 'toast_desktop_sessions', 'auto_return_all', 'take_me_back', 'auto_start_pager', 'start_collapsed', 'show_cat', 'number_hotkeys') { $new[$n] = [bool]$w.FindName($n).IsChecked }
    $delay = 0; $hours = 0.0; $seenHours = 0.0
    if (-not [int]::TryParse($w.FindName('auto_return_delay_seconds').Text.Trim(), [ref]$delay) -or $delay -lt 0 -or $delay -gt 600) { $problem.Text = 'Seconds before switching must be a whole number from 0 to 600.'; return }
    if (-not [double]::TryParse($w.FindName('hide_after_hours').Text.Trim(), [ref]$hours) -or -not ($hours -gt 0 -and $hours -le 72)) { $problem.Text = 'Hours must be more than 0 and at most 72.'; return }
    if (-not [double]::TryParse($w.FindName('hide_seen_after_hours').Text.Trim(), [ref]$seenHours) -or -not ($seenHours -gt 0 -and $seenHours -le 72)) { $problem.Text = 'Hours must be more than 0 and at most 72.'; return }
    $fadeAfter = 0; $fadeOp = 0
    if (-not [int]::TryParse($w.FindName('fade_after_seconds').Text.Trim(), [ref]$fadeAfter) -or $fadeAfter -lt 0 -or $fadeAfter -gt 3600) { $problem.Text = 'Fade after must be a whole number of seconds from 0 to 3600 (0 = never fade).'; return }
    if (-not [int]::TryParse($w.FindName('fade_opacity').Text.Trim(), [ref]$fadeOp) -or $fadeOp -lt 10 -or $fadeOp -gt 100) { $problem.Text = 'Fade to must be a whole number from 10 to 100 (percent).'; return }
    $new.auto_return_delay_seconds = $delay; $new.hide_after_hours = $hours; $new.hide_seen_after_hours = $seenHours
    $new.fade_after_seconds = $fadeAfter; $new.fade_opacity = $fadeOp
    $what = @{ hotkey_jump = 'Open the session waiting for you'; hotkey_toggle = 'Show or hide the window'; hotkey_next = 'Next session'; hotkey_prev = 'Previous session' }
    $taken = @{}   # the keys themselves, so Ctrl+Alt+1 and alt+ctrl+D1 count as the same
    foreach ($n in 'hotkey_jump', 'hotkey_toggle', 'hotkey_next', 'hotkey_prev') {
        $v = $w.FindName($n).Text.Trim()
        if (-not $v -and $n -in 'hotkey_next', 'hotkey_prev') { $new[$n] = ''; continue }   # off
        $k = ConvertTo-HotKey $v
        # without Ctrl, Alt or Win it would take over a normal key everywhere
        if (-not $k -or -not ($k.mods -band 0xB)) { $problem.Text = "$($what[$n]): '$v' is not a shortcut. Use something like Ctrl+Alt+J."; return }
        $id = "$($k.mods -band 0xF)|$($k.vk)"
        if ($taken[$id]) { $problem.Text = "$($what[$n]) and $($taken[$id]) use the same keys. Pick a different shortcut."; return }
        $taken[$id] = $what[$n]; $new[$n] = $v
    }
    if ($new.number_hotkeys) {
        foreach ($d in 1..9) {
            foreach ($spec in "Ctrl+Alt+$d", "Ctrl+Alt+NumPad$d") {
                $k = ConvertTo-HotKey $spec; $id = "$($k.mods -band 0xF)|$($k.vk)"
                if ($taken[$id]) { $problem.Text = "$($taken[$id]) uses $spec, which opens row $d. Pick a different shortcut, or turn the number shortcuts off."; return }
            }
        }
    }
    $new.ignore_folders = @($w.FindName('ignore_folders').Text -split "`r?`n" | ForEach-Object { $_.Trim().Trim('"') } | Where-Object { $_ })
    Save-Config $new
    $failed = Register-HotKeys
    Wake-Pager
    $script:lastSig = $null
    Update-View
    if ($failed.Count) { $problem.Text = "Saved, but another program already uses $($failed -join ' and '). Pick a different shortcut."; return }
    $w.Close()
}

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(2)
$timer.Add_Tick({ if (-not $script:menuOpen) { try { Sync-Config; Update-View } catch {} } })

# header right-click
function Show-HeaderMenu {
    $m = New-Object System.Windows.Controls.ContextMenu
    $add = { param($text, $action) $i = New-MenuItem $text $null $action; [void]$m.Items.Add($i); $i }
    if (Test-Snoozed) { [void](& $add 'Turn alerts back on' { Set-Snooze '' }) }
    [void](& $add 'Quiet for 30 minutes' { Set-Snooze (Get-Date).AddMinutes(30).ToString('o') })
    [void](& $add 'Quiet for 1 hour' { Set-Snooze (Get-Date).AddHours(1).ToString('o') })
    [void](& $add 'Quiet until I turn alerts back on' { Set-Snooze 'off' })
    [void]$m.Items.Add((New-Object System.Windows.Controls.Separator))
    $every = & $add 'Bring me back for every session' { Save-Config @{ auto_return_all = -not [bool]$cfg.auto_return_all } }
    $every.IsChecked = [bool]$cfg.auto_return_all
    $back = & $add 'Take me back after I reply' { Save-Config @{ take_me_back = -not [bool]$cfg.take_me_back } }
    $back.IsChecked = [bool]$cfg.take_me_back
    [void](& $add 'Clear finished sessions from the list' {
        $script:lastAll | Where-Object { $_.eff -in 'done', 'error', 'stopped', 'idle' } | ForEach-Object { Remove-Item (Join-Path $sessDir "$($_.session_id).json") -Force -ErrorAction SilentlyContinue } })
    [void](& $add 'Track everything again (clear stopped sessions and folders)' {
        Remove-Item (Join-Path $sessDir '*.muted') -Force -ErrorAction SilentlyContinue
        Save-Config @{ ignore_folders = @() } })
    [void]$m.Items.Add((New-Object System.Windows.Controls.Separator))
    [void](& $add 'Settings...' { Show-Settings })
    [void](& $add 'Open settings file' { Start-Process "$env:SystemRoot\System32\notepad.exe" "`"$cfgFile`"" })
    $m.Add_Opened({ $script:menuOpen = $true }); $m.Add_Closed({ $script:menuOpen = $false })
    $m.IsOpen = $true
}
$Header.Add_MouseRightButtonUp({ param($sender, $e) $e.Handled = $true; Show-HeaderMenu })

# countdown bar: runs only during a countdown
$returnTimer = New-Object System.Windows.Threading.DispatcherTimer
$returnTimer.Interval = [TimeSpan]::FromMilliseconds(250)
$returnTimer.Add_Tick({ try { Update-ReturnBar } catch {} })

# don't let the log grow forever
$logFile = New-Object IO.FileInfo (Join-Path $root 'events.log')
if ($logFile.Exists -and $logFile.Length -gt 200KB) { try { $logFile.Delete() } catch {} }

Update-View
Wake-Pager
$timer.Start()
# drop what was only needed for starting up
$win.Add_ContentRendered({ [GC]::Collect(); [GC]::WaitForPendingFinalizers(); [GC]::Collect() })
$win.Add_Closed({ $timer.Stop(); $mutex.ReleaseMutex() })
$app = New-Object System.Windows.Application
$app.ShutdownMode = 'OnMainWindowClose'
[void]$app.Run($win)
