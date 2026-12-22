<#
  hud-smoke.ps1 - acceptance test for engine/scripts/hud.ps1.

  Run:
      powershell.exe -NoProfile -ExecutionPolicy Bypass -File test/hud-smoke.ps1

  It starts a PRIVATE hud host (own pipe name, so a live overlay on the
  production pipe "dsh-cc-hud" is never disturbed), then checks the eight things
  that actually decide whether the overlay is safe to ship:

    1  status line shape          ok <state> <label> | guard=.. | session=.. | latch=..
    2  one layered window per display, exact monitor rect, all five extended
       styles present
    3  click-through: WindowFromPoint never lands on a hud window
    4  no focus steal: GetForegroundWindow is the same hwnd before/after
    5  not in screenshots: hidden vs working full-screen captures differ by
       ~0 in the border band where the glow is (WDA_EXCLUDEFROMCAPTURE)
    5b positive control: the same comparison with -ExposeToCapture MUST differ a
       lot - otherwise "~0" would only prove nothing was ever painted
    6  UTF-8 label round-trip over the pipe (Chinese built from [char] codes,
       so this file stays ASCII and cannot be mojibake itself)
    7  Escape path: session/latchdir honoured, "__test escape" pauses the hud and
       writes <latchdir>/<key>.json - exactly five keys, UTF-8, no BOM, pid/time
       of this host - and "resumed" does NOT delete it
    8  quit: process exits, pipe released, windows gone

  Artifacts (PNGs, latch, log) go to %TEMP%\dsh-cc-hud-smoke-<guid> and are
  deleted at the end unless -KeepArtifacts is passed. No scheduled task, no
  registry, no leftover process: every host this script starts is on a private
  pipe and is quit/killed in the finally block.

  Exit codes: 0 all checks passed, 1 at least one failed, 2 script error.
#>
[CmdletBinding()]
param(
  # repository root; defaults to the parent of this script's directory
  [string]$RepoRoot = '',
  [switch]$KeepArtifacts
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)

$utf8 = [System.Text.UTF8Encoding]::new($false)
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

if (-not $RepoRoot) {
  $here = Split-Path -Parent $MyInvocation.MyCommand.Path
  $RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $here '..'))
}
$hudScript = Join-Path $RepoRoot 'engine\scripts\hud.ps1'
$captureScript = Join-Path $RepoRoot 'engine\scripts\capture.ps1'
foreach ($f in @($hudScript, $captureScript)) {
  if (-not (Test-Path -LiteralPath $f)) {
    [Console]::Error.WriteLine("hud-smoke.ps1: missing required script: $f")
    exit 2
  }
}

$stamp = [guid]::NewGuid().ToString('N').Substring(0, 8)
$work = Join-Path $env:TEMP ('dsh-cc-hud-smoke-' + $stamp)
[void][System.IO.Directory]::CreateDirectory($work)
$latchDir = Join-Path $work 'interrupts'

# Private pipes: never the production one.
$pipe = 'dsh-cc-hud-smoke-' + $stamp
$pipeExposed = 'dsh-cc-hud-expose-' + $stamp
$DEFAULT_PIPE = 'dsh-cc-hud'

# ---------------------------------------------------------------------------
# reporting
# ---------------------------------------------------------------------------
$script:results = New-Object System.Collections.ArrayList

function Add-Check([string]$Name, [bool]$Ok, [string]$Evidence) {
  $tag = 'FAIL'
  if ($Ok) { $tag = 'PASS' }
  [void]$script:results.Add([pscustomobject]@{ name = $Name; ok = $Ok })
  Write-Output ("[{0}] {1} -- {2}" -f $tag, $Name, $Evidence)
}

function Add-Info([string]$Text) { Write-Output ("[INFO] " + $Text) }

