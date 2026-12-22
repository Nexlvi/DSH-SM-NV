<#
  input.ps1 - mouse / keyboard actuation for the DSH computer-vision loop.

  Part of the `computer-vision-control` skill. This is the "hands" half of the
  loop: capture.ps1 sees, this script acts. Every action prints a JSON result so
  the model can confirm what was sent before capturing the next frame.

  Requires FullLanguage PowerShell and an interactive desktop session.

  Exit 0 on success. Non-zero on failure.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [ValidateSet('click', 'move', 'drag', 'text', 'key', 'scroll', 'activate', 'cursor',
               'setvalue', 'gettext', 'focus')]
  [string]$Action,

  # click/move/drag: virtual-desktop coordinates
  [int]$X = 0,
  [int]$Y = 0,
  [int]$X2 = 0,
  [int]$Y2 = 0,

  # element id from inspect.ps1 (path form "0", "2.1", "2.1.3"). Acts on the
  # element itself - no coordinates needed, nothing moves on screen.
  [string]$ElementId,

  # click by visible name instead of an id: "淇濆瓨", "鎸夐挳:纭畾". Searches the
  # accessible names inside -Hwnd (exact match first, then substring).
  [string]$ElementName,

  # setvalue: the new value for that element (ValuePattern / RangeValuePattern)
  [string]$Value,

  # click: left | right | middle
  [ValidateSet('left', 'right', 'middle')]
  [string]$Button = 'left',
  [int]$Count = 1,

  # text: the literal string to type
  [string]$Text,

  # text: unicode (SendInput per char, layout-independent) | paste (clipboard, fast for long text)
  #                        | auto (paste when the text is long, unicode otherwise)
  [ValidateSet('unicode', 'paste', 'auto')]
  [string]$Method = 'auto',

  # key: a named key, e.g. ENTER, TAB, ESC, F5, UP, LEFT, PAGEUP, DELETE, WIN, CTRL
  [string]$Key,
  # key: comma-separated modifiers held down around -Key, e.g. "CTRL,SHIFT"
  [string]$Modifiers = '',

  # scroll: positive = up, negative = down. One notch = 120 units.
  [int]$Amount = 0,

  # activate: window title match (substring or wildcard) or exact handle
  [string]$Title,
  [string]$Handle,

  # activate: also put keyboard focus on the first input child (Edit / RichEdit /
  # NotepadTextBox ...). Needed for WinUI/WPF apps where the top-level window can be
  # foreground while the text control still has no caret.
  [switch]$FocusChild,

  # HOW the pointer actions are delivered:
  #   auto     (default) UI Automation -> window messages -> FAIL. Never moves the
  #            physical cursor and never steals focus.
  #   uia      force the UI Automation pattern path
  #   post     force window-message injection (PostMessage)
  #   physical the old SendInput/SetCursorPos path - this DOES move the user's mouse
  [ValidateSet('auto', 'uia', 'post', 'physical')]
  [string]$Mode = 'auto',

  # explicit target window for the non-physical paths (default: the window under x,y)
  [string]$Hwnd,

  # allow auto mode to fall back to physical injection when both background paths
  # fail. Off by default: "it silently grabbed my mouse" is the failure we removed.
  [switch]$AllowPhysical,

  # do not draw the synthetic pointer
  [switch]$NoVirtualCursor,

  # sleep after the action, so the UI can settle before the next capture
  [int]$SettleMs = 120,

  # COORDINATE PROVENANCE (Codex CUA's screenshotId semantics, adapted).
  # Every capture.ps1 run mints a capture_id and records the observation
  # (region + image size + real scale) in one well-known file. Pass that id here
  # and the coordinate action is REFUSED, before any injection, when:
  #   - no capture is on record,
  #   - the id is not the LATEST capture (you are clicking on a stale frame), or
  #   - the point falls outside the captured region (your mapping is wrong).
  # Omit it to keep the old behaviour (no validation).
  [string]$CaptureId,

  # where the observation file lives (default: <project>\runtime\_last-observation.json)
  [string]$ObservationFile
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

# --- UTF-8 output guard -----------------------------------------------------
# Must be set before any output. Without it this process emits cp936 bytes for
# non-ASCII text when launched with a hidden console (as the MCP server does), and
# the JSON consumer decodes them as UTF-8, producing mojibake in window titles.
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)


function Fail([string]$Message) {
  # Machine-readable failure on stdout as well: act.ps1 calls this script
  # IN-PROCESS, where [Console]::Error bypasses PowerShell's 2>&1 capture, so a
  # stderr-only message reached the caller as "error":"" - the reason was lost
  # exactly when it mattered.
  [Console]::Error.WriteLine("input.ps1: $Message")
  if ($Message) {
    $payload = [ordered]@{ ok = $false; script = 'input.ps1'; error = $Message }
    if ($Action) { $payload.action = $Action }
    # Write-Output (not [Console]::Out): in-process callers like act.ps1 capture
    # the PowerShell success stream, and [Console] out bypasses it.
    Write-Output ($payload | ConvertTo-Json -Compress)
  }
  exit 2
}

