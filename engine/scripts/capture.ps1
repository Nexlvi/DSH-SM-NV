<#
  capture.ps1 - screen / window / region capture for the DSH computer-vision loop.

  Part of the `computer-vision-control` skill. Writes a PNG to disk so that the
  harness `read_image` tool can commit it into model context.

  Requires: FullLanguage PowerShell + a session that can interact with the
  desktop (danger-full-access / non-service session). Multi-monitor aware:
  coordinates are in virtual-desktop space, origin may be negative.

  Exit 0 on success (JSON on stdout). Non-zero on failure.
#>
[CmdletBinding()]
param(
  # full  = entire virtual desktop (all monitors)
  # window= one top-level window by -Title match or -Handle
  # rect  = explicit -X -Y -Width -Height in virtual-desktop coordinates
  [ValidateSet('full', 'window', 'rect')]
  [string]$Mode = 'full',

  # window mode: case-insensitive substring or wildcard match on the window title
  [string]$Title,

  # window mode: exact HWND (decimal or 0x-prefixed)
  [string]$Handle,

  # window mode: capture the client area only (excludes title bar / borders)
  [switch]$ClientArea,

  # rect mode
  [int]$X = 0,
  [int]$Y = 0,
  [int]$Width = 0,
  [int]$Height = 0,

  # destination PNG path (created, parent dirs auto-created)
  [Parameter(Mandatory = $true)]
  [string]$Out,

  # scale factor, 1.0 = native pixels. Downscaling saves tokens for read_image.
  [double]$Scale = 1.0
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
  [Console]::Error.WriteLine("capture.ps1: $Message")
  # Also emit a parseable failure on stdout: callers that run this script
  # in-process cannot see [Console]::Error (it bypasses PowerShell's 2>&1).
  if ($Message) {
    Write-Output ([ordered]@{ ok = $false; script = 'capture.ps1'; error = $Message } | ConvertTo-Json -Compress)
  }
  exit 2
}

# --- native interop ---------------------------------------------------------
if (-not ('DshCvcNative' -as [type])) {
  Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class DshCvcNative {
  [StructLayout(LayoutKind.Sequential)]
  public struct RECT { public int Left, Top, Right, Bottom; }

  [StructLayout(LayoutKind.Sequential)]
  public struct POINT { public int X, Y; }

  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT r);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr hWnd, out RECT r);
  [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr hWnd, ref POINT p);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr hWnd, System.Text.StringBuilder s, int max);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextLengthW(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr p);
  public delegate bool EnumProc(IntPtr hWnd, IntPtr p);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);

  [DllImport("shcore.dll")] public static extern int SetProcessDpiAwareness(int value);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();

  [DllImport("user32.dll")] public static extern int GetSystemMetrics(int index);
  [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT p);
  [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(POINT p);
  [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr hWnd, uint flags);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr hWnd, System.Text.StringBuilder s, int max);

  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hWnd, IntPtr hdcBlt, uint nFlags);

  [DllImport("dwmapi.dll")]
  public static extern int DwmGetWindowAttribute(IntPtr hwnd, int attr, out int val, int size);

  // DWMWA_CLOAKED = 14: a window owned by another virtual desktop or a suspended
  // UWP app is "cloaked" - visible according to IsWindowVisible but not on screen.
  public static int GetCloaked(IntPtr hWnd) {
    try {
      int v;
      int hr = DwmGetWindowAttribute(hWnd, 14, out v, sizeof(int));
      if (hr != 0) return -1;
      return v;
    } catch { return -1; }
  }
}
'@
}

# DPI awareness: without this, captures are silently downscaled on scaled displays.
$dpiAware = 'unknown'
try { if ([DshCvcNative]::SetProcessDpiAwareness(2) -eq 0) { $dpiAware = 'per-monitor-v2' } } catch { }
if ($dpiAware -eq 'unknown') {
  try { if ([DshCvcNative]::SetProcessDPIAware()) { $dpiAware = 'system' } } catch { }
}