# ---------------------------------------------------------------------------
# native probe (separate type name from the host's own class)
# ---------------------------------------------------------------------------
if (-not ('DshCcHudProbe' -as [type])) {
  Add-Type -ErrorAction Stop -ReferencedAssemblies 'System.Drawing' -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;

public static class DshCcHudProbe
{
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; public POINT(int x, int y) { X = x; Y = y; } }
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct MONITORINFOEX
    {
        public int cbSize; public RECT rcMonitor, rcWork; public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string szDevice;
    }
    public delegate bool EnumWindowsProc(IntPtr h, IntPtr p);
    public delegate bool MonitorEnumProc(IntPtr mon, IntPtr hdc, ref RECT r, IntPtr d);

    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc cb, IntPtr p);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern int GetWindowLongW(IntPtr h, int index);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr h, StringBuilder s, int max);
    [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(POINT p);
    [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr h, uint flags);
    [DllImport("user32.dll")] public static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr clip, MonitorEnumProc cb, IntPtr d);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern bool GetMonitorInfoW(IntPtr mon, ref MONITORINFOEX info);

    public static long Foreground() { return GetForegroundWindow().ToInt64(); }

    // What the OS will do with this window in a capture: 0x11 =
    // WDA_EXCLUDEFROMCAPTURE, 0x1 = WDA_MONITOR, 0 = WDA_NONE.
    [DllImport("user32.dll", SetLastError = true)] public static extern bool GetWindowDisplayAffinity(IntPtr hwnd, out uint affinity);

    public static long Affinity(long h)
    {
        uint a;
        try { return GetWindowDisplayAffinity(new IntPtr(h), out a) ? (long)a : -1; }
        catch { return -2; }
    }

    public static long WindowAt(int x, int y) { return WindowFromPoint(new POINT(x, y)).ToInt64(); }

    public static long Root(long h) { return GetAncestor(new IntPtr(h), 2).ToInt64(); }

    public static long ExStyle(long h) { return (uint)GetWindowLongW(new IntPtr(h), -20); }

    public static string ClassOf(long h)
    {
        StringBuilder sb = new StringBuilder(256);
        GetClassNameW(new IntPtr(h), sb, sb.Capacity);
        return sb.ToString();
    }

    // "hwnd|left|top|right|bottom|ex(long)|visible(0/1)|class"
    public static string[] WindowsOfPid(int pid)
    {
        List<string> rows = new List<string>();
        EnumWindowsProc cb = delegate (IntPtr h, IntPtr p)
        {
            uint wp;
            GetWindowThreadProcessId(h, out wp);
            if ((int)wp != pid) return true;
            RECT r;
            GetWindowRect(h, out r);
            uint ex = (uint)GetWindowLongW(h, -20);
            rows.Add(h.ToInt64().ToString(CultureInfo.InvariantCulture) + "|" +
                     r.Left + "|" + r.Top + "|" + r.Right + "|" + r.Bottom + "|" +
                     ex.ToString(CultureInfo.InvariantCulture) + "|" +
                     (IsWindowVisible(h) ? "1" : "0") + "|" + ClassOf(h.ToInt64()));
            return true;
        };
        EnumWindows(cb, IntPtr.Zero);
        GC.KeepAlive(cb);
        return rows.ToArray();
    }

    // "left|top|right|bottom|primary(0/1)"
    public static string[] Displays()
    {
        List<string> rows = new List<string>();
        MonitorEnumProc cb = delegate (IntPtr mon, IntPtr hdc, ref RECT r, IntPtr d)
        {
            MONITORINFOEX info = new MONITORINFOEX();
            info.cbSize = Marshal.SizeOf(typeof(MONITORINFOEX));
            if (!GetMonitorInfoW(mon, ref info)) return true;
            rows.Add(info.rcMonitor.Left + "|" + info.rcMonitor.Top + "|" + info.rcMonitor.Right + "|" + info.rcMonitor.Bottom + "|" + (((info.dwFlags & 1) != 0) ? "1" : "0"));
            return true;
        };
        EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, cb, IntPtr.Zero);
        GC.KeepAlive(cb);
        return rows.ToArray();
    }

    static byte[] Bytes(string path, out int stride, out int w, out int h)
    {
        using (Bitmap bmp = new Bitmap(path))
        {
            w = bmp.Width; h = bmp.Height;
            BitmapData bd = bmp.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            try
            {
                stride = bd.Stride;
                byte[] buf = new byte[bd.Stride * h];
                Marshal.Copy(bd.Scan0, buf, 0, buf.Length);
                return buf;
            }
            finally { bmp.UnlockBits(bd); }
        }
    }

    // Compare the OUTER BAND of two captures: that is where the glow is, so a
    // painted (not excluded) overlay would change nearly every pixel there.
    public static string CompareBand(string a, string b, int band, int tol)
    {
        int sa, wa, ha, sb, wb, hb;
        byte[] ba = Bytes(a, out sa, out wa, out ha);
        byte[] bb = Bytes(b, out sb, out wb, out hb);
        if (wa != wb || ha != hb) return "size-mismatch " + wa + "x" + ha + " vs " + wb + "x" + hb;
        long total = 0, diff = 0;
        for (int y = 0; y < ha; y++)
        {
            bool edgeY = y < band || y >= ha - band;
            for (int x = 0; x < wa; x++)
            {
                if (!edgeY && x >= band && x < wa - band) { x = wa - band - 1; continue; }
                total++;
                int oa = y * sa + x * 4, ob = y * sb + x * 4;
                int d = Math.Abs(ba[oa] - bb[ob]) + Math.Abs(ba[oa + 1] - bb[ob + 1]) + Math.Abs(ba[oa + 2] - bb[ob + 2]);
                if (d > tol * 3) diff++;
            }
        }
        double ratio = total == 0 ? 0.0 : (double)diff / total;
        return "diff=" + diff + " total=" + total + " ratio=" + ratio.ToString("F6", CultureInfo.InvariantCulture) + " size=" + wa + "x" + ha;
    }

    // Share of accent orange pixels in the outer band (BGR order in the buffer).
    public static string OrangeBand(string path, int band)
    {
        int stride, w, h;
        byte[] b = Bytes(path, out stride, out w, out h);
        long total = 0, orange = 0;
        for (int y = 0; y < h; y++)
        {
            bool edgeY = y < band || y >= h - band;
            for (int x = 0; x < w; x++)
            {
                if (!edgeY && x >= band && x < w - band) { x = w - band - 1; continue; }
                total++;
                int o = y * stride + x * 4;
                int bl = b[o], gr = b[o + 1], re = b[o + 2];
                if (re > 150 && gr > 55 && gr < 200 && bl < 150 && re > bl + 60) orange++;
            }
        }
        double ratio = total == 0 ? 0.0 : (double)orange / total;
        return "orange=" + orange + " total=" + total + " ratio=" + ratio.ToString("F6", CultureInfo.InvariantCulture);
    }

    // Mean per-channel shift in the outer band: B minus A.
    //
    // Why not "how many pixels differ": the desktop itself moves between two
    // captures (a clock, a caret, the chat UI), which made a pixel-count
    // comparison useless on this machine - the stability control scored HIGHER
    // than the glow signal. A mean shift is immune to that noise (motion adds
    // and subtracts), and the glow has a colour signature no ordinary window
    // reproduces: it raises RED far more than BLUE (orange over whatever is
    // there). So the gate is the chromatic term dR - dB, not dR alone.
    public static string MeanDelta(string a, string b, int band)
    {
        int sa, wa, ha, sb, wb, hb;
        byte[] ba = Bytes(a, out sa, out wa, out ha);
        byte[] bb = Bytes(b, out sb, out wb, out hb);
        if (wa != wb || ha != hb) return "size-mismatch " + wa + "x" + ha + " vs " + wb + "x" + hb;
        long n = 0, dr = 0, dg = 0, dbl = 0;
        for (int y = 0; y < ha; y++)
        {
            bool edgeY = y < band || y >= ha - band;
            for (int x = 0; x < wa; x++)
            {
                if (!edgeY && x >= band && x < wa - band) { x = wa - band - 1; continue; }
                int oa = y * sa + x * 4, ob = y * sb + x * 4;
                dr += bb[ob + 2] - ba[oa + 2];
                dg += bb[ob + 1] - ba[oa + 1];
                dbl += bb[ob] - ba[oa];
                n++;
            }
        }
        if (n == 0) return "empty";
        double r = (double)dr / n, g = (double)dg / n, bl = (double)dbl / n;
        return "dR=" + r.ToString("F2", CultureInfo.InvariantCulture) +
               " dG=" + g.ToString("F2", CultureInfo.InvariantCulture) +
               " dB=" + bl.ToString("F2", CultureInfo.InvariantCulture) +
               " chroma=" + (r - bl).ToString("F2", CultureInfo.InvariantCulture) +
               " n=" + n;
    }
}
'@
}