# --- native interop ---------------------------------------------------------
if (-not ('DshCvcInput' -as [type])) {
  Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class DshCvcInput {
  [StructLayout(LayoutKind.Sequential)]
  public struct RECT { public int Left, Top, Right, Bottom; }

  [StructLayout(LayoutKind.Sequential)]
  public struct POINT { public int X, Y; }

  public const int INPUT_MOUSE = 0;
  public const int INPUT_KEYBOARD = 1;

  public const uint KEYEVENTF_EXTENDEDKEY = 0x0001;
  public const uint KEYEVENTF_KEYUP = 0x0002;
  public const uint KEYEVENTF_UNICODE = 0x0004;
  public const uint KEYEVENTF_SCANCODE = 0x0008;

  public const uint MOUSEEVENTF_MOVE = 0x0001;
  public const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
  public const uint MOUSEEVENTF_LEFTUP = 0x0004;
  public const uint MOUSEEVENTF_RIGHTDOWN = 0x0008;
  public const uint MOUSEEVENTF_RIGHTUP = 0x0010;
  public const uint MOUSEEVENTF_MIDDLEDOWN = 0x0020;
  public const uint MOUSEEVENTF_MIDDLEUP = 0x0040;
  public const uint MOUSEEVENTF_WHEEL = 0x0800;
  public const uint MOUSEEVENTF_ABSOLUTE = 0x8000;

  public const int SM_XVIRTUALSCREEN = 76;
  public const int SM_YVIRTUALSCREEN = 77;
  public const int SM_CXVIRTUALSCREEN = 78;
  public const int SM_CYVIRTUALSCREEN = 79;

  [StructLayout(LayoutKind.Sequential)]
  public struct MOUSEINPUT { public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }

  [StructLayout(LayoutKind.Sequential)]
  public struct KEYBDINPUT { public ushort wVk; public ushort wScan; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }

  [StructLayout(LayoutKind.Explicit)]
  public struct InputUnion {
    [FieldOffset(0)] public MOUSEINPUT mi;
    [FieldOffset(0)] public KEYBDINPUT ki;
  }

  [StructLayout(LayoutKind.Sequential)]
  public struct INPUT { public int type; public InputUnion u; }

  [DllImport("user32.dll", SetLastError = true)]
  public static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT p);
  [DllImport("user32.dll")] public static extern int GetSystemMetrics(int index);

  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT r);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr hWnd, System.Text.StringBuilder s, int max);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextLengthW(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr p);
  public delegate bool EnumProc(IntPtr hWnd, IntPtr p);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr hWnd, uint flags);

  // Foreground acquisition. WHY THIS IS THE CRITICAL PIECE: SendInput events are
  // delivered to the FOREGROUND window's input queue. If the target is not the
  // foreground window, every key and click silently goes somewhere else while
  // SendInput still reports success. Measured on this machine:
  //   plain SetForegroundWindow                  -> refused (returns false)
  //   SW_MINIMIZE + SW_RESTORE + SetForegroundWindow -> works
  //   AttachThreadInput to the foreground thread -> works
  // So try plain first (cheapest, no flicker), then the two fallbacks, and let the
  // caller VERIFY by reading back GetForegroundWindow rather than trusting a code.
  [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
  [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern IntPtr SetFocus(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr parent, EnumProc cb, IntPtr p);

  public static bool IsForeground(IntPtr hWnd) { return GetForegroundWindow() == hWnd; }

  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr hWnd, System.Text.StringBuilder s, int max);

  // 1 = plain, 2 = minimize/restore, 3 = attach-to-foreground-thread, 0 = failed
  public static int ForceForeground(IntPtr hWnd) {
    if (SetForegroundWindow(hWnd) && IsForeground(hWnd)) return 1;

    // Fallback A: a minimize/restore cycle makes Windows treat the process as
    // having user-initiated activation.
    ShowWindow(hWnd, 6);   // SW_MINIMIZE
    System.Threading.Thread.Sleep(180);
    ShowWindow(hWnd, 9);   // SW_RESTORE
    System.Threading.Thread.Sleep(220);
    if (SetForegroundWindow(hWnd) && IsForeground(hWnd)) return 2;

    // Fallback B: attach our input queue to the CURRENT foreground thread, which
    // makes SetForegroundWindow legal.
    uint pidFg = 0;
    IntPtr fg = GetForegroundWindow();
    uint tidFg = 0;
    if (fg != IntPtr.Zero) tidFg = GetWindowThreadProcessId(fg, out pidFg);
    uint thisTid = GetCurrentThreadId();
    bool attached = false;
    try {
      if (tidFg != 0 && tidFg != thisTid) attached = AttachThreadInput(thisTid, tidFg, true);
      BringWindowToTop(hWnd);
      SetFocus(hWnd);
      if (SetForegroundWindow(hWnd) && IsForeground(hWnd)) return 3;
    } finally {
      if (attached) AttachThreadInput(thisTid, tidFg, false);
    }
    return 0;
  }

  // Put keyboard focus on the input control itself. For WinUI/WPF targets the
  // top-level window can be foreground while the text control still has no caret.
  public static IntPtr FocusInputChild(IntPtr hWnd) {
    IntPtr found = IntPtr.Zero;
    EnumChildWindows(hWnd, delegate(IntPtr h, IntPtr p) {
      if (found != IntPtr.Zero) return true;
      string c = ClassOf(h);
      if (c == "RichEditD2DPT" || c == "Edit" || c == "RichEdit20W" || c == "RichEdit50W" ||
          c == "NotepadTextBox" || c == "Scintilla" || c == "TextBox") {
        found = h; return false;
      }
      return true;
    }, IntPtr.Zero);
    if (found != IntPtr.Zero) SetFocus(found);
    return found;
  }

  public static string ClassOf(IntPtr h) {
    System.Text.StringBuilder sb = new System.Text.StringBuilder(256);
    GetClassNameW(h, sb, 256);
    return sb.ToString();
  }

  [DllImport("shcore.dll")] public static extern int SetProcessDpiAwareness(int value);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();

  // ---- background (non-pointer-stealing) injection ---------------------
  [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(POINT p);
  [DllImport("user32.dll")] public static extern bool ScreenToClient(IntPtr hWnd, ref POINT p);
  [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr hWnd, ref POINT p);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)]
  public static extern bool PostMessageW(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)]
  public static extern IntPtr SendMessageW(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
  [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "SendMessageW")]
  public static extern IntPtr SendMessageTextW(IntPtr hWnd, uint msg, IntPtr wParam, string lParam);
  [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "PostMessageW")]
  public static extern bool PostMessageTextW(IntPtr hWnd, uint msg, IntPtr wParam, string lParam);
  [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);

  public static int LoHi(int lo, int hi) { return (int)((uint)(hi << 16) | ((uint)lo & 0xFFFF)); }

  public static int InputSize { get { return Marshal.SizeOf(typeof(INPUT)); } }

  public static void Mouse(uint flags, int dx, int dy, uint data) {
    INPUT[] a = new INPUT[1];
    a[0].type = INPUT_MOUSE;
    a[0].u.mi.dx = dx; a[0].u.mi.dy = dy;
    a[0].u.mi.mouseData = data; a[0].u.mi.dwFlags = flags;
    a[0].u.mi.time = 0; a[0].u.mi.dwExtraInfo = IntPtr.Zero;
    uint sent = SendInput(1, a, InputSize);
    if (sent != 1) throw new Exception("SendInput(mouse) sent " + sent + "/1, Win32Error=" + Marshal.GetLastWin32Error());
  }

  public static void Key(ushort vk, ushort scan, uint flags) {
    INPUT[] a = new INPUT[1];
    a[0].type = INPUT_KEYBOARD;
    a[0].u.ki.wVk = vk; a[0].u.ki.wScan = scan;
    a[0].u.ki.dwFlags = flags;
    a[0].u.ki.time = 0; a[0].u.ki.dwExtraInfo = IntPtr.Zero;
    uint sent = SendInput(1, a, InputSize);
    if (sent != 1) throw new Exception("SendInput(key) sent " + sent + "/1, Win32Error=" + Marshal.GetLastWin32Error());
  }

  public static void UnicodeChar(char c) {
    Key(0, (ushort)c, KEYEVENTF_UNICODE);
    Key(0, (ushort)c, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP);
  }

  /// Move the pointer to an absolute position in virtual-desktop pixels.
  ///
  /// WHY SetCursorPos AND NOT SendInput: the classic recipe normalizes the target
  /// into 0..65535 and sends MOUSEEVENTF_ABSOLUTE, but on this machine that
  /// normalization is applied against the wrong denominator, so x compresses.
  /// Measured 2026-10-13 on a two-monitor desktop (DISPLAY1 2048x1152 primary +
  /// DISPLAY2 1920x1080 at x=2560, virtual desktop 4480x1440):
  ///
  ///   requested x   SendInput normalized   actual cursor
  ///       1000            14632                571
  ///       3000            43895               1714
  ///       4479            65535               2559   <- the second monitor was
  ///                                                     UNREACHABLE
  ///
  /// That is a uniform 0.571 factor, i.e. 4480 * 0.571 = 2559: the value was being
  /// scaled as if the desktop were 2560 wide. SetCursorPos takes real pixels and
  /// reproduced every target exactly (0, 1000, 3000, 4479 all OK), so use it.
  public static void MoveTo(int x, int y) {
    if (!SetCursorPos(x, y)) {
      throw new Exception("SetCursorPos(" + x + "," + y + ") failed, Win32Error=" + Marshal.GetLastWin32Error());
    }
  }

  /// Kept for callers that explicitly want the normalized SendInput path; it is
  /// known to be wrong on multi-monitor/scaled desktops (see MoveTo above).
  public static void MoveToNormalized(int x, int y) {
    int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
    int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
    int vw = GetSystemMetrics(SM_CXVIRTUALSCREEN);
    int vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);
    if (vw <= 1) vw = 2;
    if (vh <= 1) vh = 2;
    long nx = (long)((x - vx) * 65535.0 / (vw - 1) + 0.5);
    long ny = (long)((y - vy) * 65535.0 / (vh - 1) + 0.5);
    if (nx < 0) nx = 0; if (nx > 65535) nx = 65535;
    if (ny < 0) ny = 0; if (ny > 65535) ny = 65535;
    Mouse(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE, (int)nx, (int)ny, 0);
  }
}

// MSAA (IAccessible) bridge. Measured on this machine: a WinForms button reports
// ZERO UIA patterns (GetCurrentPattern -> "Unsupported Pattern." for every id,
// and AutomationPattern.LookupById(10018) returns null because .NET's
// UIAutomationClient here has no LegacyIAccessiblePattern type). The same button
// answers accDoDefaultAction immediately - this is the layer pywinauto calls
// "LegacyIAccessible fallback", and it is what makes background clicks work on
// WinForms, Delphi, VB6 and other legacy providers.
public static class DshCvcMsaa {
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }

  [DllImport("oleacc.dll")]
  public static extern int AccessibleObjectFromWindow(IntPtr hwnd, uint dwId, ref Guid riid,
      [MarshalAs(UnmanagedType.Interface)] out object ppvObject);
  [DllImport("oleacc.dll")]
  public static extern int AccessibleObjectFromPoint(POINT pt,
      [MarshalAs(UnmanagedType.Interface)] out object ppvObject, out IntPtr pChild);

  static readonly Guid IID_IAccessible = new Guid("618736E0-3C3D-11CF-810C-00AA00389B71");

  public static object FromWindow(IntPtr hwnd) {
    object o; Guid g = IID_IAccessible;
    int hr = AccessibleObjectFromWindow(hwnd, 0xFFFFFFFC /* OBJID_CLIENT */, ref g, out o);
    if (hr != 0) throw new COMException("AccessibleObjectFromWindow hr=0x" + hr.ToString("X8"), hr);
    return o;
  }
  public static object FromPoint(int x, int y, out IntPtr child) {
    POINT p; p.X = x; p.Y = y; object o;
    int hr = AccessibleObjectFromPoint(p, out o, out child);
    if (hr != 0) throw new COMException("AccessibleObjectFromPoint hr=0x" + hr.ToString("X8"), hr);
    return o;
  }
}
'@
}

# DPI awareness must match capture.ps1, or coordinate mapping drifts on scaled displays.
$dpiAware = 'unknown'
try { if ([DshCvcInput]::SetProcessDpiAwareness(2) -eq 0) { $dpiAware = 'per-monitor-v2' } } catch { }
if ($dpiAware -eq 'unknown') { try { if ([DshCvcInput]::SetProcessDPIAware()) { $dpiAware = 'system' } } catch { } }

function Get-WindowTitle([IntPtr]$H) {
  $len = [DshCvcInput]::GetWindowTextLengthW($H)
  if ($len -le 0) { return '' }
  $sb = New-Object System.Text.StringBuilder ($len + 1)
  [void][DshCvcInput]::GetWindowTextW($H, $sb, $sb.Capacity)
  return $sb.ToString()
}

function Get-TopLevelWindows {
  $list = New-Object System.Collections.ArrayList
  $cb = [DshCvcInput+EnumProc] {
    param([IntPtr]$h, [IntPtr]$p)
    $t = Get-WindowTitle $h
    if ($t -ne '') {
      $ownerPid = 0
      [void][DshCvcInput]::GetWindowThreadProcessId($h, [ref]$ownerPid)
      [void]$list.Add([pscustomobject]@{ handle = $h; title = $t; pid = $ownerPid })
    }
    return $true
  }
  [void][DshCvcInput]::EnumWindows($cb, [IntPtr]::Zero)
  return $list
}

function Get-ButtonFlags([string]$Which) {
  switch ($Which) {
    'left' { return @{ down = [DshCvcInput]::MOUSEEVENTF_LEFTDOWN; up = [DshCvcInput]::MOUSEEVENTF_LEFTUP } }
    'right' { return @{ down = [DshCvcInput]::MOUSEEVENTF_RIGHTDOWN; up = [DshCvcInput]::MOUSEEVENTF_RIGHTUP } }
    'middle' { return @{ down = [DshCvcInput]::MOUSEEVENTF_MIDDLEDOWN; up = [DshCvcInput]::MOUSEEVENTF_MIDDLEUP } }
    default { Fail "unsupported button '$Which'" }
  }
}

