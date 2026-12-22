<#
  inspect.ps1 - UI Automation inspection for the DSH computer-vision loop.

  Part of the `computer-vision-control` skill. This is the precision half of the
  loop: capture.ps1 tells you what the screen LOOKS like, inspect.ps1 tells you
  what the UI IS. Prefer an element's rect from here over a pixel you guessed
  from an image whenever a window is a real Win32/WPF/UIA app.

  Two modes:
    -Mode tree     walk the automation tree of a window and list actionable elements
    -Mode point    report which element sits at a screen coordinate

  Requires FullLanguage PowerShell and an interactive desktop session.
  Exit 0 on success. Non-zero on failure.
#>
[CmdletBinding()]
param(
  [ValidateSet('tree', 'point')]
  [string]$Mode = 'tree',

  # tree mode: window title match (substring or wildcard) or exact handle
  [string]$Title,
  [string]$Handle,

  # tree mode: how deep to walk (1 = direct children only)
  [int]$Depth = 6,

  # tree mode: stop after this many reported elements
  [int]$Max = 120,

  # tree mode: only report elements that look actionable
  [switch]$ActionableOnly,

  # tree mode: also list every visible window (a discovery aid)
  [switch]$ListWindows,

  # tree mode: element output format
  #   json    full objects (default)
  #   compact one line per element: #0.3 Button "Save" @1002,504 60x24 enabled uia
  [ValidateSet('json', 'compact')]
  [string]$Format = 'json',

  # tree mode: also report the UIA patterns each element supports. This is the
  # fact that decides whether a background click / setvalue is possible at all.
  [switch]$WithPatterns,

  # point mode: screen coordinate in virtual-desktop space
  [int]$X = 0,
  [int]$Y = 0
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
  [Console]::Error.WriteLine("inspect.ps1: $Message")
  exit 2
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

if (-not ('DshCvcInspect' -as [type])) {
  Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class DshCvcInspect {
  [StructLayout(LayoutKind.Sequential)]
  public struct RECT { public int Left, Top, Right, Bottom; }

  [StructLayout(LayoutKind.Sequential)]
  public struct POINT { public int X, Y; }

  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT r);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr hWnd, System.Text.StringBuilder s, int max);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextLengthW(IntPtr hWnd);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassNameW(IntPtr hWnd, System.Text.StringBuilder s, int max);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr p);
  public delegate bool EnumProc(IntPtr hWnd, IntPtr p);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr hWnd, uint flags);
  [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(POINT p);
  [DllImport("shcore.dll")] public static extern int SetProcessDpiAwareness(int value);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
}
'@
}

$dpiAware = 'unknown'
try { if ([DshCvcInspect]::SetProcessDpiAwareness(2) -eq 0) { $dpiAware = 'per-monitor-v2' } } catch { }
if ($dpiAware -eq 'unknown') { try { if ([DshCvcInspect]::SetProcessDPIAware()) { $dpiAware = 'system' } } catch { } }

Add-Type -AssemblyName UIAutomationClient -ErrorAction Stop
Add-Type -AssemblyName UIAutomationTypes -ErrorAction Stop

$AE = [System.Windows.Automation.AutomationElement]
$TS = [System.Windows.Automation.TreeScope]
$CT = [System.Windows.Automation.ControlType]

function Get-WindowTitle([IntPtr]$H) {
  $len = [DshCvcInspect]::GetWindowTextLengthW($H)
  if ($len -le 0) { return '' }
  $sb = New-Object System.Text.StringBuilder ($len + 1)
  [void][DshCvcInspect]::GetWindowTextW($H, $sb, $sb.Capacity)
  return $sb.ToString()
}

function Get-WindowClass([IntPtr]$H) {
  $sb = New-Object System.Text.StringBuilder 256
  [void][DshCvcInspect]::GetClassNameW($H, $sb, $sb.Capacity)
  return $sb.ToString()
}

function Get-TopLevelWindows {
  $list = New-Object System.Collections.ArrayList
  $cb = [DshCvcInspect+EnumProc] {
    param([IntPtr]$h, [IntPtr]$p)
    if ([DshCvcInspect]::IsWindowVisible($h)) {
      $t = Get-WindowTitle $h
      if ($t -ne '') {
        $ownerPid = 0
        [void][DshCvcInspect]::GetWindowThreadProcessId($h, [ref]$ownerPid)
        [void]$list.Add([pscustomobject]@{
          handle = $h; title = $t; pid = $ownerPid; class = (Get-WindowClass $h)
        })
      }
    }
    return $true
  }
  [void][DshCvcInspect]::EnumWindows($cb, [IntPtr]::Zero)
  return $list
}