# ---------------------------------------------------------------------------
# pipe client
# ---------------------------------------------------------------------------
function Invoke-Pipe([string]$Line, [int]$ConnectMs) {
  $client = $null
  try {
    $client = [System.IO.Pipes.NamedPipeClientStream]::new('.', $pipe, [System.IO.Pipes.PipeDirection]::InOut)
    $client.Connect($ConnectMs)
    $writer = [System.IO.StreamWriter]::new($client, $utf8)
    $writer.NewLine = "`n"
    $writer.AutoFlush = $true
    $reader = [System.IO.StreamReader]::new($client, $utf8)
    try {
      $writer.WriteLine($Line)
      $reply = $reader.ReadLine()
      if ($null -eq $reply) { return $null }
      return $reply
    } finally { $writer.Dispose(); $reader.Dispose() }
  } catch {
    return $null
  } finally {
    if ($client) { $client.Dispose() }
  }
}

function Invoke-PipeOn([string]$Pipe, [string]$Line, [int]$ConnectMs) {
  # same as Invoke-Pipe but for an arbitrary pipe name (the exposed control host)
  $client = $null
  try {
    $client = [System.IO.Pipes.NamedPipeClientStream]::new('.', $Pipe, [System.IO.Pipes.PipeDirection]::InOut)
    $client.Connect($ConnectMs)
    $writer = [System.IO.StreamWriter]::new($client, $utf8)
    $writer.NewLine = "`n"
    $writer.AutoFlush = $true
    $reader = [System.IO.StreamReader]::new($client, $utf8)
    try {
      $writer.WriteLine($Line)
      return $reader.ReadLine()
    } finally { $writer.Dispose(); $reader.Dispose() }
  } catch {
    return $null
  } finally {
    if ($client) { $client.Dispose() }
  }
}