function Get-WindowTitle([IntPtr]$H) {
  $len = [DshCvcNative]::GetWindowTextLengthW($H)
  if ($len -le 0) { return '' }
  $sb = New-Object System.Text.StringBuilder ($len + 1)
  [void][DshCvcNative]::GetWindowTextW($H, $sb, $sb.Capacity)
  return $sb.ToString()
}

function Get-WindowClass([IntPtr]$H) {
  $sb = New-Object System.Text.StringBuilder 256
  [void][DshCvcNative]::GetClassNameW($H, $sb, $sb.Capacity)
  return $sb.ToString()
}

function Get-TopLevelWindows {
  $list = New-Object System.Collections.ArrayList
  $cb = [DshCvcNative+EnumProc] {
    param([IntPtr]$h, [IntPtr]$p)
    if ([DshCvcNative]::IsWindowVisible($h)) {
      $t = Get-WindowTitle $h
      if ($t -ne '') {
        $ownerPid = 0
        [void][DshCvcNative]::GetWindowThreadProcessId($h, [ref]$ownerPid)
        [void]$list.Add([pscustomobject]@{ handle = $h; title = $t; pid = $ownerPid })
      }
    }
    return $true
  }
  [void][DshCvcNative]::EnumWindows($cb, [IntPtr]::Zero)
  return $list
}

# --- resolve the capture rectangle -----------------------------------------
$bounds = New-Object DshCvcNative+RECT
$targetTitle = ''
$targetHandle = [IntPtr]::Zero

if ($Mode -eq 'full') {
  $bounds.Left = [DshCvcNative]::GetSystemMetrics(76)   # SM_XVIRTUALSCREEN
  $bounds.Top = [DshCvcNative]::GetSystemMetrics(77)    # SM_YVIRTUALSCREEN
  $bounds.Right = $bounds.Left + [DshCvcNative]::GetSystemMetrics(78)  # SM_CXVIRTUALSCREEN
  $bounds.Bottom = $bounds.Top + [DshCvcNative]::GetSystemMetrics(79)  # SM_CYVIRTUALSCREEN
}
elseif ($Mode -eq 'rect') {
  if ($Width -le 0 -or $Height -le 0) { Fail '-Width and -Height must be positive in rect mode' }
  $bounds.Left = $X; $bounds.Top = $Y
  $bounds.Right = $X + $Width; $bounds.Bottom = $Y + $Height
}
else {
  # window mode
  if ($Handle) {
    $targetHandle = if ($Handle -match '^0x') { [IntPtr][Convert]::ToInt64($Handle.Substring(2), 16) } else { [IntPtr][int64]$Handle }
  }
  else {
    if (-not $Title) { Fail 'window mode needs -Title or -Handle (or use -Title "" is not accepted; use full mode)' }
    $pattern = $Title
    $candidates = Get-TopLevelWindows | Where-Object { $_.title -like $pattern }
    if (-not $candidates) { $candidates = Get-TopLevelWindows | Where-Object { $_.title -like "*$pattern*" } }
    if (-not $candidates) {
      $visible = (Get-TopLevelWindows | ForEach-Object { $_.title }) -join ' | '
      Fail "no visible top-level window matched '$Title'. Visible titles: $visible"
    }
    # prefer the largest match; foreground window wins ties
    $fg = [DshCvcNative]::GetForegroundWindow()
    $best = $null; $bestArea = -1
    foreach ($c in $candidates) {
      $r = New-Object DshCvcNative+RECT
      if ([DshCvcNative]::GetWindowRect($c.handle, [ref]$r)) {
        $area = ($r.Right - $r.Left) * ($r.Bottom - $r.Top)
        if ($c.handle -eq $fg) { $area += 1 }
        if ($area -gt $bestArea) { $bestArea = $area; $best = $c }
      }
    }
    $targetHandle = $best.handle
  }

  if (-not [DshCvcNative]::GetWindowRect($targetHandle, [ref]$bounds)) {
    Fail "GetWindowRect failed for handle $targetHandle - window may be gone"
  }
  $targetTitle = Get-WindowTitle $targetHandle

  if ($ClientArea) {
    $cr = New-Object DshCvcNative+RECT
    if (-not [DshCvcNative]::GetClientRect($targetHandle, [ref]$cr)) { Fail 'GetClientRect failed' }
    $origin = New-Object DshCvcNative+POINT
    $origin.X = 0; $origin.Y = 0
    if (-not [DshCvcNative]::ClientToScreen($targetHandle, [ref]$origin)) { Fail 'ClientToScreen failed' }
    $bounds.Left = $origin.X; $bounds.Top = $origin.Y
    $bounds.Right = $origin.X + ($cr.Right - $cr.Left)
    $bounds.Bottom = $origin.Y + ($cr.Bottom - $cr.Top)
  }

  if ([DshCvcNative]::IsIconic($targetHandle)) { Fail 'target window is minimized; restore it before capturing' }
}