function Try-Prop($Element, $Property) {
  try {
    $v = $Element.GetCurrentPropertyValue($Property)
    if ($null -eq $v) { return $null }
    if ($v -eq [System.Windows.Automation.AutomationElement]::NotSupported) { return $null }
    if ($v -is [string] -and $v -eq '') { return $null }
    return $v
  } catch { return $null }
}

# UIA pattern ids, looked up by number: Windows PowerShell 5.1 cannot resolve
# [System.Windows.Automation.LegacyIAccessiblePattern] (measured "Unable to find
# type"), so never reference pattern types by name.
$PATTERN_IDS = [ordered]@{
  invoke          = 10000
  selection       = 10001
  value           = 10002
  rangevalue      = 10003
  scroll          = 10004
  expandcollapse  = 10005
  griditem        = 10006
  selectionitem   = 10010
  text            = 10014
  toggle          = 10015
  window          = 10016
  transformation  = 10017
  legacy          = 10018
}

function Get-ElementPatterns($Element) {
  $found = @()
  $AP = [System.Windows.Automation.AutomationPattern]
  foreach ($k in $PATTERN_IDS.Keys) {
    try {
      $p = $Element.GetCurrentPattern($AP::LookupById($PATTERN_IDS[$k]))
      if ($null -ne $p) { $found += $k }
    } catch { }
  }
  return $found
}

# Decide whether this element can be driven WITHOUT moving the user's cursor.
#   uia-pattern     a UIA pattern exists -> fully background, no cursor
#   window-messages plain Win32/WinForms control -> PostMessage/BM_CLICK works
#   uia-only        Chromium/Electron/Qt: messages are ignored, only UIA works
#   unknown         no evidence either way; the first real click writes the truth
function Get-BackgroundHint([string]$ControlType, [string]$Class, $Patterns) {
  # PATCH(dsh-computer-control) #4: Get-ElementPatterns returns an unrolled array,
  # so an element with exactly ONE pattern arrives here as a bare string and
  # `$Patterns.Count` throws PropertyNotFoundStrict (Set-StrictMode 2.0). That made
  # -WithPatterns crash on any single-pattern control (e.g. a Button with Invoke,
  # the Win11 Notepad Document). Wrap before counting.
  if ($Patterns -and @($Patterns).Count -gt 0) { return 'uia-pattern' }
  if ($Class -match 'Chrome_RenderWidgetHostHWND|Chrome_WidgetWin|MozillaWindowClass|WebViewHost|Electron|Intermediate D3D Window|Qt\d|SunAwtFrame|CEF') {
    return 'uia-only'
  }
  if ($Class -match '^WindowsForms|^#32770|^Button$|^Edit$|^RichEdit|^ComboBox$|^ListBox|^SysListView32|^SysTreeView32|^ToolbarWindow32|^msvb_lib') {
    return 'window-messages'
  }
  if ($ControlType -in @('Button', 'MenuItem', 'ListItem', 'TabItem', 'CheckBox', 'RadioButton', 'Hyperlink')) {
    return 'window-messages'
  }
  return 'unknown'
}

