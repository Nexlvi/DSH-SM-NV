<#
  act.ps1 - batch action orchestrator for the DSH computer-vision loop.

  This is the "realtime" half of computer-vision-control. capture.ps1/inspect.ps1/
  input.ps1 are all single-shot: one tool call does one thing, so a full
  act-and-verify cycle costs 4-5 model turns (each turn = seconds). act.ps1 runs a
  whole SEQUENCE of actions plus frame capture and frame diffing inside ONE tool
  call, which is what makes desktop control feel live instead of turn-by-turn.

  Contract: execute steps -> capture a verification frame -> compare it with the
  previous frame -> print one JSON. The model then only has to read_image the
  returned `file` to SEE the result of the whole batch.

  Safety model (this script can move the user's real mouse and type real keys):
    1. FAILSAFE: if the mouse is in the top-left 8x8 px corner, every subsequent
       step is aborted. Slam the pointer to the top-left corner to take back
       control. The abort is reported as failsafe_triggered.
    2. PHYSICAL-INPUT GUARD: WH_MOUSE_LL + WH_KEYBOARD_LL hooks watch for REAL
       input (injected events are ignored, so our own injection never self-trips).
       A physical click, ~500 device units of physical motion, or the physical
       Escape key stops the batch -> exit 4 with user_took_over. Escape is the
       same panic key OpenAI's Codex CUA uses. The result reports guard.state
       (armed | unavailable | off); -RequireGuard turns "could not arm" into a
       hard failure instead of a silent unguarded run.
    3. TAKEOVER LATCH: a stop is written to <OutDir>\interrupts\<SessionKey>.json
       and every later act call with the same -SessionKey refuses to inject until
       -ClearInterrupt. A stop must survive the process that observed it.
    4. Kill switch: if $env:DSH_CVC_DISABLED is set to 1/true, the script refuses
       to send any input at all.
    5. No blind bulk typing: there is no "type N times" step.
    6. Every step's result is reported individually, with the per-step duration.
    7. The clipboard is saved and restored around any paste-based step.

  Steps are JSON. Each step is {"action": "...", ...}:
    move    {x,y}
    click   {x,y,button?,count?}
    drag    {x,y,x2,y2,button?}
    scroll  {x,y,amount}
    text    {text, method?, wait?}
    key     {key, modifiers?, repeat?}
    activate{title?|handle?}
    run     {command, wait?}    - spawn a process (pwsh) and wait for the window
    sleep   {ms}
    capture {}                  - take an extra named frame mid-sequence

  usage:
    act.ps1 -Json '[{"action":"click","x":100,"y":200}]'
    act.ps1 -InFile steps.json
    act.ps1 -Json '...' -Capture after -OutDir C:\...\runtime
    act.ps1 -Json '...' -NoDiff

  Exit 0 when every step succeeded, 2 on error, 3 when the failsafe stopped it,
  4 when the human took over (and the session latch is now set), 5 when the batch
  budget ran out before the steps finished.
#>
[CmdletBinding()]
param(
  # JSON array of steps, inline
  [string]$Json,
  # JSON array of steps, from a file
  [string]$InFile,

  # capture a verification frame around the batch
  [ValidateSet('none', 'before', 'after', 'both')]
  [string]$Capture = 'after',

  # where frames and the previous-frame copy live
  [string]$OutDir,

  # name of the verification frame inside OutDir
  [string]$OutName = 'latest.png',

  # skip the pixel diff (saves ~200 ms when you already know what changed)
  [switch]$NoDiff,

  # stop and report on the first failing step
  [switch]$StopOnError,

  # do not enforce the top-left failsafe (use only for non-interactive batches)
  [switch]$NoFailsafe,

  # Before every input step, bring the active foreground window forward. This
  # exists because of a measured failure: SendInput delivers only to the FOREGROUND
  # window, so clicks and typing aimed at a background window silently do nothing
  # while every sender still reports ok. Off by default (it can steal focus from
  # the user); turn it on for unattended runs.
  [switch]$AutoActivate,

  # watchdog: stop the batch when the human grabs the mouse (or presses Escape)
  # mid-run. 500 device units of motion, any physical click, or a physical Escape
  # = takeover, matching Windows-MCP's threshold and Codex's CUA stop key.
  # -NoUserActivityWatch turns the whole guard off.
  [switch]$NoUserActivityWatch,
  [int]$UserActivityUnits = 500,

  # takeover LATCH, ported from Codex's CUA interrupt semantics: when the human
  # stops a batch, the stop reason is written to
  #   <OutDir>\interrupts\<SessionKey>.json
  # and every later act call with the same -SessionKey refuses to inject input
  # until someone clears it. This is what stops an agent from silently resuming
  # after the user said "stop" in a previous turn.
  [string]$SessionKey = 'default',
  # where the latch files live (default: <OutDir>\interrupts)
  [string]$InterruptDir,
  # delete the latch for -SessionKey, then run normally
  [switch]$ClearInterrupt,
  # run anyway even though a latch is present (does NOT clear it)
  [switch]$IgnoreInterrupt,
  # require the physical-input guard: fail instead of injecting unguarded when the
  # low-level hooks cannot be installed. Also implied by DSH_CVC_REQUIRE_GUARD=1.
  [switch]$RequireGuard,
  # explicit override: allow an unguarded run even when -RequireGuard is set
  [switch]$AllowUnguarded,
  # SELF-TEST HOOK. Pretend the human took over with this reason (e.g.
  # "physical_escape"). Real takeover detection needs a non-injected event, which
  # no automation can produce, so the abort+latch chain is proven with this knob.
  [string]$SimulateStop,

  # BATCH BUDGET. 0 = unlimited. When the elapsed time passes this, the remaining
  # steps are skipped with reason "budget_exhausted" and the batch exits 5. Same
  # idea as Codex CUA's per-request x-oai-cua-request-budget-ms: a request that
  # cannot finish in its budget must fail visibly instead of hanging the turn.
  [int]$BudgetMs = 0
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
  [Console]::Error.WriteLine("act.ps1: $Message")
  exit 2
}

# PATCH(dsh-computer-control) #2: a step-level rejection used to call Fail, which
# `exit 2`s with NOTHING on stdout -- the caller lost every step that had already
# run AND the reason the next one did not. Emit the partial batch report, then
# exit with the same code the old bare exit used.
function Fail-Step([string]$Message) {
  [Console]::Error.WriteLine("act.ps1: $Message")
  $partial = New-Object System.Collections.Generic.List[object]
  try { foreach ($r in $script:results) { [void]$partial.Add($r) } } catch { }
  $ran = 0
  $failed = 0
  foreach ($r in $partial) {
    if ($r.Contains('skipped') -and $r['skipped'] -eq $true) { continue }
    $ran++
    if ($r['ok'] -eq $false) { $failed++ }
  }
  $payload = [ordered]@{
    ok          = $false
    results     = $partial
    steps_run   = $ran
    steps_failed = $failed
    failed_step = $script:stepIndex
    error       = $Message
    exit        = 2
    next_step   = 'the step above was rejected BEFORE it ran; the results array holds the steps that did run. Fix the step and retry only the remaining work.'
  }
  try { $payload.elapsed_ms = $script:sw.ElapsedMilliseconds } catch { }
  $payload | ConvertTo-Json -Depth 6 -Compress
  exit 2
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$captureScript = Join-Path $scriptDir 'capture.ps1'
$inputScript = Join-Path $scriptDir 'input.ps1'
foreach ($s in @($captureScript, $inputScript)) {
  if (-not (Test-Path -LiteralPath $s)) { Fail "required sibling script not found: $s" }
}

if (-not $OutDir) { $OutDir = Join-Path $scriptDir '..\runtime' }
$OutDir = [System.IO.Path]::GetFullPath($OutDir)
if (-not [System.IO.Directory]::Exists($OutDir)) { [void][System.IO.Directory]::CreateDirectory($OutDir) }

# --- kill switch ------------------------------------------------------------
if ($env:DSH_CVC_DISABLED -and ($env:DSH_CVC_DISABLED -match '^(1|true|yes|on)$')) {
  Fail 'DSH_CVC_DISABLED is set; refusing to inject any input. Unset it to re-enable desktop control.'
}

# --- takeover latch ---------------------------------------------------------
# Modelled on Codex's Computer Use interrupt file. A stop is not an opinion the
# dead process keeps: it is a fact on disk, so "the user said stop" survives into
# the next turn instead of being forgotten when the batch process exits.
$interruptDir = if ($InterruptDir) { [System.IO.Path]::GetFullPath($InterruptDir) } else { Join-Path $OutDir 'interrupts' }

function Get-InterruptPath([string]$Key) {
  $safe = ($Key -replace '[^A-Za-z0-9._-]', '_')
  if ([string]::IsNullOrWhiteSpace($safe)) { $safe = 'default' }
  return (Join-Path $interruptDir ($safe + '.json'))
}

$interruptPath = Get-InterruptPath $SessionKey

function Read-Interrupt {
  if (-not (Test-Path -LiteralPath $interruptPath)) { return $null }
  try {
    $o = Get-Content -LiteralPath $interruptPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $o) { return [pscustomobject]@{ reason = 'unknown'; at = '' } }
    return $o
  } catch {
    # a corrupt latch still means "stop", never "carry on"
    return [pscustomobject]@{ reason = 'unreadable-latch'; at = '' }
  }
}

function Write-Interrupt([string]$Reason) {
  try {
    if (-not [System.IO.Directory]::Exists($interruptDir)) { [void][System.IO.Directory]::CreateDirectory($interruptDir) }
    [ordered]@{
      reason    = $Reason
      session   = $SessionKey
      at        = (Get-Date).ToString('o')
      pid       = $PID
      cwd       = (Get-Location).Path
    } | ConvertTo-Json -Compress | Set-Content -LiteralPath $interruptPath -Encoding UTF8
    return $true
  } catch { return $false }
}

function Clear-Interrupt {
  try {
    if (Test-Path -LiteralPath $interruptPath) { Remove-Item -LiteralPath $interruptPath -Force }
    return $true
  } catch { return $false }
}

$clearedInterrupt = $null
if ($ClearInterrupt) {
  $clearedInterrupt = Read-Interrupt
  [void](Clear-Interrupt)
}

if (-not $IgnoreInterrupt) {
  $latchedNow = Read-Interrupt
  if ($latchedNow) {
    [ordered]@{
      ok               = $false
      interrupted      = $true
      steps_run        = 0
      steps_failed     = 0
      session          = $SessionKey
      results          = @()
      interrupt        = [ordered]@{
        reason  = [string]$latchedNow.reason
        at      = [string]$latchedNow.at
        file    = $interruptPath
        cleared = $false
      }
      next_step        = 'a previous batch was stopped by the human and the latch is still set, so NOTHING was injected. Tell the user, then call act again with clearInterrupt:true (or a different sessionKey) only after they agree to resume.'
    } | ConvertTo-Json -Depth 6 -Compress
    exit 4
  }
}

# StrictMode makes $step.missing throw, so every optional field goes through this.
function Prop($Obj, [string]$Name, $Default = $null) {
  if ($null -eq $Obj) { return $Default }
  $p = $Obj.PSObject.Properties[$Name]
  if ($null -eq $p) { return $Default }
  if ($null -eq $p.Value) { return $Default }
  return $p.Value
}
function HasProp($Obj, [string]$Name) {
  if ($null -eq $Obj) { return $false }
  return ($null -ne $Obj.PSObject.Properties[$Name])
}

# --- parse steps ------------------------------------------------------------
$raw = $null
if ($InFile) {
  if (-not (Test-Path -LiteralPath $InFile)) { Fail "step file not found: $InFile" }
  $raw = Get-Content -LiteralPath $InFile -Raw -Encoding UTF8
} elseif ($Json) {
  $raw = $Json
} else {
  Fail 'pass -Json or -InFile with an array of steps'
}
try { $parsed = $raw | ConvertFrom-Json } catch { Fail "steps are not valid JSON: $($_.Exception.Message)" }
# ConvertFrom-Json hands back the array itself or a single object depending on the
# input; wrapping with @() around a pipeline result would double-wrap the array and
# every $step would silently be the whole array. Normalise explicitly instead.
$steps = New-Object 'System.Collections.Generic.List[object]'
if ($parsed -is [System.Array]) {
  foreach ($s in $parsed) {
    if ($s -is [System.Array]) { foreach ($s2 in $s) { $steps.Add($s2) } } else { $steps.Add($s) }
  }
} else {
  $steps.Add($parsed)
}
if ($steps.Count -eq 0) { Fail 'no steps supplied' }
foreach ($s in $steps) {
  if (-not (HasProp $s 'action')) { Fail "every step needs an 'action' field; got: $($s | ConvertTo-Json -Compress)" }
}

# --- shared user32 helpers (failsafe probe) ---------------------------------
if (-not ('DshCvcAct' -as [type])) {
  Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class DshCvcAct {
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
  [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT p);
  [DllImport("shcore.dll")] public static extern int SetProcessDpiAwareness(int value);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr hWnd, System.Text.StringBuilder s, int max);
  public static string TitleOf(IntPtr h) {
    System.Text.StringBuilder sb = new System.Text.StringBuilder(512);
    GetWindowTextW(h, sb, 512);
    return sb.ToString();
  }
}
'@
}
try { [void][DshCvcAct]::SetProcessDpiAwareness(2) } catch { try { [void][DshCvcAct]::SetProcessDPIAware() } catch { } }

