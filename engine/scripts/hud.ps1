<#
  hud.ps1 - the control-session overlay for dsh-computer-control.

  WHAT THIS IS
  -----------------------------------------------------------------------------
  A resident host that paints an ORANGE GLOW around every display plus a small
  status pill at the top centre of the primary display, so the human can see at
  a glance that the agent is driving their machine. It replaces the overlay of
  @copylee/dsh-computer-use (C# helper, WinForms LayeredForm + mini progress
  card); here there is only the glow and a one-line label, and it is a
  PowerShell/Add-Type host like the rest of this engine.

  It also OWNS THE PANIC KEY: while the glow is up a global WH_KEYBOARD_LL hook
  swallows the physical Escape key, pauses the HUD and writes the cvc takeover
  latch, so "the human pressed Esc" becomes a fact on disk instead of an opinion
  that dies with the batch process (see act.ps1 and docs/research/
  hud-notes.md).

  Everything below was proved on this machine by vcursor.ps1 / act.ps1:
    1. per-monitor DPI awareness BEFORE the first window call, or every rect is
       multiplied by the display scale;
    2. CreateDIBSection + row-wise RtlMoveMemory of PREMULTIPLIED ARGB - never
       Bitmap.GetHbitmap(), which drops the alpha channel and yields a perfectly
       successful UpdateLayeredWindow() that paints nothing;
    3. re-raise with SetWindowPos(HWND_TOPMOST, ... NOACTIVATE) after every
       UpdateLayeredWindow: topmost is a band, not a guarantee;
    4. SetWindowDisplayAffinity(hwnd, 0x11 = WDA_EXCLUDEFROMCAPTURE) or the
       agent's own screenshots see the glow (and its frame diff becomes noise).

  PROCESS MODEL
  -----------------------------------------------------------------------------
      hud.ps1 -Action host         the resident overlay (this script blocks in
                                   the message loop; callers start it hidden)
      hud.ps1 -Action start        start the host if the pipe is dead
      hud.ps1 -Action <cmd>        forward one protocol line, print the reply
      hud.ps1 -Command "<line>"    forward a raw protocol line verbatim

  Single instance: if the pipe already answers, exit 0 without a second glow
  (two overlays would fight over topmost and both would swallow Esc).

  PIPE PROTOCOL (named pipe "dsh-cc-hud", UTF-8, one line in / one line out)
  -----------------------------------------------------------------------------
      status                          ok <state> <label> | guard=<armed|unavailable|off>
                                      | session=<key> | latch=<path|none>
                                      [ | latch_error=<msg> ]
      state working|paused|idle|error  ok state <s>            (bad arg -> err)
      paused | resumed                 ok paused / ok resumed  (state only)
      label <text>                     ok label <text>         (empty clears)
      hide                             ok hide                 (= state idle)
      session <key>                    ok session <key>        (sanitized)
      latchdir <absolute path>         ok latchdir <path>
      quit                             ok quit
      anything else                    err unknown <cmd>

  Only -TestEscape hosts accept "__test escape", which routes through the exact
  same path as the hook (pause + latch) without touching the keyboard. It exists
  so test/hud-smoke.ps1 can prove the latch format; production never sets it.

  IDLE POLICY: state/label/session/latchdir/paused/resumed count as activity;
  `status` deliberately does not, so a poll cannot keep the overlay alive. After
  -IdleExitMs (default 120000) of silence the host exits. While idle the glow
  windows are hidden, their DIBs freed and the timer stopped: CPU ~0.

  The label text is never taken from a command line (Chinese would arrive as
  cp936 mojibake): it comes over the pipe, which both sides read/write as UTF-8
  without a BOM. This file is pure ASCII on purpose so Windows PowerShell 5.1
  reads it identically in every locale; the built-in Chinese defaults are
  \u-escaped in the C# below.

  Exit codes: 0 ok / 2 script failure / 3 host replied "err" / 4 no host.
#>
[CmdletBinding()]
param(
  # host = run the resident overlay here; everything else is a pipe client
  [ValidateSet('host', 'start', 'stop', 'status', 'state', 'paused', 'resumed',
               'label', 'hide', 'quit', 'session', 'latchdir')]
  [string]$Action = 'host',

  # -Action state/latchdir/session argument, or the raw line for -Command
  [string]$Value = '',

  # -Action label: ASCII-safe shortcut. For anything else use -LabelFile.
  [string]$Label = '',

  # -Action label: read the label from a UTF-8 file (Chinese-safe, no BOM needed)
  [string]$LabelFile = '',

  # -Command: forward this exact protocol line (what lib/engine.mjs will use)
  [string]$Command = '',

  [int]$TimeoutMs = 2000,

  # host: how long without a command before the overlay exits
  [int]$IdleExitMs = 120000,

  # host: do not install the global Escape hook (status reports guard=off)
  [switch]$NoGuard,

  # host diagnostic: do NOT hide the overlay from screen capture. The smoke test
  # uses it as a positive control - with this switch the same frame comparison
  # must show a large difference, which proves the "diff ~ 0" result above is
  # WDA working rather than nothing being painted at all.
  [switch]$ExposeToCapture,

  # host test hook: accept "__test escape" on the pipe (see header)
  [switch]$TestEscape,

  # host: append a startup/exit trace to this file (diagnostics only)
  [string]$LogPath = '',

  # pipe name. Production uses dsh-cc-hud; test/hud-smoke.ps1 passes a private
  # name so a smoke run can never talk to (or disturb) the live overlay.
  [string]$PipeName = 'dsh-cc-hud'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# UTF-8 out/in guard: the protocol is UTF-8 without a BOM on both directions.
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)

function Fail([string]$Message) {
  [Console]::Error.WriteLine("hud.ps1: $Message")
  exit 2
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$scriptPath = Join-Path $scriptDir 'hud.ps1'
if (-not $PipeName -or $PipeName.Trim().Length -eq 0) { Fail 'PipeName must not be empty' }
$pipeName = $PipeName.Trim()

$utf8 = [System.Text.UTF8Encoding]::new($false)

# ---------------------------------------------------------------------------
# pipe client
# ---------------------------------------------------------------------------
function Invoke-HudPipe([string]$Line, [int]$ConnectMs) {
  $client = [System.IO.Pipes.NamedPipeClientStream]::new('.', $pipeName,
    [System.IO.Pipes.PipeDirection]::InOut)
  try {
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
    } finally {
      $writer.Dispose()
      $reader.Dispose()
    }
  } catch {
    return $null
  } finally {
    $client.Dispose()
  }
}

function Test-HudAlive([int]$ConnectMs) {
  return ($null -ne (Invoke-HudPipe 'status' $ConnectMs))
}