function Describe-Element($Element, [string]$Id = '') {
  $ct = Try-Prop $Element $AE::ControlTypeProperty
  $name = Try-Prop $Element $AE::NameProperty
  $autoId = Try-Prop $Element $AE::AutomationIdProperty
  $cls = Try-Prop $Element $AE::ClassNameProperty
  $enabled = Try-Prop $Element $AE::IsEnabledProperty
  $offscreen = Try-Prop $Element $AE::IsOffscreenProperty
  $r = $null
  try {
    $b = $Element.Current.BoundingRectangle
    # Treat a degenerate or absurdly-sentinel rectangle as "no usable geometry".
    # UIA providers that decline to answer return an empty or wildly negative
    # rect; forwarding that as a click point would send the cursor off-screen.
    if ($b -and -not [double]::IsNaN($b.X) -and -not [double]::IsNaN($b.Y) -and
        -not [double]::IsNaN($b.Width) -and -not [double]::IsNaN($b.Height) -and
        $b.Width -gt 0 -and $b.Height -gt 0 -and
        $b.X -gt -20000 -and $b.Y -gt -20000 -and $b.X -lt 40000 -and $b.Y -lt 40000) {
      $r = $b
    }
  } catch { }

  $ctypeName = if ($ct) { $ct.ProgrammaticName -replace '^ControlType\.', '' } else { '' }
  $patterns = @()
  if ($WithPatterns) { $patterns = Get-ElementPatterns $Element }

  $desc = [ordered]@{}
  if ($Id) { $desc.id = $Id }
  if ($ct) { $desc.control_type = $ctypeName }
  if ($name) { $desc.name = [string]$name }
  if ($autoId) { $desc.automation_id = [string]$autoId }
  if ($cls) { $desc.class = [string]$cls }
  if ($null -ne $enabled) { $desc.enabled = [bool]$enabled }
  if ($null -ne $offscreen) { $desc.offscreen = [bool]$offscreen }
  if ($WithPatterns) {
    $desc.patterns = @($patterns)
    $desc.background_ok = (Get-BackgroundHint $ctypeName ([string]$cls) $patterns)
  }
  if ($r) {
    $cx = [int][Math]::Round($r.X + $r.Width / 2)
    $cy = [int][Math]::Round($r.Y + $r.Height / 2)
    $desc.rect = [ordered]@{
      left = [int][Math]::Round($r.X); top = [int][Math]::Round($r.Y)
      right = [int][Math]::Round($r.X + $r.Width); bottom = [int][Math]::Round($r.Y + $r.Height)
      width = [int][Math]::Round($r.Width); height = [int][Math]::Round($r.Height)
    }
    $desc.click_point = [ordered]@{ x = $cx; y = $cy }
  }
  return $desc
}

# One line per element, designed to be cheap in tokens:
#   #0.3 Button "Save" @1002,504 60x24 enabled patterns=invoke
function Format-ElementCompact($Desc) {
  $id = if ($Desc.Contains('id')) { '#' + $Desc['id'] } else { '#' }
  $type = if ($Desc.Contains('control_type')) { $Desc['control_type'] } else { '?' }
  $name = if ($Desc.Contains('name')) { '"' + $Desc['name'] + '"' } else { '""' }
  $pos = if ($Desc.Contains('click_point')) { '@' + $Desc['click_point']['x'] + ',' + $Desc['click_point']['y'] } else { '@?' }
  $size = if ($Desc.Contains('rect')) { $Desc['rect']['width'].ToString() + 'x' + $Desc['rect']['height'].ToString() } else { '?x?' }
  $flags = ''
  if ($Desc.Contains('enabled') -and -not $Desc['enabled']) { $flags += ' disabled' }
  if ($Desc.Contains('offscreen') -and $Desc['offscreen']) { $flags += ' offscreen' }
  if ($Desc.Contains('patterns') -and $Desc['patterns'].Count -gt 0) { $flags += ' patterns=' + ($Desc['patterns'] -join ',') }
  return "$id $type $name $pos $size$flags"
}

$ACTIONABLE = @(
  'Button', 'Edit', 'ComboBox', 'CheckBox', 'RadioButton', 'Hyperlink', 'MenuItem',
  'TabItem', 'ListItem', 'TreeItem', 'SplitButton', 'Slider', 'Spinner', 'ScrollBar',
  'DataItem', 'HeaderItem', 'Calendar', 'Thumb', 'Text'
)

if ($ListWindows -and $Mode -eq 'tree') {
  $wins = Get-TopLevelWindows | Sort-Object title
  $rows = @()
  foreach ($w in $wins) {
    $r = New-Object DshCvcInspect+RECT
    [void][DshCvcInspect]::GetWindowRect($w.handle, [ref]$r)
    $rows += [ordered]@{
      handle = [int64]$w.handle
      title = $w.title
      class = $w.class
      pid = [int]$w.pid
      rect = [ordered]@{ left = $r.Left; top = $r.Top; width = ($r.Right - $r.Left); height = ($r.Bottom - $r.Top) }
    }
  }
  ([ordered]@{ ok = $true; mode = 'list-windows'; count = $rows.Count; windows = $rows } | ConvertTo-Json -Depth 5 -Compress)
  exit 0
}