function Wait-PipeUp([int]$TimeoutMs) {
  $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
  while ((Get-Date) -lt $deadline) {
    $r = Invoke-Pipe 'status' 400
    if ($r -and $r.StartsWith('ok ')) { return $r }
    Start-Sleep -Milliseconds 200
  }
  return $null
}

function Start-HudHost([string]$Pipe, [string[]]$Extra) {
  $spawnArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $hudScript,
                 '-Action', 'host', '-PipeName', $Pipe) + $Extra
  $p = Start-Process -FilePath $psExe -ArgumentList $spawnArgs -WindowStyle Hidden -PassThru
  return $p
}

function Invoke-Capture([string]$OutFile) {
  $json = & $psExe -NoProfile -ExecutionPolicy Bypass -File $captureScript -Mode full -Out $OutFile -Scale 1.0 2>&1
  $line = ($json | Where-Object { $_ -like '{"ok":*' } | Select-Object -First 1)
  if (-not $line) { throw "capture.ps1 produced no JSON: $($json -join ' ')" }
  return ($line | ConvertFrom-Json)
}

function Get-ProcCpu([int]$ProcessId, [int]$Seconds) {
  $p = Get-Process -Id $ProcessId -ErrorAction Stop
  $t0 = $p.TotalProcessorTime
  Start-Sleep -Seconds $Seconds
  $p.Refresh()
  $t1 = $p.TotalProcessorTime
  $cpu = ($t1 - $t0).TotalSeconds
  return [math]::Round($cpu / $Seconds * 100.0, 2)   # percent of ONE core
}

# ---------------------------------------------------------------------------
# test state
# ---------------------------------------------------------------------------
$hostProc = $null
$exposedProc = $null
$hostPid = 0
$hudHwnds = @()