# ===========================================================================
# synthetic pointer + background injection
# ===========================================================================
# The physical cursor belongs to the user. Everything below injects without
# touching it:
#   - vcursor host: draws OUR pointer sprite (see vcursor.ps1)
#   - UI Automation: invoke/toggle/select the element under the point
#   - PostMessage:   deliver mouse messages to the window under the point
# "physical" mode still exists, but it is an explicit opt-in now.

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$vcursorScript = Join-Path $scriptDir 'vcursor.ps1'
$pipe = 'dsh-cvc-vcursor'
$script:vcReady = $false
$script:uiaReady = $false

function Write-Dbg([string]$m) {
  if ($env:DSH_CVC_DEBUG -ne '1') { return }
  [Console]::Error.WriteLine("dbg: $m")
  try {
    $lf = Join-Path $env:TEMP 'dsh-cvc-input-debug.log'
    Add-Content -LiteralPath $lf -Value ((Get-Date).ToString('HH:mm:ss.fff') + ' ' + $m)
  } catch { }
}

function Send-Vcursor([string]$Line) {
  $c = New-Object System.IO.Pipes.NamedPipeClientStream('.', $pipe, [System.IO.Pipes.PipeDirection]::InOut)
  try {
    $c.Connect(400)
    $sw = New-Object System.IO.StreamWriter($c, (New-Object System.Text.UTF8Encoding($false)))
    $sw.NewLine = "`n"; $sw.AutoFlush = $true
    $sr = New-Object System.IO.StreamReader($c, [System.Text.Encoding]::UTF8)
    $sw.WriteLine($Line)
    return $sr.ReadLine()
  } finally { $c.Dispose() }
}

function Ensure-Vcursor([int]$x, [int]$y) {
  if ($NoVirtualCursor) { return $false }
  if ($script:vcReady) { return $true }
  try { $r = Send-Vcursor 'status'; if ($r -like 'ok*') { $script:vcReady = $true; return $true } } catch { }
  if (-not (Test-Path -LiteralPath $vcursorScript)) { return $false }
  Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList @(
    '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $vcursorScript,
    '-Action', 'start', '-X', "$x", '-Y', "$y") | Out-Null
  for ($i = 0; $i -lt 25; $i++) {
    Start-Sleep -Milliseconds 120
    try { $r = Send-Vcursor 'status'; if ($r -like 'ok*') { $script:vcReady = $true; return $true } } catch { }
  }
  return $false
}

function Move-VirtualPointer([int]$x, [int]$y, [switch]$Press) {
  if ($NoVirtualCursor) { return $false }
  try {
    if (-not (Ensure-Vcursor $x $y)) { return $false }
    [void](Send-Vcursor "jump $x $y")
    if ($Press) { [void](Send-Vcursor 'press') }
    return $true
  } catch { return $false }
}