if ($Mode -eq 'point') {
  $pt = New-Object DshCvcInspect+POINT
  $pt.X = $X; $pt.Y = $Y
  $h = [DshCvcInspect]::WindowFromPoint($pt)
  if ($h -eq [IntPtr]::Zero) { Fail "no window at ($X,$Y)" }
  $root = [DshCvcInspect]::GetAncestor($h, 2)  # GA_ROOT
  $el = $AE::FromHandle($h)
  $out = [ordered]@{
    ok = $true
    mode = 'point'
    query = [ordered]@{ x = $X; y = $Y }
    window = [ordered]@{
      handle = [int64]$h
      root_handle = [int64]$root
      title = (Get-WindowTitle $root)
      class = (Get-WindowClass $h)
    }
    element = Describe-Element $el
    dpi_awareness = $dpiAware
  }
  $out | ConvertTo-Json -Depth 6 -Compress
  exit 0
}

# --- tree mode --------------------------------------------------------------
if (-not $Title -and -not $Handle) { Fail 'tree mode needs -Title or -Handle (use -ListWindows to discover titles)' }

$target = [IntPtr]::Zero
if ($Handle) {
  $target = if ($Handle -match '^0x') { [IntPtr][Convert]::ToInt64($Handle.Substring(2), 16) } else { [IntPtr][int64]$Handle }
}
else {
  $all = Get-TopLevelWindows
  $match = $all | Where-Object { $_.title -like $Title } | Select-Object -First 1
  if (-not $match) { $match = $all | Where-Object { $_.title -like "*$Title*" } | Select-Object -First 1 }
  if (-not $match) {
    $visible = ($all | ForEach-Object { $_.title }) -join ' | '
    Fail "no window matched '$Title'. Visible titles: $visible"
  }
  $target = $match.handle
}

$rootEl = $AE::FromHandle($target)
if ($null -eq $rootEl) { Fail "UI Automation could not attach to handle $target (elevated app? UIA disabled?)" }

$collected = New-Object System.Collections.ArrayList
$truncated = $false

# Iterative breadth-first walk. A recursive helper would have to smuggle state
# through $script: scope, which is fragile under StrictMode; a work queue is
# both simpler and depth-bounded without recursion limits.
#
# Every element also gets a stable PATH id ("0", "2.1", "2.1.3" = child indexes
# from the window root). A path survives across tool calls - unlike a live UIA
# reference, which dies with the one-shot PowerShell process - so input.ps1 can
# act on an element that inspect.ps1 reported earlier.
$queue = New-Object System.Collections.Queue
$queue.Enqueue([pscustomobject]@{ element = $rootEl; level = 1; path = '' })

while ($queue.Count -gt 0) {
  $node = $queue.Dequeue()
  if ($node.level -gt $Depth) { continue }

  $children = $null
  try { $children = $node.element.FindAll($TS::Children, [System.Windows.Automation.Condition]::TrueCondition) } catch { continue }
  if ($null -eq $children) { continue }

  $ci = 0
  foreach ($child in $children) {
    $path = if ($node.path -eq '') { [string]$ci } else { $node.path + '.' + $ci }
    $ci++
    $d = Describe-Element $child $path
    # StrictMode turns a missing key on an ordered dictionary into a terminating
    # error, so probe with Contains() instead of dot-access.
    $hasType = $d.Contains('control_type')
    $hasName = $d.Contains('name')
    $hasRect = $d.Contains('rect')

    $isActionable = $false
    if ($hasType -and ($ACTIONABLE -contains $d['control_type'])) { $isActionable = $true }
    if ($hasName -and $hasRect) { $isActionable = $true }

    if ((-not $ActionableOnly) -or $isActionable) {
      $d['depth'] = $node.level
      [void]$collected.Add($d)
      if ($collected.Count -ge $Max) { $truncated = $true; break }
    }
    $queue.Enqueue([pscustomobject]@{ element = $child; level = ($node.level + 1); path = $path })
  }
  if ($truncated) { break }
}