try {
  # 0. the production pipe name is still dsh-cc-hud (default parameter)
  $hudText = [System.IO.File]::ReadAllText($hudScript)
  $needle = [string]([char]36) + "PipeName = 'dsh-cc-hud'"
  Add-Check 'pipe name default' $hudText.Contains($needle) "hud.ps1 -PipeName default is '$DEFAULT_PIPE'"

  # 1. start + wait
  $fgBefore = [DshCcHudProbe]::Foreground()
  $hostProc = Start-HudHost $pipe @('-TestEscape', '-IdleExitMs', '600000', '-LogPath', (Join-Path $work 'host.log'))
  $hostPid = $hostProc.Id
  $first = Wait-PipeUp 30000
  Add-Check 'host starts and answers' ($null -ne $first) ("pid=$hostPid pipe=$pipe reply='" + $first + "'")
  if ($null -eq $first) { throw 'the hud host never answered; the rest cannot be measured' }

  # 2. status line shape
  $shape = '^ok (idle|working|paused|error) .+ \| guard=(armed|unavailable|off) \| session=[^ ]+ \| latch=(none|.+)$'
  Add-Check 'status format' ($first -match $shape) $first

  # 3. state command + windows
  $r = Invoke-Pipe 'state working' 1500
  Start-Sleep -Milliseconds 700
  $st = Invoke-Pipe 'status' 1500
  Add-Check 'state working applies' (($r -eq 'ok state working') -and ($st -match '^ok working ')) "state reply='$r' status='$st'"

  $rows = [DshCcHudProbe]::WindowsOfPid($hostPid)
  $displays = [DshCcHudProbe]::Displays()
  $hud = @()
  foreach ($row in $rows) {
    $f = $row.Split('|')
    # only our own window classes: a hidden console window belongs to the same
    # process and must not be mistaken for the overlay
    if (-not $f[7].StartsWith('DshCcHud')) { continue }
    $hud += [pscustomobject]@{
      hwnd = [long]$f[0]; l = [int]$f[1]; t = [int]$f[2]; r = [int]$f[3]; b = [int]$f[4]
      ex = [long]$f[5]; vis = ($f[6] -eq '1'); cls = $f[7]
    }
  }
  $hudHwnds = @($hud | ForEach-Object { $_.hwnd })
  $matched = 0
  foreach ($d in $displays) {
    $g = $d.Split('|')
    $dl = [int]$g[0]; $dt = [int]$g[1]; $dr = [int]$g[2]; $db = [int]$g[3]
    $hit = @($hud | Where-Object { $_.l -eq $dl -and $_.t -eq $dt -and $_.r -eq $dr -and $_.b -eq $db })
    if ($hit.Count -eq 1) { $matched++ }
  }
  $L = 0x80000; $TR = 0x20; $TW = 0x80; $NA = 0x08000000; $TP = 0x8
  $stylesOk = $true
  foreach ($w in $hud) {
    if (($w.ex -band $L) -eq 0 -or ($w.ex -band $TR) -eq 0 -or ($w.ex -band $TW) -eq 0 -or
        ($w.ex -band $NA) -eq 0 -or ($w.ex -band $TP) -eq 0) { $stylesOk = $false }
  }
  $visOk = (@($hud | Where-Object { -not $_.vis }).Count -eq 0)
  $windowsOk = ($matched -eq $displays.Count) -and ($hud.Count -ge $displays.Count + 1) -and $stylesOk -and $visOk
  Add-Check 'layered windows per display' $windowsOk ("displays=$($displays.Count) hudWindows=$($hud.Count) rectMatch=$matched stylesOk=$stylesOk allVisible=$visOk")

  # 4. click-through
  $hitHud = 0; $probed = 0
  foreach ($d in $displays) {
    $g = $d.Split('|')
    $dl = [int]$g[0]; $dt = [int]$g[1]; $dr = [int]$g[2]; $db = [int]$g[3]
    $pts = @(
      @{ x = $dl + 3; y = [int](($dt + $db) / 2) },
      @{ x = [int](($dl + $dr) / 2); y = $dt + 3 },
      @{ x = [int](($dl + $dr) / 2); y = [int](($dt + $db) / 2) }
    )
    foreach ($pt in $pts) {
      $probed++
      $h = [DshCcHudProbe]::WindowAt($pt.x, $pt.y)
      $root = [DshCcHudProbe]::Root($h)
      if (($hudHwnds -contains $h) -or ($hudHwnds -contains $root)) { $hitHud++ }
    }
  }
  Add-Check 'click-through' ($hitHud -eq 0) ("WindowFromPoint probed $probed points on the glow edge/centre, hud hits=$hitHud")

  # 5. no focus steal
  $fgAfter = [DshCcHudProbe]::Foreground()
  $fgIsHud = ($hudHwnds -contains $fgAfter)
  Add-Check 'no focus steal' (($fgAfter -eq $fgBefore) -and (-not $fgIsHud)) ("foreground before=0x{0:X} after=0x{1:X} hudIsForeground={2}" -f $fgBefore, $fgAfter, $fgIsHud)

  # 6. not in screenshots: two-way evidence
  #    (a) deterministic: every hud window carries WDA_EXCLUDEFROMCAPTURE
  #    (b) empirical: hidden-vs-working captures show no orange colour shift in
  #        the border band, while the -ExposeToCapture control shows a large one
  $aff = @($hud | ForEach-Object { [DshCcHudProbe]::Affinity($_.hwnd) })
  $affOk = ($aff.Count -gt 0) -and (@($aff | Where-Object { $_ -ne 0x11 }).Count -eq 0)
  Add-Check 'affinity = WDA_EXCLUDEFROMCAPTURE' $affOk ("GetWindowDisplayAffinity on {0} hud windows = [{1}] (expect 17 = 0x11)" -f $aff.Count, ($aff -join ', '))

  $band = 48
  $pngA = Join-Path $work 'a-hidden.png'
  $pngB = Join-Path $work 'b-working.png'
  $pngC = Join-Path $work 'c-hidden.png'
  [void](Invoke-Pipe 'hide' 2000); Start-Sleep -Milliseconds 350
  $shotA = Invoke-Capture $pngA
  [void](Invoke-Pipe 'state working' 3000); Start-Sleep -Milliseconds 500
  $shotB = Invoke-Capture $pngB
  [void](Invoke-Pipe 'hide' 2000); Start-Sleep -Milliseconds 350
  $shotC = Invoke-Capture $pngC
  $ab = [DshCcHudProbe]::MeanDelta($pngA, $pngB, $band)
  $ac = [DshCcHudProbe]::MeanDelta($pngA, $pngC, $band)
  $abChroma = [double]([regex]::Match($ab, 'chroma=(-?[0-9.]+)').Groups[1].Value)
  Add-Check 'not in screenshots (WDA)' ([math]::Abs($abChroma) -lt 6.0) ("border-band colour shift hidden-vs-working: $ab ; stability control hidden-vs-hidden: $ac")
  Add-Info ("capture sizes: a={0}x{1} b={2}x{3} c={4}x{5}" -f $shotA.output_size.width, $shotA.output_size.height, $shotB.output_size.width, $shotB.output_size.height, $shotC.output_size.width, $shotC.output_size.height)

  # 7. positive control: same drawing WITHOUT WDA must be visible in captures
  $exposedProc = Start-HudHost $pipeExposed @('-ExposeToCapture', '-NoGuard', '-IdleExitMs', '600000')
  $exposedPid = $exposedProc.Id
  $upE = $null
  $deadline = (Get-Date).AddSeconds(30)
  while ((Get-Date) -lt $deadline) {
    $upE = Invoke-PipeOn $pipeExposed 'status' 400
    if ($upE -and $upE.StartsWith('ok ')) { break }
    $upE = $null
    Start-Sleep -Milliseconds 200
  }
  $pngD = Join-Path $work 'd-exposed.png'
  $exposedChroma = -999.0
  if ($upE) {
    [void](Invoke-PipeOn $pipeExposed 'state working' 3000)
    Start-Sleep -Milliseconds 800
    [void](Invoke-Capture $pngD)
    $ad = [DshCcHudProbe]::MeanDelta($pngA, $pngD, $band)
    $exposedChroma = [double]([regex]::Match($ad, 'chroma=(-?[0-9.]+)').Groups[1].Value)
    # The control must beat the excluded case by a wide margin (and be clearly
    # orange in absolute terms): otherwise "no shift" would only mean nothing
    # was painted at all. Measured on this machine: excluded ~0.2, control ~13.
    $controlOk = ($exposedChroma -gt 8.0) -and ($exposedChroma -gt (4.0 * [math]::Abs($abChroma) + 5.0))
    Add-Check 'positive control: glow is drawable' $controlOk ("with -ExposeToCapture the same band shift is $ad - so the ~0 above is exclusion, not an empty overlay")
    [void](Invoke-PipeOn $pipeExposed 'quit' 1500)
  } else {
    Add-Check 'positive control: glow is drawable' $false 'the -ExposeToCapture host never answered'
  }
  Start-Sleep -Milliseconds 400
  try { if (-not $exposedProc.HasExited) { $exposedProc.Kill() } } catch { }

  # 8. UTF-8 label round-trip (Chinese assembled from code points: this file stays ASCII)
  $cjk = [string]([char]0x6B63) + [string]([char]0x5728) + [string]([char]0x64CD) + [string]([char]0x63A7) + ' ' + [string]([char]0x2D) + ' hud-smoke ' + [string]([char]0x2713)
  $lr = Invoke-Pipe ('label ' + $cjk) 1500
  $ls = Invoke-Pipe 'status' 1500
  $labelOk = ($ls -and $ls.Contains($cjk) -and $lr.Contains($cjk))
  Add-Check 'utf-8 label round-trip' $labelOk ("sent='" + $cjk + "' reply='" + $lr + "' status='" + $ls + "'")

  # 9. session sanitising
  $sr1 = Invoke-Pipe 'session a b/c:d' 1500
  $sr2 = Invoke-Pipe 'session ' 1500
  $sr3 = Invoke-Pipe 'session Task-42.ok_x' 1500
  $sessionOk = ($sr1 -eq 'ok session a_b_c_d') -and ($sr2 -eq 'ok session default') -and ($sr3 -eq 'ok session Task-42.ok_x')
  Add-Check 'session sanitising' $sessionOk "hostile='$sr1' empty='$sr2' plain='$sr3'"

  # 10. Escape -> pause + latch
  $ldr = Invoke-Pipe ('latchdir ' + $latchDir) 1500
  [void](Invoke-Pipe 'state working' 1500)
  $gr = Invoke-Pipe 'status' 1500
  $guardArmed = ($gr -match 'guard=armed')
  Add-Check 'guard armed while visible' $guardArmed $gr

  $esc = Invoke-Pipe '__test escape' 1500
  Start-Sleep -Milliseconds 500
  $ps2 = Invoke-Pipe 'status' 1500
  $latchPath = Join-Path $latchDir 'Task-42.ok_x.json'
  $pausedOk = ($esc -eq 'ok test escape') -and ($ps2 -match '^ok paused ') -and $ps2.Contains('latch=' + $latchPath)
  Add-Check 'escape pauses and reports latch' $pausedOk "reply='$esc' status='$ps2'"

  $latchOk = $false
  $latchEvidence = 'latch file missing: ' + $latchPath
  if (Test-Path -LiteralPath $latchPath) {
    $bytes = [System.IO.File]::ReadAllBytes($latchPath)
    $bom = ($bytes.Length -ge 3) -and ($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF)
    $raw = [System.IO.File]::ReadAllText($latchPath, $utf8)
    $o = $null
    try { $o = $raw | ConvertFrom-Json } catch { }
    if ($o) {
      $keys = @($o.PSObject.Properties | ForEach-Object { $_.Name })
      $sortedKeys = ($keys | Sort-Object) -join ','
      $wantKeys = 'at,cwd,pid,reason,session'
      $atOk = ([string]$o.at) -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{7}[+-]\d{2}:\d{2}$'
      $cwdOk = ([string]$o.cwd).Length -gt 0
      $pidOk = ([int]$o.pid) -eq $hostPid
      $latchOk = (-not $bom) -and ($sortedKeys -eq $wantKeys) -and ($o.reason -eq 'physical_escape') -and
                 ($o.session -eq 'Task-42.ok_x') -and $atOk -and $pidOk -and $cwdOk
      $latchEvidence = ("bytes={0} bom={1} keys=[{2}] reason='{3}' session='{4}' at='{5}' pid={6}(host={7}) cwd='{8}'" -f `
        $bytes.Length, $bom, $sortedKeys, $o.reason, $o.session, $o.at, $o.pid, $hostPid, $o.cwd)
    } else { $latchEvidence = 'latch is not valid JSON: ' + $raw }
  }
  Add-Check 'escape latch format' $latchOk $latchEvidence

  # 11. resumed keeps the latch (clearing belongs to the plugin)
  $res = Invoke-Pipe 'resumed' 1500
  Start-Sleep -Milliseconds 400
  $still = Test-Path -LiteralPath $latchPath
  $rs = Invoke-Pipe 'status' 1500
  Add-Check 'resumed keeps the latch' (($res -eq 'ok resumed') -and $still -and ($rs -match '^ok working ')) ("reply='$res' latchStillThere=$still status='$rs'")

  # 12. guard off while idle, err handling, and the host survives errors
  [void](Invoke-Pipe 'hide' 1500)
  Start-Sleep -Milliseconds 400
  $idle = Invoke-Pipe 'status' 1500
  $unknown = Invoke-Pipe 'frobnicate' 1500
  $badState = Invoke-Pipe 'state bogus' 1500
  $alive = Invoke-Pipe 'status' 1500
  $guardOffOk = ($idle -match 'guard=off') -and ($unknown -eq 'err unknown frobnicate') -and
                ($badState -like 'err *') -and ($alive -match '^ok ')
  Add-Check 'idle guard off + error handling' $guardOffOk "idle='$idle' unknown='$unknown' badState='$badState' alive='$alive'"

  # 13. CPU: idle ~0, working small (measured, not asserted too tightly)
  $cpuIdle = Get-ProcCpu $hostPid 2
  [void](Invoke-Pipe 'state working' 1500)
  Start-Sleep -Milliseconds 600
  $cpuWork = Get-ProcCpu $hostPid 3
  Add-Info ("cpu idle={0}% of one core, working={1}% of one core (machine has {2} logical cpus)" -f $cpuIdle, $cpuWork, [Environment]::ProcessorCount)
  Add-Check 'idle cpu is near zero' ($cpuIdle -lt 1.0) ("idle cpu = $cpuIdle % of one core over 2s")

  # 14. quit
  $q = Invoke-Pipe 'quit' 2000
  $exited = $hostProc.WaitForExit(8000)
  Start-Sleep -Milliseconds 300
  $left = @()
  if (-not $exited) { $left = [DshCcHudProbe]::WindowsOfPid($hostPid) }
  $pipeGone = $null -eq (Invoke-Pipe 'status' 400)
  $windowsGone = ([DshCcHudProbe]::WindowsOfPid($hostPid)).Count -eq 0
  Add-Check 'quit releases everything' (($q -eq 'ok quit') -and $exited -and $pipeGone -and $windowsGone) ("reply='$q' exited=$exited pipeGone=$pipeGone windowsGone=$windowsGone")
}
catch {
  Add-Check 'harness' $false ("unexpected failure: " + $_.Exception.Message)
}
finally {
  # --- cleanup: every host on our private pipes, our artifacts, nothing else ---
  foreach ($p in @($hostProc, $exposedProc)) {
    if ($null -eq $p) { continue }
    try {
      if (-not $p.HasExited) {
        [void](Invoke-PipeOn $pipe 'quit' 300)
        [void](Invoke-PipeOn $pipeExposed 'quit' 300)
        Start-Sleep -Milliseconds 400
      }
    } catch { }
    try { if (-not $p.HasExited) { $p.Kill() } } catch { }
  }
  Start-Sleep -Milliseconds 200
  if (-not $KeepArtifacts) {
    try { Remove-Item -LiteralPath $work -Recurse -Force } catch { }
  } else {
    Add-Info ("artifacts kept in " + $work)
  }
}

# ---------------------------------------------------------------------------
# summary
# ---------------------------------------------------------------------------
$total = $script:results.Count
$passed = @($script:results | Where-Object { $_.ok }).Count
Write-Output ''
Write-Output ("hud-smoke: {0}/{1} checks passed" -f $passed, $total)
$leftover = @()
try {
  $leftover = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop |
      Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -and
                     ($_.CommandLine.Contains($pipe) -or $_.CommandLine.Contains($pipeExposed)) })
} catch { }
$leftoverOk = ($leftover.Count -eq 0)
Write-Output ("no leftover hud process on our private pipes: " + $leftoverOk)
Write-Output ("artifacts removed: " + (-not $KeepArtifacts))
if ($passed -eq $total -and $total -gt 0 -and $leftoverOk) {
  Write-Output 'RESULT: PASS'
  exit 0
}
Write-Output 'RESULT: FAIL'
exit 1