# --- coordinate provenance (adapted from Codex CUA's screenshotId) ----------
function Get-ObservationPath {
  if ($ObservationFile) { return [System.IO.Path]::GetFullPath($ObservationFile) }
  return [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..\runtime\_last-observation.json'))
}

function Read-Observation {
  $p = Get-ObservationPath
  if (-not (Test-Path -LiteralPath $p)) { return $null }
  try { return (Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

# Refuses BEFORE injection. A coordinate that cannot be traced to the newest
# observation is the same defect class as the measured 2.402->2.857 scale
# accident: a number reached the injector without anyone proving where it came
# from. Returning provenance also makes the mapping visible in every result.
function Assert-CoordinateProvenance([int]$px, [int]$py, [switch]$WithSecond, [int]$px2 = 0, [int]$py2 = 0) {
  if ([string]::IsNullOrEmpty($CaptureId)) { return $null }
  $obs = Read-Observation
  if (-not $obs) {
    Fail ("-CaptureId '$CaptureId' was given but there is no capture on record at $(Get-ObservationPath). Take a screenshot first (capture tool / capture.ps1), then cite its capture_id")
  }
  # StrictMode 2.0 throws on a missing property, so every field is probed.
  $latest = ''
  if ($obs.PSObject.Properties['capture_id']) { $latest = [string]$obs.capture_id }
  if ([string]::IsNullOrEmpty($latest)) {
    Fail ("the observation file at $(Get-ObservationPath) has no capture_id (written by an older capture.ps1). Re-capture with the current scripts")
  }
  if ($latest -ne $CaptureId) {
    $ageText = ''
    try {
      if ($obs.PSObject.Properties['at']) {
        $ms = [int](([DateTimeOffset]::Now - [DateTimeOffset]::Parse([string]$obs.at)).TotalMilliseconds)
        $ageText = ", taken ${ms} ms ago"
      }
    } catch { }
    Fail ("-CaptureId '$CaptureId' is not the latest observation (latest is '$latest'$ageText). Coordinates derived from an older frame are exactly how a click lands on the wrong element - re-capture and use the fresh id")
  }
  $cm = $null
  if ($obs.PSObject.Properties['coordinate_mapping']) { $cm = $obs.coordinate_mapping }
  $sx = $null; $sy = $null
  if ($cm) { $sx = $cm.scale_x; $sy = $cm.scale_y }
  $r = $null
  if ($obs.PSObject.Properties['captured_rect']) { $r = $obs.captured_rect }
  if ($null -ne $r) {
    $left = [int]$r.left; $top = [int]$r.top
    $right = $left + [int]$r.width; $bottom = $top + [int]$r.height
    $points = @(, @($px, $py))
    if ($WithSecond) { $points += , @($px2, $py2) }
    foreach ($pt in $points) {
      $cx = [int]$pt[0]; $cy = [int]$pt[1]
      if ($cx -lt $left -or $cx -gt $right -or $cy -lt $top -or $cy -gt $bottom) {
        Fail ("point ($cx,$cy) is OUTSIDE the captured region (left=$left top=$top width=$([int]$r.width) height=$([int]$r.height)). This is the image-pixels-vs-screen-pixels mistake: multiply by scale_x=$sx / scale_y=$sy, or re-capture with scale 1.0")
      }
    }
  }
  $prov = [ordered]@{ capture_id = $CaptureId; captured_rect = $r }
  if ($obs.PSObject.Properties['at']) { $prov.observation_at = [string]$obs.at }
  if ($obs.PSObject.Properties['output_size']) { $prov.output_size = $obs.output_size }
  if ($null -ne $sx) { $prov.scale_x = $sx; $prov.scale_y = $sy }
  return $prov
}

# --- clipboard: verify, never hope -----------------------------------------
# The clipboard is a shared singleton: when another process owns it, SetText
# silently does nothing, and a blind CTRL+V pastes the WRONG text. Codex's CUA
# verifies the clipboard before pasting; so do we.
function Set-ClipboardVerified([string]$Value, [int]$Tries = 3, [int]$TimeoutMs = 800) {
  $last = $null
  for ($i = 1; $i -le $Tries; $i++) {
    try { [System.Windows.Forms.Clipboard]::SetText($Value) }
    catch { Start-Sleep -Milliseconds 90; continue }
    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ([DateTime]::UtcNow -lt $deadline) {
      Start-Sleep -Milliseconds 40
      try { $last = [System.Windows.Forms.Clipboard]::GetText() } catch { $last = $null }
      if ($last -ceq $Value) { return [pscustomobject]@{ ok = $true; tries = $i; readback = $last } }
    }
  }
  return [pscustomobject]@{ ok = $false; tries = $Tries; readback = $last }
}

# --- window usability: say WHAT is wrong, not just "failed" ----------------
function Assert-WindowUsable([IntPtr]$H) {
  if ($H -eq [IntPtr]::Zero) { return }
  if ([DshCvcInput]::IsIconic($H)) {
    Fail ("window 0x{0:X} is MINIMIZED, so it cannot be hit-tested or injected into. Call -Action activate for that handle (or its title), then capture again and retry" -f [int64]$H)
  }
  if (-not [DshCvcInput]::IsWindowVisible($H)) {
    Fail ("window 0x{0:X} is not visible (hidden, cloaked, or on another virtual desktop). Call -Action activate for it, verify is_foreground, then retry" -f [int64]$H)
  }
}

function Resolve-PointWindow([int]$x, [int]$y) {
  if ($Hwnd) {
    $h = if ($Hwnd -match '^0x') { [IntPtr][Convert]::ToInt64($Hwnd.Substring(2), 16) } else { [IntPtr][int64]$Hwnd }
    if (-not [DshCvcInput]::IsWindow($h)) { return $null }
    Assert-WindowUsable $h
    $root = [DshCvcInput]::GetAncestor($h, 2)
    if ($root -eq [IntPtr]::Zero) { $root = $h }
    return [pscustomobject]@{ leaf = $h; root = $root; class = [DshCvcInput]::ClassOf($h); title = (Get-WindowTitle $root) }
  }
  $p = New-Object DshCvcInput+POINT
  $p.X = $x; $p.Y = $y
  $leaf = [DshCvcInput]::WindowFromPoint($p)
  if ($leaf -eq [IntPtr]::Zero) { return $null }
  $root = [DshCvcInput]::GetAncestor($leaf, 2)
  if ($root -eq [IntPtr]::Zero) { $root = $leaf }
  return [pscustomobject]@{ leaf = $leaf; root = $root; class = [DshCvcInput]::ClassOf($leaf); title = (Get-WindowTitle $root) }
}

function Initialize-Uia {  if ($script:uiaReady) { return $true }
  try {
    Add-Type -AssemblyName UIAutomationClient -ErrorAction Stop
    Add-Type -AssemblyName UIAutomationTypes -ErrorAction Stop
    $script:uiaReady = $true
    return $true
  } catch { return $false }
}

function Get-DeepestElementAt([IntPtr]$Root, [int]$x, [int]$y) {
  $AE = [System.Windows.Automation.AutomationElement]
  $TS = [System.Windows.Automation.TreeScope]
  $cond = [System.Windows.Automation.Condition]::TrueCondition
  $el = $AE::FromHandle($Root)
  if ($null -eq $el) { return $null }
  for ($depth = 0; $depth -lt 24; $depth++) {
    $next = $null
    try { $kids = $el.FindAll($TS::Children, $cond) } catch { break }
    if ($null -eq $kids) { break }
    foreach ($k in $kids) {
      try { $r = $k.Current.BoundingRectangle } catch { continue }
      if ($r.IsEmpty -or $r.Width -le 0 -or $r.Height -le 0) { continue }
      if ($x -ge $r.X -and $x -le ($r.X + $r.Width) -and $y -ge $r.Y -and $y -le ($r.Y + $r.Height)) { $next = $k; break }
    }
    if ($null -eq $next) { break }
    $el = $next
  }
  return $el
}

function Get-ElementLabel($el) {
  try {
    $ct = $el.Current.ControlType.ProgrammaticName -replace '^ControlType\.', ''
    $nm = $el.Current.Name
    return ($ct + ':' + $nm)
  } catch { return '' }
}

function Invoke-ElementDefault($el) {
  # Background activation ladder, cheapest first. Every step is recorded so a
  # failure tells the caller WHY nothing landed instead of a bare null:
  #   1. UIA patterns (Invoke/Toggle/Select/Expand/Legacy)  - no input at all
  #   2. MSAA accDoDefaultAction (oleacc)                   - legacy/WinForms
  
  $AP = [System.Windows.Automation.AutomationPattern]
  $tries = @()
  try { $p = $el.GetCurrentPattern($AP::LookupById(10000)); $p.Invoke(); return "uia-invoke" } catch { }
  try { $p = $el.GetCurrentPattern($AP::LookupById(10015)); $p.Toggle(); return "uia-toggle" } catch { }
  try { $p = $el.GetCurrentPattern($AP::LookupById(10010)); $p.Select(); return "uia-select" } catch { }
  try {
    $p = $el.GetCurrentPattern($AP::LookupById(10005))
    if ($p.Current.ExpandCollapseState -ne "Expanded") { $p.Expand(); return "uia-expand" }
  } catch { }
  try { $p = $el.GetCurrentPattern($AP::LookupById(10018)); $p.DoDefaultAction(); return "uia-legacy-default" } catch { }

  $h = [IntPtr]::Zero
  try { $h = Get-ElementWindowHandle $el } catch { $tries += "hwnd:" + $_.Exception.Message }
  if ($h -ne [IntPtr]::Zero) {
    try {
      $acc = [DshCvcMsaa]::FromWindow($h)
      if ($null -ne $acc) {
        $da = ""
        try { $da = [string]$acc.accDefaultAction(0) } catch { }
        $acc.accDoDefaultAction(0)
        return ("msaa-default-action" + $(if ($da) { " [" + $da + "]" } else { "" }))
      }
      $tries += "msaa:null-accessible"
    } catch { $tries += "msaa:" + $_.Exception.Message }
  } else { $tries += "hwnd:none" }
  $script:lastBackgroundWhy = ($tries -join "; ")
  return $null
}

function Invoke-UiaClick([IntPtr]$Root, [int]$x, [int]$y, [string]$Button) {
  if ($Button -ne 'left') { return $null }   # patterns have no notion of right-click
  if (-not (Initialize-Uia)) { return $null }
  $el = Get-DeepestElementAt $Root $x $y
  if ($null -eq $el) { return $null }
  $method = Invoke-ElementDefault $el
  if (-not $method) { return $null }
  return [pscustomobject]@{ method = $method; element = (Get-ElementLabel $el) }
}

# MSAA at a coordinate: AccessibleObjectFromPoint does not move the cursor and
# reaches legacy controls that UIA reports as an anonymous Pane.
function Invoke-MsaaClickAtPoint([int]$x, [int]$y, [string]$Button) {
  if ($Button -ne 'left') { return $null }
  $childId = 0
  $acc = Get-MsaaAtPoint $x $y ([ref]$childId)
  if ($null -eq $acc) { return $null }
  $r = Invoke-MsaaDefaultAction $acc $childId
  if (-not $r) { return $null }
  return [pscustomobject]@{ method = 'msaa-point-default-action'; element = ("child=" + $childId) }
}

# ---- element ids (path form "0.3.1") --------------------------------------
# inspect.ps1 gives every element a path id. A live UIA reference cannot cross a
# process boundary (each tool call is a fresh PowerShell), so the id IS the path:
# the chain of child indexes from the window root. Re-walking is cheap, and the
# snapshot cache supplies the rect when the live tree shifted a little.

function Get-ElementByPath([IntPtr]$Root, [string]$Path) {
  if (-not (Initialize-Uia)) { return $null }
  if ([string]::IsNullOrEmpty($Path)) { return $null }
  $AE = [System.Windows.Automation.AutomationElement]
  $TS = [System.Windows.Automation.TreeScope]
  $cond = [System.Windows.Automation.Condition]::TrueCondition
  $el = $AE::FromHandle($Root)
  if ($null -eq $el) { return $null }
  foreach ($seg in $Path.Split('.')) {
    $idx = 0
    if (-not [int]::TryParse($seg, [ref]$idx)) { return $null }
    $kids = $null
    try { $kids = $el.FindAll($TS::Children, $cond) } catch { return $null }
    if ($null -eq $kids -or $kids.Count -le $idx) { return $null }
    $el = $kids[$idx]
  }
  return $el
}

function Get-CachedElement([IntPtr]$Hwnd, [string]$Id) {
  $file = Join-Path $scriptDir ("..\runtime\trees\" + [int64]$Hwnd + ".json")
  if (-not (Test-Path -LiteralPath $file)) { return $null }
  try { $snap = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $null }
  foreach ($e in $snap.elements) { if ([string]$e.id -eq $Id) { return $e } }
  return $null
}

# The element's own top-level/native window handle: UIA exposes NativeWindowHandle
# only on elements that own an HWND, so walk up until one answers.
# ---- MSAA (IAccessible) helpers -------------------------------------------
# The third injection layer, after UIA patterns. On this machine the WinForms
# probe's button reports no UIA patterns at all, yet answers accDoDefaultAction -
# so skipping MSAA means "background click works only on some apps".

function Get-MsaaFromWindow([IntPtr]$Hwnd) {
  try { return [DshCvcMsaa]::FromWindow($Hwnd) } catch { Write-Dbg ("msaa FromWindow 0x{0:X} failed: {1}" -f [int64]$Hwnd, $_.Exception.Message); return $null }
}

function Get-MsaaAtPoint([int]$x, [int]$y, [ref]$ChildId) {
  try {
    $child = [IntPtr]::Zero
    $acc = [DshCvcMsaa]::FromPoint($x, $y, [ref]$child)
    $ChildId.Value = [int]$child
    return $acc
  } catch { $ChildId.Value = 0; return $null }
}

function Invoke-MsaaDefaultAction($Acc, [int]$ChildId = 0) {
  if ($null -eq $Acc) { return $null }
  try {
    $action = ''
    try { $action = [string]$Acc.accDefaultAction($ChildId) } catch { }
    $Acc.accDoDefaultAction($ChildId)
    if ($action) { return $action } else { return 'msaa-default-action' }
  } catch { Write-Dbg ('msaa action failed: ' + $_.Exception.Message); return $null }
}

function Get-MsaaValue($Acc) {
  if ($null -eq $Acc) { return $null }
  try { $v = $Acc.accValue(0); if ($null -ne $v) { return [string]$v } } catch { }
  return $null
}

function Set-MsaaValue($Acc, [string]$NewValue) {
  if ($null -eq $Acc) { return $false }
  try { $Acc.put_accValue(0, $NewValue); return $true } catch { return $false }
}

function Get-ElementWindowHandle($El) {
  $node = $El
  for ($i = 0; $i -lt 12 -and $null -ne $node; $i++) {
    try {
      $h = [int]$node.Current.NativeWindowHandle
      if ($h -ne 0) { return [IntPtr]$h }
    } catch { }
    try { $node = [System.Windows.Automation.TreeWalker]::RawViewWalker.GetParent($node) } catch { return [IntPtr]::Zero }
  }
  return [IntPtr]::Zero
}

function Set-ElementValue($El, [string]$NewValue) {
  $AP = [System.Windows.Automation.AutomationPattern]
  try {
    $vp = $El.GetCurrentPattern($AP::LookupById(10002))
    $vp.SetValue($NewValue)
    return 'uia-value-set'
  } catch { }
  try {
    $rp = $El.GetCurrentPattern($AP::LookupById(10003))
    $d = 0.0
    if ([double]::TryParse($NewValue, [ref]$d)) { $rp.SetValue($d); return 'uia-rangevalue-set' }
  } catch { }
  # MSAA put_accValue: what WinForms TextBox / most legacy edits actually honour.
  # Verified by reading back, because put_accValue can silently no-op.
  try {
    $hw = Get-ElementWindowHandle $El
    if ($hw -ne [IntPtr]::Zero) {
      $acc = Get-MsaaFromWindow $hw
      if ($acc -and (Set-MsaaValue $acc $NewValue)) {
        if ((Get-MsaaValue $acc) -eq $NewValue) { return 'msaa-put-value' }
      }
    }
  } catch { }

  # Last background resort (this is what pywinauto's win32 backend does): write
  # the text straight into the control's window with WM_SETTEXT. Works for real
  # Win32/WinForms edit controls even when they are covered or unfocused, and it
  # touches neither the cursor nor the keyboard queue.
  if ($El) {
    $h = Get-ElementWindowHandle $El
    if ($h -ne [IntPtr]::Zero) {
      try { [void][DshCvcInput]::SendMessageTextW($h, 0x000C, [IntPtr]::Zero, $NewValue); return 'wm-settext' } catch { }
    }
  }

  # Editable text without a ValuePattern: focus + select-all + type. The select
  # all/typing go through SendInput (keyboard queue), so this only lands when the
  # target is the foreground window - the caller is told which path was used.
  try {
    $El.SetFocus()
    Start-Sleep -Milliseconds 60
    Send-NamedKey (Resolve-Key 'CTRL')
    Send-NamedKey (Resolve-Key 'A')
    Send-NamedKey (Resolve-Key 'A') -Up
    Send-NamedKey (Resolve-Key 'CTRL') -Up
    Start-Sleep -Milliseconds 40
    foreach ($ch in $NewValue.ToCharArray()) { [DshCvcInput]::UnicodeChar($ch); Start-Sleep -Milliseconds 10 }
    return 'keyboard-type'
  } catch { }
  return $null
}

function Get-ElementText($El) {
  $AP = [System.Windows.Automation.AutomationPattern]
  try {
    $tp = $El.GetCurrentPattern($AP::LookupById(10014))
    $t = $tp.DocumentRange.GetText(-1)
    if ($null -ne $t) { return [pscustomobject]@{ text = [string]$t; via = 'uia-text-pattern' } }
  } catch { }
  try {
    $vp = $El.GetCurrentPattern($AP::LookupById(10002))
    $v = $vp.Current.Value
    if ($null -ne $v) { return [pscustomobject]@{ text = [string]$v; via = 'uia-value-pattern' } }
  } catch { }
  try {
    $hw = Get-ElementWindowHandle $El
    if ($hw -ne [IntPtr]::Zero) {
      $acc = Get-MsaaFromWindow $hw
      $v = Get-MsaaValue $acc
      if ($null -ne $v -and $v -ne '') { return [pscustomobject]@{ text = $v; via = 'msaa-accvalue' } }
    }
  } catch { }
  try {
    $nm = $El.Current.Name
    if ($nm) { return [pscustomobject]@{ text = [string]$nm; via = 'uia-name' } }
  } catch { }
  return $null
}

function Invoke-PostClick([IntPtr]$Leaf, [int]$x, [int]$y, [string]$Button, [int]$Count) {
  $MK = if ($Button -eq 'right') { 0x0002 } elseif ($Button -eq 'middle') { 0x0010 } else { 0x0001 }
  $DOWN = if ($Button -eq 'right') { 0x0204 } elseif ($Button -eq 'middle') { 0x0207 } else { 0x0201 }
  $UP = if ($Button -eq 'right') { 0x0205 } elseif ($Button -eq 'middle') { 0x0208 } else { 0x0202 }
  $DBL = if ($Button -eq 'left') { 0x0203 } else { 0 }

  $cls = [DshCvcInput]::ClassOf($Leaf)
  # A real Win32 button answers BM_CLICK even when its window is in the background
  # and not foreground - the cheapest reliable case.
  if ($Button -eq 'left' -and $Count -eq 1 -and $cls -eq 'Button') {
    [void][DshCvcInput]::SendMessageW($Leaf, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero)
    return 'post-bm-click'
  }

  $pt = New-Object DshCvcInput+POINT
  $pt.X = $x; $pt.Y = $y
  [void][DshCvcInput]::ScreenToClient($Leaf, [ref]$pt)
  $lp = [IntPtr][DshCvcInput]::LoHi($pt.X, $pt.Y)

  [void][DshCvcInput]::PostMessageW($Leaf, 0x0200, [IntPtr]::Zero, $lp)          # WM_MOUSEMOVE
  for ($i = 0; $i -lt $Count; $i++) {
    if ($i -gt 0 -and $DBL -ne 0) {
      [void][DshCvcInput]::PostMessageW($Leaf, [uint32]$DBL, [IntPtr]$MK, $lp)   # WM_LBUTTONDBLCLK
    }
    [void][DshCvcInput]::PostMessageW($Leaf, [uint32]$DOWN, [IntPtr]$MK, $lp)
    Start-Sleep -Milliseconds 25
    [void][DshCvcInput]::PostMessageW($Leaf, [uint32]$UP, [IntPtr]::Zero, $lp)
    if ($i -lt ($Count - 1)) { Start-Sleep -Milliseconds 60 }
  }
  return 'post-mouse-messages'
}

function Invoke-PostScroll([IntPtr]$Leaf, [int]$x, [int]$y, [int]$Notches) {
  $delta = if ($Notches -gt 0) { 120 } else { -120 }
  $wp = [IntPtr]([int](($delta -band 0xFFFF) -shl 16))
  $lp = [IntPtr][DshCvcInput]::LoHi($x, $y)   # WM_MOUSEWHEEL wants SCREEN coordinates
  for ($i = 0; $i -lt [Math]::Abs($Notches); $i++) {
    [void][DshCvcInput]::PostMessageW($Leaf, 0x020A, $wp, $lp)
    Start-Sleep -Milliseconds 20
  }
  return 'post-mouse-wheel'
}

function Invoke-PostDrag([IntPtr]$Leaf, [int]$x, [int]$y, [int]$x2, [int]$y2) {
  $a = New-Object DshCvcInput+POINT; $a.X = $x; $a.Y = $y
  [void][DshCvcInput]::ScreenToClient($Leaf, [ref]$a)
  $b = New-Object DshCvcInput+POINT; $b.X = $x2; $b.Y = $y2
  [void][DshCvcInput]::ScreenToClient($Leaf, [ref]$b)
  [void][DshCvcInput]::PostMessageW($Leaf, 0x0200, [IntPtr]::Zero, [IntPtr][DshCvcInput]::LoHi($a.X, $a.Y))
  [void][DshCvcInput]::PostMessageW($Leaf, 0x0201, [IntPtr]1, [IntPtr][DshCvcInput]::LoHi($a.X, $a.Y))
  $steps = 12
  for ($i = 1; $i -le $steps; $i++) {
    $ix = [int]($a.X + ($b.X - $a.X) * $i / $steps)
    $iy = [int]($a.Y + ($b.Y - $a.Y) * $i / $steps)
    [void][DshCvcInput]::PostMessageW($Leaf, 0x0200, [IntPtr]1, [IntPtr][DshCvcInput]::LoHi($ix, $iy))
    Start-Sleep -Milliseconds 18
  }
  [void][DshCvcInput]::PostMessageW($Leaf, 0x0202, [IntPtr]::Zero, [IntPtr][DshCvcInput]::LoHi($b.X, $b.Y))
  return 'post-drag'
}

# Key name -> virtual-key code. Extend this table rather than guessing codes.
$VK = @{
  'BACKSPACE' = 0x08; 'TAB' = 0x09; 'CLEAR' = 0x0C; 'ENTER' = 0x0D; 'RETURN' = 0x0D
  'SHIFT' = 0x10; 'CTRL' = 0x11; 'CONTROL' = 0x11; 'ALT' = 0x12; 'PAUSE' = 0x13
  'CAPSLOCK' = 0x14; 'ESC' = 0x1B; 'ESCAPE' = 0x1B; 'SPACE' = 0x20
  'PAGEUP' = 0x21; 'PAGEDOWN' = 0x22; 'END' = 0x23; 'HOME' = 0x24
  'LEFT' = 0x25; 'UP' = 0x26; 'RIGHT' = 0x27; 'DOWN' = 0x28
  'PRINTSCREEN' = 0x2C; 'INSERT' = 0x2D; 'DELETE' = 0x2E; 'DEL' = 0x2E
  'WIN' = 0x5B; 'LWIN' = 0x5B; 'RWIN' = 0x5C; 'APPS' = 0x5D
  'NUMLOCK' = 0x90; 'SCROLLLOCK' = 0x91
  'F1' = 0x70; 'F2' = 0x71; 'F3' = 0x72; 'F4' = 0x73; 'F5' = 0x74; 'F6' = 0x75
  'F7' = 0x76; 'F8' = 0x77; 'F9' = 0x78; 'F10' = 0x79; 'F11' = 0x7A; 'F12' = 0x7B
}
# Letters and digits map straight to their ASCII codes.
foreach ($c in [char[]]'ABCDEFGHIJKLMNOPQRSTUVWXYZ') { $VK["$c"] = [int][char]$c }
foreach ($d in 0..9) { $VK["$d"] = 0x30 + $d }

function Resolve-Key([string]$Name) {
  $k = $Name.Trim().ToUpperInvariant()
  if ($VK.ContainsKey($k)) { return [uint16]$VK[$k] }
  Fail "unknown key name '$Name'. Known names include: ENTER, TAB, ESC, SPACE, BACKSPACE, DELETE, HOME, END, PAGEUP, PAGEDOWN, UP, DOWN, LEFT, RIGHT, F1-F12, WIN, CTRL, SHIFT, ALT, A-Z, 0-9"
}

function Send-NamedKey([uint16]$Vk, [switch]$Up) {
  $flags = 0
  # Arrow / navigation / win keys are extended keys; sending them without the
  # extended flag produces the numpad equivalent on many layouts.
  if ($Vk -in @(0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x2D, 0x2E, 0x5B, 0x5C, 0x5D)) {
    $flags = $flags -bor [DshCvcInput]::KEYEVENTF_EXTENDEDKEY
  }
  if ($Up) { $flags = $flags -bor [DshCvcInput]::KEYEVENTF_KEYUP }
  [DshCvcInput]::Key($Vk, 0, $flags)
}

# Resolve an element id into something actionable: the live UIA element plus a
# centre point (live rect, else the cached rect from inspect.ps1's snapshot).
# Per-app authorization (scripts/policy.ps1). Refuses to inject into an app the
# user has not granted; the policy file stays the single source of truth.
$policyScript = Join-Path $scriptDir 'policy.ps1'
$script:policyChecked = @{}
function Assert-TargetAllowed([IntPtr]$Hwnd) {
  if ($Hwnd -eq [IntPtr]::Zero) { return }
  $key = [int64]$Hwnd
  if ($script:policyChecked.ContainsKey($key)) { return }
  $script:policyChecked[$key] = $true
  if (-not (Test-Path -LiteralPath $policyScript)) { return }
  $procId = [uint32]0
  [void][DshCvcInput]::GetWindowThreadProcessId($Hwnd, [ref]$procId)
  if ($procId -eq 0) { return }
  $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $policyScript -Action assert -ProcessId $procId 2>$null
  if ($LASTEXITCODE -ne 0) {
    $v = ($out | Out-String).Trim()
    Fail ("refusing to control this app (not authorised): " + $v + "  |  grant it with: scripts/policy.ps1 -Action allow -App <exe>, or set DSH_CVC_ALLOW_ALL=1")
  }
}

# Find a control by the name the user sees. Used when the agent knows the label
# but not the tree path: dialogs that just appeared, menu items, list rows.
function Find-ElementByName([IntPtr]$Root, [string]$Name) {
  if (-not (Initialize-Uia)) { return $null }
  $AE = [System.Windows.Automation.AutomationElement]
  $TS = [System.Windows.Automation.TreeScope]
  $cond = [System.Windows.Automation.Condition]::TrueCondition
  $rootEl = $AE::FromHandle($Root)
  if ($null -eq $rootEl) { return $null }
  $queue = New-Object System.Collections.Queue
  $queue.Enqueue([pscustomobject]@{ el = $rootEl; depth = 0 })
  $partial = $null
  $seen = 0
  while ($queue.Count -gt 0 -and $seen -lt 600) {
    $node = $queue.Dequeue()
    if ($node.depth -gt 8) { continue }
    $kids = $null
    try { $kids = $node.el.FindAll($TS::Children, $cond) } catch { continue }
    if ($null -eq $kids) { continue }
    foreach ($k in $kids) {
      $seen++
      $nm = ""
      try { $nm = [string]$k.Current.Name } catch { }
      if ($nm) {
        if ($nm -eq $Name) {
          $enabled = $true
          try { $enabled = [bool]$k.Current.IsEnabled } catch { }
          if ($enabled) { return $k }
        }
        elseif ($null -eq $partial -and $nm.IndexOf($Name, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $partial = $k }
      }
      $queue.Enqueue([pscustomobject]@{ el = $k; depth = ($node.depth + 1) })
    }
  }
  return $partial
}

# Turn a name into the same target shape Resolve-ElementTarget returns.
function Resolve-NameTarget {
  if ([string]::IsNullOrEmpty($ElementName)) { return $null }
  # PATCH(dsh-computer-control) #7: fall back to the foreground window instead of
  # demanding -Hwnd. Resolved HERE, at injection time, so "activate X then click
  # 保存" works inside one batch - a handle captured before the batch would be the
  # window that was in front then, not the one the control lives in now.
  if ([string]::IsNullOrEmpty($Hwnd)) {
    $root = [DshCvcInput]::GetForegroundWindow()
    if ($root -eq [IntPtr]::Zero) { Fail 'name targeting needs a window, and there is no foreground window' }
    $Hwnd = '0x' + ([int64]$root).ToString('X')
  } else {
    $root = if ($Hwnd -match '^0x') { [IntPtr][Convert]::ToInt64($Hwnd.Substring(2), 16) } else { [IntPtr][int64]$Hwnd }
  }
  if (-not [DshCvcInput]::IsWindow($root)) { Fail "window $Hwnd does not exist any more" }
  $el = Find-ElementByName $root $ElementName
  if ($null -eq $el) { Fail "no control named '$ElementName' inside window $Hwnd. Run inspect_ui to list the names that exist." }
  $x = 0; $y = 0; $ct = ''
  try { $b = $el.Current.BoundingRectangle; $x = [int][Math]::Round($b.X + $b.Width / 2); $y = [int][Math]::Round($b.Y + $b.Height / 2) } catch { }
  try { $ct = $el.Current.ControlType.ProgrammaticName -replace '^ControlType\.', '' } catch { }
  return [pscustomobject]@{ element = $el; hwnd = $root; x = $x; y = $y; rect_source = 'name'; name = $ElementName; control_type = $ct; cached = $null }
}

function Resolve-ElementTarget {
  if ([string]::IsNullOrEmpty($ElementId)) { return $null }
  # PATCH(dsh-computer-control) #7b: same foreground fallback as name targeting.
  if ([string]::IsNullOrEmpty($Hwnd)) {
    $root = [DshCvcInput]::GetForegroundWindow()
    if ($root -eq [IntPtr]::Zero) {
      Fail 'element actions need a window, and there is no foreground window: pass the handle that inspect_ui reported'
    }
    $Hwnd = '0x' + ([int64]$root).ToString('X')
  } else {
    $root = if ($Hwnd -match '^0x') { [IntPtr][Convert]::ToInt64($Hwnd.Substring(2), 16) } else { [IntPtr][int64]$Hwnd }
  }
  if (-not [DshCvcInput]::IsWindow($root)) { Fail "window $Hwnd does not exist any more; re-run inspect_ui" }
  Assert-WindowUsable $root

  $live = Get-ElementByPath $root $ElementId
  $cached = Get-CachedElement $root $ElementId
  $x = 0; $y = 0; $rectSource = $null
  if ($live) {
    try {
      $b = $live.Current.BoundingRectangle
      if ($b.Width -gt 0 -and $b.Height -gt 0) {
        $x = [int][Math]::Round($b.X + $b.Width / 2)
        $y = [int][Math]::Round($b.Y + $b.Height / 2)
        $rectSource = 'live'
      }
    } catch { }
  }
  if ($rectSource -eq $null -and $cached -and $cached.click_point) {
    $x = [int]$cached.click_point.x
    $y = [int]$cached.click_point.y
    $rectSource = 'cached-snapshot'
  }
  if (-not $live -and -not $cached) {
    Fail "element id '$ElementId' is not in window $Hwnd any more (tree changed). Re-run inspect_ui -Mode tree -WithPatterns."
  }
  return [pscustomobject]@{
    element = $live
    hwnd = $root
    x = $x
    y = $y
    rect_source = $rectSource
    name = if ($cached) { [string]$cached.name } else { '' }
    control_type = if ($cached) { [string]$cached.control_type } else { '' }
    cached = $cached
  }
}

# --- dispatch ---------------------------------------------------------------
# Coordinate provenance is checked BEFORE anything is injected: an untraceable
# coordinate must never reach the injector. Element-id actions are exempt (they
# do not travel through pixels).
$provenance = $null
if ($CaptureId) {
  if ($Action -eq 'drag') {
    $provenance = Assert-CoordinateProvenance -px $X -py $Y -WithSecond -px2 $X2 -py2 $Y2
  } elseif ($Action -in @('click', 'move', 'scroll')) {
    if (-not ($Action -eq 'click' -and -not [string]::IsNullOrEmpty($ElementId))) {
      $provenance = Assert-CoordinateProvenance -px $X -py $Y
    }
  }
}

$before = New-Object DshCvcInput+POINT
[void][DshCvcInput]::GetCursorPos([ref]$before)

$summary = [ordered]@{ ok = $true; action = $Action }
if ($provenance) { $summary.coordinate_provenance = $provenance }

switch ($Action) {
  'move' {
    $summary.target = [ordered]@{ x = $X; y = $Y }
    if ($Mode -eq 'physical') {
      [DshCvcInput]::MoveTo($X, $Y)
      $summary.injection = 'physical-setcursorpos'
      $summary.pointer_moved = $true
    } else {
      $summary.injection = 'virtual-pointer'
      $summary.virtual_cursor = Move-VirtualPointer $X $Y
      $summary.pointer_moved = $false
    }
  }

  'cursor' {
    $summary.cursor = [ordered]@{ x = $before.X; y = $before.Y }
  }

  'click' {
    if ($Count -lt 1 -or $Count -gt 3) { Fail '-Count must be 1..3' }
    $done = $null

    # Element mode: act on the element itself. The path id is re-resolved live,
    # so list scrolls and re-layout do not silently click the wrong place.
    if ($ElementId -or $ElementName) {
      $t = if ($ElementName -and -not $ElementId) { Resolve-NameTarget } else { Resolve-ElementTarget }
      Assert-TargetAllowed $t.hwnd
      $X = $t.x; $Y = $t.y
      $summary.target = [ordered]@{ x = $X; y = $Y }
      $summary.button = $Button
      $summary.count = $Count
      $summary.element = [ordered]@{ id = $(if ($ElementId) { $ElementId } else { "name:" + $ElementName }); name = $t.name; control_type = $t.control_type; rect_source = $t.rect_source }
      $summary.pointer_moved = $false

      if ($Mode -eq 'physical') {
        $summary.virtual_cursor = Move-VirtualPointer $X $Y -Press
        $f = Get-ButtonFlags $Button
        [DshCvcInput]::MoveTo($X, $Y)
        Start-Sleep -Milliseconds 40
        for ($i = 0; $i -lt $Count; $i++) {
          [DshCvcInput]::Mouse($f.down, 0, 0, 0); Start-Sleep -Milliseconds 25
          [DshCvcInput]::Mouse($f.up, 0, 0, 0)
          if ($i -lt ($Count - 1)) { Start-Sleep -Milliseconds 80 }
        }
        $done = 'physical-sendinput'
        $summary.pointer_moved = $true
      }
      else {
        $summary.virtual_cursor = Move-VirtualPointer $X $Y -Press
        if ($Mode -in @('auto', 'uia') -and $t.element -and $Button -eq 'left') {
          $m = Invoke-ElementDefault $t.element
          if ($m) { $done = $m }
        }
        if (-not $done -and $Mode -in @('auto', 'post')) {
          # Message path targets the ELEMENT'S OWN window, not WindowFromPoint:
          # with an element id, being covered by another window is irrelevant -
          # that is the whole point of index-based targeting. Only fall back to
          # the window under the point when the element has no native handle.
          $leafHwnd = [IntPtr]::Zero
          if ($t.element) { $leafHwnd = Get-ElementWindowHandle $t.element }
          if ($leafHwnd -eq [IntPtr]::Zero) {
            $w = Resolve-PointWindow $X $Y
            if ($w) { $leafHwnd = $w.leaf; $summary.window = [ordered]@{ class = $w.class; title = $w.title; leaf = [int64]$w.leaf } }
          }
          else {
            $summary.window = [ordered]@{ leaf = [int64]$leafHwnd; via = 'element-native-handle' }
          }
          if ($leafHwnd -ne [IntPtr]::Zero) { $done = Invoke-PostClick $leafHwnd $X $Y $Button $Count }
        }
        if (-not $done -and $AllowPhysical) {
          $f = Get-ButtonFlags $Button
          [DshCvcInput]::MoveTo($X, $Y); Start-Sleep -Milliseconds 40
          for ($i = 0; $i -lt $Count; $i++) {
            [DshCvcInput]::Mouse($f.down, 0, 0, 0); Start-Sleep -Milliseconds 25
            [DshCvcInput]::Mouse($f.up, 0, 0, 0)
            if ($i -lt ($Count - 1)) { Start-Sleep -Milliseconds 80 }
          }
          $done = 'physical-sendinput-fallback'
          $summary.pointer_moved = $true
        }
        if (-not $done) {
          Fail ("element '$ElementId' ($($t.control_type) '$($t.name)') supports no UIA pattern and window messages did not apply. " +

                "Try action 'focus' then 'key ENTER'/'key SPACE', or re-run inspect_ui to refresh ids.")
        }
        $summary.injection = $done
        try { if ($script:vcReady) { [void](Send-Vcursor 'release') } } catch { }
      }
    }
    else {

    # Authorization gate for coordinate clicks. The element path checks the
    # element's own window; a coordinate click has no element, so resolve the
    # window under the point and check it BEFORE anything is injected.
    $gate = Resolve-PointWindow $X $Y
    if ($gate) { Assert-TargetAllowed $gate.root }

    $summary.target = [ordered]@{ x = $X; y = $Y }
    $summary.button = $Button
    $summary.count = $Count

    if ($Mode -eq 'physical') {
      $f = Get-ButtonFlags $Button
      [DshCvcInput]::MoveTo($X, $Y)
      Start-Sleep -Milliseconds 40
      for ($i = 0; $i -lt $Count; $i++) {
        [DshCvcInput]::Mouse($f.down, 0, 0, 0)
        Start-Sleep -Milliseconds 25
        [DshCvcInput]::Mouse($f.up, 0, 0, 0)
        if ($i -lt ($Count - 1)) { Start-Sleep -Milliseconds 80 }
      }
      $done = 'physical-sendinput'
      $summary.pointer_moved = $true
    }
    else {
      # show WHERE the agent is clicking before the click lands
      $summary.virtual_cursor = Move-VirtualPointer $X $Y -Press
      $summary.pointer_moved = $false
      $w = Resolve-PointWindow $X $Y
      if ($w) {
        $summary.window = [ordered]@{ class = $w.class; title = $w.title; leaf = [int64]$w.leaf }
      }
      if ($Mode -in @('auto', 'uia') -and $w) {
        $r = Invoke-UiaClick $w.root $X $Y $Button
        if ($r) { $done = $r.method; $summary.element = $r.element }
      }
      if (-not $done -and $Mode -in @('auto', 'uia') -and $Button -eq 'left') {
        if ($null -eq $w) { $w = Resolve-PointWindow $X $Y }
        $m = Invoke-MsaaClickAtPoint $X $Y $Button
        if ($m) { $done = $m.method; $summary.element = $m.element }
      }
      if (-not $done -and $Mode -in @('auto', 'post') -and $w) {
        $done = Invoke-PostClick $w.leaf $X $Y $Button $Count
      }
      if ($done -eq 'uia-invoke' -and $Count -gt 1) { $summary.warning = 'UI Automation invoked the element once; click_count>1 only applies to the message path' }
      if (-not $done -and $AllowPhysical) {
        $f = Get-ButtonFlags $Button
        [DshCvcInput]::MoveTo($X, $Y)
        Start-Sleep -Milliseconds 40
        for ($i = 0; $i -lt $Count; $i++) {
          [DshCvcInput]::Mouse($f.down, 0, 0, 0)
          Start-Sleep -Milliseconds 25
          [DshCvcInput]::Mouse($f.up, 0, 0, 0)
          if ($i -lt ($Count - 1)) { Start-Sleep -Milliseconds 80 }
        }
        $done = 'physical-sendinput-fallback'
        $summary.pointer_moved = $true
      }
      if (-not $done) {
        $desc = if ($w) { "'" + $w.class + "' / '" + $w.title + "'" } else { 'no window at that point' }
        Fail ("no background injection path worked at ($X,$Y) over $desc. UI Automation found no invokable element and window messages were not accepted. " +
              "Re-run with -Mode physical to move the user's pointer (explicit opt-in), or retry with -Mode post if the target is a plain Win32 control.")
      }
      $summary.injection = $done
      if ($done -like 'post-*') {
        # PostMessage is fire-and-forget: the call succeeding proves the message was
        # queued, not that the target acted on it.
        $summary.verify_with = 'frame_diff.changed_percent or a fresh inspect_ui tree - window messages are only queued, not confirmed'
      }
      try { if ($script:vcReady) { [void](Send-Vcursor 'release') } } catch { }
    }
    }
  }

  'setvalue' {
    if ([string]::IsNullOrEmpty($ElementId) -and [string]::IsNullOrEmpty($ElementName)) { Fail 'setvalue needs -ElementId (from inspect_ui -WithPatterns)' }
    $t = if ($ElementName -and -not $ElementId) { Resolve-NameTarget } else { Resolve-ElementTarget }
    Assert-TargetAllowed $t.hwnd
    if (-not $t.element) { Fail "element '$ElementId' is no longer resolvable; re-run inspect_ui" }
    $summary.element = [ordered]@{ id = $ElementId; name = $t.name; control_type = $t.control_type }
    $m = Set-ElementValue $t.element $Value
    if (-not $m) { Fail "element '$ElementId' exposes neither ValuePattern nor RangeValuePattern and could not take keyboard focus; type with action 'text' after 'focus' instead" }
    $summary.injection = $m
    $summary.value = $Value
    $summary.pointer_moved = $false
    if ($m -eq 'keyboard-type') { $summary.warning = 'fell back to keyboard: the target must be focused for this to land' }
  }

  'gettext' {
    if ([string]::IsNullOrEmpty($ElementId) -and [string]::IsNullOrEmpty($ElementName)) { Fail 'gettext needs -ElementId (from inspect_ui)' }
    $t = if ($ElementName -and -not $ElementId) { Resolve-NameTarget } else { Resolve-ElementTarget }
    Assert-TargetAllowed $t.hwnd
    if (-not $t.element) { Fail "element '$ElementId' is no longer resolvable; re-run inspect_ui" }
    $got = Get-ElementText $t.element
    if (-not $got) { Fail "element '$ElementId' exposes no Text/Value pattern and has no name" }
    $summary.element = [ordered]@{ id = $ElementId; name = $t.name; control_type = $t.control_type }
    $summary.text = $got.text
    $summary.via = $got.via
    $summary.length = $got.text.Length
    $summary.pointer_moved = $false
  }

  'focus' {
    if ([string]::IsNullOrEmpty($ElementId) -and [string]::IsNullOrEmpty($ElementName)) { Fail 'focus needs -ElementId (from inspect_ui)' }
    $t = if ($ElementName -and -not $ElementId) { Resolve-NameTarget } else { Resolve-ElementTarget }
    Assert-TargetAllowed $t.hwnd
    if (-not $t.element) { Fail "element '$ElementId' is no longer resolvable; re-run inspect_ui" }
    $t.element.SetFocus()
    Start-Sleep -Milliseconds 80
    $hasFocus = $false
    try { $hasFocus = [bool]$t.element.Current.HasKeyboardFocus } catch { }
    $summary.element = [ordered]@{ id = $ElementId; name = $t.name; control_type = $t.control_type }
    $summary.focused = $hasFocus
    $summary.pointer_moved = $false
    if (-not $hasFocus) { $summary.warning = 'SetFocus() returned but HasKeyboardFocus is still false - the window may not be foreground; keyboard input would go elsewhere' }
  }

  'drag' {
    $summary.from = [ordered]@{ x = $X; y = $Y }
    $summary.to = [ordered]@{ x = $X2; y = $Y2 }
    $summary.button = $Button
    $gate = Resolve-PointWindow $X $Y
    if ($gate) { Assert-TargetAllowed $gate.root }
    if ($Mode -eq 'physical') {
      $f = Get-ButtonFlags $Button
      [DshCvcInput]::MoveTo($X, $Y)
      Start-Sleep -Milliseconds 60
      [DshCvcInput]::Mouse($f.down, 0, 0, 0)
      Start-Sleep -Milliseconds 60
      # interpolate: a single jump makes many apps treat the gesture as a click
      $steps = 12
      for ($i = 1; $i -le $steps; $i++) {
        $ix = [int]($X + ($X2 - $X) * $i / $steps)
        $iy = [int]($Y + ($Y2 - $Y) * $i / $steps)
        [DshCvcInput]::MoveTo($ix, $iy)
        Start-Sleep -Milliseconds 20
      }
      Start-Sleep -Milliseconds 60
      [DshCvcInput]::Mouse($f.up, 0, 0, 0)
      $summary.injection = 'physical-sendinput'
      $summary.pointer_moved = $true
    }
    else {
      $summary.virtual_cursor = Move-VirtualPointer $X $Y -Press
      $summary.pointer_moved = $false
      $w = Resolve-PointWindow $X $Y
      if (-not $w) { Fail "no window at ($X,$Y)" }
      $summary.injection = Invoke-PostDrag $w.leaf $X $Y $X2 $Y2
      try { if ($script:vcReady) { [void](Send-Vcursor 'release') } } catch { }
    }
  }

  'scroll' {
    if ($Amount -eq 0) { Fail '-Amount must be non-zero (positive = up)' }
    $notches = [Math]::Abs($Amount)
    if ($notches -gt 60) { $notches = 60 }
    $summary.target = [ordered]@{ x = $X; y = $Y }
    $summary.notches = $notches
    $summary.direction = if ($Amount -gt 0) { 'up' } else { 'down' }
    $gate = Resolve-PointWindow $X $Y
    if ($gate) { Assert-TargetAllowed $gate.root }
    if ($Mode -eq 'physical') {
      [DshCvcInput]::MoveTo($X, $Y)
      Start-Sleep -Milliseconds 40
      $delta = if ($Amount -gt 0) { 120 } else { -120 }
      for ($i = 0; $i -lt $notches; $i++) {
        [DshCvcInput]::Mouse([DshCvcInput]::MOUSEEVENTF_WHEEL, 0, 0, [uint32]($delta -band 0xFFFFFFFF))
        Start-Sleep -Milliseconds 30
      }
      $summary.injection = 'physical-sendinput'
      $summary.pointer_moved = $true
    }
    else {
      $summary.virtual_cursor = Move-VirtualPointer $X $Y
      $summary.pointer_moved = $false
      $w = Resolve-PointWindow $X $Y
      if (-not $w) { Fail "no window at ($X,$Y)" }
      $summary.injection = Invoke-PostScroll $w.leaf $X $Y $(if ($Amount -gt 0) { $notches } else { -$notches })
    }
  }

  'text' {
    if ([string]::IsNullOrEmpty($Text)) { Fail '-Text is empty; nothing to type' }
    # SendInput only reaches the foreground window, so that window is the app
    # being controlled: authorize it, not the one the caller believes it targets.
    Assert-TargetAllowed ([DshCvcInput]::GetForegroundWindow())
    # PATCH(dsh-computer-control) #9: never auto-fill a password field. Adapted
    # from Codex CUA's hand-off guard (UIA IsPassword): the model may type into
    # ordinary fields, but secrets are entered by the user, not by automation.
    # Runs before clipboard or SendInput so a refusal injects nothing.
    $pwdGuard = $false
    try {
      if (Initialize-Uia) {
        $fgEl = [System.Windows.Automation.AutomationElement]::FocusedElement
        if ($null -ne $fgEl) {
          try { if ([bool]$fgEl.Current.IsPassword) { $pwdGuard = $true } } catch { }
        }
      }
    } catch { }
    if ($pwdGuard) {
      Fail 'refusing to type into a password field (UIA IsPassword=true). Leave it for the user to fill, then continue.'
    }
    $usePaste = $false
    if ($Method -eq 'paste') { $usePaste = $true }
    elseif ($Method -eq 'auto' -and $Text.Length -gt 100) { $usePaste = $true }

    if ($usePaste) {
      # Clipboard round-trip: far faster and more reliable than thousands of
      # SendInput packets for long text. Verified before CTRL+V, previous
      # clipboard restored afterwards.
      Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
      $prev = $null
      $prevHad = $false
      try { $prev = [System.Windows.Forms.Clipboard]::GetText(); $prevHad = $true } catch { }
      $clip = Set-ClipboardVerified -Value $Text
      if (-not $clip.ok) {
        $rb = if ($null -eq $clip.readback) { '<null>' } else { '"' + $clip.readback.Substring(0, [Math]::Min(60, $clip.readback.Length)) + '"' }
        Fail ("clipboard does not contain the requested text after $($clip.tries) attempts (read back: $rb). Refusing to send CTRL+V: that would paste whatever the clipboard really holds. Another app may be holding the clipboard open, or a delayed-render owner is fighting for it")
      }
      $summary.clipboard_verified = $true
      $summary.clipboard_tries = $clip.tries
      Send-NamedKey (Resolve-Key 'CTRL')
      Send-NamedKey (Resolve-Key 'V')
      Send-NamedKey (Resolve-Key 'V') -Up
      Send-NamedKey (Resolve-Key 'CTRL') -Up
      Start-Sleep -Milliseconds 80
      if ($prevHad) {
        try { [System.Windows.Forms.Clipboard]::SetText($prev); $summary.clipboard_restored = $true }
        catch { $summary.clipboard_restored = $false }
      }
      $summary.method = 'paste'
    }
    else {
      foreach ($ch in $Text.ToCharArray()) {
        if ($ch -eq "`r") { continue }
        if ($ch -eq "`n") { Send-NamedKey (Resolve-Key 'ENTER'); Start-Sleep -Milliseconds 15; continue }
        [DshCvcInput]::UnicodeChar($ch)
        Start-Sleep -Milliseconds 12
      }
      $summary.method = 'unicode'
    }
    $summary.length = $Text.Length
  }

  'key' {
    if (-not $Key) { Fail '-Key is required for key action' }
    Assert-TargetAllowed ([DshCvcInput]::GetForegroundWindow())
    $mods = @()
    if ($Modifiers) {
      foreach ($m in $Modifiers.Split(',')) {
        if ($m.Trim()) { $mods += (Resolve-Key $m) }
      }
    }
    foreach ($m in $mods) { Send-NamedKey $m; Start-Sleep -Milliseconds 15 }
    $vk = Resolve-Key $Key
    Send-NamedKey $vk
    Start-Sleep -Milliseconds 25
    Send-NamedKey $vk -Up
    # release modifiers in reverse order so the chord unwinds cleanly
    for ($i = $mods.Count - 1; $i -ge 0; $i--) {
      Start-Sleep -Milliseconds 15
      Send-NamedKey $mods[$i] -Up
    }
    $summary.key = $Key
    $summary.modifiers = $Modifiers
    $summary.modifier_count = $mods.Count
  }

  'activate' {
    $target = [IntPtr]::Zero
    $targetTitle = ''
    if ($Handle) {
      $target = if ($Handle -match '^0x') { [IntPtr][Convert]::ToInt64($Handle.Substring(2), 16) } else { [IntPtr][int64]$Handle }
    }
    elseif ($Title) {
      $all = Get-TopLevelWindows
      $match = $all | Where-Object { $_.title -like $Title } | Select-Object -First 1
      if (-not $match) { $match = $all | Where-Object { $_.title -like "*$Title*" } | Select-Object -First 1 }
      if (-not $match) {
        $visible = ($all | ForEach-Object { $_.title }) -join ' | '
        Fail "no window matched '$Title'. Visible titles: $visible"
      }
      $target = $match.handle
    }
    else { Fail 'activate needs -Title or -Handle' }
    # Bringing a window to the front is part of controlling it.
    Assert-TargetAllowed $target

    if ([DshCvcInput]::IsIconic($target)) {
      # SW_RESTORE = 9
      [void][DshCvcInput]::ShowWindow($target, 9)
      Start-Sleep -Milliseconds 250
    }

    # ForceForeground tries plain -> minimize/restore -> attach-to-foreground-thread
    # and returns which strategy won. Verify the outcome independently: a return
    # code is not evidence, GetForegroundWindow is.
    $methodCode = [DshCvcInput]::ForceForeground($target)
    Start-Sleep -Milliseconds 120
    $isFg = [DshCvcInput]::IsForeground($target)
    $methodName = switch ($methodCode) {
      1 { 'plain-setforegroundwindow' }
      2 { 'minimize-restore' }
      3 { 'attach-thread-input' }
      default { 'failed' }
    }
    $summary.foreground_method = $methodName
    $summary.is_foreground = $isFg

    if ($FocusChild) {
      $child = [DshCvcInput]::FocusInputChild($target)
      Start-Sleep -Milliseconds 120
      $summary.focused_child = if ($child -ne [IntPtr]::Zero) { [ordered]@{ handle = [int64]$child; class = [DshCvcInput]::ClassOf($child) } } else { $null }
    }

    if (-not $isFg) {
      Fail "could not bring the window to the foreground (all strategies failed). SendInput events would land in another window, so refusing to continue. Window: '$targetTitle'."
    }
    $targetTitle = Get-WindowTitle $target
    $r = New-Object DshCvcInput+RECT
    [void][DshCvcInput]::GetWindowRect($target, [ref]$r)
    $summary.handle = [int64]$target
    $summary.title = $targetTitle
    $summary.rect = [ordered]@{ left = $r.Left; top = $r.Top; right = $r.Right; bottom = $r.Bottom }
  }

  default { Fail "unhandled action '$Action'" }
}

if ($SettleMs -gt 0) { Start-Sleep -Milliseconds $SettleMs }

$after = New-Object DshCvcInput+POINT
[void][DshCvcInput]::GetCursorPos([ref]$after)
$summary.cursor_after = [ordered]@{ x = $after.X; y = $after.Y }
$summary.dpi_awareness = $dpiAware
$summary.next_step = 'capture.ps1 a fresh frame (or -ClientArea for the target window) and inspect the result visually'

$summary | ConvertTo-Json -Depth 5 -Compress
exit 0