function Get-ForegroundWindowInfo {
  $h = [DshCvcAct]::GetForegroundWindow()
  if ($h -eq [IntPtr]::Zero) { return $null }
  return [pscustomobject]@{ handle = [int64]$h; title = [DshCvcAct]::TitleOf($h) }
}

function Get-CursorXY {
  $p = New-Object DshCvcAct+POINT
  [void][DshCvcAct]::GetCursorPos([ref]$p)
  return @{ x = $p.X; y = $p.Y }
}

# Failsafe: top-left 8x8 of the virtual desktop.
function Test-Failsafe {
  if ($NoFailsafe) { return $false }
  $c = Get-CursorXY
  return ($c.x -ge -1 -and $c.x -le 7 -and $c.y -ge -1 -and $c.y -le 7)
}

# --- clipboard save/restore (only touched when a paste step runs) -----------
$clipSaved = $false
$clipPrev = $null
function Save-Clipboard {
  if ($script:clipSaved) { return }
  try {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    if ([System.Windows.Forms.Clipboard]::ContainsText()) { $script:clipPrev = [System.Windows.Forms.Clipboard]::GetText() }
    $script:clipSaved = $true
  } catch { $script:clipSaved = $true }
}
function Restore-Clipboard {
  if (-not $script:clipSaved) { return }
  try { if ($null -ne $script:clipPrev) { [System.Windows.Forms.Clipboard]::SetText($script:clipPrev) } } catch { }
}