$capW = $bounds.Right - $bounds.Left
$capH = $bounds.Bottom - $bounds.Top
if ($capW -le 0 -or $capH -le 0) { Fail "resolved capture size is empty ($capW x $capH)" }

# --- occlusion detection ----------------------------------------------------
# CopyFromScreen grabs whatever pixels are on screen at these coordinates, NOT
# the contents of the window we resolved. An obscured window therefore yields a
# frame of whatever covers it - a silently WRONG image, which is far more
# dangerous than an error. Detect it and say so.
$occluded = $false
$occludedBy = ''
$occludedByHandle = $null
$cloaked = $false

if ($Mode -eq 'window') {
  try { if ([DshCvcNative]::GetCloaked($targetHandle) -gt 0) { $cloaked = $true } } catch { }

  $c = New-Object DshCvcNative+POINT
  $c.X = [int]($bounds.Left + $capW / 2)
  $c.Y = [int]($bounds.Top + $capH / 2)
  $hit = [DshCvcNative]::WindowFromPoint($c)
  if ($hit -ne [IntPtr]::Zero -and $hit -ne $targetHandle) {
    $hitRoot = $hit
    # climb to the top-level ancestor for a meaningful comparison
    $guard = 0
    while ($guard -lt 32) {
      $parent = [DshCvcNative]::GetAncestor($hitRoot, 1)  # GA_PARENT
      if ($parent -eq [IntPtr]::Zero -or $parent -eq $hitRoot) { break }
      $hitRoot = $parent
      $guard++
    }
    if ($hitRoot -ne $targetHandle) {
      $occluded = $true
      $occludedByHandle = $hit
      $occludedBy = Get-WindowTitle $hitRoot
      if ($occludedBy -eq '') { $occludedBy = "(untitled, class $(Get-WindowClass $hitRoot))" }
    }
  }
}

# --- grab pixels ------------------------------------------------------------
Add-Type -AssemblyName System.Drawing -ErrorAction Stop

$outW = [int][Math]::Round($capW * $Scale)
$outH = [int][Math]::Round($capH * $Scale)
if ($outW -lt 1) { $outW = 1 }
if ($outH -lt 1) { $outH = 1 }