# ---------------------------------------------------------------------------
# client actions
# ---------------------------------------------------------------------------
if ($Action -ne 'host') {

  if ($Command) {
    $line = $Command
  } else {
    switch ($Action) {
      'start' { $line = '' }
      'stop' { $line = 'quit' }
      'quit' { $line = 'quit' }
      'status' { $line = 'status' }
      'hide' { $line = 'hide' }
      'paused' { $line = 'paused' }
      'resumed' { $line = 'resumed' }
      'state' { $line = 'state ' + $Value }
      'session' { $line = 'session ' + $Value }
      'latchdir' { $line = 'latchdir ' + $Value }
      'label' {
        $text = $Label
        if ($LabelFile) {
          if (-not (Test-Path -LiteralPath $LabelFile)) { Fail "label file not found: $LabelFile" }
          $text = [System.IO.File]::ReadAllText($LabelFile, $utf8)
        }
        $text = $text.Trim()
        if ($text -match "`r|`n") { Fail 'label must be a single line' }
        if ($text) { $line = 'label ' + $text } else { $line = 'label' }
      }
      default { Fail "unhandled action: $Action" }
    }
  }

  if ($Action -eq 'start') {
    if (Test-HudAlive 250) { Write-Output 'ok running'; exit 0 }
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $spawnArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $scriptPath,
                   '-Action', 'host', '-IdleExitMs', $IdleExitMs, '-PipeName', $pipeName)
    if ($NoGuard) { $spawnArgs += '-NoGuard' }
    if ($TestEscape) { $spawnArgs += '-TestEscape' }
    if ($ExposeToCapture) { $spawnArgs += '-ExposeToCapture' }
    if ($LogPath) { $spawnArgs += @('-LogPath', $LogPath) }
    $proc = Start-Process -FilePath $psExe -ArgumentList $spawnArgs -WindowStyle Hidden -PassThru
    for ($i = 0; $i -lt 80; $i++) {
      Start-Sleep -Milliseconds 250
      if (Test-HudAlive 200) { Write-Output ('ok started ' + $proc.Id); exit 0 }
      if ($proc.HasExited) { break }
    }
    Fail 'the hud host did not come up'
  }

  $reply = Invoke-HudPipe $line $TimeoutMs
  if ($null -eq $reply) { Fail "no hud host is answering on pipe '$pipeName'" }
  Write-Output $reply
  if ($reply -like 'ok*') { exit 0 }
  exit 3
}

# ---------------------------------------------------------------------------
# host
# ---------------------------------------------------------------------------
# Single instance. The spec is "the pipe is taken, so there is nothing to do":
# a second glow would double-paint and race for the Escape key.
if (Test-HudAlive 250) { exit 0 }

$mutex = $null
try {
  $created = $false
  $mutex = [System.Threading.Mutex]::new($true, ('Local\dsh-cc-hud-host-' + $pipeName), [ref]$created)
  if (-not $created) { exit 0 }
} catch { }