# --- invoke a sibling script and parse its JSON -----------------------------
# NOTE: the hashtable parameter must NOT be named $Args - that collides with
# PowerShell's automatic $Args and turns the call into a remaining-arguments bind.
function Invoke-Step {
  param(
    [Parameter(Mandatory = $true)][string]$Script,
    [Parameter(Mandatory = $true)][hashtable]$Params
  )
  # Splat a NAME->VALUE hashtable: PowerShell then binds each key to the matching
  # parameter. An ordered string array ("-X", "5", ...) is order-dependent and can
  # bind a flag as the value, which produced "the argument -Action does not belong
  # to the set ..." during development.
  $splat = @{}
  foreach ($k in $Params.Keys) {
    $v = $Params[$k]
    if ($v -is [switch] -or $v -is [bool]) { if ($v) { $splat[$k] = $true } }
    else { $splat[$k] = $v }
  }
  $out = & $Script @splat 2>&1
  $code = $LASTEXITCODE
  $text = ($out | Out-String).Trim()
  $json = $null
  foreach ($line in ($text -split "`r?`n")) {
    $t = $line.Trim()
    if ($t.StartsWith('{') -and $t.EndsWith('}')) {
      try { $json = $t | ConvertFrom-Json } catch { }
    }
  }
  return [pscustomobject]@{ exit = $code; raw = $text; json = $json }
}

# --- frame capture + diff ---------------------------------------------------
Add-Type -AssemblyName System.Drawing -ErrorAction Stop

