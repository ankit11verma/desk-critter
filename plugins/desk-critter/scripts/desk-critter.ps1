# Desk Critter: a pixel critter that keeps you company while Claude Code works.
# Unofficial add-on, not made by or affiliated with Anthropic.
# Claude Code's hooks POST their JSON to http://127.0.0.1:47777/hook. The critter acts out
# what Claude is doing, and answers PermissionRequest / AskUserQuestion from its bubble.
param([int]$Port = 47777, [int]$TestSec = 0)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

# ---- single instance ---------------------------------------------------------
$created = $false
$mutex = New-Object System.Threading.Mutex($true, 'Local\DeskCritter', [ref]$created)
if (-not $created) { exit 0 }

# ---- tiny HTTP server (runs on background threads, UI polls its queue) -------
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Collections.Concurrent;

public static class BuddySound {
    // notes: frequency (0 = rest) and duration in seconds; soft square wave, 8-bit style
    public static byte[] Make(double[] freqs, double[] durs, double vol) {
        int rate = 22050;
        int total = 0;
        for (int i = 0; i < durs.Length; i++) total += (int)(durs[i] * rate);
        var pcm = new short[total];
        int pos = 0;
        for (int n = 0; n < freqs.Length; n++) {
            int len = (int)(durs[n] * rate);
            double f = freqs[n];
            for (int i = 0; i < len; i++) {
                double v = 0;
                if (f > 0) {
                    double t = (double)i / rate;
                    double ph = (t * f) % 1.0;
                    double sq = ph < 0.5 ? 1.0 : -1.0;
                    double sn = Math.Sin(2 * Math.PI * f * t);
                    double env = Math.Min(1.0, i / (rate * 0.005)) * Math.Min(1.0, (len - i) / (rate * 0.03));
                    v = (0.45 * sq + 0.55 * sn) * env * vol;
                }
                pcm[pos + i] = (short)(v * 32767);
            }
            pos += len;
        }
        var ms = new MemoryStream();
        var w = new BinaryWriter(ms);
        w.Write(Encoding.ASCII.GetBytes("RIFF")); w.Write(36 + total * 2);
        w.Write(Encoding.ASCII.GetBytes("WAVE")); w.Write(Encoding.ASCII.GetBytes("fmt "));
        w.Write(16); w.Write((short)1); w.Write((short)1); w.Write(rate); w.Write(rate * 2);
        w.Write((short)2); w.Write((short)16);
        w.Write(Encoding.ASCII.GetBytes("data")); w.Write(total * 2);
        foreach (short s in pcm) w.Write(s);
        w.Flush();
        return ms.ToArray();
    }
}