if (-not ('DshCcHud' -as [type])) {
  Add-Type -ErrorAction Stop -ReferencedAssemblies 'System.Drawing', 'System.Core' -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

public static class DshCcHud
{
    // ---- Win32 types ----------------------------------------------------
    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; public POINT(int x, int y) { X = x; Y = y; } }
    [StructLayout(LayoutKind.Sequential)] public struct SIZE { public int cx, cy; public SIZE(int x, int y) { cx = x; cy = y; } }
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; public int Width { get { return Right - Left; } } public int Height { get { return Bottom - Top; } } }
    [StructLayout(LayoutKind.Sequential, Pack = 1)] public struct BLENDFUNCTION { public byte BlendOp, BlendFlags, SourceConstantAlpha, AlphaFormat; }
    [StructLayout(LayoutKind.Sequential)] public struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam, lParam; public uint time; public POINT pt; }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct WNDCLASSEX
    {
        public int cbSize; public uint style; public WndProc lpfnWndProc;
        public int cbClsExtra, cbWndExtra; public IntPtr hInstance, hIcon, hCursor, hbrBackground;
        public string lpszMenuName, lpszClassName; public IntPtr hIconSm;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct MONITORINFOEX
    {
        public int cbSize; public RECT rcMonitor, rcWork; public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string szDevice;
    }

    [StructLayout(LayoutKind.Sequential)] public struct KBDLLHOOKSTRUCT { public uint vkCode, scanCode, flags, time; public IntPtr extra; }

    [StructLayout(LayoutKind.Sequential)]
    public struct BITMAPINFOHEADER
    {
        public int biSize, biWidth, biHeight; public short biPlanes, biBitCount;
        public int biCompression, biSizeImage, biXPelsPerMeter, biYPelsPerMeter, biClrUsed, biClrImportant;
    }
    [StructLayout(LayoutKind.Sequential)] public struct BITMAPINFO { public BITMAPINFOHEADER bmiHeader; public int bmiColors0; }

    public delegate IntPtr WndProc(IntPtr h, uint m, IntPtr w, IntPtr l);
    public delegate bool MonitorEnumProc(IntPtr mon, IntPtr hdc, ref RECT rect, IntPtr data);
    public delegate IntPtr HookProc(int code, IntPtr w, IntPtr l);

    // ---- user32 / gdi32 / shcore ---------------------------------------
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern ushort RegisterClassExW(ref WNDCLASSEX c);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr CreateWindowExW(uint exStyle, string cls, string name, uint style,
        int x, int y, int w, int h, IntPtr parent, IntPtr menu, IntPtr inst, IntPtr param);
    [DllImport("user32.dll")] public static extern IntPtr DefWindowProcW(IntPtr h, uint m, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern bool DestroyWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern void PostQuitMessage(int code);
    [DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr h, uint m, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern int GetMessageW(out MSG m, IntPtr h, uint a, uint b);
    [DllImport("user32.dll")] public static extern bool TranslateMessage(ref MSG m);
    [DllImport("user32.dll")] public static extern IntPtr DispatchMessageW(ref MSG m);
    [DllImport("user32.dll")] public static extern IntPtr SetTimer(IntPtr h, IntPtr id, uint ms, IntPtr proc);
    [DllImport("user32.dll")] public static extern bool KillTimer(IntPtr h, IntPtr id);
    [DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr h);
    [DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr h, IntPtr dc);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] public static extern bool SetWindowDisplayAffinity(IntPtr h, uint affinity);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool UpdateLayeredWindow(IntPtr hwnd, IntPtr hdcDst, ref POINT pptDst, ref SIZE psize,
        IntPtr hdcSrc, ref POINT pptSrc, int crKey, ref BLENDFUNCTION pblend, int flags);
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool UpdateLayeredWindow(IntPtr hwnd, IntPtr hdcDst, IntPtr pptDst, IntPtr psize,
        IntPtr hdcSrc, IntPtr pptSrc, int crKey, ref BLENDFUNCTION pblend, int flags);
    [DllImport("user32.dll")] public static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr clip, MonitorEnumProc proc, IntPtr data);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern bool GetMonitorInfoW(IntPtr mon, ref MONITORINFOEX info);
    [DllImport("user32.dll", SetLastError = true)] public static extern IntPtr SetWindowsHookExW(int idHook, HookProc fn, IntPtr hMod, uint tid);
    [DllImport("user32.dll")] public static extern bool UnhookWindowsHookEx(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr CallNextHookEx(IntPtr h, int code, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern bool PostThreadMessageW(uint tid, uint msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr ctx);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("shcore.dll")] public static extern int SetProcessDpiAwareness(int value);
    [DllImport("shcore.dll")] public static extern int GetDpiForMonitor(IntPtr mon, int type, out uint dx, out uint dy);
    [DllImport("gdi32.dll")] public static extern IntPtr CreateCompatibleDC(IntPtr dc);
    [DllImport("gdi32.dll")] public static extern bool DeleteDC(IntPtr dc);
    [DllImport("gdi32.dll")] public static extern IntPtr SelectObject(IntPtr dc, IntPtr obj);
    [DllImport("gdi32.dll")] public static extern bool DeleteObject(IntPtr obj);
    [DllImport("gdi32.dll")] public static extern IntPtr CreateDIBSection(IntPtr hdc, ref BITMAPINFO bmi, uint usage, out IntPtr bits, IntPtr section, uint offset);
    [DllImport("kernel32.dll", EntryPoint = "RtlMoveMemory")] public static extern void RtlMoveMemory(IntPtr dst, IntPtr src, UIntPtr len);
    [DllImport("kernel32.dll")] public static extern IntPtr GetModuleHandleW(string name);
    [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();

    // ---- constants ------------------------------------------------------
    const int WS_EX_LAYERED = 0x80000, WS_EX_TRANSPARENT = 0x20, WS_EX_TOOLWINDOW = 0x80,
              WS_EX_NOACTIVATE = 0x08000000, WS_EX_TOPMOST = 0x8;
    const uint WS_POPUP = 0x80000000;
    const uint SWP_NOSIZE = 0x1, SWP_NOMOVE = 0x2, SWP_NOACTIVATE = 0x10, SWP_SHOWWINDOW = 0x40;
    const int ULW_ALPHA = 2;
    const byte AC_SRC_OVER = 0, AC_SRC_ALPHA = 1;
    const uint WM_TIMER = 0x0113, WM_DESTROY = 0x0002, WM_QUIT = 0x0012;
    const uint WM_KEYDOWN = 0x0100, WM_SYSKEYDOWN = 0x0104;
    const uint LLKHF_INJECTED = 0x10;
    const uint VK_ESCAPE = 0x1B;
    const int WH_KEYBOARD_LL = 13;
    const uint WDA_EXCLUDEFROMCAPTURE = 0x11, WDA_MONITOR = 0x1;
    const uint WM_APP = 0x8000;
    const uint MSG_APPLY = WM_APP + 1, MSG_ESCAPE = WM_APP + 2, MSG_EXIT = WM_APP + 3;
    const int TIMER_ANIM = 1, TIMER_HOUSE = 2;
    const int ANIM_MS = 40, HOUSE_MS = 1000;
    const int PEAK_ALPHA = 185;      // brightest pixel of the working glow
    const string CLS_GLOW = "DshCcHudGlow", CLS_PILL = "DshCcHudPill";

    static readonly Color Accent = Color.FromArgb(255, 217, 119, 87);    // #D97757
    static readonly Color AccentHi = Color.FromArgb(255, 240, 160, 106); // #F0A06A
    static readonly Color Amber = Color.FromArgb(255, 245, 166, 35);
    static readonly Color AmberHi = Color.FromArgb(255, 255, 193, 94);
    static readonly Color Danger = Color.FromArgb(255, 229, 72, 77);
    static readonly Color DangerHi = Color.FromArgb(255, 255, 122, 122);

    // ---- state ----------------------------------------------------------
    static readonly object gate = new object();
    static string pipeName = "dsh-cc-hud";
    static string state = "idle";
    static string labelText = "";
    static string sessionKey = "default";
    static string latchDir = "";
    static string latchError = "";
    static string cwdText = "";
    static int idleExitMs = 120000;
    static bool guardEnabled = true;
    static bool testEscape = false;
    static bool captureExcluded = true;
    static bool running = true;
    static DateTime lastActive = DateTime.UtcNow;
    static DateTime shownAt = DateTime.UtcNow;

    static IntPtr mainHwnd = IntPtr.Zero;
    static List<Glow> glows = new List<Glow>();
    static Pill pill = new Pill();
    static RECT primaryRect, primaryWork;
    static float primaryScale = 1f;
    static string fontName = "";
    static WndProc procRef;
    static string logPath = "";

    // hook thread
    static IntPtr keyHook = IntPtr.Zero;
    static HookProc hookProc;
    static Thread hookThread;
    static uint hookThreadId;
    static readonly ManualResetEvent hookReady = new ManualResetEvent(false);
    static readonly Regex unsafeKey = new Regex("[^A-Za-z0-9._-]", RegexOptions.Compiled);

    // ---- small helpers --------------------------------------------------
    static void Log(string m)
    {
        if (logPath == null || logPath.Length == 0) return;
        try { File.AppendAllText(logPath, DateTime.Now.ToString("HH:mm:ss.fff", CultureInfo.InvariantCulture) + " " + m + "\r\n", Encoding.UTF8); } catch { }
    }

    static void Hide(IntPtr h)
    {
        if (h == IntPtr.Zero) return;
        if (!captureExcluded) return;   // -ExposeToCapture: diagnostic only
        // WDA_EXCLUDEFROMCAPTURE (Win10 2004+); WDA_MONITOR blanks it on older builds.
        try { if (!SetWindowDisplayAffinity(h, WDA_EXCLUDEFROMCAPTURE)) SetWindowDisplayAffinity(h, WDA_MONITOR); } catch { }
    }

    static string FontName()
    {
        if (fontName != null && fontName.Length > 0) return fontName;
        string[] wanted = new string[] { "Microsoft YaHei UI", "Microsoft YaHei", "Segoe UI" };
        try
        {
            FontFamily[] fams = FontFamily.Families;
            foreach (string want in wanted)
                foreach (FontFamily f in fams)
                    if (string.Equals(f.Name, want, StringComparison.OrdinalIgnoreCase)) { fontName = want; return fontName; }
        }
        catch { }
        fontName = "Segoe UI";
        return fontName;
    }

    static Font MakeFont(float px, FontStyle style)
    {
        try { return new Font(FontName(), px, style, GraphicsUnit.Pixel); }
        catch { return new Font("Segoe UI", px, style, GraphicsUnit.Pixel); }
    }

    static string Iso()
    {
        return DateTimeOffset.Now.ToString("yyyy-MM-ddTHH:mm:ss.fffffffzzz", CultureInfo.InvariantCulture);
    }

    static string JsonEsc(string s)
    {
        if (s == null) return "";
        StringBuilder sb = new StringBuilder(s.Length + 8);
        foreach (char c in s)
        {
            if (c == '"') sb.Append("\\\"");
            else if (c == '\\') sb.Append("\\\\");
            else if (c == '\n') sb.Append("\\n");
            else if (c == '\r') sb.Append("\\r");
            else if (c == '\t') sb.Append("\\t");
            else if (c < ' ') sb.Append("\\u").Append(((int)c).ToString("x4", CultureInfo.InvariantCulture));
            else sb.Append(c);
        }
        return sb.ToString();
    }

    // The rendered label: the caller's text plus the state suffix, so "paused"
    // always reads as paused even when the caller never relabels.
    static string EffectiveLabel(string st)
    {
        string b = labelText == null ? "" : labelText.Trim();
        bool has = b.Length > 0;
        if (st == "paused") return has ? b + " \u5df2\u6682\u505c" : "\u5df2\u6682\u505c";
        if (st == "error") return has ? b + " \u51fa\u9519" : "\u51fa\u9519";
        return has ? b : "\u6b63\u5728\u64cd\u63a7";
    }

    // ---- layered surface drawing ---------------------------------------
    // Draw into a premultiplied 32bpp bitmap, then copy the rows into our own
    // top-down DIB. GetHbitmap() would drop the alpha and paint nothing.
    static bool BlitToWindow(IntPtr hwnd, Bitmap bmp, int x, int y, bool full)
    {
        IntPtr screenDc = GetDC(IntPtr.Zero);
        IntPtr memDc = CreateCompatibleDC(screenDc);
        BitmapData bd = null;
        try
        {
            BITMAPINFO bi = new BITMAPINFO();
            bi.bmiHeader.biSize = Marshal.SizeOf(typeof(BITMAPINFOHEADER));
            bi.bmiHeader.biWidth = bmp.Width;
            bi.bmiHeader.biHeight = -bmp.Height;      // negative = top-down
            bi.bmiHeader.biPlanes = 1;
            bi.bmiHeader.biBitCount = 32;
            bi.bmiHeader.biCompression = 0;
            IntPtr bits;
            IntPtr dib = CreateDIBSection(screenDc, ref bi, 0, out bits, IntPtr.Zero, 0);
            if (dib == IntPtr.Zero) return false;
            try
            {
                bd = bmp.LockBits(new Rectangle(0, 0, bmp.Width, bmp.Height), ImageLockMode.ReadOnly, PixelFormat.Format32bppPArgb);
                int rowBytes = bmp.Width * 4;
                for (int yy = 0; yy < bmp.Height; yy++)
                    RtlMoveMemory(new IntPtr(bits.ToInt64() + (long)yy * rowBytes),
                                  new IntPtr(bd.Scan0.ToInt64() + (long)yy * bd.Stride), (UIntPtr)rowBytes);
                bmp.UnlockBits(bd); bd = null;

                IntPtr old = SelectObject(memDc, dib);
                try
                {
                    BLENDFUNCTION blend = new BLENDFUNCTION();
                    blend.BlendOp = AC_SRC_OVER; blend.BlendFlags = 0;
                    blend.SourceConstantAlpha = 255; blend.AlphaFormat = AC_SRC_ALPHA;
                    if (full)
                    {
                        POINT dst = new POINT(x, y);
                        SIZE size = new SIZE(bmp.Width, bmp.Height);
                        POINT src = new POINT(0, 0);
                        return UpdateLayeredWindow(hwnd, screenDc, ref dst, ref size, memDc, ref src, 0, ref blend, ULW_ALPHA);
                    }
                    return UpdateLayeredWindow(hwnd, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, memDc, IntPtr.Zero, 0, ref blend, ULW_ALPHA);
                }
                finally { SelectObject(memDc, old); }
            }
            finally { DeleteObject(dib); }
        }
        catch { return false; }
        finally
        {
            if (bd != null) { try { bmp.UnlockBits(bd); } catch { } }
            if (memDc != IntPtr.Zero) DeleteDC(memDc);
            if (screenDc != IntPtr.Zero) ReleaseDC(IntPtr.Zero, screenDc);
        }
    }

    // Most of the time we only change the whole-layer alpha (the breathing), so
    // the blend-only form of UpdateLayeredWindow keeps the DIB untouched: no
    // per-frame 15 MB memcpy for a full-screen glow. hdcDst must be NULL in this
    // form, so no screen DC is needed at all (50 calls/s otherwise).
    static void SetWindowAlpha(IntPtr hwnd, byte alpha)
    {
        try
        {
            BLENDFUNCTION blend = new BLENDFUNCTION();
            blend.BlendOp = AC_SRC_OVER; blend.BlendFlags = 0;
            blend.SourceConstantAlpha = alpha; blend.AlphaFormat = AC_SRC_ALPHA;
            UpdateLayeredWindow(hwnd, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, 0, ref blend, ULW_ALPHA);
        }
        catch { }
    }

    // ---- one glow window per display ------------------------------------
    class Glow
    {
        public IntPtr hwnd = IntPtr.Zero;
        public RECT rect;
        public float scale = 1f;
        public string builtFor = "";
        public bool shown = false;

        public bool Create(IntPtr inst, string cls)
        {
            hwnd = CreateWindowExW(
                WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST,
                cls, "dsh-cc-hud glow", WS_POPUP,
                rect.Left, rect.Top, rect.Width, rect.Height,
                IntPtr.Zero, IntPtr.Zero, inst, IntPtr.Zero);
            if (hwnd == IntPtr.Zero) return false;
            Hide(hwnd);
            return true;
        }

        public void Build(string st)
        {
            int w = rect.Width, h = rect.Height;
            if (w <= 0 || h <= 0) return;
            Color col = Accent, colHi = AccentHi;
            if (st == "paused") { col = Amber; colHi = AmberHi; }
            else if (st == "error") { col = Danger; colHi = DangerHi; }

            using (Bitmap bmp = new Bitmap(w, h, PixelFormat.Format32bppPArgb))
            {
                using (Graphics g = Graphics.FromImage(bmp))
                {
                    g.Clear(Color.Transparent);
                    g.SmoothingMode = SmoothingMode.None;
                    g.PixelOffsetMode = PixelOffsetMode.None;
                    if (st == "paused")
                    {
                        // Solid band: no gradient, no breathing - "frozen amber".
                        int band = Math.Max(8, (int)Math.Round(12f * scale));
                        using (Pen p = new Pen(Color.FromArgb(205, col), band)) { p.Alignment = PenAlignment.Inset; g.DrawRectangle(p, 0, 0, w, h); }
                        using (Pen p = new Pen(Color.FromArgb(245, colHi), Math.Max(2, band / 3))) { p.Alignment = PenAlignment.Inset; g.DrawRectangle(p, 0, 0, w, h); }
                    }
                    else
                    {
                        // Gradient halo: 1px rings fading outward, plus one solid
                        // inner line at the very edge (same shape as the
                        // computer-use overlay drawing).
                        int depth = Math.Max(14, (int)Math.Round(30f * scale));
                        for (int i = 0; i < depth; i++)
                        {
                            double f = 1.0 - (double)i / depth;
                            int a = (int)Math.Round(PEAK_ALPHA * Math.Pow(f, 1.9));
                            if (a <= 0) continue;
                            using (Pen p = new Pen(Color.FromArgb(a, col), 1f)) g.DrawRectangle(p, i, i, w - 1 - 2 * i, h - 1 - 2 * i);
                        }
                        int line = Math.Max(2, (int)Math.Round(2.5f * scale));
                        using (Pen p = new Pen(Color.FromArgb(235, colHi), line)) { p.Alignment = PenAlignment.Inset; g.DrawRectangle(p, 0, 0, w, h); }
                    }
                }
                if (BlitToWindow(hwnd, bmp, rect.Left, rect.Top, true)) Raise();
            }
            builtFor = st;
        }

        public void Show(bool on)
        {
            if (hwnd == IntPtr.Zero) return;
            if (on == shown) return;
            ShowWindow(hwnd, on ? 8 /*SW_SHOWNA*/ : 0 /*SW_HIDE*/);
            shown = on;
        }

        public void Raise()
        {
            if (hwnd == IntPtr.Zero) return;
            SetWindowPos(hwnd, new IntPtr(-1), 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
        }

        public void Destroy()
        {
            if (hwnd != IntPtr.Zero) { DestroyWindow(hwnd); hwnd = IntPtr.Zero; }
        }
    }

    // ---- the label pill -------------------------------------------------
    class Pill
    {
        public IntPtr hwnd = IntPtr.Zero;
        public int w, h, x, y;
        public string builtFor = "";
        public bool shown = false;

        public bool Create(IntPtr inst, string cls)
        {
            hwnd = CreateWindowExW(
                WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST,
                cls, "dsh-cc-hud label", WS_POPUP, 0, 0, 16, 16,
                IntPtr.Zero, IntPtr.Zero, inst, IntPtr.Zero);
            if (hwnd == IntPtr.Zero) return false;
            Hide(hwnd);
            return true;
        }

        public void Build(string text, string st, float sc)
        {
            Color col = Accent, colHi = AccentHi;
            if (st == "paused") { col = Amber; colHi = AmberHi; }
            else if (st == "error") { col = Danger; colHi = DangerHi; }

            float px = 9.5f * 1.333f * sc;
            using (Font font = MakeFont(px, FontStyle.Bold))
            using (Bitmap probe = new Bitmap(1, 1))
            using (Graphics pg = Graphics.FromImage(probe))
            {
                pg.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAliasGridFit;
                StringFormat fmt = new StringFormat(StringFormat.GenericTypographic);
                fmt.FormatFlags |= StringFormatFlags.MeasureTrailingSpaces | StringFormatFlags.NoWrap;
                SizeF need = pg.MeasureString(text, font, 100000, fmt);

                float padX = 14f * sc, padY = 7f * sc;
                int maxW = (int)Math.Max(120f * sc, primaryWork.Width * 0.55f);
                w = (int)Math.Ceiling(need.Width + 2f * padX);
                if (w < (int)Math.Round(90 * sc)) w = (int)Math.Round(90 * sc);
                if (w > maxW) w = maxW;
                h = (int)Math.Ceiling(need.Height + 2f * padY);
                if (h < (int)Math.Round(26 * sc)) h = (int)Math.Round(26 * sc);

                x = primaryRect.Left + (primaryRect.Width - w) / 2;
                y = primaryWork.Top + (int)Math.Round(14f * sc);

                using (Bitmap bmp = new Bitmap(w, h, PixelFormat.Format32bppPArgb))
                {
                    using (Graphics g = Graphics.FromImage(bmp))
                    {
                        g.SmoothingMode = SmoothingMode.AntiAlias;
                        g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAliasGridFit;
                        g.Clear(Color.Transparent);
                        RectangleF body = new RectangleF(0.5f, 0.5f, w - 1f, h - 1f);
                        using (GraphicsPath path = Rounded(body, Math.Min(h / 2f, 12f * sc)))
                        {
                            using (SolidBrush bg = new SolidBrush(Color.FromArgb(240, 31, 30, 29))) g.FillPath(bg, path);
                            using (Pen edge = new Pen(Color.FromArgb(225, col), Math.Max(1f, 1.3f * sc))) g.DrawPath(edge, path);
                        }
                        StringFormat draw = new StringFormat(StringFormat.GenericTypographic);
                        draw.LineAlignment = StringAlignment.Center;
                        draw.Trimming = StringTrimming.EllipsisCharacter;
                        draw.FormatFlags |= StringFormatFlags.NoWrap;
                        using (SolidBrush fg = new SolidBrush(Color.FromArgb(250, 250, 249)))
                            g.DrawString(text, font, fg, new RectangleF(padX, 0, w - 2f * padX, h), draw);
                        // A 1px accent tick on the left edge: reads as "agent
                        // session" without needing an icon file.
                        using (SolidBrush dot = new SolidBrush(Color.FromArgb(235, colHi)))
                            g.FillEllipse(dot, 5f * sc, h / 2f - 2f * sc, 4f * sc, 4f * sc);
                    }
                    if (BlitToWindow(hwnd, bmp, x, y, true))
                    {
                        SetWindowPos(hwnd, new IntPtr(-1), 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
                    }
                }
            }
            builtFor = text + "|" + st;
        }

        public void Show(bool on)
        {
            if (hwnd == IntPtr.Zero) return;
            if (on == shown) return;
            ShowWindow(hwnd, on ? 8 : 0);
            shown = on;
        }

        public void Raise()
        {
            if (hwnd == IntPtr.Zero || !shown) return;
            SetWindowPos(hwnd, new IntPtr(-1), 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
        }

        public void Destroy()
        {
            if (hwnd != IntPtr.Zero) { DestroyWindow(hwnd); hwnd = IntPtr.Zero; }
        }
    }

    static GraphicsPath Rounded(RectangleF r, float radius)
    {
        GraphicsPath p = new GraphicsPath();
        float d = radius * 2f;
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }

    // ---- displays -------------------------------------------------------
    static List<RECT> Monitors(out List<float> scales)
    {
        List<RECT> list = new List<RECT>();
        List<float> sc = new List<float>();
        MonitorEnumProc cb = delegate (IntPtr mon, IntPtr hdc, ref RECT r, IntPtr data)
        {
            MONITORINFOEX info = new MONITORINFOEX();
            info.cbSize = Marshal.SizeOf(typeof(MONITORINFOEX));
            if (!GetMonitorInfoW(mon, ref info)) return true;
            uint dx = 96, dy = 96;
            try { if (GetDpiForMonitor(mon, 0, out dx, out dy) != 0) dx = 96; } catch { dx = 96; }
            list.Add(info.rcMonitor);
            sc.Add(dx / 96f);
            if ((info.dwFlags & 1) != 0) { primaryRect = info.rcMonitor; primaryWork = info.rcWork; primaryScale = dx / 96f; }
            return true;
        };
        EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, cb, IntPtr.Zero);
        GC.KeepAlive(cb);
        if (primaryRect.Width == 0 && list.Count > 0)
        {
            primaryRect = list[0]; primaryWork = list[0]; primaryScale = sc[0];
        }
        scales = sc;
        return list;
    }

    // ---- guard (physical Escape) ---------------------------------------
    static void StartGuard()
    {
        if (!guardEnabled) return;
        if (keyHook != IntPtr.Zero || hookThread != null) return;
        hookReady.Reset();
        hookThread = new Thread(GuardLoop);
        hookThread.IsBackground = true;
        hookThread.Name = "dsh-cc-hud-guard";
        hookThread.Start();
        hookReady.WaitOne(2000);
        Log("guard armed=" + (keyHook != IntPtr.Zero));
    }

    static void StopGuard()
    {
        try
        {
            if (hookThreadId != 0) PostThreadMessageW(hookThreadId, WM_QUIT, IntPtr.Zero, IntPtr.Zero);
            if (hookThread != null) { hookThread.Join(1200); hookThread = null; }
        }
        catch { }
        hookThreadId = 0;
        keyHook = IntPtr.Zero;
    }

    static void GuardLoop()
    {
        hookProc = GuardCallback;
        hookThreadId = GetCurrentThreadId();
        IntPtr mod = GetModuleHandleW(null);
        try { keyHook = SetWindowsHookExW(WH_KEYBOARD_LL, hookProc, mod, 0); }
        catch { keyHook = IntPtr.Zero; }
        hookReady.Set();
        if (keyHook == IntPtr.Zero) return;
        try
        {
            MSG m;
            while (GetMessageW(out m, IntPtr.Zero, 0, 0) > 0) { TranslateMessage(ref m); DispatchMessageW(ref m); }
        }
        catch { }
        try { if (keyHook != IntPtr.Zero) UnhookWindowsHookEx(keyHook); } catch { }
        keyHook = IntPtr.Zero;
    }

    // Physical Escape only: our own SendInput sets LLKHF_INJECTED, so agent
    // keystrokes can never trip this. The key is swallowed (return 1) because
    // otherwise DeepSeek Harness reads it as "stop generating".
    static IntPtr GuardCallback(int code, IntPtr w, IntPtr l)
    {
        if (code >= 0)
        {
            try
            {
                KBDLLHOOKSTRUCT d = (KBDLLHOOKSTRUCT)Marshal.PtrToStructure(l, typeof(KBDLLHOOKSTRUCT));
                uint msg = (uint)(int)w;
                if ((d.flags & LLKHF_INJECTED) == 0 && (msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN) && d.vkCode == VK_ESCAPE)
                {
                    IntPtr h = mainHwnd;
                    if (h != IntPtr.Zero) PostMessageW(h, MSG_ESCAPE, IntPtr.Zero, IntPtr.Zero);
                    return new IntPtr(1);      // swallow Escape
                }
            }
            catch { }
        }
        return CallNextHookEx(keyHook, code, w, l);
    }

    // ---- the takeover latch --------------------------------------------
    static string LatchPath(string key, string dir)
    {
        if (dir == null || dir.Trim().Length == 0) return "";
        return Path.Combine(dir, key + ".json");
    }

    static void WriteAtomic(string path, string text)
    {
        string tmp = path + ".tmp";
        File.WriteAllText(tmp, text, new UTF8Encoding(false));   // UTF-8, no BOM
        try
        {
            if (File.Exists(path)) File.Replace(tmp, path, null);
            else File.Move(tmp, path);
        }
        catch
        {
            try { if (File.Exists(path)) File.Delete(path); } catch { }
            File.Move(tmp, path);
        }
    }

    // Exactly five keys, same shape as act.ps1's Write-Interrupt so the plugin
    // (and a later `desktop_session resume`) can read both.
    static void WriteLatch(string reason)
    {
        string key, dir, cw;
        lock (gate) { key = sessionKey; dir = latchDir; cw = cwdText; }
        if (dir == null || dir.Trim().Length == 0)
        {
            lock (gate) { latchError = "latchdir not set"; }
            Log("latch not written: latchdir not set");
            return;
        }
        try
        {
            string path = LatchPath(key, dir);
            Directory.CreateDirectory(dir);
            StringBuilder sb = new StringBuilder();
            sb.Append("{\"reason\":\"").Append(JsonEsc(reason)).Append("\"");
            sb.Append(",\"session\":\"").Append(JsonEsc(key)).Append("\"");
            sb.Append(",\"at\":\"").Append(Iso()).Append("\"");
            sb.Append(",\"pid\":").Append(Process.GetCurrentProcess().Id.ToString(CultureInfo.InvariantCulture));
            sb.Append(",\"cwd\":\"").Append(JsonEsc(cw)).Append("\"}");
            WriteAtomic(path, sb.ToString());
            lock (gate) { latchError = ""; }
            Log("latch written " + path);
        }
        catch (Exception e)
        {
            lock (gate) { latchError = e.GetType().Name + ": " + e.Message; }
            Log("latch write failed: " + e.Message);
        }
    }

    // ---- apply the state to the screen ---------------------------------
    // `applied` makes the pipe reply mean "it is on screen": the pipe thread
    // posts the message and waits for the UI thread to finish rendering, so a
    // caller never has to guess how long the glow takes to appear.
    static readonly ManualResetEvent applied = new ManualResetEvent(true);

    static void Apply()
    {
        try { ApplyCore(); }
        finally { applied.Set(); }
    }

    static void ApplyCore()
    {
        string st, lb;
        lock (gate) { st = state; lb = EffectiveLabel(st); }

        if (st == "idle")
        {
            StopAnim();
            foreach (Glow g in glows) { g.Show(false); g.builtFor = ""; }
            pill.Show(false);
            pill.builtFor = "";
            SetGuard(false);
            return;
        }

        SetGuard(true);
        foreach (Glow g in glows)
        {
            if (g.builtFor != st) g.Build(st);
            g.Show(true);
            SetWindowAlpha(g.hwnd, 255);
            g.Raise();
        }
        if (pill.builtFor != (lb + "|" + st)) pill.Build(lb, st, primaryScale);
        pill.Show(true);
        pill.Raise();
        if (st == "working")
        {
            if (shownAt == DateTime.MinValue) shownAt = DateTime.UtcNow;
            StartAnim();
        }
        else
        {
            StopAnim();
            shownAt = DateTime.MinValue;
        }
    }

    static void EnsureHouseTimer()
    {
        if (mainHwnd != IntPtr.Zero) SetTimer(mainHwnd, (IntPtr)TIMER_HOUSE, (uint)HOUSE_MS, IntPtr.Zero);
    }

    static void StartAnim()
    {
        if (mainHwnd == IntPtr.Zero) return;
        SetTimer(mainHwnd, (IntPtr)TIMER_ANIM, (uint)ANIM_MS, IntPtr.Zero);
    }

    static void StopAnim()
    {
        if (mainHwnd == IntPtr.Zero) return;
        KillTimer(mainHwnd, (IntPtr)TIMER_ANIM);
    }

    // Breathing: only the whole-layer alpha changes, so nothing is repainted
    // (a 2560x1440 DIB memcpy per frame would be ~370 MB/s).
    static void AnimTick()
    {
        string st;
        lock (gate) { st = state; }
        if (st != "working") { StopAnim(); return; }
        double t = (DateTime.UtcNow - shownAt).TotalSeconds;
        double fadeIn = Math.Min(1.0, t / 0.35);
        double breath = 0.62 + 0.38 * (0.5 + 0.5 * Math.Sin(t * Math.PI * 2 / 2.6));
        int a = (int)Math.Round(255.0 * fadeIn * breath);
        if (a < 40) a = 40;
        if (a > 255) a = 255;
        byte alpha = (byte)a;
        foreach (Glow g in glows) SetWindowAlpha(g.hwnd, alpha);
    }

    static void HouseTick()
    {
        bool shown, expired;
        lock (gate) { shown = state != "idle"; expired = (DateTime.UtcNow - lastActive).TotalMilliseconds > idleExitMs; }
        if (expired)
        {
            Log("idle exit after " + idleExitMs + " ms");
            StopAnim();
            StopGuard();
            PostQuitMessage(0);
            return;
        }
        if (shown)
        {
            foreach (Glow g in glows) if (g.shown) g.Raise();
            pill.Raise();
        }
    }

    static void SetGuard(bool on)
    {
        if (!guardEnabled) return;
        if (on)
        {
            if (keyHook == IntPtr.Zero && hookThread == null) StartGuard();
        }
        else StopGuard();
    }

    // ---- Escape handling ------------------------------------------------
    // The hook, and the test command, both land here: pause + latch. The latch
    // file is written here (not in the hook callback) so no file I/O runs inside
    // the low-level hook - a slow write there would get the hook removed.
    static void OnEscape()
    {
        lock (gate) { state = "paused"; lastActive = DateTime.UtcNow; }
        WriteLatch("physical_escape");
        Apply();
    }

    // ---- protocol -------------------------------------------------------
    static string Status()
    {
        string st, lb, key, dir, err;
        lock (gate)
        {
            st = state; lb = EffectiveLabel(st); key = sessionKey;
            dir = latchDir; err = latchError;
        }
        // off        = deliberately not armed (no guard wanted, or nothing to guard)
        // unavailable= it should be armed but SetWindowsHookEx failed
        // armed      = the Escape hook is live
        string guard;
        bool shouldGuard = guardEnabled && st != "idle";
        if (!shouldGuard) guard = "off";
        else guard = keyHook != IntPtr.Zero ? "armed" : "unavailable";
        string path = LatchPath(key, dir);
        string latch = "none";
        try { if (path.Length > 0 && File.Exists(path)) latch = path; } catch { }
        StringBuilder sb = new StringBuilder();
        sb.Append("ok ").Append(st).Append(' ').Append(lb);
        sb.Append(" | guard=").Append(guard);
        sb.Append(" | session=").Append(key);
        sb.Append(" | latch=").Append(latch);
        if (err != null && err.Length > 0) sb.Append(" | latch_error=").Append(err.Replace("\r", " ").Replace("\n", " "));
        return sb.ToString();
    }

    static string SanitizeKey(string raw)
    {
        string s = raw == null ? "" : raw.Trim();
        s = unsafeKey.Replace(s, "_");
        if (s.Trim().Length == 0) return "default";
        return s;
    }

    static string Handle(string line)
    {
        line = (line == null ? "" : line).Trim();
        if (line.Length == 0) return "err empty";
        string cmd = line, rest = "";
        int sp = line.IndexOf(' ');
        if (sp > 0) { cmd = line.Substring(0, sp); rest = line.Substring(sp + 1).Trim(); }
        cmd = cmd.ToLowerInvariant();

        // Every command except `status` counts as activity, so polling can
        // never keep the overlay alive forever.
        if (cmd != "status") { lock (gate) { lastActive = DateTime.UtcNow; } }

        switch (cmd)
        {
            case "status": return Status();

            case "state":
                {
                    string v = rest.ToLowerInvariant();
                    if (v != "working" && v != "paused" && v != "idle" && v != "error")
                        return "err bad state " + (rest.Length > 0 ? rest : "(none)");
                    lock (gate) { state = v; shownAt = DateTime.UtcNow; }
                    PostAndWait(MSG_APPLY);
                    return "ok state " + v;
                }

            case "paused":
                lock (gate) { state = "paused"; }
                PostAndWait(MSG_APPLY);
                return "ok paused";

            case "resumed":
                // Never deletes the latch: clearing it belongs to the plugin /
                // `desktop_session resume`.
                lock (gate) { state = "working"; shownAt = DateTime.UtcNow; }
                PostAndWait(MSG_APPLY);
                return "ok resumed";

            case "label":
                lock (gate) { labelText = rest; }
                PostAndWait(MSG_APPLY);
                return rest.Length > 0 ? "ok label " + rest : "ok label";

            case "hide":
                lock (gate) { state = "idle"; }
                PostAndWait(MSG_APPLY);
                return "ok hide";

            case "session":
                {
                    string key = SanitizeKey(rest);
                    lock (gate) { sessionKey = key; }
                    return "ok session " + key;
                }

            case "latchdir":
                {
                    string p = rest;
                    if (p.Length >= 2 && p[0] == '"' && p[p.Length - 1] == '"') p = p.Substring(1, p.Length - 2);
                    if (p.Length == 0) return "err bad latchdir (none)";
                    try { p = Path.GetFullPath(p); }
                    catch { return "err bad latchdir " + rest; }
                    lock (gate) { latchDir = p; latchError = ""; }
                    return "ok latchdir " + p;
                }

            case "quit":
                lock (gate) { running = false; }
                Post(MSG_EXIT);
                return "ok quit";

            case "__test":
                if (testEscape && rest.ToLowerInvariant() == "escape")
                {
                    PostAndWait(MSG_ESCAPE);
                    return "ok test escape";
                }
                return "err unknown __test";

            default: return "err unknown " + cmd;
        }
    }

    static void Post(uint msg)
    {
        IntPtr h = mainHwnd;
        if (h != IntPtr.Zero) PostMessageW(h, msg, IntPtr.Zero, IntPtr.Zero);
    }

    // Post a state change and wait until the UI thread has rendered it, so the
    // protocol reply is not a promise about the future.
    static void PostAndWait(uint msg)
    {
        IntPtr h = mainHwnd;
        if (h == IntPtr.Zero) return;
        applied.Reset();
        PostMessageW(h, msg, IntPtr.Zero, IntPtr.Zero);
        applied.WaitOne(5000);
    }

    // ---- pipe server ----------------------------------------------------
    // The pipe is a REQUEST/RESPONSE channel: one line in, one line out, then
    // the client closes. Two things matter here:
    //   * the pipe name must never disappear between calls. Creating the server
    //     per connection (the vcursor template) unregisters the name for a
    //     moment after every reply; a client connecting inside that window gets
    //     ENOENT, and lib/engine.mjs reads ENOENT as "no host", spawns a
    //     redundant host and retries. So the NEXT instance is created while the
    //     current one is still being served (maxInstances 2), giving a
    //     zero-gap handoff.
    //   * a broken instance must not kill the channel: every failure recreates
    //     it instead of leaving the pipe loop for good.
    static bool ServeOne(NamedPipeServerStream srv)
    {
        StreamReader rd = new StreamReader(srv, new UTF8Encoding(false), false, 4096, true);
        StreamWriter wr = new StreamWriter(srv, new UTF8Encoding(false), 4096, true);
        bool sawQuit = false;
        try
        {
            wr.NewLine = "\n";
            wr.AutoFlush = true;
            string line;
            while ((line = rd.ReadLine()) != null)
            {
                line = line.TrimStart('\uFEFF');           // tolerate a BOM
                if (line.Trim().Length == 0) continue;
                string reply = Handle(line);
                wr.WriteLine(reply);
                string word = line.Trim();
                int sp = word.IndexOf(' ');
                if (sp > 0) word = word.Substring(0, sp);
                if (string.Equals(word, "quit", StringComparison.OrdinalIgnoreCase)) { sawQuit = true; break; }
            }
        }
        catch { }
        finally
        {
            try { wr.Flush(); } catch { }
            try { wr.Dispose(); } catch { }
            try { rd.Dispose(); } catch { }
        }
        return sawQuit;
    }

    static NamedPipeServerStream NewPipe()
    {
        return new NamedPipeServerStream(pipeName, PipeDirection.InOut, 2,
            PipeTransmissionMode.Byte, PipeOptions.None);
    }

    static void PipeLoop()
    {
        while (true)
        {
            bool alive;
            lock (gate) { alive = running; }
            if (!alive) break;
            NamedPipeServerStream cur = null;
            bool stop = false;
            try
            {
                cur = NewPipe();
                while (true)
                {
                    lock (gate) { alive = running; }
                    if (!alive) { stop = true; break; }
                    cur.WaitForConnection();
                    // Pre-create the next instance BEFORE serving, so the name
                    // stays registered for the whole handoff.
                    NamedPipeServerStream next = null;
                    try { next = NewPipe(); }
                    catch { next = null; }
                    bool sawQuit = ServeOne(cur);
                    try { cur.Dispose(); } catch { }
                    cur = next;
                    if (sawQuit) { stop = true; break; }
                    if (cur == null) cur = NewPipe();
                }
            }
            catch
            {
                Thread.Sleep(80);      // recreate: a broken instance must not end the channel
            }
            finally
            {
                try { if (cur != null) cur.Dispose(); } catch { }
            }
            if (stop) break;
        }
        Log("pipe loop ended");
    }

    // ---- window proc ----------------------------------------------------
    static IntPtr Proc(IntPtr h, uint msg, IntPtr w, IntPtr l)
    {
        if (msg == MSG_APPLY) { Apply(); return IntPtr.Zero; }
        if (msg == MSG_ESCAPE) { OnEscape(); return IntPtr.Zero; }
        if (msg == MSG_EXIT) { PostQuitMessage(0); return IntPtr.Zero; }
        if (msg == WM_TIMER)
        {
            int id = w.ToInt32();
            if (id == TIMER_ANIM) AnimTick();
            else if (id == TIMER_HOUSE) HouseTick();
            return IntPtr.Zero;
        }
        if (msg == WM_DESTROY) { PostQuitMessage(0); return IntPtr.Zero; }
        return DefWindowProcW(h, msg, w, l);
    }

    // ---- entry point ----------------------------------------------------
    public static int Run(string pipe, int idleMs, bool guard, bool testEsc, bool exclude, string cwdArg, string log)
    {
        // MUST come before the first window call: a DPI-unaware host asks for
        // (297,297) and paints at (371,371) on a 125% display.
        try { if (!SetProcessDpiAwarenessContext(new IntPtr(-4))) SetProcessDpiAwareness(2); }
        catch { try { SetProcessDPIAware(); } catch { } }

        pipeName = pipe;
        idleExitMs = idleMs;
        guardEnabled = guard;
        testEscape = testEsc;
        captureExcluded = exclude;
        cwdText = cwdArg;
        logPath = log;

        Log("run start pipe=" + pipe + " idle=" + idleMs + " guard=" + guard + " test=" + testEsc + " excludeFromCapture=" + exclude);

        IntPtr inst = GetModuleHandleW(null);
        procRef = Proc;                 // root the delegate: the GC must not take it

        WNDCLASSEX wc = new WNDCLASSEX();
        wc.cbSize = Marshal.SizeOf(typeof(WNDCLASSEX));
        wc.lpfnWndProc = procRef;
        wc.hInstance = inst;
        wc.lpszClassName = CLS_GLOW;
        if (RegisterClassExW(ref wc) == 0)
        {
            Log("RegisterClassExW(glow) failed " + Marshal.GetLastWin32Error());
            return 3;
        }
        WNDCLASSEX wc2 = new WNDCLASSEX();
        wc2.cbSize = Marshal.SizeOf(typeof(WNDCLASSEX));
        wc2.lpfnWndProc = procRef;
        wc2.hInstance = inst;
        wc2.lpszClassName = CLS_PILL;
        if (RegisterClassExW(ref wc2) == 0)
        {
            Log("RegisterClassExW(pill) failed " + Marshal.GetLastWin32Error());
            return 3;
        }

        List<float> scales;
        List<RECT> rects = Monitors(out scales);
        if (rects.Count == 0)
        {
            Log("no displays");
            return 4;
        }
        for (int i = 0; i < rects.Count; i++)
        {
            Glow g = new Glow();
            g.rect = rects[i];
            g.scale = scales[i];
            if (!g.Create(inst, CLS_GLOW))
            {
                Log("CreateWindowExW(glow) failed " + Marshal.GetLastWin32Error());
                return 4;
            }
            glows.Add(g);
            if (i == 0) mainHwnd = g.hwnd;
        }
        if (!pill.Create(inst, CLS_PILL)) { Log("CreateWindowExW(pill) failed"); return 4; }

        EnsureHouseTimer();
        Apply();                        // starts hidden: glow is opt-in per state

        Thread tp = new Thread(PipeLoop);
        tp.IsBackground = true;
        tp.Name = "dsh-cc-hud-pipe";
        tp.Start();

        MSG msg;
        while (true)
        {
            int r = GetMessageW(out msg, IntPtr.Zero, 0, 0);
            if (r == 0 || r == -1) break;
            TranslateMessage(ref msg);
            DispatchMessageW(ref msg);
        }

        Log("run exit");
        StopAnim();
        StopGuard();
        if (mainHwnd != IntPtr.Zero) { KillTimer(mainHwnd, (IntPtr)TIMER_ANIM); KillTimer(mainHwnd, (IntPtr)TIMER_HOUSE); }
        foreach (Glow g in glows) g.Destroy();
        glows.Clear();
        pill.Destroy();
        mainHwnd = IntPtr.Zero;
        return 0;
    }
}
'@
}

$exitCode = 0
try {
  $exitCode = [DshCcHud]::Run($pipeName, $IdleExitMs, (-not $NoGuard), [bool]$TestEscape,
    (-not $ExposeToCapture), (Get-Location).Path, $LogPath)
} finally {
  if ($mutex) { try { $mutex.ReleaseMutex() } catch { }; $mutex.Dispose() }
}
exit $exitCode
