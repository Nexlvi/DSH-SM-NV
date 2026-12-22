# policy.ps1 - per-application authorization for dsh-cvc.
#
# WHY: a computer-use agent is only as safe as the set of windows it will touch.
# Borrowed from copylee711/dsh-computer-use, whose request_access/list_granted
# pair makes the grant explicit per app instead of per session.
#
# Rules, in order:
#   1. DSH itself is never controllable (it is the thing driving us).
#   2. A default deny list (password managers, banking, UAC-ish shells) always wins.
#   3. If DSH_CVC_ALLOW_ALL=1 the allow list is skipped (deny list still applies).
#   4. Otherwise the app must be in the allow list at ~/.dsh-cvc/policy.json.
#
# Usage (also callable from input.ps1 / act.ps1):
#   policy.ps1 -Action status
#   policy.ps1 -Action allow   -App notepad.exe
#   policy.ps1 -Action deny    -App alipay.exe
#   policy.ps1 -Action revoke  -App notepad.exe
#   policy.ps1 -Action assert  -Pid 1234
[CmdletBinding()]
param(
  [ValidateSet('status', 'allow', 'deny', 'revoke', 'assert', 'reset')]
  [string]$Action = 'status',
  [string]$App,
  [int]$ProcessId = 0
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)

function Fail([string]$Message) {
  [Console]::Error.WriteLine("policy.ps1: $Message")
  exit 2
}

$stateDir = Join-Path $env:USERPROFILE '.dsh-cvc'
$policyPath = Join-Path $stateDir 'policy.json'
if (-not (Test-Path -LiteralPath $stateDir)) { [void][System.IO.Directory]::CreateDirectory($stateDir) }

# Hard deny: touching these is always wrong, whatever the user granted.
$ALWAYS_DENY = @(
  'dsh.exe', 'deepseek-harness.exe', 'electron.exe',          # the harness driving us
  '1password.exe', 'keepass.exe', 'keepassxc.exe', 'bitwarden.exe', 'lastpass.exe',
  'lockapp.exe', 'logonui.exe', 'winlogon.exe', 'consent.exe',  # lock screen / UAC
  'credentialuibroker.exe', 'useraccountcontrolsettings.exe'
)

function Read-Policy {
  $default = [ordered]@{ allow = @(); deny = @(); updated_at = $null }
  if (-not (Test-Path -LiteralPath $policyPath)) { return $default }
  try {
    $j = Get-Content -LiteralPath $policyPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $allow = @(); $deny = @()
    if ($j.PSObject.Properties['allow']) { $allow = @($j.allow | Where-Object { $_ }) }
    if ($j.PSObject.Properties['deny']) { $deny = @($j.deny | Where-Object { $_ }) }
    $updated = if ($j.PSObject.Properties['updated_at']) { $j.updated_at } else { $null }
    return [ordered]@{ allow = $allow; deny = $deny; updated_at = $updated }
  } catch { return $default }
}

function Write-Policy($Policy) {
  $Policy.updated_at = (Get-Date).ToString('o')
  ($Policy | ConvertTo-Json -Depth 4) | Set-Content -LiteralPath $policyPath -Encoding UTF8
}

function Normalize-App([string]$Name) {
  if (-not $Name) { return '' }
  $n = $Name.Trim().ToLowerInvariant()
  if (-not $n.EndsWith('.exe')) { $n = $n + '.exe' }
  return $n
}

function Get-ProcessNameOfPid([int]$ProcessId) {
  try { return (Get-Process -Id $ProcessId -ErrorAction Stop).ProcessName.ToLowerInvariant() + '.exe' }
  catch { return '' }
}

# Returns @{ allowed; reason; app }
function Test-AppAllowed([string]$ExeName) {
  $app = Normalize-App $ExeName
  if (-not $app) { return [ordered]@{ allowed = $false; reason = 'unknown-process'; app = '' } }
  if ($ALWAYS_DENY -contains $app) {
    return [ordered]@{ allowed = $false; reason = 'always-deny'; app = $app }
  }
  $pol = Read-Policy
  if ($pol.deny -contains $app) {
    return [ordered]@{ allowed = $false; reason = 'deny-list'; app = $app }
  }
  if ($env:DSH_CVC_ALLOW_ALL -match '^(1|true|yes|on)$') {
    return [ordered]@{ allowed = $true; reason = 'allow-all-env'; app = $app }
  }
  if ($pol.allow -contains $app) {
    return [ordered]@{ allowed = $true; reason = 'granted'; app = $app }
  }
  return [ordered]@{ allowed = $false; reason = 'not-granted'; app = $app }
}

switch ($Action) {
  'status' {
    $pol = Read-Policy
    [ordered]@{
      ok = $true
      policy_path = $policyPath
      allow = @($pol.allow)
      deny = @($pol.deny) + @($ALWAYS_DENY)
      allow_all = ($env:DSH_CVC_ALLOW_ALL -match '^(1|true|yes|on)$')
      updated_at = $pol.updated_at
    } | ConvertTo-Json -Depth 4 -Compress
    exit 0
  }
  'allow' {
    if (-not $App) { Fail '-Action allow needs -App (e.g. notepad.exe)' }
    $app = Normalize-App $App
    if ($ALWAYS_DENY -contains $app) { Fail "$app can never be authorised" }
    $pol = Read-Policy
    if ($pol.allow -notcontains $app) { $pol.allow = @($pol.allow) + $app }
    if ($pol.deny -contains $app) { $pol.deny = @($pol.deny | Where-Object { $_ -ne $app }) }
    Write-Policy $pol
    [ordered]@{ ok = $true; action = 'allow'; app = $app; allow = @($pol.allow) } | ConvertTo-Json -Depth 4 -Compress
    exit 0
  }
  'deny' {
    if (-not $App) { Fail '-Action deny needs -App' }
    $app = Normalize-App $App
    $pol = Read-Policy
    if ($pol.deny -notcontains $app) { $pol.deny = @($pol.deny) + $app }
    $pol.allow = @($pol.allow | Where-Object { $_ -ne $app })
    Write-Policy $pol
    [ordered]@{ ok = $true; action = 'deny'; app = $app; deny = @($pol.deny) } | ConvertTo-Json -Depth 4 -Compress
    exit 0
  }
  'revoke' {
    if (-not $App) { Fail '-Action revoke needs -App' }
    $app = Normalize-App $App
    $pol = Read-Policy
    $pol.allow = @($pol.allow | Where-Object { $_ -ne $app })
    Write-Policy $pol
    [ordered]@{ ok = $true; action = 'revoke'; app = $app; allow = @($pol.allow) } | ConvertTo-Json -Depth 4 -Compress
    exit 0
  }
  'reset' {
    Remove-Item -LiteralPath $policyPath -Force -ErrorAction SilentlyContinue
    [ordered]@{ ok = $true; action = 'reset'; policy_path = $policyPath } | ConvertTo-Json -Compress
    exit 0
  }
  'assert' {
    if (-not $ProcessId) { Fail '-Action assert needs -ProcessId' }
    $exe = Get-ProcessNameOfPid $ProcessId
    $verdict = Test-AppAllowed $exe
    $verdict | ConvertTo-Json -Depth 4 -Compress
    if ($verdict.allowed) { exit 0 } else { exit 3 }
  }
  default { Fail "unhandled action '$Action'" }
}