function Get-FrameSignature([string]$Path, [int]$Grid = 32) {
  # Downscale to Grid x Grid and return the raw pixel bytes + step size, so two
  # frames can be compared cheaply without keeping both bitmaps in memory.
  $src = [System.Drawing.Image]::FromFile($Path)
  try {
    $bmp = New-Object System.Drawing.Bitmap($Grid, $Grid, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.DrawImage($src, 0, 0, $Grid, $Grid)
    $g.Dispose()
    $rect = New-Object System.Drawing.Rectangle(0, 0, $Grid, $Grid)
    $data = $bmp.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::ReadOnly, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
    $bytes = New-Object byte[] ($data.Stride * $Grid)
    [System.Runtime.InteropServices.Marshal]::Copy($data.Scan0, $bytes, 0, $bytes.Length)
    $bmp.UnlockBits($data)
    $stride = $data.Stride
    $bmp.Dispose()
    return [pscustomobject]@{ bytes = $bytes; stride = $stride; grid = $Grid; w = $src.Width; h = $src.Height }
  } finally { $src.Dispose() }
}

function Compare-FrameSignatures($A, $B, [int]$Threshold = 24) {
  if ($null -eq $A -or $null -eq $B) { return $null }
  if ($A.grid -ne $B.grid) { return $null }
  $g = $A.grid
  $changedCells = 0
  $sum = 0.0
  $maxDelta = 0
  $minX = $g; $minY = $g; $maxX = -1; $maxY = -1
  for ($y = 0; $y -lt $g; $y++) {
    for ($x = 0; $x -lt $g; $x++) {
      $o = $y * $A.stride + $x * 3
      $d = [Math]::Abs([int]$A.bytes[$o] - [int]$B.bytes[$o]) +
           [Math]::Abs([int]$A.bytes[$o + 1] - [int]$B.bytes[$o + 1]) +
           [Math]::Abs([int]$A.bytes[$o + 2] - [int]$B.bytes[$o + 2])
      $d = [int]($d / 3)
      $sum += $d
      if ($d -gt $maxDelta) { $maxDelta = $d }
      if ($d -gt $Threshold) {
        $changedCells++
        if ($x -lt $minX) { $minX = $x }
        if ($y -lt $minY) { $minY = $y }
        if ($x -gt $maxX) { $maxX = $x }
        if ($y -gt $maxY) { $maxY = $y }
      }
    }
  }
  $cells = $g * $g
  # map changed cells back to pixels of the ORIGINAL frame
  $sx = $A.w / $g
  $sy = $A.h / $g
  return [ordered]@{
    changed_percent = [Math]::Round(100.0 * $changedCells / $cells, 2)
    mean_delta      = [Math]::Round($sum / $cells, 2)
    max_delta       = $maxDelta
    changed_bbox    = if ($maxX -ge 0) {
      [ordered]@{
        x      = [int][Math]::Floor($minX * $sx)
        y      = [int][Math]::Floor($minY * $sy)
        width  = [int][Math]::Ceiling(($maxX - $minX + 1) * $sx)
        height = [int][Math]::Ceiling(($maxY - $minY + 1) * $sy)
      }
    } else { $null }
  }
}

function Capture-Frame([string]$OutPath) {
  $r = Invoke-Step -Script $captureScript -Params @{ Mode = 'full'; Out = $OutPath }
  if ($r.exit -ne 0 -or -not $r.json) { return $null }
  return $r.json
}

$lastFramePath = Join-Path $OutDir '_last.png'
$prevSigPath = Join-Path $OutDir '_last.sig.json'

# ---------------------------------------------------------------------------
# physical-user watchdog (ported from Windows-MCP's control_hooks idea)
# ---------------------------------------------------------------------------
# Background injection never touches the pointer or the input queue, so ANY
# physical mouse event during a batch is the human. A low-level hook (WH_MOUSE_LL)
# ignores injected events, accumulates motion path length with a 500 ms segment
# gap (Windows-MCP's semantics: 500 device units, hypot accumulation), and flips
# TookOver when the human clearly grabbed the mouse - or pressed any button.
# The batch then stops instead of clicking over whatever they are doing.
if (-not ('DshCvcUserActivity' -as [type])) {
  Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;

public static class DshCvcUserActivity {
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
  [StructLayout(LayoutKind.Sequential)] public struct MSLLHOOKSTRUCT { public POINT pt; public uint mouseData, flags, time; public IntPtr extra; }
  [StructLayout(LayoutKind.Sequential)] public struct KBDLLHOOKSTRUCT { public uint vkCode, scanCode, flags, time; public IntPtr extra; }
  [StructLayout(LayoutKind.Sequential)] public struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam, lParam; public uint time; public POINT pt; }

  delegate IntPtr HookProc(int code, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] static extern IntPtr SetWindowsHookExW(int idHook, HookProc fn, IntPtr hMod, uint tid);
  [DllImport("user32.dll")] static extern bool UnhookWindowsHookEx(IntPtr h);
  [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr h, int code, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] static extern int GetMessageW(out MSG m, IntPtr h, uint a, uint b);
  [DllImport("user32.dll")] static extern bool TranslateMessage(ref MSG m);
  [DllImport("user32.dll")] static extern IntPtr DispatchMessageW(ref MSG m);
  [DllImport("user32.dll")] static extern bool PostThreadMessageW(uint tid, uint msg, IntPtr w, IntPtr l);
  [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
  [DllImport("kernel32.dll")] static extern IntPtr GetModuleHandleW(string n);

  const int WH_MOUSE_LL = 14;
  const int WH_KEYBOARD_LL = 13;
  const uint WM_QUIT = 0x0012;
  const uint WM_KEYDOWN = 0x0100;
  const uint WM_SYSKEYDOWN = 0x0104;
  const uint LLMHF_INJECTED = 0x00000001;
  const uint LLKHF_INJECTED = 0x00000010;
  const uint VK_ESCAPE = 0x1B;

  static HookProc mouseProc, keyProc;
  static IntPtr mouseHook = IntPtr.Zero;
  static IntPtr keyHook = IntPtr.Zero;
  static Thread thread;
  static uint threadId;
  static readonly ManualResetEvent ready = new ManualResetEvent(false);
  static volatile string stopReason;
  static volatile bool watchKeys = true;
  static double accum;
  static int lastX, lastY;
  static long lastTicks;
  static int threshold = 500;
  static int segmentMs = 500;

  // One nullable reason for the whole stop: null means "the human is still
  // hands-off". Kept as a string so callers can tell WHY the batch died
  // (physical_click / physical_motion / physical_escape).
  public static string StopReason { get { return stopReason; } }
  public static bool TookOver { get { return stopReason != null; } }
  public static double Accumulated { get { return accum; } }
  public static bool MouseArmed { get { return mouseHook != IntPtr.Zero; } }
  public static bool KeyboardArmed { get { return keyHook != IntPtr.Zero; } }

  public static void Reset() { stopReason = null; accum = 0; lastTicks = 0; }

  public static bool Start(int thresholdUnits, int segmentGapMs) { return Start(thresholdUnits, segmentGapMs, true); }

  public static bool Start(int thresholdUnits, int segmentGapMs, bool keyboard) {
    if (mouseHook != IntPtr.Zero || keyHook != IntPtr.Zero) return MouseArmed;
    threshold = thresholdUnits > 0 ? thresholdUnits : 500;
    segmentMs = segmentGapMs > 0 ? segmentGapMs : 500;
    watchKeys = keyboard;
    Reset();
    ready.Reset();
    thread = new Thread(Loop);
    thread.IsBackground = true;
    thread.Start();
    ready.WaitOne(2500);
    return MouseArmed;
  }

  // Called by the guard thread, or by a test/other component that decides the
  // human took over. First reason wins so the original cause is not masked.
  public static void MarkStop(string reason) {
    if (reason == null || reason.Length == 0) reason = "user_took_over";
    if (stopReason == null) stopReason = reason;
  }

  static void Loop() {
    mouseProc = MouseCallback;
    keyProc = KeyCallback;
    threadId = GetCurrentThreadId();
    IntPtr mod = GetModuleHandleW(null);
    mouseHook = SetWindowsHookExW(WH_MOUSE_LL, mouseProc, mod, 0);
    if (watchKeys) keyHook = SetWindowsHookExW(WH_KEYBOARD_LL, keyProc, mod, 0);
    ready.Set();
    if (mouseHook == IntPtr.Zero && keyHook == IntPtr.Zero) return;
    MSG msg;
    while (GetMessageW(out msg, IntPtr.Zero, 0, 0) > 0) { TranslateMessage(ref msg); DispatchMessageW(ref msg); }
    if (mouseHook != IntPtr.Zero) { UnhookWindowsHookEx(mouseHook); mouseHook = IntPtr.Zero; }
    if (keyHook != IntPtr.Zero) { UnhookWindowsHookEx(keyHook); keyHook = IntPtr.Zero; }
  }

  static IntPtr MouseCallback(int code, IntPtr w, IntPtr l) {
    if (code >= 0) {
      try {
        MSLLHOOKSTRUCT d = (MSLLHOOKSTRUCT)Marshal.PtrToStructure(l, typeof(MSLLHOOKSTRUCT));
        uint msg = (uint)(int)w;
        if ((d.flags & LLMHF_INJECTED) == 0) {
          if (msg == 0x0201 || msg == 0x0204 || msg == 0x0207) MarkStop("physical_click");
          long now = Stopwatch.GetTimestamp();
          long freq = Stopwatch.Frequency;
          if (lastTicks != 0 && (now - lastTicks) * 1000.0 / freq <= segmentMs) {
            double dx = d.pt.X - lastX, dy = d.pt.Y - lastY;
            accum += Math.Sqrt(dx * dx + dy * dy);
            if (accum >= threshold) MarkStop("physical_motion");
          }
          lastX = d.pt.X; lastY = d.pt.Y; lastTicks = now;
        }
      } catch { }
    }
    return CallNextHookEx(mouseHook, code, w, l);
  }

  // Codex's CUA uses the physical Escape key as the panic stop. Injected events
  // are ignored, exactly like the mouse path, so our own SendInput keystrokes
  // can never trip the guard.
  static IntPtr KeyCallback(int code, IntPtr w, IntPtr l) {
    if (code >= 0) {
      try {
        KBDLLHOOKSTRUCT d = (KBDLLHOOKSTRUCT)Marshal.PtrToStructure(l, typeof(KBDLLHOOKSTRUCT));
        uint msg = (uint)(int)w;
        if ((d.flags & LLKHF_INJECTED) == 0 && (msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN) && d.vkCode == VK_ESCAPE) {
          MarkStop("physical_escape");
        }
      } catch { }
    }
    return CallNextHookEx(keyHook, code, w, l);
  }

  public static void Stop() {
    if (threadId != 0) PostThreadMessageW(threadId, WM_QUIT, IntPtr.Zero, IntPtr.Zero);
    if (thread != null) { thread.Join(1500); thread = null; }
    threadId = 0;
  }
}
'@
}

function Send-VcursorCmd([string]$Line) {
  # best-effort: the pill is cosmetic feedback, never a reason to fail a batch
  try {
    $c = New-Object System.IO.Pipes.NamedPipeClientStream('.', 'dsh-cvc-vcursor', [System.IO.Pipes.PipeDirection]::InOut)
    try {
      $c.Connect(250)
      $sw2 = New-Object System.IO.StreamWriter($c, (New-Object System.Text.UTF8Encoding($false)))
      $sw2.NewLine = "`n"; $sw2.AutoFlush = $true
      $sr = New-Object System.IO.StreamReader($c, [System.Text.Encoding]::UTF8)
      $sw2.WriteLine($Line)
      [void]$sr.ReadLine()
      return $true
    } finally { $c.Dispose() }
  } catch { return $false }
}

$results = New-Object System.Collections.ArrayList
$failsafeHit = $false
$userTookOver = $false
$userStopReason = $null
$budgetHit = $false
$lastPill = ''
$stepIndex = 0
$sw = [Diagnostics.Stopwatch]::StartNew()
$stepError = $null

# optional "before" frame
$beforeInfo = $null
if ($Capture -in @('before', 'both')) {
  try {
    $beforeInfo = Capture-Frame (Join-Path $OutDir '_before.png')
    if ($beforeInfo) { $beforeInfo | ConvertTo-Json -Depth 5 -Compress | Set-Content -LiteralPath $prevSigPath -Encoding UTF8 }
  } catch { }
}

# The newest observation this batch can honestly cite: the before-frame if we
# just took one, otherwise whatever capture.ps1 last recorded on disk.
$currentCaptureId = $null
if ($beforeInfo -and $beforeInfo.PSObject.Properties['capture_id']) { $currentCaptureId = [string]$beforeInfo.capture_id }
if (-not $currentCaptureId) {
  try {
    $obsFile = Join-Path $scriptDir '..\runtime\_last-observation.json'
    if (Test-Path -LiteralPath $obsFile) {
      $obs = Get-Content -LiteralPath $obsFile -Raw -Encoding UTF8 | ConvertFrom-Json
      if ($obs -and $obs.PSObject.Properties['capture_id']) { $currentCaptureId = [string]$obs.capture_id }
    }
  } catch { }
}

# --- arm the physical-input guard ------------------------------------------
# A guard that silently fails to install is worse than no guard: the caller
# believes it is protected. Codex's CUA refuses to continue in that case; we
# report it in the result and only hard-fail when the caller asked for it.
$guardState = if ($NoUserActivityWatch) { 'off' } else { 'unavailable' }
$guardMouse = $false
$guardKeyboard = $false
$guardNote = $null
if (-not $NoUserActivityWatch) {
  $armed = $false
  try { $armed = [DshCvcUserActivity]::Start($UserActivityUnits, 500, $true) } catch { $armed = $false }
  if ($armed) {
    $guardState = 'armed'
    $guardMouse = [DshCvcUserActivity]::MouseArmed
    $guardKeyboard = [DshCvcUserActivity]::KeyboardArmed
  } else {
    $requireGuard = [bool]$RequireGuard -or ($env:DSH_CVC_REQUIRE_GUARD -match '^(1|true|yes|on)$')
    if ($requireGuard -and -not $AllowUnguarded) {
      Fail 'the physical-input guard (WH_MOUSE_LL / WH_KEYBOARD_LL) could not be installed, so a human takeover would go undetected. Pass -AllowUnguarded to inject anyway, or -NoUserActivityWatch to say you do not want a guard.'
    }
    $guardNote = 'the low-level input hooks did not arm, so physical mouse/keyboard takeover was NOT detected during this run'
  }
}
if ($SimulateStop) { [DshCvcUserActivity]::MarkStop($SimulateStop) }

$null = Send-VcursorCmd ("pill act: " + $steps.Count + " step(s)")

try {

foreach ($step in $steps) {
  if (-not $step.action) { Fail-Step "step $stepIndex has no 'action'" }

  if ($failsafeHit) {
    [void]$results.Add([ordered]@{ index = $stepIndex; action = $step.action; ok = $false; skipped = $true; reason = 'failsafe_triggered' })
    $stepIndex++
    continue
  }
  $liveStop = $null
  try { $liveStop = [DshCvcUserActivity]::StopReason } catch { $liveStop = $null }
  if ($userTookOver -or $liveStop) {
    if (-not $userTookOver) { $userTookOver = $true; $userStopReason = $liveStop }
    [void]$results.Add([ordered]@{ index = $stepIndex; action = $step.action; ok = $false; skipped = $true; reason = 'user_took_over'; stop_reason = $userStopReason })
    $stepIndex++
    continue
  }
  if (Test-Failsafe) {
    $failsafeHit = $true
    [void]$results.Add([ordered]@{ index = $stepIndex; action = $step.action; ok = $false; skipped = $true; reason = 'failsafe_triggered' })
    $stepIndex++
    continue
  }

  if ($budgetHit) {
    [void]$results.Add([ordered]@{ index = $stepIndex; action = $step.action; ok = $false; skipped = $true; reason = 'budget_exhausted' })
    $stepIndex++
    continue
  }
  if ($BudgetMs -gt 0 -and $sw.ElapsedMilliseconds -ge $BudgetMs) {
    $budgetHit = $true
    [void]$results.Add([ordered]@{ index = $stepIndex; action = $step.action; ok = $false; skipped = $true; reason = 'budget_exhausted' })
    $stepIndex++
    continue
  }

  $t0 = $sw.ElapsedMilliseconds
  $entry = [ordered]@{ index = $stepIndex; action = $step.action; ok = $true }
  $inv = $null
  $fatal = $false

  # AutoActivate: bring the window that owns the foreground (or the one named by
  # the step) to the front before injecting. Only meaningful for PHYSICAL steps:
  # background injection (UI Automation / window messages) deliberately does not
  # need - and must not take - the foreground. Off by default.
  if ($AutoActivate -and ($step.action -in @('move', 'click', 'drag', 'scroll', 'text', 'key')) -and
      ([string](Prop $step 'mode' 'auto')) -eq 'physical') {
    $actArgs = @{ Action = 'activate' }
    if (HasProp $step 'activate') { $actArgs.Title = [string](Prop $step 'activate' '') }
    elseif (HasProp $step 'window') { $actArgs.Title = [string](Prop $step 'window' '') }
    else {
      # default: the current foreground window (activate by its own handle)
      $fgw = Get-ForegroundWindowInfo
      if ($fgw) { $actArgs.Handle = [string]$fgw.handle }
    }
    if ($actArgs.ContainsKey('Title') -or $actArgs.ContainsKey('Handle')) {
      $aa = Invoke-Step -Script $inputScript -Params $actArgs
      $entry.auto_activate = if ($aa.json) { [string](Prop $aa.json 'foreground_method' '') } else { 'failed' }
    }
  }

  # Pointer steps default to BACKGROUND injection: UI Automation / window
  # messages, which never move the user's cursor and never take the foreground.
  # mode:"physical" is the explicit opt-in that restores the old behaviour.
  $stepMode = [string](Prop $step 'mode' 'auto')
  $mouseArgs = @{ Mode = $stepMode }
  if (HasProp $step 'hwnd') { $mouseArgs.Hwnd = [string](Prop $step 'hwnd' '') }
  if (Prop $step 'allowPhysical' $false) { $mouseArgs.AllowPhysical = $true }
  if ((HasProp $step 'virtual') -and ((Prop $step 'virtual' $true) -eq $false)) { $mouseArgs.NoVirtualCursor = $true }
  if (HasProp $step 'settleMs') { $mouseArgs.SettleMs = [int](Prop $step 'settleMs' 120) }
  # Coordinate provenance: "captureId":"<id>" cites an exact frame;
  # "provenance":true (or "captureId":"auto") pins the newest frame this batch
  # knows about, which turns a stale-frame click into a hard refusal.
  $stepCapture = [string](Prop $step 'captureId' '')
  if (-not $stepCapture -and (Prop $step 'provenance' $false)) { $stepCapture = 'auto' }
  if ($stepCapture) {
    if ($stepCapture -eq 'auto') {
      $stepCapture = if ($currentCaptureId) { $currentCaptureId } else { '' }
      if (-not $stepCapture) {
        Fail-Step "step $stepIndex asked for provenance but this batch has no capture to cite; add a 'capture' step first (or pass -Capture before) or give an explicit captureId"
      }
    }
    $mouseArgs.CaptureId = $stepCapture
  }

  switch ($step.action) {
    'move'   {
      $a = $mouseArgs.Clone(); $a.Action = 'move'; $a.X = (Prop $step 'x' 0); $a.Y = (Prop $step 'y' 0)
      $inv = Invoke-Step -Script $inputScript -Params $a
    }
    'click'  {
      $a = $mouseArgs.Clone(); $a.Action = 'click'; $a.X = (Prop $step 'x' 0); $a.Y = (Prop $step 'y' 0)
      if (HasProp $step 'element') { $a.ElementId = [string](Prop $step 'element' '') }
      if (HasProp $step 'name') { $a.ElementName = [string](Prop $step 'name' '') }
      if (HasProp $step 'button') { $a.Button = Prop $step 'button' }
      if (HasProp $step 'count') { $a.Count = [int](Prop $step 'count' 1) }
      $inv = Invoke-Step -Script $inputScript -Params $a
    }
    'drag'   {
      $a = $mouseArgs.Clone(); $a.Action = 'drag'
      if (HasProp $step 'element') { $a.ElementId = [string](Prop $step 'element' '') }
      if (HasProp $step 'name') { $a.ElementName = [string](Prop $step 'name' '') }
      $a.X = (Prop $step 'x' 0); $a.Y = (Prop $step 'y' 0); $a.X2 = (Prop $step 'x2' 0); $a.Y2 = (Prop $step 'y2' 0)
      if (HasProp $step 'button') { $a.Button = Prop $step 'button' }
      $inv = Invoke-Step -Script $inputScript -Params $a
    }
    'scroll' {
      $a = $mouseArgs.Clone(); $a.Action = 'scroll'; $a.X = (Prop $step 'x' 0); $a.Y = (Prop $step 'y' 0)
      $a.Amount = [int](Prop $step 'amount' 3)
      $inv = Invoke-Step -Script $inputScript -Params $a
    }
    'setvalue' {
      if (-not (HasProp $step 'element')) { Fail-Step "step $stepIndex 'setvalue' needs 'element' (an id from inspect_ui)" }
      $a = $mouseArgs.Clone(); $a.Action = 'setvalue'
      $a.ElementId = [string](Prop $step 'element' '')
    if (HasProp $step 'name') { $a.ElementName = [string](Prop $step 'name' '') }
      $a.Value = [string](Prop $step 'value' '')
      $inv = Invoke-Step -Script $inputScript -Params $a
    }
    'gettext' {
      if (-not (HasProp $step 'element')) { Fail-Step "step $stepIndex 'gettext' needs 'element'" }
      $a = $mouseArgs.Clone(); $a.Action = 'gettext'
      $a.ElementId = [string](Prop $step 'element' '')
    if (HasProp $step 'name') { $a.ElementName = [string](Prop $step 'name' '') }
      $inv = Invoke-Step -Script $inputScript -Params $a
    }
    'focus' {
      if (-not (HasProp $step 'element')) { Fail-Step "step $stepIndex 'focus' needs 'element'" }
      $a = $mouseArgs.Clone(); $a.Action = 'focus'
      $a.ElementId = [string](Prop $step 'element' '')
    if (HasProp $step 'name') { $a.ElementName = [string](Prop $step 'name' '') }
      $inv = Invoke-Step -Script $inputScript -Params $a
    }
    'text'   {
      $txt = [string](Prop $step 'text' '')
      if ([string]::IsNullOrEmpty($txt)) { Fail-Step "step $stepIndex 'text' needs a non-empty 'text'" }
      $method = [string](Prop $step 'method' 'auto')
      if ($method -eq 'paste' -or ($method -eq 'auto' -and $txt.Length -gt 100)) { Save-Clipboard }
      $a = @{ Action = 'text'; Text = $txt }
      if (HasProp $step 'method') { $a.Method = $method }
      if (HasProp $step 'wait') { $a.SettleMs = [int](Prop $step 'wait' 120) }
      $inv = Invoke-Step -Script $inputScript -Params $a
    }
    'key'    {
      $keyName = [string](Prop $step 'key' '')
      if (-not $keyName) { Fail-Step "step $stepIndex 'key' needs 'key'" }
      $a = @{ Action = 'key'; Key = $keyName }
      if (HasProp $step 'modifiers') { $a.Modifiers = [string](Prop $step 'modifiers' '') }
      if (HasProp $step 'wait') { $a.SettleMs = [int](Prop $step 'wait' 120) }
      $rep = [int](Prop $step 'repeat' 1)
      if ($rep -lt 1) { $rep = 1 }
      if ($rep -gt 50) { Fail-Step "step $stepIndex 'repeat' must be <= 50" }
      for ($i = 0; $i -lt $rep; $i++) {
        $inv = Invoke-Step -Script $inputScript -Params $a
        if ($inv.exit -ne 0) { break }
      }
      if ($rep -gt 1) { $entry.repeat = $rep }
    }
    'activate' {
      $a = @{ Action = 'activate' }
      if (HasProp $step 'title') { $a.Title = [string](Prop $step 'title' '') }
      if (HasProp $step 'handle') { $a.Handle = [string](Prop $step 'handle' '') }
      $inv = Invoke-Step -Script $inputScript -Params $a
    }
    'run' {
      # launch a program, optionally wait for a matching window title to appear
      $cmd = [string](Prop $step 'command' '')
      if (-not $cmd) { Fail-Step "step $stepIndex 'run' needs 'command'" }
      # Launching is a system state change, and the launched program cannot be
      # authorized before it exists. Refuse the hard-deny set up front so the
      # agent cannot start (and then drive) the harness or a password manager.
      $neverLaunch = @(
        'dsh.exe', 'deepseek-harness.exe', 'deepseek harness.exe', 'electron.exe',
        '1password.exe', 'keepass.exe', 'keepassxc.exe', 'bitwarden.exe', 'lastpass.exe',
        'lockapp.exe', 'logonui.exe', 'winlogon.exe', 'consent.exe',
        'credentialuibroker.exe', 'useraccountcontrolsettings.exe'
      )
      $policyPath = Join-Path $env:USERPROFILE '.dsh-cvc\policy.json'
      if (Test-Path -LiteralPath $policyPath) {
        try {
          $pol = Get-Content -LiteralPath $policyPath -Raw -Encoding UTF8 | ConvertFrom-Json
          if ($pol.PSObject.Properties['deny']) {
            foreach ($d in @($pol.deny)) { if ($d) { $neverLaunch += ([string]$d).ToLower() } }
          }
        } catch { }
      }
      $firstToken = ((($cmd.Trim()) -split '\s+')[0]).Trim('"', "'")
      $launchLeaf = ''
      try { $launchLeaf = [System.IO.Path]::GetFileName($firstToken).ToLower() } catch { $launchLeaf = $firstToken.ToLower() }
      if ($launchLeaf -and ($neverLaunch -contains $launchLeaf)) {
        Fail-Step "step $stepIndex 'run' refused: '$launchLeaf' is on the never-controllable list"
      }
      # pwsh (PowerShell 7) is NOT installed on every machine - this one only has
      # Windows PowerShell 5.1, where Start-Process -FilePath 'pwsh' dies with
      # "The system cannot find the file specified". Resolve the shell we have.
      $shell = if (Get-Command pwsh -ErrorAction SilentlyContinue) { 'pwsh' } else { 'powershell.exe' }
      Start-Process -FilePath $shell -ArgumentList @('-NoProfile', '-Command', $cmd) -WindowStyle Hidden | Out-Null
      $entry.command = $cmd
      $entry.shell = $shell
      $wantTitle = [string](Prop $step 'waitForTitle' '')
      $maxMs = [int](Prop $step 'wait' 6000)
      if ($wantTitle) {
        $wsw = [Diagnostics.Stopwatch]::StartNew()
        $found = $false
        while ($wsw.ElapsedMilliseconds -lt $maxMs) {
          Start-Sleep -Milliseconds 200
          $w = Invoke-Step -Script (Join-Path $scriptDir 'inspect.ps1') -Params @{ Mode = 'tree'; ListWindows = $true }
          if ($w.json) {
            $hit = $w.json.windows | Where-Object { $_.title -like $wantTitle } | Select-Object -First 1
            if ($hit) { $found = $true; $entry.window = [ordered]@{ title = $hit.title; handle = $hit.handle }; break }
          }
        }
        $entry.window_appeared = $found
        $entry.waited_ms = $wsw.ElapsedMilliseconds
        if (-not $found) { $entry.warning = "no window matching '$wantTitle' appeared within ${maxMs}ms" }
      } else {
        Start-Sleep -Milliseconds 400
      }
    }
    'sleep'  { $ms = [int](Prop $step 'ms' 200); Start-Sleep -Milliseconds $ms; $entry.ms_slept = $ms }
    'capture' {
      $x = Capture-Frame (Join-Path $OutDir ("step{0:d2}.png" -f $stepIndex))
      $entry.captured = if ($x) { $x.file } else { $null }
      # A mid-batch capture becomes the newest observation, so later steps can
      # cite it with "provenance":true instead of a hand-copied id.
      if ($x -and $x.PSObject.Properties['capture_id']) {
        $currentCaptureId = [string]$x.capture_id
        $entry.capture_id = $currentCaptureId
      }
    }
    default { Fail-Step "step $stepIndex has unknown action '$($step.action)'" }
  }

  if ($inv -and $inv.exit -ne 0) {
    $entry.ok = $false
    # Prefer the child's own words. Its stderr is invisible here (it writes via
    # [Console]::Error, which bypasses 2>&1), so the script also prints a JSON
    # failure line; without this the step reported error:"" and the reason vanished.
    $msg = ''
    # The parsed error field IS the message; raw stdout also contains that JSON
    # line, so prefer the field first and never nest JSON inside JSON.
    if ($inv.json -and $inv.json.PSObject.Properties['error'] -and $inv.json.error) { $msg = [string]$inv.json.error }
    if (-not $msg -and $inv.raw) { $msg = [string]$inv.raw }
    if (-not $msg) { $msg = "step script exited $($inv.exit) with no diagnostic" }
    $entry.error = $msg
    $fatal = $true
  }
  elseif ($inv -and $inv.json) {
    # surface the useful fields without dumping the whole result
    foreach ($k in @('cursor_after', 'handle', 'title', 'method', 'length', 'notches', 'key',
                     'injection', 'pointer_moved', 'virtual_cursor', 'element',
                     'capture_id', 'coordinate_provenance', 'window',
                     'clipboard_verified', 'clipboard_tries', 'clipboard_restored',
                     # PATCH(dsh-computer-control) #1: "read it back" evidence was being
                     # dropped here, so gettext/setvalue/activate results arrived with the
                     # verdict missing. See docs/research/vendored-patches.md.
                     'text', 'via', 'value', 'focused', 'is_foreground',
                     'foreground_method', 'focused_child', 'direction', 'button',
                     'count', 'target', 'verify_with', 'warning', 'modifiers',
                     'modifier_count', 'dpi_awareness', 'rect')) {
      if ($inv.json.PSObject.Properties[$k]) { $entry[$k] = $inv.json.$k }
    }
  }
  $entry.ms = $sw.ElapsedMilliseconds - $t0
  [void]$results.Add($entry)
  if ($fatal -and $StopOnError) { break }
  $stepIndex++
}

} catch {
  $stepError = $_.Exception.Message
}

if ($userTookOver -and -not $userStopReason) {
  try { $userStopReason = [DshCvcUserActivity]::StopReason } catch { }
  if (-not $userStopReason) { $userStopReason = 'user_took_over' }
}
try { [DshCvcUserActivity]::Stop() } catch { }
$null = Send-VcursorCmd 'pillhide'
# On a stop the synthetic pointer goes away too: leaving it parked on screen
# after the human grabbed control reads as if the agent is still working.
if ($userTookOver) { $null = Send-VcursorCmd 'hide' }

Restore-Clipboard

# --- verification frame + diff ---------------------------------------------
$frame = $null
$diff = $null
if ($Capture -ne 'none') {
  # keep a copy of the previous latest frame so the diff has something to compare
  $latestPath = Join-Path $OutDir $OutName
  $hadPrev = Test-Path -LiteralPath $latestPath
  if ($hadPrev) { Copy-Item -LiteralPath $latestPath -Destination $lastFramePath -Force }

  $frame = Capture-Frame $latestPath
  if ($frame -and $hadPrev -and -not $NoDiff) {
    try {
      $A = Get-FrameSignature $lastFramePath
      $B = Get-FrameSignature $latestPath
      $diff = Compare-FrameSignatures $A $B
    } catch { $diff = $null }
  }
}

$ran = 0; $failed = 0
foreach ($r in $results) {
  $isSkipped = $r.Contains('skipped') -and $r['skipped'] -eq $true
  if (-not $isSkipped) { $ran++ }
  if (-not $isSkipped -and $r['ok'] -eq $false) { $failed++ }
}
# A stopped batch is not a success, even though no step "failed": the steps that
# were skipped never ran, so ok stays false and the caller cannot mistake it.
$ok = ($failed -eq 0) -and ($null -eq $stepError) -and (-not $userTookOver) -and (-not $failsafeHit) -and (-not $budgetHit)

$summary = [ordered]@{
  ok                = [bool]$ok
  steps_run         = $ran
  steps_failed      = $failed
  failsafe_triggered = $failsafeHit
  elapsed_ms        = $sw.ElapsedMilliseconds
  results           = $results
  guard             = [ordered]@{
    state          = $guardState
    mouse_hook     = $guardMouse
    keyboard_hook  = $guardKeyboard
    threshold_units = $UserActivityUnits
    stop_keys      = @('Escape')
  }
}
if ($guardNote) { $summary.guard.note = $guardNote }
if ($BudgetMs -gt 0) { $summary.budget_ms = $BudgetMs }
if ($budgetHit) { $summary.budget_exhausted = $true }
if ($clearedInterrupt) { $summary.interrupt_cleared = [string]$clearedInterrupt.reason }
if ($stepError) { $summary.step_error = $stepError }

if ($beforeInfo -and $beforeInfo.PSObject.Properties['file']) { $summary.before_frame = $beforeInfo.file }
if ($frame) {
  if ($frame.PSObject.Properties['file']) { $summary.file = $frame.file }
  $summary.frame = [ordered]@{
    captured_rect = $frame.captured_rect
    output_size   = $frame.output_size
    pixel_source  = $frame.pixel_source
    bytes         = $frame.bytes
    cursor        = $frame.cursor
  }
  if ($frame.PSObject.Properties['capture_id']) { $summary.frame.capture_id = [string]$frame.capture_id }
  if ($frame.PSObject.Properties['coordinate_mapping']) { $summary.frame.coordinate_mapping = $frame.coordinate_mapping }
  # PATCH(dsh-computer-control) #3b: expose the end-of-batch foreground window.
  if ($frame.PSObject.Properties['foreground']) { $summary.frame.foreground = $frame.foreground }
  # A batch that captured nothing around the steps (Capture=none) still has the
  # latch/guard facts; nothing else to add here.
}
if ($diff) {
  $summary.frame_diff = $diff
  if ($diff.changed_percent -lt 0.05) {
    $summary.frame_diff.verdict = 'screen did not visibly change - the action probably missed, or the target was already in this state'
  } else {
    $summary.frame_diff.verdict = 'screen changed; the changed_bbox is where to look next'
  }
}

if ($userTookOver) {
  # Persist the stop BEFORE reporting, so the next act call in the same session
  # cannot silently resume. Clearing it is an explicit, separate decision.
  $latched = Write-Interrupt $userStopReason
  $summary.user_took_over = $true
  $summary.interrupt = [ordered]@{
    reason  = $userStopReason
    latched = [bool]$latched
    session = $SessionKey
    file    = if ($latched) { $interruptPath } else { $null }
  }
  $summary.next_step = 'the human took the mouse/keyboard (or pressed Escape) mid-batch, so the remaining steps were NOT executed and the session latch is now set. Report what was done, ask before resuming, then call act with clearInterrupt:true.'
  $summary | ConvertTo-Json -Depth 6 -Compress
  exit 4
}

if ($failsafeHit) {
  $summary.next_step = 'FAILSAFE: the pointer was in the top-left corner, so remaining steps were NOT executed. Ask the user before resuming.'
  $summary | ConvertTo-Json -Depth 6 -Compress
  exit 3
}

if ($budgetHit) {
  $summary.next_step = "BUDGET: the batch used its $BudgetMs ms budget, so the remaining steps were NOT executed. Split the work into smaller batches or raise the budget; do not assume the skipped steps happened."
  $summary | ConvertTo-Json -Depth 6 -Compress
  exit 5
}

$summary.next_step = if ($summary.Contains('file')) {
  'read_image the "file" path to SEE the result of this batch, then decide the next batch'
} else {
  'no frame captured; inspect the results array'
}
$summary | ConvertTo-Json -Depth 6 -Compress
if ($ok) { exit 0 } else { exit 2 }