# PATCH(dsh-computer-control) #8: Codex-CUA-style structured accessibility
# context. A raw tree alone does not tell the model which control currently has
# keyboard focus or what text is selected; typing without that is a blind
# action. Only report focus that actually lives inside the target window.
$focusedLine = $null
$selectedText = $null
try {
  $fe = $AE::FocusedElement
  if ($null -ne $fe) {
    $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
    $probe = $fe
    $owned = $false
    $guard = 0
    while ($null -ne $probe -and $guard -lt 64) {
      $probeHwnd = [IntPtr]::Zero
      try { $probeHwnd = [IntPtr]$probe.Current.NativeWindowHandle } catch { $probeHwnd = [IntPtr]::Zero }
      if ($probeHwnd -eq $target) { $owned = $true; break }
      try { $probe = $walker.GetParent($probe) } catch { $probe = $null }
      $guard++
    }
    if ($owned) {
      $fType = ''
      $fName = ''
      $fAuto = ''
      $fClass = ''
      $fPassword = $false
      try { $fType = [string]($fe.Current.ControlType.ProgrammaticName -replace '^ControlType\.', '') } catch { }
      try { $fPassword = [bool]$fe.Current.IsPassword } catch { }
      if (-not $fPassword) {
        try { $fName = [string]$fe.Current.Name } catch { }
        try { $fAuto = [string]$fe.Current.AutomationId } catch { }
        # Class names of password edits often contain "EDIT"; do not leak any
        # identifying detail when the provider marked the field as a password.
        try { $fClass = [string]$fe.Current.ClassName } catch { }
      }
      $fBits = @()
      if ($fType) { $fBits += $fType }
      if ($fPassword) {
        $fBits += '[password field: value withheld, typing refused]'
      } else {
        $fBits += ('"' + $fName + '"')
        if ($fAuto) { $fBits += ('#' + $fAuto) }
        if ($fClass) { $fBits += ('.' + $fClass) }
      }
      $focusedLine = ($fBits -join ' ')
      if (-not $fPassword) {
        try {
          $tp = $fe.GetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern)
          $ranges = $tp.GetSelection()
          if ($null -ne $ranges -and $ranges.Count -gt 0) {
            $sel = [string]$ranges[0].GetText(-1)
            if ($sel.Length -gt 0) { $selectedText = $sel }
          }
        } catch { }
      }
    }
  }
} catch { }

$rootRect = $null
try {
  $b = $rootEl.Current.BoundingRectangle
  if ($b -and -not [double]::IsNaN($b.X) -and -not [double]::IsNaN($b.Width) -and
      $b.Width -gt 0 -and $b.Height -gt 0 -and $b.X -gt -20000 -and $b.Y -gt -20000) {
    $rootRect = [ordered]@{ left = [int]$b.X; top = [int]$b.Y; width = [int]$b.Width; height = [int]$b.Height }
  }
} catch { }

$winTitle = Get-WindowTitle $target
$winClass = Get-WindowClass $target
$capturedAt = (Get-Date).ToString('o')

$out = [ordered]@{
  ok = $true
  mode = 'tree'
  window = [ordered]@{
    handle = [int64]$target
    title = $winTitle
    class = $winClass
    rect = $rootRect
  }
  captured_at = $capturedAt
  depth_limit = $Depth
  element_count = $collected.Count
  truncated = $truncated
  actionable_only = [bool]$ActionableOnly
  dpi_awareness = $dpiAware
}
if ($null -ne $focusedLine) { $out.focused_element = $focusedLine }
if ($null -ne $selectedText) { $out.selected_text = $selectedText }

if ($Format -eq 'compact') {
  # ~10 lines of tokens per element instead of ~40: id, type, name, click point,
  # size, and only the flags that change a decision.
  $lines = @()
  foreach ($d in $collected) { $lines += (Format-ElementCompact $d) }
  $out.tree = ($lines -join "`n")
  $out.next_step = 'act with {"action":"click","element":"<id>"} or {"action":"setvalue","element":"<id>","value":"..."}'
}
else {
  $out.elements = $collected
  $out.next_step = 'act with {"action":"click","element":"<id>"} (background, no cursor) or pass a click_point to input.ps1'
}

# Snapshot cache: element ids are paths, so a later input.ps1 call can re-walk the
# tree by path. The cached rect/name is the fallback when the live tree shifted
# slightly (list scrolled, row inserted) - it lets a click still land instead of
# failing outright, while the id's name is checked first.
try {
  $cacheDir = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..\runtime\trees'))
  if (-not [System.IO.Directory]::Exists($cacheDir)) { [void][System.IO.Directory]::CreateDirectory($cacheDir) }
  $snap = [ordered]@{
    hwnd = [int64]$target; title = $winTitle; class = $winClass
    captured_at = $capturedAt; depth = $Depth; elements = $collected
  }
  ($snap | ConvertTo-Json -Depth 8 -Compress) | Set-Content -LiteralPath (Join-Path $cacheDir ("$([int64]$target).json")) -Encoding UTF8
  $out.snapshot = Join-Path $cacheDir ("$([int64]$target).json")
} catch { }

$out | ConvertTo-Json -Depth 6 -Compress
exit 0