public static class BuddyWin {
    [System.Runtime.InteropServices.DllImport("iphlpapi.dll")]
    static extern uint GetExtendedTcpTable(IntPtr table, ref int size, bool sort, int af, int tableClass, uint reserved);
    [System.Runtime.InteropServices.DllImport("kernel32.dll")]
    static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint pid);
    [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    static extern bool Process32FirstW(IntPtr snap, ref PE32 pe);
    [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    static extern bool Process32NextW(IntPtr snap, ref PE32 pe);
    [System.Runtime.InteropServices.DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr h);
    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential, CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    struct PE32 {
        public uint dwSize, cntUsage, th32ProcessID; public IntPtr th32DefaultHeapID;
        public uint th32ModuleID, cntThreads, th32ParentProcessID; public int pcPriClassBase; public uint dwFlags;
        [System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.ByValTStr, SizeConst = 260)] public string szExeFile;
    }
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [System.Runtime.InteropServices.DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [System.Runtime.InteropServices.DllImport("user32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    static extern int GetWindowTextW(IntPtr h, StringBuilder sb, int max);
    [System.Runtime.InteropServices.DllImport("user32.dll")] static extern IntPtr GetWindow(IntPtr h, uint cmd);
    [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
    [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
    [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr h);
    [System.Runtime.InteropServices.DllImport("user32.dll")] static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);

    // which process owns the client end of a loopback connection to us
    public static int PidForPort(int clientPort, int serverPort) {
        int size = 0;
        GetExtendedTcpTable(IntPtr.Zero, ref size, false, 2, 5, 0);
        IntPtr buf = System.Runtime.InteropServices.Marshal.AllocHGlobal(size + 4096);
        try {
            size += 4096;
            if (GetExtendedTcpTable(buf, ref size, false, 2, 5, 0) != 0) return 0;
            int n = System.Runtime.InteropServices.Marshal.ReadInt32(buf);
            for (int i = 0; i < n; i++) {
                IntPtr row = buf + 4 + i * 24;
                int lp = Port(System.Runtime.InteropServices.Marshal.ReadInt32(row, 8));
                int rp = Port(System.Runtime.InteropServices.Marshal.ReadInt32(row, 16));
                if (lp == clientPort && rp == serverPort) return System.Runtime.InteropServices.Marshal.ReadInt32(row, 20);
            }
        } finally { System.Runtime.InteropServices.Marshal.FreeHGlobal(buf); }
        return 0;
    }
    static int Port(int dw) { return ((dw & 0xFF) << 8) | ((dw >> 8) & 0xFF); }

    // pid, then its parent, grandparent, ... (at most 16)
    public static int[] Ancestors(int pid) {
        var parent = new System.Collections.Generic.Dictionary<int, int>();
        IntPtr snap = CreateToolhelp32Snapshot(2, 0);
        try {
            var pe = new PE32(); pe.dwSize = (uint)System.Runtime.InteropServices.Marshal.SizeOf(typeof(PE32));
            if (Process32FirstW(snap, ref pe)) {
                do { parent[(int)pe.th32ProcessID] = (int)pe.th32ParentProcessID; } while (Process32NextW(snap, ref pe));
            }
        } finally { CloseHandle(snap); }
        var list = new System.Collections.Generic.List<int>();
        int cur = pid;
        while (cur > 0 && list.Count < 16 && !list.Contains(cur)) {
            list.Add(cur);
            int p; if (!parent.TryGetValue(cur, out p)) break; cur = p;
        }
        return list.ToArray();
    }

    // a visible top-level window of pid, preferring one whose title contains hint
    public static IntPtr WindowOf(int pid, string hint) {
        IntPtr best = IntPtr.Zero, any = IntPtr.Zero;
        EnumWindows((h, l) => {
            uint wp; GetWindowThreadProcessId(h, out wp);
            if (wp != pid || !IsWindowVisible(h) || GetWindow(h, 4) != IntPtr.Zero) return true;
            var sb = new StringBuilder(512); GetWindowTextW(h, sb, 512);
            string t = sb.ToString();
            if (t.Length == 0) return true;
            if (any == IntPtr.Zero) any = h;
            if (!string.IsNullOrEmpty(hint) && best == IntPtr.Zero && t.IndexOf(hint, StringComparison.OrdinalIgnoreCase) >= 0) best = h;
            return true;
        }, IntPtr.Zero);
        return best != IntPtr.Zero ? best : any;
    }

    public static bool Focus(IntPtr h) {
        if (h == IntPtr.Zero) return false;
        if (IsIconic(h)) ShowWindow(h, 9);
        keybd_event(0x12, 0, 0, UIntPtr.Zero); keybd_event(0x12, 0, 2, UIntPtr.Zero); // Alt tap lifts the foreground lock
        BringWindowToTop(h);
        return SetForegroundWindow(h);
    }
}

public class BuddyReq {
    public int ClientPid;
    public string Body;
    public string Response;
    public volatile bool Expired;
    public ManualResetEventSlim Done = new ManualResetEventSlim(false);
}

public class BuddyServer {
    public ConcurrentQueue<BuddyReq> Queue = new ConcurrentQueue<BuddyReq>();
    private TcpListener listener;

    public BuddyServer(int port) {
        listener = new TcpListener(IPAddress.Loopback, port);
        listener.Start();
        Thread t = new Thread(AcceptLoop);
        t.IsBackground = true;
        t.Start();
    }

    private void AcceptLoop() {
        while (true) {
            TcpClient c;
            try { c = listener.AcceptTcpClient(); } catch { return; }
            Thread t = new Thread(() => Handle(c));
            t.IsBackground = true;
            t.Start();
        }
    }

    private static string ReadLine(Stream s) {
        var sb = new StringBuilder();
        int b;
        while ((b = s.ReadByte()) != -1) {
            if (b == '\n') break;
            if (b != '\r') sb.Append((char)b);
            if (sb.Length > 65536) break;
        }
        return sb.ToString();
    }

    private static byte[] ReadExact(Stream s, int len) {
        byte[] buf = new byte[len];
        int read = 0;
        while (read < len) {
            int n = s.Read(buf, read, len - read);
            if (n <= 0) break;
            read += n;
        }
        if (read == len) return buf;
        byte[] cut = new byte[read];
        Array.Copy(buf, cut, read);
        return cut;
    }

    private void Handle(TcpClient c) {
        try {
            using (c) {
                NetworkStream s = c.GetStream();
                s.ReadTimeout = 15000;
                string first = ReadLine(s);
                if (!first.StartsWith("POST") && !first.StartsWith("GET")) return;
                int len = 0;
                bool chunked = false;
                while (true) {
                    string line = ReadLine(s);
                    if (line.Length == 0) break;
                    int i = line.IndexOf(':');
                    if (i < 0) continue;
                    string k = line.Substring(0, i).Trim().ToLowerInvariant();
                    string v = line.Substring(i + 1).Trim();
                    if (k == "content-length") int.TryParse(v, out len);
                    if (k == "transfer-encoding" && v.ToLowerInvariant().Contains("chunked")) chunked = true;
                }
                var body = new MemoryStream();
                if (chunked) {
                    while (true) {
                        string sz = ReadLine(s).Split(';')[0].Trim();
                        int n = 0;
                        try { n = Convert.ToInt32(sz, 16); } catch { break; }
                        if (n == 0) { ReadLine(s); break; }
                        byte[] part = ReadExact(s, n);
                        body.Write(part, 0, part.Length);
                        ReadLine(s);
                    }
                } else if (len > 0) {
                    byte[] part = ReadExact(s, len);
                    body.Write(part, 0, part.Length);
                }

                string resp = "{}";
                if (body.Length > 0) {
                    var req = new BuddyReq();
                    req.Body = Encoding.UTF8.GetString(body.ToArray());
                    try { req.ClientPid = BuddyWin.PidForPort(((IPEndPoint)c.Client.RemoteEndPoint).Port, ((IPEndPoint)c.Client.LocalEndPoint).Port); } catch { }
                    Queue.Enqueue(req);
                    if (!req.Done.Wait(TimeSpan.FromSeconds(590))) req.Expired = true;
                    if (req.Response != null) resp = req.Response;
                }
                byte[] rb = Encoding.UTF8.GetBytes(resp);
                byte[] hb = Encoding.ASCII.GetBytes(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " + rb.Length +
                    "\r\nConnection: close\r\n\r\n");
                s.Write(hb, 0, hb.Length);
                s.Write(rb, 0, rb.Length);
                s.Flush();
            }
        } catch { }
    }
}
'@

try { $server = New-Object BuddyServer $Port } catch { exit 0 }

# ---- sound effects ---------------------------------------------------------------
$DataDir = Join-Path $env:APPDATA 'desk-critter'
if (-not (Test-Path -LiteralPath $DataDir)) { New-Item -ItemType Directory -Path $DataDir -Force | Out-Null }
$MuteFile = Join-Path $DataDir 'muted'
$SelfPath = $PSCommandPath
$StartupLnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'Desk Critter.lnk'
$Sounds = @{}
$defs = @{
    hello    = @(@(784, 1047),            @(0.08, 0.14))
    ask      = @(@(880, 0, 880, 1319),    @(0.07, 0.04, 0.07, 0.16))
    question = @(@(659, 880, 988),        @(0.08, 0.08, 0.16))
    done     = @(@(523, 659, 784, 0, 1047), @(0.08, 0.08, 0.08, 0.03, 0.24))
    bye      = @(@(1047, 784, 523),       @(0.09, 0.09, 0.2))
}
foreach ($k in $defs.Keys) {
    $Sounds[$k] = [BuddySound]::Make([double[]]$defs[$k][0], [double[]]$defs[$k][1], 0.22)
}
function Play-Sfx([string]$name) {
    if (Test-Path -LiteralPath $MuteFile) { return }
    try {
        $sp = New-Object System.Media.SoundPlayer (New-Object System.IO.MemoryStream (,$Sounds[$name]))
        $sp.Play()
    } catch {}
}

# ---- helpers -----------------------------------------------------------------
$bc = New-Object System.Windows.Media.BrushConverter
function Brush([string]$c) { $bc.ConvertFromString($c) }

# ---- which app is this chat in? (VS Code, the Claude app, a terminal ...) ----------
# Walk up from the process that sent the hook to the first ancestor that owns a window.
$AppCache = @{}
function Resolve-ChatApp($d, [int]$clientPid) {
    $sid = "$($d.session_id)"
    if ($sid -and $AppCache[$sid]) { return $AppCache[$sid] }
    $app = @{ name = 'Claude Code'; pid = 0 }
    if ($clientPid -gt 0) {
        try {
            foreach ($id in [BuddyWin]::Ancestors($clientPid)) {
                $proc = Get-Process -Id $id -ErrorAction SilentlyContinue
                if (-not $proc) { continue }
                $path = "$($proc.Path)"; $nm = "$($proc.ProcessName)"
                $label = $null
                if ($nm -eq 'Code' -or $nm -eq 'Code - Insiders') { $label = 'VS Code' }
                elseif ($nm -eq 'Cursor') { $label = 'Cursor' }
                elseif ($nm -eq 'Windsurf') { $label = 'Windsurf' }
                elseif ($nm -eq 'Claude' -and $path -notmatch '\\claude-code\\|\\\.vscode\\|\\\.cursor\\') { $label = 'Claude' }
                elseif ($nm -match '^(WindowsTerminal|OpenConsole|conhost|wezterm-gui|alacritty|mintty)$') { $label = 'Terminal' }
                if ($label -and [BuddyWin]::WindowOf($id, '') -ne [IntPtr]::Zero) { $app = @{ name = $label; pid = $id }; break }
                if ($label) { $app = @{ name = $label; pid = 0 } }   # keep walking: the window is on a parent
            }
        } catch { Log-Err $_ }
    }
    if ($sid -and $app.pid -gt 0) { $AppCache[$sid] = $app }
    return $app
}

function Focus-App($app, $d) {
    try {
        $hint = $null; if ($d -and $d.cwd) { $hint = Split-Path "$($d.cwd)" -Leaf }
        if ($app -and $app.pid -gt 0) {
            $h = [BuddyWin]::WindowOf([int]$app.pid, $hint)
            if ([BuddyWin]::Focus($h)) { return }
        }
        # fallback: any VS Code window
        $proc = Get-Process Code -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
        if ($proc) { [void][BuddyWin]::Focus([BuddyWin]::WindowOf($proc.Id, $hint)) }
    } catch { Log-Err $_ }
}

$LogFile = Join-Path $DataDir 'desk-critter.log'
function Log-Err($e) { try { Add-Content $LogFile ("[$([DateTime]::Now.ToString('HH:mm:ss'))] $($e.Exception.Message) @ line $($e.InvocationInfo.ScriptLineNumber)") } catch {} }

# ---- which chat is this? (title from the session transcript, cached briefly) ----
$TitleCache = @{}
function Read-TitleFrom([string]$txt) {
    foreach ($key in 'customTitle', 'aiTitle') {
        $m = [regex]::Matches($txt, '"' + $key + '"\s*:\s*"((?:[^"\\]|\\.)*)"')
        if ($m.Count -gt 0) {
            $raw = $m[$m.Count - 1].Groups[1].Value
            try { return ('"' + $raw + '"' | ConvertFrom-Json) } catch { return $raw }
        }
    }
    return $null
}
function Get-ChatLabel($d) {
    $folder = 'Claude Code'
    if ($d.cwd) { $folder = Split-Path "$($d.cwd)" -Leaf }
    $sid = "$($d.session_id)"; $tp = "$($d.transcript_path)"
    $title = $null
    $hit = $TitleCache[$sid]
    if ($hit -and ([DateTime]::Now - $hit.at).TotalSeconds -lt 30) { $title = $hit.title }
    elseif ($tp -and (Test-Path -LiteralPath $tp)) {
        try {
            $fs = [System.IO.File]::Open($tp, 'Open', 'Read', 'ReadWrite')
            try {
                $len = [int][Math]::Min([double]262144, [double]$fs.Length)
                [void]$fs.Seek(-$len, 'End')
                $buf = New-Object byte[] $len; [void]$fs.Read($buf, 0, $len)
                $title = Read-TitleFrom ([System.Text.Encoding]::UTF8.GetString($buf))
                if (-not $title -and $fs.Length -gt $len) {
                    [void]$fs.Seek(0, 'Begin')
                    $n = [int][Math]::Min([double]2097152, [double]$fs.Length)
                    $buf = New-Object byte[] $n; [void]$fs.Read($buf, 0, $n)
                    $title = Read-TitleFrom ([System.Text.Encoding]::UTF8.GetString($buf))
                }
            } finally { $fs.Close() }
        } catch {}
        $TitleCache[$sid] = @{ title = $title; at = [DateTime]::Now }
    }
    if ($title) { return "$title  $([char]0x00B7)  $folder" }
    return $folder
}

function Respond($req, $obj) {
    if ($null -eq $obj) { $req.Response = '{}' }
    else { $req.Response = ($obj | ConvertTo-Json -Depth 20 -Compress) }
    $req.Done.Set()
}

# ---- window ------------------------------------------------------------------
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        Topmost="True" ShowInTaskbar="False" ResizeMode="NoResize" ShowActivated="False"
        SizeToContent="Height" Width="340" FontFamily="Segoe UI">
  <Window.Resources>
    <Style x:Key="Pill" TargetType="ButtonBase">
      <Setter Property="Background" Value="#F0EEE6"/>
      <Setter Property="Foreground" Value="#3D3929"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Margin" Value="0,0,0,7"/>
      <Setter Property="MinWidth" Value="150"/>
      <Setter Property="HorizontalAlignment" Value="Right"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ButtonBase">
            <Border x:Name="bd" Background="{TemplateBinding Background}" CornerRadius="17"
                    Padding="18,8" BorderBrush="#E3DFD3" BorderThickness="1">
              <Border.Effect><DropShadowEffect BlurRadius="12" ShadowDepth="2" Opacity="0.22"/></Border.Effect>
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Opacity" Value="0.85"/>
              </Trigger>
              <Trigger Property="ToggleButton.IsChecked" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#F6D8CB"/>
                <Setter TargetName="bd" Property="BorderBrush" Value="#D97757"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Primary" TargetType="ButtonBase" BasedOn="{StaticResource Pill}">
      <Setter Property="Background" Value="#D97757"/>
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <Style x:Key="Quiet" TargetType="ButtonBase" BasedOn="{StaticResource Pill}">
      <Setter Property="Background" Value="#E9E6DC"/>
      <Setter Property="Foreground" Value="#6B675C"/>
      <Setter Property="FontSize" Value="12"/>
    </Style>
  </Window.Resources>

  <Grid x:Name="Root" Margin="6" Opacity="0">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <StackPanel x:Name="AskArea" Grid.Row="0" HorizontalAlignment="Right" Margin="0,0,10,2" Visibility="Collapsed">
      <Border Background="White" CornerRadius="16" Padding="14,8,8,9" MaxWidth="290" HorizontalAlignment="Right"
              BorderBrush="#EDE9DE" BorderThickness="1">
        <Border.Effect><DropShadowEffect BlurRadius="16" ShadowDepth="2" Opacity="0.25"/></Border.Effect>
        <DockPanel>
          <Button x:Name="CloseX" DockPanel.Dock="Right" Content="x" Width="20" Height="20" Padding="0"
                  Background="Transparent" BorderThickness="0" Foreground="#B0AC9F" FontSize="12" Cursor="Hand"
                  VerticalAlignment="Top" Margin="6,-2,0,0"/>
          <StackPanel>
            <TextBlock x:Name="Project" Foreground="#9A968A" FontSize="10.5" TextWrapping="Wrap" TextTrimming="CharacterEllipsis" MaxWidth="250" MaxHeight="30"/>
            <TextBlock x:Name="Heading" Foreground="#C96442" FontSize="15" FontWeight="SemiBold" TextWrapping="Wrap"/>
          </StackPanel>
        </DockPanel>
      </Border>
      <StackPanel x:Name="Buttons" HorizontalAlignment="Right" Margin="0,8,0,0"/>
    </StackPanel>

    <Canvas x:Name="Stage" Grid.Row="1" Width="150" Height="100" HorizontalAlignment="Right" Cursor="Hand"/>
  </Grid>
</Window>
'@

$win = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader ([xml]$xaml)))
$stage = $win.FindName('Stage')
$askArea = $win.FindName('AskArea')
$buttonsPanel = $win.FindName('Buttons')

# ---- pixel art ---------------------------------------------------------------
$P = 6                 # size of one buddy pixel
$BY = 34               # top of the body inside the buddy group
$Coral = '#D97757'; $Ink = '#2B1B17'

function Add-Rect($parent, [double]$x, [double]$y, [double]$w, [double]$h, [string]$color) {
    $r = New-Object System.Windows.Shapes.Rectangle
    $r.Width = $w; $r.Height = $h; $r.Fill = (Brush $color); $r.SnapsToDevicePixels = $true
    [System.Windows.Controls.Canvas]::SetLeft($r, $x)
    [System.Windows.Controls.Canvas]::SetTop($r, $y)
    [void]$parent.Children.Add($r)
    return $r
}
function Cell($parent, $col, $row, $w, $h, $color) { Add-Rect $parent ($col * $P) ($BY + $row * $P) ($w * $P) ($h * $P) $color }

function Add-Map($parent, [double]$x0, [double]$y0, [int]$px, [string[]]$rows, [hashtable]$colors) {
    for ($r = 0; $r -lt $rows.Count; $r++) {
        for ($c = 0; $c -lt $rows[$r].Length; $c++) {
            $ch = [string]$rows[$r][$c]
            if ($colors.ContainsKey($ch)) { [void](Add-Rect $parent ($x0 + $c * $px) ($y0 + $r * $px) $px $px $colors[$ch]) }
        }
    }
}
function New-Layer($parent, [double]$x = 0, [double]$y = 0) {
    $cv = New-Object System.Windows.Controls.Canvas
    [System.Windows.Controls.Canvas]::SetLeft($cv, $x)
    [System.Windows.Controls.Canvas]::SetTop($cv, $y)
    [void]$parent.Children.Add($cv)
    return $cv
}

# shadow (does not bob)
$shadow = New-Object System.Windows.Shapes.Ellipse
$shadow.Width = 76; $shadow.Height = 7; $shadow.Fill = (Brush '#30000000')
[System.Windows.Controls.Canvas]::SetLeft($shadow, 60); [System.Windows.Controls.Canvas]::SetTop($shadow, 90)
[void]$stage.Children.Add($shadow)

# the buddy group (bobs and hops)
$G = New-Layer $stage 50 0
$G.Width = 96; $G.Height = 92
$bob = New-Object System.Windows.Media.TranslateTransform
$G.RenderTransform = $bob

$legs = @( (Cell $G 2 7 1 2 $Coral), (Cell $G 4 7 1 2 $Coral), (Cell $G 11 7 1 2 $Coral), (Cell $G 13 7 1 2 $Coral) )
$body = Cell $G 2 0 12 7 $Coral
$armL = Cell $G 0 3 2 2 $Coral
$armR = Cell $G 14 3 2 2 $Coral
$eyeL = Cell $G 5 2 1 2 $Ink
$eyeR = Cell $G 10 2 1 2 $Ink

$happy = New-Layer $G
foreach ($pt in @(@(4,3),@(5,2),@(6,3),@(9,3),@(10,2),@(11,3))) { [void](Cell $happy $pt[0] $pt[1] 1 1 $Ink) }
$happy.Visibility = 'Collapsed'

# above-head marks
$bang = New-Layer $G
[void](Add-Rect $bang 44 2 8 16 '#C96442'); [void](Add-Rect $bang 44 22 8 8 '#C96442')
$quest = New-Layer $G
Add-Map $quest 38 0 4 @('.###.', '#...#', '....#', '..##.', '..#..', '.....', '..#..') @{ '#' = '#C96442' }
$dots = @( (Add-Rect $G 30 18 6 6 '#B0AC9F'), (Add-Rect $G 45 18 6 6 '#B0AC9F'), (Add-Rect $G 60 18 6 6 '#B0AC9F') )

$sparkles = @()
foreach ($sp in @(@(0, 6), @(80, 0), @(-6, 40), @(88, 34))) {
    $spk = New-Layer $G $sp[0] $sp[1]
    Add-Map $spk 0 0 3 @('.#.', '###', '.#.') @{ '#' = '#F2C14E' }
    $sparkles += $spk
}

$zs = @()
foreach ($i in 0..2) {
    $t = New-Object System.Windows.Controls.TextBlock
    $t.Text = 'z'; $t.FontFamily = 'Consolas'; $t.FontWeight = 'Bold'; $t.FontSize = 12 + 3 * $i
    $t.Foreground = (Brush '#8A867A')
    [void]$G.Children.Add($t)
    $zs += $t
}

# props next to the buddy (do not bob)
$props = @{}
$props.run = New-Layer $stage 4 58
[void](Add-Rect $props.run 0 0 40 30 '#2B2A27')
Add-Map $props.run 4 4 4 @('#..', '.#.', '#..') @{ '#' = '#7BC67E' }
$cursor = Add-Rect $props.run 20 12 8 4 '#7BC67E'

$props.read = New-Layer $stage 10 52
[void](Add-Rect $props.read 0 0 30 36 '#D8D4C8'); [void](Add-Rect $props.read 2 2 26 32 'White')
$readLines = @(); foreach ($y in 8, 15, 22, 29) { $readLines += (Add-Rect $props.read 6 $y 18 3 '#B8B3A6') }

$props.write = New-Layer $stage 10 52
[void](Add-Rect $props.write 0 0 30 36 '#D8D4C8'); [void](Add-Rect $props.write 2 2 26 32 'White')
$writeLines = @(); foreach ($y in 8, 15, 22, 29) { $writeLines += (Add-Rect $props.write 6 $y 18 3 '#D97757') }

$props.web = New-Layer $stage 6 54
Add-Map $props.web 0 0 5 @('..bbb..', '.bgbbb.', 'bggbbbb', 'bbbggbb', 'bbbbggb', '.bbbbb.', '..bbb..') @{ 'b' = '#6A9BCC'; 'g' = '#7BC67E' }

$props.search = New-Layer $stage 6 54
Add-Map $props.search 0 0 5 @('.kkk...', 'kwwwk..', 'kwwwk..', 'kwwwk..', '.kkk...', '....kk.', '.....kk') @{ 'k' = '#3D3929'; 'w' = '#CFE3F2' }

foreach ($k in @($props.Keys)) { $props[$k].Visibility = 'Collapsed' }

# ---- state -------------------------------------------------------------------
$S = @{
    state = 'hello'; since = [DateTime]::Now; activity = 'think'
    project = 'Claude Code'; label = 'Claude Code'; sessions = (New-Object 'System.Collections.Generic.HashSet[string]')
    asks = (New-Object System.Collections.Queue); cur = $null; toggles = @()
    bubbleUntil = $null; byeAt = $null; hidden = $false; f = 0
    anchorRight = 0; anchorBottom = 0
}

function Set-State([string]$name) { $S.state = $name; $S.since = [DateTime]::Now }

function Activity-For([string]$tool) {
    switch -Regex ($tool) {
        '^(Bash|PowerShell)$'               { return 'run' }
        '^Read$'                            { return 'read' }
        '^(Edit|Write|NotebookEdit)$'       { return 'write' }
        '^(Grep|Glob|ToolSearch)$'          { return 'search' }
        '^(WebFetch|WebSearch)$|claude-in-chrome' { return 'web' }
        default                             { return 'think' }
    }
}

function Set-Working([string]$activity) {
    if ($S.cur) { return }
    $S.activity = $activity
    Hide-Bubble
    Set-State 'working'
}

function Show-Bubble([string]$heading, [string]$hover) {
    $win.FindName('Project').Text = $S.label
    $h = $win.FindName('Heading'); $h.Text = $heading; $h.ToolTip = $(if ($hover) { $hover } else { $null })
    $buttonsPanel.Children.Clear()
    $askArea.Visibility = 'Visible'
    if ($S.hidden) { $S.hidden = $false; $win.FindName('Root').Opacity = 1; $win.FindName('Root').IsHitTestVisible = $true }
}
function Hide-Bubble { $askArea.Visibility = 'Collapsed'; $buttonsPanel.Children.Clear(); $S.bubbleUntil = $null }

function Add-Pill([string]$label, [string]$style = 'Pill') {
    if ($style -eq 'Toggle') { $b = New-Object System.Windows.Controls.Primitives.ToggleButton; $style = 'Pill' }
    else { $b = New-Object System.Windows.Controls.Button }
    $b.Content = $label; $b.Tag = $label
    $b.Style = $win.FindResource($style)
    [void]$buttonsPanel.Children.Add($b)
    return $b
}

# ---- asks (permission + questions) --------------------------------------------
function Show-NextAsk {
    if ($S.cur -or $S.asks.Count -eq 0) { return }
    $S.cur = $S.asks.Dequeue()
    Play-Sfx $(if ($S.cur.kind -eq 'permission') { 'ask' } else { 'question' })
    Render-Ask
}

function Render-Ask {
    $a = $S.cur
    if ($a.data.cwd) { $S.project = Split-Path $a.data.cwd -Leaf }
    $S.label = Get-ChatLabel $a.data
    if ($a.kind -eq 'permission') {
        $tool = "$($a.data.tool_name)"; $ti = $a.data.tool_input
        $heading = switch -Regex ($tool) {
            '^(Bash|PowerShell)$'         { 'Can I run a command?' }
            '^(Edit|Write|NotebookEdit)$' { 'Can I edit a file?' }
            '^Read$'                      { 'Can I read a file?' }
            '^(WebFetch|WebSearch)$'      { 'Can I go online?' }
            '^ExitPlanMode$'              { 'Ready to start on the plan?' }
            '^mcp__'                      { "Can I use $(($tool -split '__')[1])?" }
            default                       { "Can I use $($tool)?" }
        }
        $hover = $tool
        if ($ti.command) { $hover = "$($ti.command)" } elseif ($ti.file_path) { $hover = "$($ti.file_path)" } elseif ($ti.url) { $hover = "$($ti.url)" }
        if ($hover.Length -gt 400) { $hover = $hover.Substring(0, 400) + ' ...' }
        Show-Bubble $heading $hover
        (Add-Pill 'Allow' 'Primary').Add_Click({ Answer-Permission 'allow' })
        (Add-Pill 'Deny').Add_Click({ Answer-Permission 'deny' })
        $S.activity = Activity-For $tool
        Set-State 'ask'
    } else {
        $q = @($a.data.tool_input.questions)[$a.qi]
        Show-Bubble "$($q.question)" $null
        if ($q.multiSelect) {
            $S.toggles = @()
            foreach ($o in @($q.options)) { $S.toggles += (Add-Pill "$($o.label)" 'Toggle') }
            (Add-Pill 'Send' 'Primary').Add_Click({
                $sel = @($S.toggles | Where-Object { $_.IsChecked } | ForEach-Object { "$($_.Tag)" })
                if ($sel.Count -gt 0) { Answer-Option ($sel -join ', ') }
            })
        } else {
            $first = $true
            foreach ($o in @($q.options)) {
                $b = Add-Pill "$($o.label)" $(if ($first) { 'Primary' } else { 'Pill' })
                $b.Add_Click({ Answer-Option "$($this.Tag)" })
                $first = $false
            }
        }
        Set-State 'question'
    }
    (Add-Pill "Answer in $($a.app.name)" 'Quiet').Add_Click({ Answer-InApp })
}

function Answer-Permission([string]$behavior) {
    $dec = @{ behavior = $behavior }
    if ($behavior -eq 'deny') { $dec.message = 'The user denied this from Desk Critter.' }
    Respond $S.cur.req @{ hookSpecificOutput = @{ hookEventName = 'PermissionRequest'; decision = $dec } }
    Finish-Ask
}

function Answer-Option([string]$label) {
    $a = $S.cur
    $qs = @($a.data.tool_input.questions)
    $a.answers["$($qs[$a.qi].question)"] = $label
    $a.qi++
    if ($a.qi -lt $qs.Count) { Render-Ask; return }
    Respond $a.req @{ hookSpecificOutput = @{
        hookEventName = 'PreToolUse'; permissionDecision = 'allow'
        permissionDecisionReason = 'Answered from Desk Critter'
        updatedInput = @{ questions = $a.data.tool_input.questions; answers = $a.answers }
    } }
    Finish-Ask
}

function Answer-InApp { $a = $S.cur; Respond $a.req $null; Finish-Ask; Focus-App $a.app $a.data }

function Finish-Ask {
    $S.cur = $null
    Hide-Bubble
    Set-State 'working'
    Show-NextAsk
}

$win.FindName('CloseX').Add_Click({
    if ($S.cur) { Answer-InApp } else { Hide-Bubble; if ($S.state -eq 'done') { Set-State 'idle' } }
})

# ---- incoming hook events -------------------------------------------------------
function Handle-Req($req) {
    try { $d = $req.Body | ConvertFrom-Json } catch { Respond $req $null; return }
    if ($d.session_id) { [void]$S.sessions.Add("$($d.session_id)") }
    $app = Resolve-ChatApp $d $req.ClientPid
    if ($d.cwd -and -not $S.cur) { $S.project = Split-Path $d.cwd -Leaf; $S.label = Get-ChatLabel $d }
    $S.byeAt = $null

    switch ("$($d.hook_event_name)") {
        'PermissionRequest' {
            $S.asks.Enqueue(@{ kind = 'permission'; req = $req; data = $d; app = $app })
            Show-NextAsk
        }
        'PreToolUse' {
            if ("$($d.tool_name)" -eq 'AskUserQuestion') {
                $S.asks.Enqueue(@{ kind = 'question'; req = $req; data = $d; app = $app; qi = 0; answers = [ordered]@{} })
                Show-NextAsk
            } else {
                Respond $req $null
                Set-Working (Activity-For "$($d.tool_name)")
            }
        }
        'UserPromptSubmit' { Respond $req $null; Hide-Bubble; Set-Working 'think' }
        'Stop' {
            Respond $req $null
            if (-not $S.cur) {
                Set-State 'done'
                Show-Bubble 'All done!' $null
                $S.doneApp = $app; $S.doneData = $d
                (Add-Pill "Open $($app.name)" 'Primary').Add_Click({ Hide-Bubble; Set-State 'idle'; Focus-App $S.doneApp $S.doneData })
                (Add-Pill 'Dismiss' 'Quiet').Add_Click({ Hide-Bubble; Set-State 'idle' })
                $S.bubbleUntil = [DateTime]::Now.AddSeconds(20)
                Play-Sfx 'done'
            }
        }
        'SessionEnd' {
            Respond $req $null
            if ("$($d.reason)" -ne 'clear') {
                [void]$S.sessions.Remove("$($d.session_id)")
                if ($S.sessions.Count -eq 0) {
                    Set-State 'bye'; Show-Bubble 'Bye for now!' $null; Play-Sfx 'bye'
                    $S.byeAt = [DateTime]::Now.AddSeconds(3)
                }
            }
        }
        default { Respond $req $null }
    }
}

# ---- right-click menu + dragging ---------------------------------------------------
$menu = New-Object System.Windows.Controls.ContextMenu
$miHide = New-Object System.Windows.Controls.MenuItem; $miHide.Header = 'Hide until Claude needs me'
$miHide.Add_Click({ $S.hidden = $true; $r = $win.FindName('Root'); $r.Opacity = 0; $r.IsHitTestVisible = $false })
$miQuit = New-Object System.Windows.Controls.MenuItem; $miQuit.Header = 'Close (comes back with your next message)'
$miQuit.Add_Click({ $win.Close() })
$miMute = New-Object System.Windows.Controls.MenuItem; $miMute.Header = 'Sounds'; $miMute.IsCheckable = $true
$miMute.IsChecked = -not (Test-Path -LiteralPath $MuteFile)
$miMute.Add_Click({
    if ($miMute.IsChecked) { Remove-Item -LiteralPath $MuteFile -ErrorAction SilentlyContinue; Play-Sfx 'hello' }
    else { Set-Content -LiteralPath $MuteFile 'muted' }
})
$miBoot = New-Object System.Windows.Controls.MenuItem; $miBoot.Header = 'Start with Windows'; $miBoot.IsCheckable = $true
$miBoot.IsChecked = Test-Path -LiteralPath $StartupLnk
$miBoot.Add_Click({
    try {
        if ($miBoot.IsChecked) {
            $lnk = (New-Object -ComObject WScript.Shell).CreateShortcut($StartupLnk)
            $lnk.TargetPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
            $lnk.Arguments = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "' + $SelfPath + '"'
            $lnk.WindowStyle = 7; $lnk.Description = 'Desk Critter for Claude Code'; $lnk.Save()
        } else { Remove-Item -LiteralPath $StartupLnk -ErrorAction SilentlyContinue }
    } catch { Log-Err $_ }
})
[void]$menu.Items.Add($miMute); [void]$menu.Items.Add($miBoot); [void]$menu.Items.Add($miHide); [void]$menu.Items.Add($miQuit)
$stage.ContextMenu = $menu

$stage.Add_MouseLeftButtonDown({
    try { $win.DragMove() } catch {}
    $S.anchorRight = $win.Left + $win.ActualWidth
    $S.anchorBottom = $win.Top + $win.ActualHeight
})

$win.Add_Loaded({
    $wa = [System.Windows.SystemParameters]::WorkArea
    $S.anchorRight = $wa.Right - 4
    $S.anchorBottom = $wa.Bottom - 2
    $win.Left = $S.anchorRight - $win.ActualWidth
    $win.Top = $S.anchorBottom - $win.ActualHeight
    Show-Bubble "Hi! I'll keep an eye on things." $null
    Play-Sfx 'hello'
    $S.bubbleUntil = [DateTime]::Now.AddSeconds(4)
})
# keep the bottom-right corner fixed while the bubble grows and shrinks
$win.Add_SizeChanged({
    if ($S.anchorBottom -gt 0) {
        $win.Top = $S.anchorBottom - $win.ActualHeight
        $win.Left = $S.anchorRight - $win.ActualWidth
    }
})

# ---- animation + queue pump -----------------------------------------------------------
function Set-Eyes([string]$mode, [double]$dx = 0) {
    if ($mode -eq 'happy') { $happy.Visibility = 'Visible'; $eyeL.Visibility = 'Collapsed'; $eyeR.Visibility = 'Collapsed'; return }
    $happy.Visibility = 'Collapsed'; $eyeL.Visibility = 'Visible'; $eyeR.Visibility = 'Visible'
    if ($mode -eq 'closed') { $h = $P; $top = $BY + 3 * $P } else { $h = 2 * $P; $top = $BY + 2 * $P }
    foreach ($e in @(@($eyeL, 5), @($eyeR, 10))) {
        $e[0].Height = $h
        [System.Windows.Controls.Canvas]::SetTop($e[0], $top)
        [System.Windows.Controls.Canvas]::SetLeft($e[0], $e[1] * $P + $dx)
    }
}
function Set-Arms([double]$l, [double]$r) {
    [System.Windows.Controls.Canvas]::SetTop($armL, $BY + 3 * $P - $l)
    [System.Windows.Controls.Canvas]::SetTop($armR, $BY + 3 * $P - $r)
}
function Set-Legs([bool]$walk, [int]$phase) {
    for ($i = 0; $i -lt 4; $i++) {
        $up = $walk -and ((($i % 2) -eq 0) -eq ($phase -eq 0))
        $legs[$i].Height = $(if ($up) { $P } else { 2 * $P })
    }
}

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(50)
$timer.Add_Tick({
    try {
        # pump hook requests
        $item = $null
        while ($server.Queue.TryDequeue([ref]$item)) { Handle-Req $item }

        if ($S.cur -and $S.cur.req.Expired) { $S.cur = $null; Hide-Bubble; Set-State 'idle'; Show-NextAsk }
        if ($S.bubbleUntil -and [DateTime]::Now -gt $S.bubbleUntil) { Hide-Bubble; if ($S.state -in 'done', 'hello') { Set-State 'idle' } }
        if ($S.byeAt -and [DateTime]::Now -gt $S.byeAt) { $win.Close(); return }

        $root = $win.FindName('Root')
        if (-not $S.hidden -and $root.Opacity -lt 1) { $root.Opacity = [Math]::Min(1.0, $root.Opacity + 0.08) }

        $S.f++
        $f = $S.f
        $t = $f * 0.05
        $age = ([DateTime]::Now - $S.since).TotalSeconds
        $st = $S.state
        if ($st -eq 'idle' -and $age -gt 120) { $st = 'sleep' }

        $showBang = $false; $showQuest = $false; $dotsOn = $false; $spark = $false; $zOn = $false
        $prop = $null
        $blink = (($f % 80) -lt 3)

        switch ($st) {
            'working' {
                $bob.Y = -[Math]::Abs([Math]::Sin($t * 7)) * 3
                $ph = [int](($f / 4) % 2)
                Set-Legs $true $ph
                if ($S.activity -eq 'think') {
                    $dotsOn = $true
                    $look = $(if ((($f / 30) % 2) -lt 1) { -$P } else { $P })
                    Set-Eyes $(if ($blink) { 'closed' } else { 'open' }) $look
                    Set-Arms 0 0
                } else {
                    $prop = $S.activity
                    Set-Eyes $(if ($blink) { 'closed' } else { 'open' }) (-$P)
                    if ($S.activity -in 'run', 'write') { Set-Arms ($ph * $P) ((1 - $ph) * $P) } else { Set-Arms 0 0 }
                }
            }
            'ask' {
                $bob.Y = -[Math]::Abs([Math]::Sin($t * 5)) * 12
                Set-Legs $false 0; Set-Eyes 'open' 0
                $w = [int](($f / 5) % 2); Set-Arms ($P * 2) ($P * (1 + $w * 2))
                $showBang = $true
            }
            'question' {
                $bob.Y = -[Math]::Abs([Math]::Sin($t * 5)) * 12
                Set-Legs $false 0; Set-Eyes 'open' 0
                $w = [int](($f / 5) % 2); Set-Arms ($P * (1 + $w * 2)) ($P * 2)
                $showQuest = $true
            }
            'done' {
                if ($age -lt 2.5) { $bob.Y = -[Math]::Abs([Math]::Sin($t * 6)) * 16 } else { $bob.Y = [Math]::Sin($t * 2) * 2 }
                Set-Legs $false 0; Set-Eyes 'happy'
                $w = [int](($f / 4) % 2); Set-Arms ($P * 3) ($P * 3)
                $spark = $true
            }
            'sleep' {
                $bob.Y = [Math]::Sin($t * 1) * 1.5 + 2
                Set-Legs $false 0; Set-Eyes 'closed' 0; Set-Arms 0 0
                $zOn = $true
            }
            'bye' {
                $bob.Y = [Math]::Sin($t * 2) * 2
                Set-Legs $false 0; Set-Eyes 'happy'
                $w = [int](($f / 4) % 2); Set-Arms 0 ($P * (1 + $w * 2))
                $root.Opacity = [Math]::Max(0.0, 1.0 - ([DateTime]::Now - $S.since).TotalSeconds / 3)
            }
            default {
                # idle / hello
                $bob.Y = [Math]::Sin($t * 2) * 2
                Set-Legs $false 0
                Set-Eyes $(if ($blink) { 'closed' } else { 'open' }) 0
                if ($st -eq 'hello') { $w = [int](($f / 5) % 2); Set-Arms 0 ($P * (1 + $w * 2)) } else { Set-Arms 0 0 }
            }
        }

        $bang.Visibility = $(if ($showBang) { 'Visible' } else { 'Collapsed' })
        $quest.Visibility = $(if ($showQuest) { 'Visible' } else { 'Collapsed' })
        for ($i = 0; $i -lt 3; $i++) {
            $dots[$i].Visibility = $(if ($dotsOn) { 'Visible' } else { 'Collapsed' })
            $dots[$i].Fill = (Brush $(if ([int](($f / 6) % 3) -eq $i) { '#3D3929' } else { '#B0AC9F' }))
        }
        for ($i = 0; $i -lt $sparkles.Count; $i++) {
            $sparkles[$i].Visibility = $(if ($spark -and ((([int]($f / 5)) + $i) % 2 -eq 0)) { 'Visible' } else { 'Collapsed' })
        }
        for ($i = 0; $i -lt 3; $i++) {
            $z = $zs[$i]
            if ($zOn) {
                $z.Visibility = 'Visible'
                $prog = (($f + $i * 20) % 60) / 60.0
                [System.Windows.Controls.Canvas]::SetLeft($z, 70 + $prog * 18 + $i * 2)
                [System.Windows.Controls.Canvas]::SetTop($z, 28 - $prog * 28)
                $z.Opacity = 1 - $prog
            } else { $z.Visibility = 'Collapsed' }
        }

        foreach ($k in @($props.Keys)) { $props[$k].Visibility = $(if ($k -eq $prop) { 'Visible' } else { 'Collapsed' }) }
        if ($prop -eq 'run') { $cursor.Visibility = $(if ((($f / 8) % 2) -lt 1) { 'Visible' } else { 'Collapsed' }) }
        if ($prop -eq 'write') {
            $n = ($f % 80) / 20.0
            for ($i = 0; $i -lt 4; $i++) { $writeLines[$i].Width = [Math]::Max(0.0, [Math]::Min(18.0, ($n - $i) * 18.0)) }
        }
        if ($prop -eq 'search') {
            [System.Windows.Controls.Canvas]::SetLeft($props.search, 6 + [Math]::Cos($t * 3) * 4)
            [System.Windows.Controls.Canvas]::SetTop($props.search, 54 + [Math]::Sin($t * 3) * 3)
        }
        if ($prop -eq 'web') { [System.Windows.Controls.Canvas]::SetTop($props.web, 54 + [Math]::Sin($t * 3) * 2) }

        $stage.ToolTip = $S.label
    } catch { Log-Err $_ }
})
$timer.Start()
if ($TestSec -gt 0) { $tt = New-Object System.Windows.Threading.DispatcherTimer; $tt.Interval = [TimeSpan]::FromSeconds($TestSec); $tt.Add_Tick({ [Console]::WriteLine("ticks=$($S.f) opacity=$($win.FindName('Root').Opacity) state=$($S.state)"); $win.Close() }); $tt.Start() }

[void]$win.ShowDialog()
$timer.Stop()
exit 0