$bmp = New-Object System.Drawing.Bitmap($outW, $outH, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
$gfx = [System.Drawing.Graphics]::FromImage($bmp)
$gfx.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
$gfx.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality

$source = 'screen'
if ($Mode -eq 'window' -and (-not $ClientArea) -and ($occluded -and -not $cloaked)) {
  # PrintWindow asks the window to render itself into our device context, so the
  # result does not depend on what happens to be on top of it. PW_RENDERFULLCONTENT
  # (0x2) is required for DirectComposition surfaces such as Chrome's.
  $hdc = $gfx.GetHdc()
  $printed = $false
  try {
    $printed = [DshCvcNative]::PrintWindow($targetHandle, $hdc, 0x00000002)
  } catch { $printed = $false }
  finally { $gfx.ReleaseHdc($hdc) }
  if ($printed) { $source = 'printwindow' }
}

if ($source -eq 'screen') {
  $gfx.CopyFromScreen($bounds.Left, $bounds.Top, 0, 0, (New-Object System.Drawing.Size($capW, $capH)), [System.Drawing.CopyPixelOperation]::SourceCopy)
}
$gfx.Dispose()

# --- save (create parent dirs ourselves; System.Drawing will not) ------------
$full = [System.IO.Path]::GetFullPath($Out)
$dir = [System.IO.Path]::GetDirectoryName($full)
if ($dir -and -not [System.IO.Directory]::Exists($dir)) { [void][System.IO.Directory]::CreateDirectory($dir) }
try {
  $bmp.Save($full, [System.Drawing.Imaging.ImageFormat]::Png)
} catch {
  $bmp.Dispose()
  Fail "could not save PNG to '$full': $($_.Exception.Message)"
}
# PATCH(dsh-computer-control) #3: a 32x32 signature for node-side frame diffing,
# plus a foreground-window snapshot. Both are additive; act.ps1's own diff is
# untouched. Must run while $bmp is still alive. See vendored-patches.md.
$sigGrid = 32
$sigPath = $null
try {
  $sigBmp = New-Object System.Drawing.Bitmap($sigGrid, $sigGrid, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
  $sigG = [System.Drawing.Graphics]::FromImage($sigBmp)
  $sigG.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
  $sigG.DrawImage($bmp, 0, 0, $sigGrid, $sigGrid)
  $sigG.Dispose()
  $sigRect = New-Object System.Drawing.Rectangle(0, 0, $sigGrid, $sigGrid)
  $sigData = $sigBmp.LockBits($sigRect, [System.Drawing.Imaging.ImageLockMode]::ReadOnly, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
  $sigBytes = New-Object byte[] ($sigGrid * $sigGrid * 3)
  for ($sigRow = 0; $sigRow -lt $sigGrid; $sigRow++) {
    [System.Runtime.InteropServices.Marshal]::Copy(
      [IntPtr]($sigData.Scan0.ToInt64() + [int64]$sigRow * $sigData.Stride),
      $sigBytes, $sigRow * $sigGrid * 3, $sigGrid * 3)
  }
  $sigBmp.UnlockBits($sigData)
  $sigBmp.Dispose()
  [System.IO.File]::WriteAllBytes($full + '.sig', $sigBytes)
  $sigPath = $full + '.sig'
} catch { $sigPath = $null }

$fgInfo = $null
try {
  $fgH = [DshCvcNative]::GetForegroundWindow()
  if ($fgH -ne [IntPtr]::Zero) {
    $fgPid = [uint32]0
    [void][DshCvcNative]::GetWindowThreadProcessId($fgH, [ref]$fgPid)
    $fgInfo = [ordered]@{
      handle         = ('0x{0:X8}' -f [int64]$fgH)
      handle_decimal = [int64]$fgH
      class          = (Get-WindowClass $fgH)
      title          = (Get-WindowTitle $fgH)
      pid            = [int]$fgPid
    }
  }
} catch { $fgInfo = $null }

$bmp.Dispose()

$info = Get-Item -LiteralPath $full
if ($info.Length -le 0) { Fail "PNG at '$full' is empty" }

$cursor = New-Object DshCvcNative+POINT
[void][DshCvcNative]::GetCursorPos([ref]$cursor)

# --- observation record (coordinate provenance) -----------------------------
# Every frame mints a capture_id and leaves ONE shared record of the newest
# observation. input.ps1 can then refuse a coordinate that cites an older frame
# or falls outside the captured region - the same guarantee Codex's CUA gets
# from its screenshotId. One well-known path, because "the latest observation"
# is a single fact, not a per-directory one.
$captureId = [guid]::NewGuid().ToString('N').Substring(0, 12)
$scaleX = if ($outW -gt 0) { [double]$capW / [double]$outW } else { 1.0 }
$scaleY = if ($outH -gt 0) { [double]$capH / [double]$outH } else { 1.0 }
$obsPath = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\runtime\_last-observation.json'))
try {
  $obsDir = Split-Path -Parent $obsPath
  if (-not [System.IO.Directory]::Exists($obsDir)) { [void][System.IO.Directory]::CreateDirectory($obsDir) }
  [ordered]@{
    capture_id         = $captureId
    at                 = (Get-Date).ToString('o')
    file               = $full
    mode               = $Mode
    captured_rect      = [ordered]@{ left = $bounds.Left; top = $bounds.Top; width = $capW; height = $capH }
    output_size        = [ordered]@{ width = $outW; height = $outH }
    coordinate_mapping = [ordered]@{ scale_x = $scaleX; scale_y = $scaleY }
    window_handle      = if ($targetHandle -ne [IntPtr]::Zero) { [int64]$targetHandle } else { $null }
    window_title       = $targetTitle
  } | ConvertTo-Json -Depth 5 -Compress | Set-Content -LiteralPath $obsPath -Encoding UTF8
} catch { }

$result = [ordered]@{
  ok             = $true
  capture_id     = $captureId
  file           = $full
  mode           = $Mode
  captured_rect  = [ordered]@{ left = $bounds.Left; top = $bounds.Top; width = $capW; height = $capH }
  output_size    = [ordered]@{ width = $outW; height = $outH }
  coordinate_mapping = [ordered]@{
    scale_x = $scaleX
    scale_y = $scaleY
    formula = 'screen = captured_rect.left/top + image_px * scale'
  }
  scale          = $Scale
  dpi_awareness  = $dpiAware
  pixel_source   = $source
  window_title   = $targetTitle
  window_handle  = if ($targetHandle -ne [IntPtr]::Zero) { [int64]$targetHandle } else { $null }
  bytes          = $info.Length
  cursor         = [ordered]@{ x = $cursor.X; y = $cursor.Y }
  # PATCH(dsh-computer-control) #3 (see above)
  signature      = if ($sigPath) { [ordered]@{ file = $sigPath; grid = $sigGrid; width = $outW; height = $outH } } else { $null }
  foreground     = $fgInfo
}

if ($Mode -eq 'window') {
  $result.window_occluded = $occluded
  $result.window_cloaked = $cloaked
  if ($occluded) {
    $result.occluded_by = $occludedBy
    $result.occluded_by_handle = if ($null -ne $occludedByHandle) { [int64]$occludedByHandle } else { $null }
  }
  if ($source -eq 'printwindow') {
    $result.capture_warning = 'Window was obscured; used PrintWindow so the frame shows the target window. DirectComposition/GPU surfaces may render blank in this mode - verify the image content before trusting it.'
  }
  elseif ($occluded -and $ClientArea) {
    $result.capture_warning = 'Window was obscured and -ClientArea forbids PrintWindow. THIS FRAME LIKELY SHOWS A DIFFERENT WINDOW. Activate the target first (input.ps1 -Action activate).'
  }
  elseif ($cloaked) {
    $result.capture_warning = 'Window is cloaked (other virtual desktop or suspended UWP). It is not on screen; the frame may be stale or empty.'
  }
}

$result.next_step = if ($result.Contains('capture_warning')) {
  "read_image the 'file' path, but treat the content as UNVERIFIED until it visibly shows '$targetTitle'"
} else {
  "call read_image on the 'file' path above to bring this frame into model context"
}
$result | ConvertTo-Json -Depth 5 -Compress
exit 0
