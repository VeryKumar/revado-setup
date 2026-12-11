<#
.SYNOPSIS
  Sets up a Windows computer to run Revado around the clock. Safe to run again: every step checks first and only
  changes what is missing.

.DESCRIPTION
  Mode Plan  (default) reports what it would change and changes nothing.
  Mode Apply makes the changes.
  Mode Ask   shows the plan, then asks before applying.

  Steps: preflight, folders, shell-history, power, updates, autologon, chrome, python, tailscale, rustdesk, ssh,
  ollama, agekey, watchdog, practice, antivirus. Run a subset with -Only, e.g. -Only power,watchdog

  Where the settings come from, first found wins:
    1. -BundlePath: a client.json from Revado, with an optional "secrets" section
    2. -SetupCode: fetched once from Revado's enrollment address (-EnrollUrl) over HTTPS
    3. client.json (+ bundle.secrets.json) next to this script, as on the first towers
    4. built-in defaults: everything installs; Tailscale and RustDesk wait for a person to sign in or read out the ID
  The local model comes from Detect-Hardware.ps1 and profiles.json unless -ModelProfile is given.
  Written for Windows PowerShell 5.1, which every Windows 10/11 machine has.
#>
[CmdletBinding()]
param(
  [ValidateSet('Plan', 'Apply', 'Ask')][string]$Mode = 'Plan',
  [string]$ConfigPath,
  [string]$SecretsPath,
  [string]$BundlePath,
  [string]$SetupCode,
  [string]$EnrollUrl = 'https://app.revado.ai/api/device-setup',
  [string]$ModelProfile,
  [string[]]$Only
)

$ErrorActionPreference = 'Stop'
# powershell -File passes "-Only a,b" as one string; split it here.
if ($Only) { $Only = @($Only | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
# Windows PowerShell 5.1 leaves $PSScriptRoot empty in parameter defaults, so resolve the script's folder here.
$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $ConfigPath) { $ConfigPath = Join-Path $ScriptDir 'client.json' }
if (-not $SecretsPath) { $SecretsPath = Join-Path $ScriptDir 'bundle.secrets.json' }
$Root = Join-Path $env:ProgramData 'Revado'
$LogDir = Join-Path $Root 'logs'
$BinDir = Join-Path $Root 'bin'
$CfgDir = Join-Path $Root 'config'
$script:Apply = ($Mode -eq 'Apply')
$script:Planned = New-Object System.Collections.ArrayList
$script:Manual = New-Object System.Collections.ArrayList
$script:Problems = New-Object System.Collections.ArrayList

# ---------------------------------------------------------------- helpers
function Say([string]$msg, [string]$color = 'Gray') { Write-Host $msg -ForegroundColor $color; Add-Content -Path $script:LogFile -Value ("{0:s} {1}" -f (Get-Date), $msg) -ErrorAction SilentlyContinue }
function Ok([string]$msg) { Say "  ok    $msg" 'Green' }
function Info([string]$msg) { Say "  info  $msg" 'Gray' }
function Warn([string]$msg) { Say "  WARN  $msg" 'Yellow'; [void]$script:Problems.Add($msg) }
function ManualStep([string]$msg) { Say "  YOU   $msg" 'Cyan'; [void]$script:Manual.Add($msg) }
function Change([string]$what, [scriptblock]$do) {
  if ($script:Apply) { Say "  do    $what" 'White'; & $do }
  else { Say "  would $what" 'White'; [void]$script:Planned.Add($what) }
}
function Want([string]$step) { (-not $Only) -or ($Only -contains $step) }
function Get-Cfg([object]$obj, [string]$path, $default = $null) {
  $cur = $obj
  foreach ($part in $path.Split('.')) {
    if ($null -eq $cur) { return $default }
    $p = $cur.PSObject.Properties[$part]
    if ($null -eq $p) { return $default }
    $cur = $p.Value
  }
  if ($null -eq $cur) { return $default } else { return $cur }
}
function Find-Exe([string[]]$candidates) { foreach ($c in $candidates) { if ($c -and (Test-Path $c)) { return $c } }; return $null }
# Runs a program and returns its exit code and output. Windows PowerShell 5.1 turns a program's error output
# into exceptions when $ErrorActionPreference is Stop, so relax it here.
function Invoke-Native([string]$exe, [string[]]$argv) {
  $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
  try { $out = & $exe @argv 2>&1 | Out-String; return [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out.Trim() } }
  finally { $ErrorActionPreference = $old }
}
# For programs that may open a window and never exit (RustDesk): give up after $seconds.
function Invoke-WithTimeout([string]$exe, [string[]]$argv, [int]$seconds = 20) {
  $p = Start-Process -FilePath $exe -ArgumentList $argv -PassThru -WindowStyle Hidden
  if (-not $p.WaitForExit($seconds * 1000)) { try { $p.Kill() } catch { }; return $false }
  return $true
}
function Install-Winget([string]$id) {
  $wg = Get-Command winget -ErrorAction SilentlyContinue
  if (-not $wg) { Warn "winget is missing, so $id cannot be installed automatically. Install it by hand."; return }
  & winget install --id $id -e --silent --accept-package-agreements --accept-source-agreements | Out-Host
}
function Set-RegDword([string]$path, [string]$name, [int]$value) {
  if (-not (Test-Path $path)) { New-Item -Path $path -Force | Out-Null }
  New-ItemProperty -Path $path -Name $name -Value $value -PropertyType DWord -Force | Out-Null
}
function Get-RegValue([string]$path, [string]$name) {
  try { return (Get-ItemProperty -Path $path -Name $name -ErrorAction Stop).$name } catch { return $null }
}
function Download-Verified([string]$url, [string]$dest, [string]$sha256) {
  Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing
  $h = (Get-FileHash -Path $dest -Algorithm SHA256).Hash.ToLower()
  if ($h -ne $sha256.ToLower()) { Remove-Item $dest -Force; throw "Checksum mismatch for $url" }
}

# ---------------------------------------------------------------- start
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host 'Run this as administrator (the Revado setup wizard does that for you).' -ForegroundColor Red; exit 1 }
foreach ($d in @($Root, $LogDir)) { if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null } }
$script:LogFile = Join-Path $LogDir ("setup-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))

$cfg = $null; $sec = $null; $source = 'defaults'
if ($BundlePath -and (Test-Path $BundlePath)) {
  $cfg = Get-Content $BundlePath -Raw | ConvertFrom-Json; $source = "bundle $BundlePath"
} elseif ($SetupCode) {
  $code = ($SetupCode -replace '[^A-Za-z0-9-]', '')
  $script:EnrollCode = $code
  try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $cfg = Invoke-RestMethod -Uri ("{0}/{1}" -f $EnrollUrl.TrimEnd('/'), $code) -Method Post -Body (@{ computer = $env:COMPUTERNAME } | ConvertTo-Json) -ContentType 'application/json' -TimeoutSec 30
    $source = 'setup code'
  } catch { Write-Host "The setup code could not be checked with Revado ($($_.Exception.Message)). Continuing with defaults." -ForegroundColor Yellow }
} elseif (Test-Path $ConfigPath) {
  $cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json; $source = 'client.json'
  if (Test-Path $SecretsPath) { $sec = Get-Content $SecretsPath -Raw | ConvertFrom-Json }
}
if (-not $cfg) { $cfg = [pscustomobject]@{ client = 'unenrolled' } }
# Secrets travel inside the bundle or the enrollment answer under "secrets"; they are used in memory and never saved.
if (-not $sec -and $cfg.PSObject.Properties['secrets']) { $sec = $cfg.secrets; $cfg.PSObject.Properties.Remove('secrets') }

# The person signed in to the desktop is the account the agents run as, unless the settings name another.
$desktopUser = (Get-CimInstance Win32_ComputerSystem).UserName
if ($desktopUser) { $desktopUser = $desktopUser.Split('\')[-1] }
if (-not $cfg.PSObject.Properties['tower']) { $cfg | Add-Member -NotePropertyName tower -NotePropertyValue ([pscustomobject]@{}) }
if (-not $cfg.tower.PSObject.Properties['agent_user'] -and $desktopUser) { $cfg.tower | Add-Member -NotePropertyName agent_user -NotePropertyValue $desktopUser }

# Hardware decides the local model.
$hw = $null
try { $hw = (& (Join-Path $ScriptDir 'Detect-Hardware.ps1')) | ConvertFrom-Json } catch { }
$profilesFile = @((Join-Path $ScriptDir 'profiles.json'), (Join-Path $ScriptDir '..\config\profiles.json')) | Where-Object { Test-Path $_ } | Select-Object -First 1
$prof = if ($ModelProfile) { $ModelProfile } elseif ($hw) { $hw.profile } else { 'cloud-only' }
$models = @()
if ($profilesFile) { $pp = (Get-Content $profilesFile -Raw | ConvertFrom-Json).profiles | Where-Object { $_.name -eq $prof } | Select-Object -First 1; if ($pp) { $models = @($pp.models) } }
if (-not $cfg.PSObject.Properties['ollama']) {
  $cfg | Add-Member -NotePropertyName ollama -NotePropertyValue ([pscustomobject]@{ enabled = ($models.Count -gt 0); models = $models })
}
$agentHome = if ($cfg.tower.agent_user) { "C:\Users\$($cfg.tower.agent_user)" } else { $env:USERPROFILE }
foreach ($kv in @(@('app_exe', "$agentHome\AppData\Local\Programs\Ollama\ollama app.exe"), @('cli_exe', "$agentHome\AppData\Local\Programs\Ollama\ollama.exe"))) {
  if (-not $cfg.ollama.PSObject.Properties[$kv[0]]) { $cfg.ollama | Add-Member -NotePropertyName $kv[0] -NotePropertyValue $kv[1] }
}
if (-not $cfg.ollama.PSObject.Properties['models']) {
  $m = @(); if ($cfg.ollama.PSObject.Properties['model']) { $m = @($cfg.ollama.model) }
  $cfg.ollama | Add-Member -NotePropertyName models -NotePropertyValue $m
}
# The folders step copies this (secrets removed) to C:\ProgramData\Revado\config\client.json for the watchdog.
$script:ResolvedCfg = Join-Path $env:TEMP ("revado-client-{0}.json" -f $PID)
$cfg | ConvertTo-Json -Depth 6 | Set-Content -Path $script:ResolvedCfg -Encoding UTF8
$ConfigPath = $script:ResolvedCfg
$client = Get-Cfg $cfg 'client' 'unknown'
Get-ChildItem -Path $ScriptDir -File | Unblock-File -ErrorAction SilentlyContinue

Say ("Revado setup for '{0}' on {1}. Mode: {2}. Settings: {3}" -f $client, $env:COMPUTERNAME, $Mode, $source) 'Cyan'
$modelText = if ($models.Count) { $models -join ', ' } else { 'none' }
if ($hw) { Say ("Hardware: {0} GB memory, best graphics memory {1} GB. Local model profile '{2}': {3}" -f $hw.ram_gb, $hw.best_vram_gb, $prof, $modelText) 'Cyan' }

if ($Mode -eq 'Ask') { $script:Apply = $false }

function Invoke-AllSteps {

  # ---------------------------------------------------------- preflight (read only)
  if (Want 'preflight') {
    Say 'Preflight'
    $os = Get-CimInstance Win32_OperatingSystem
    Info ("{0} build {1}, last boot {2:g}" -f $os.Caption, $os.BuildNumber, $os.LastBootUpTime)
    $gpus = Get-CimInstance Win32_VideoController | ForEach-Object { $_.Name }
    Info ("Graphics: {0}" -f ($gpus -join '; '))
    $c = Get-PSDrive -Name C
    $freePct = [math]::Round(100 * $c.Free / ($c.Used + $c.Free))
    if ($freePct -lt 15) { Warn "C: has only $freePct% free" } else { Ok "C: $freePct% free" }
    $bl = $null
    try { $bl = Get-BitLockerVolume -MountPoint 'C:' -ErrorAction Stop } catch { }
    if ($bl -and $bl.ProtectionStatus -eq 'On') { Ok 'Disk encryption (BitLocker) is on for C:' }
    else {
      Warn 'Disk encryption is OFF or unknown for C:. Patient data on this disk is readable if the tower is stolen.'
      if ($os.Caption -match 'Home') {
        ManualStep 'Windows Home has no BitLocker. Look for Settings > Privacy & security > Device encryption; if it is not there, upgrade to Windows Pro and turn on BitLocker with TPM unlock (no PIN, so it still restarts unattended). Save the recovery key in the client vault.'
      } else {
        ManualStep 'Turn on BitLocker with TPM unlock (Control Panel > BitLocker Drive Encryption) and save the recovery key in the client vault.'
      }
    }
    $pending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
    if ($pending) { Info 'A Windows Update restart is pending.' }
    if ($hw) { Change 'save the hardware reading to config\hardware.json' { if (-not (Test-Path $CfgDir)) { New-Item -ItemType Directory -Path $CfgDir -Force | Out-Null }; $hw | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $CfgDir 'hardware.json') -Encoding UTF8 } }
    ManualStep 'In the BIOS, set "Restore on AC power loss" (or "After power failure") to Power On. Software cannot set this.'
  }

  # ---------------------------------------------------------- folders
  if (Want 'folders') {
    Say 'Revado folders'
    foreach ($d in @($BinDir, $CfgDir, (Join-Path $Root 'capture'))) {
      if (Test-Path $d) { Ok "$d exists" } else { Change "create $d" { New-Item -ItemType Directory -Path $d -Force | Out-Null } }
    }
    # Only SYSTEM, Administrators and the agent user may read Revado's folders.
    $agent = Get-Cfg $cfg 'tower.agent_user' $null
    if ($agent -and -not (Get-LocalUser -Name $agent -ErrorAction SilentlyContinue)) { Warn "agent user '$agent' is not a local account on this machine"; $agent = $null }
    Change "restrict $Root to SYSTEM, Administrators$(if ($agent) { ", $agent" })" {
      & icacls $Root /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null
      # Qualify the account: when the computer and the user share a name (BILAL\bilal), a bare name resolves to the computer.
      if ($agent) { $q = if ($agent.Contains('\')) { $agent } else { "$env:COMPUTERNAME\$agent" }; & icacls $Root /grant:r "${q}:(OI)(CI)M" | Out-Null }
    }
    $det = Join-Path $ScriptDir 'Detect-Hardware.ps1'
    if (Test-Path $det) { Change "copy Detect-Hardware.ps1 to $BinDir" { Copy-Item $det $BinDir -Force } }
    $cfgDst = Join-Path $CfgDir 'client.json'
    if ((Test-Path $cfgDst) -and ((Get-FileHash $cfgDst).Hash -eq (Get-FileHash $ConfigPath).Hash)) { Ok 'client.json up to date' }
    else { Change "copy client.json to $CfgDir" { Copy-Item -Path $ConfigPath -Destination $cfgDst -Force } }
  }

  # ---------------------------------------------------------- shell history (passwords typed into PowerShell)
  if ((Want 'shell-history') -and (Get-Cfg $cfg 'tower.clear_shell_history' $true)) {
    Say 'PowerShell history files'
    $files = Get-ChildItem -Path 'C:\Users\*\AppData\Roaming\Microsoft\Windows\PowerShell\PSReadLine\*_history.txt' -ErrorAction SilentlyContinue
    if (-not $files) { Ok 'no saved PowerShell history found' }
    foreach ($f in $files) {
      if ($f.Length -eq 0) { Ok "$($f.FullName) is empty"; continue }
      Change "clear $($f.FullName) ($([math]::Round($f.Length/1KB,1)) KB). It can hold passwords typed at the prompt" { Clear-Content -Path $f.FullName }
    }
    Info 'Command Prompt (cmd) keeps no history file. Its history is gone once the window closes.'
  }

  # ---------------------------------------------------------- power
  if (Want 'power') {
    Say 'Power: never sleep or hibernate on wall power'
    Change 'set sleep and hibernate timeouts on AC power to never' {
      & powercfg /change standby-timeout-ac 0
      & powercfg /change hibernate-timeout-ac 0
    }
    $hib = Get-RegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Power' 'HibernateEnabled'
    if ($hib -eq 0) { Ok 'hibernate (and Fast Startup) already off' }
    else { Change 'turn off hibernate, which also turns off Fast Startup (a frequent cause of half-started services after a restart)' { & powercfg /hibernate off } }
  }

  # ---------------------------------------------------------- Windows Update restarts
  if (Want 'updates') {
    Say 'Windows Update: restart only outside office hours'
    $start = [int](Get-Cfg $cfg 'tower.update_active_hours.start' 6)
    $end = [int](Get-Cfg $cfg 'tower.update_active_hours.end' 23)
    $p = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
    $cur = @((Get-RegValue $p 'SetActiveHours'), (Get-RegValue $p 'ActiveHoursStart'), (Get-RegValue $p 'ActiveHoursEnd'))
    if ($cur[0] -eq 1 -and $cur[1] -eq $start -and $cur[2] -eq $end) { Ok "active hours already ${start}:00-${end}:00" }
    else {
      Change "set active hours ${start}:00-${end}:00 so update restarts happen overnight" {
        Set-RegDword $p 'SetActiveHours' 1
        Set-RegDword $p 'ActiveHoursStart' $start
        Set-RegDword $p 'ActiveHoursEnd' $end
      }
    }
  }

  # ---------------------------------------------------------- automatic sign-in after restart
  if (Want 'autologon') {
    Say 'Automatic sign-in (screen automation needs a signed-in desktop after every restart)'
    $user = Get-Cfg $cfg 'tower.agent_user' $null
    $wl = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
    if (-not $user) { Info 'tower.agent_user not set in client.json; skipping' }
    elseif ((Get-RegValue $wl 'AutoAdminLogon') -eq '1' -and (Get-RegValue $wl 'DefaultUserName') -eq $user) { Ok "already signs in automatically as $user" }
    else {
      Change "turn on automatic sign-in as $user with Microsoft's Autologon tool (stores the password encrypted, not in plain text)" {
        $exe = Join-Path $BinDir 'Autologon64.exe'
        Invoke-WebRequest -Uri 'https://live.sysinternals.com/Autologon64.exe' -OutFile $exe -UseBasicParsing
        $sig = Get-AuthenticodeSignature $exe
        if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Microsoft') { Remove-Item $exe -Force; throw 'Autologon64.exe signature check failed' }
        $pw = Read-Host -AsSecureString "Windows password for $user (leave empty if the account has none)"
        $plain = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($pw))
        & $exe $user $env:COMPUTERNAME $plain /accepteula | Out-Null
        $plain = $null
      }
    }
  }

  # ---------------------------------------------------------- Chrome (the agents work in the signed-in browser)
  if (Want 'chrome') {
    Say 'Google Chrome'
    $chrome = Find-Exe @("$env:ProgramFiles\Google\Chrome\Application\chrome.exe", "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe", "$agentHome\AppData\Local\Google\Chrome\Application\chrome.exe")
    if ($chrome) { Ok "installed ($chrome)" } else { Change 'install Google Chrome' { Install-Winget 'Google.Chrome' } }
    ManualStep 'Open Chrome as the signed-in user and sign in to the office websites Revado will use. Leave Chrome open.'
  }

  # ---------------------------------------------------------- Python (runs Revado's agents)
  if (Want 'python') {
    Say 'Python 3.12'
    $py = Find-Exe @("$env:ProgramFiles\Python312\python.exe")
    if ($py) { Ok "installed ($py)" }
    else { Change 'install Python 3.12 for all users' { & winget install --id Python.Python.3.12 -e --silent --scope machine --accept-package-agreements --accept-source-agreements --override '/quiet InstallAllUsers=1 PrependPath=1 Include_test=0' | Out-Host } }
    $appDir = Join-Path $Root 'agents\app'
    if (Test-Path $appDir) { Ok "$appDir exists" } else { Change "create $appDir (Revado installs its agents here over the private network)" { New-Item -ItemType Directory -Path $appDir -Force | Out-Null } }
  }

  # ---------------------------------------------------------- Tailscale
  if (Want 'tailscale') {
    Say 'Tailscale (private network to Revado)'
    $ts = Find-Exe @("$env:ProgramFiles\Tailscale\tailscale.exe", "${env:ProgramFiles(x86)}\Tailscale\tailscale.exe")
    if (-not $ts) {
      Change 'install Tailscale' { Install-Winget 'Tailscale.Tailscale' }
      $ts = Find-Exe @("$env:ProgramFiles\Tailscale\tailscale.exe")
    }
    if ($ts) {
      $st = $null
      try { $st = (& $ts status --json) | ConvertFrom-Json } catch { }
      if ($st -and $st.BackendState -eq 'Running') {
        Ok ("connected as {0} ({1})" -f $st.Self.HostName, ($st.Self.TailscaleIPs -join ', '))
        Change 'keep Tailscale running when nobody is signed in (unattended mode)' {
          $r = Invoke-Native $ts @('set', '--unattended=true')
          if ($r.Code -ne 0) { Warn "tailscale set --unattended failed: $($r.Out)"; ManualStep 'Tailscale tray icon > Preferences > Run unattended.' }
        }
        if ($st.Self.KeyExpiry) {
          Warn ("this device's Tailscale key expires {0}. When it does, Revado loses the connection." -f $st.Self.KeyExpiry)
          ManualStep 'Tailscale admin console > Machines > this tower > ... > Disable key expiry.'
        } else { Ok 'key expiry is off' }
      } else {
        $key = Get-Cfg $sec 'tailscale_auth_key' $null
        $hostname = Get-Cfg $cfg 'tower.hostname' ("revado-$client")
        $tags = Get-Cfg $cfg 'tower.tailscale_tags' @('tag:revado-cell')
        if ($key) {
          Change "join Revado's network as $hostname with tags $($tags -join ',')" {
            & $ts up --unattended "--auth-key=$key" "--hostname=$hostname" "--advertise-tags=$($tags -join ',')"
          }
        } else { ManualStep 'Tailscale is installed but not signed in, and the bundle has no auth key. Sign in from the tray icon.' }
      }
    }
  }

  # ---------------------------------------------------------- RustDesk
  if (Want 'rustdesk') {
    Say 'RustDesk (screen access; second route in case Tailscale is down)'
    $rd = Find-Exe @("$env:ProgramFiles\RustDesk\rustdesk.exe")
    if (-not $rd) {
      Change 'install RustDesk' { Install-Winget 'RustDesk.RustDesk' }
      $rd = Find-Exe @("$env:ProgramFiles\RustDesk\rustdesk.exe")
    }
    if ($rd) {
      $svc = Get-Service -Name 'RustDesk' -ErrorAction SilentlyContinue
      if ($svc -and $svc.StartType -eq 'Automatic') { Ok "service installed ($($svc.Status))" }
      else { Change 'install RustDesk as an automatic service so it runs before anyone signs in' { [void](Invoke-WithTimeout $rd @('--install-service') 60) } }
      # Direct IP access listens on TCP 21118. Listening = on.
      $direct = Get-NetTCPConnection -LocalPort 21118 -State Listen -ErrorAction SilentlyContinue
      if ($direct) { Ok 'direct connection (port 21118) is on, so Revado can connect over Tailscale' }
      else {
        Change 'turn on direct connection so Revado can connect over Tailscale without RustDesk''s public relay' {
          if (-not (Invoke-WithTimeout $rd @('--option', 'direct-server', 'Y') 20)) { Warn 'RustDesk did not accept --option' }
        }
        ManualStep 'If port 21118 is still closed: RustDesk > Settings > Security > Enable direct IP access.'
      }
      $srv = Get-Cfg $cfg 'rustdesk.server' $null
      $srvKey = Get-Cfg $cfg 'rustdesk.key' ''
      if ($srv) { Change "point RustDesk at Revado's server $srv" { [void](Invoke-WithTimeout $rd @('--config', "host=$srv,key=$srvKey") 20) } }
      $idFile = Join-Path $env:TEMP 'revado-rustdesk-id.txt'
      $p = Start-Process -FilePath $rd -ArgumentList '--get-id' -RedirectStandardOutput $idFile -WindowStyle Hidden -PassThru
      if (-not $p.WaitForExit(15000)) { try { $p.Kill() } catch { } }
      $rid = Get-Content $idFile -ErrorAction SilentlyContinue | Where-Object { $_.Trim() } | Select-Object -First 1
      Remove-Item $idFile -ErrorAction SilentlyContinue
      if ($rid) { Say "  ID    RustDesk ID: $rid" 'Cyan'; [void]$script:Manual.Add("Send Revado this RustDesk ID: $rid") }
      $pw = Get-Cfg $sec 'rustdesk_password' $null
      if ($pw) { Change 'set RustDesk''s permanent password from the bundle' { [void](Invoke-WithTimeout $rd @('--password', $pw) 20) } }
      else { ManualStep 'RustDesk has no permanent password yet. Revado sets one with your setup code, or set it in RustDesk > Settings > Security.' }
    }
  }

  # ---------------------------------------------------------- SSH (commands and logs without opening the screen)
  if (Want 'ssh') {
    Say 'SSH: key login only, Tailscale only'
    $keys = @(Get-Cfg $cfg 'tower.ssh_public_keys' @())
    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
    if ($cap.State -eq 'Installed') { Ok 'OpenSSH Server installed' }
    else { Change 'install OpenSSH Server' { Add-WindowsCapability -Online -Name $cap.Name | Out-Null } }
    $sshd = Get-Service sshd -ErrorAction SilentlyContinue
    if ($sshd -and $sshd.StartType -eq 'Automatic' -and $sshd.Status -eq 'Running') { Ok 'sshd running and starts automatically' }
    else { Change 'start sshd and make it start automatically' { Set-Service sshd -StartupType Automatic; Start-Service sshd } }
    $ak = Join-Path $env:ProgramData 'ssh\administrators_authorized_keys'
    $have = @(); if (Test-Path $ak) { $have = @(Get-Content $ak | Where-Object { $_.Trim() }) }
    $missing = @($keys | Where-Object { $have -notcontains $_ })
    if ($keys.Count -eq 0) { Warn 'tower.ssh_public_keys is empty in client.json' }
    elseif ($missing.Count -eq 0) { Ok "all $($keys.Count) Revado keys present" }
    else {
      Change "add $($missing.Count) Revado key(s) and lock the key file to Administrators and SYSTEM" {
        Set-Content -Path $ak -Value (@($have) + @($missing)) -Encoding ascii
        & icacls $ak /inheritance:r /grant '*S-1-5-32-544:F' '*S-1-5-18:F' | Out-Null
      }
    }
    $sc = Join-Path $env:ProgramData 'ssh\sshd_config'
    if ((Test-Path $sc) -and ((Get-Content $sc) -match '^PasswordAuthentication no')) { Ok 'password login is off' }
    else {
      Change 'turn off password login (keys only)' {
        (Get-Content $sc) -replace '^#?PasswordAuthentication .*', 'PasswordAuthentication no' | Set-Content $sc -Encoding ascii
        Restart-Service sshd
      }
    }
    $rule = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
    $scope = $null; if ($rule) { $scope = ($rule | Get-NetFirewallAddressFilter).RemoteAddress }
    if ($scope -contains '100.64.0.0/10' -or $scope -eq '100.64.0.0/255.192.0.0') { Ok 'firewall allows SSH from Tailscale addresses only' }
    else {
      Change 'limit SSH in the firewall to Tailscale addresses (100.64.0.0/10)' {
        if ($rule) { $rule | Set-NetFirewallRule -RemoteAddress 100.64.0.0/10 }
        else { New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (Tailscale only)' -Direction Inbound -Protocol TCP -LocalPort 22 -RemoteAddress 100.64.0.0/10 -Action Allow | Out-Null }
      }
    }
    if ((Get-RegValue 'HKLM:\SOFTWARE\OpenSSH' 'DefaultShell') -match 'powershell') { Ok 'SSH opens PowerShell' }
    else {
      Change 'make SSH open PowerShell' {
        if (-not (Test-Path 'HKLM:\SOFTWARE\OpenSSH')) { New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' | Out-Null }
        New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -Value "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -PropertyType String -Force | Out-Null
      }
    }
  }

  # ---------------------------------------------------------- Ollama (local model sized to this computer)
  if ((Want 'ollama') -and (Get-Cfg $cfg 'ollama.enabled' $false)) {
    Say ("Ollama (local model; profile '{0}')" -f $prof)
    foreach ($h in @([Environment]::GetEnvironmentVariable('OLLAMA_HOST', 'Machine'), [Environment]::GetEnvironmentVariable('OLLAMA_HOST', 'User'))) {
      if ($h -and $h -notmatch '^(127\.0\.0\.1|localhost)') { Warn "OLLAMA_HOST is '$h', which exposes the model beyond this machine. Remove it unless that is intended." }
    }
    $cli = Get-Cfg $cfg 'ollama.cli_exe' $null
    $app = Get-Cfg $cfg 'ollama.app_exe' $null
    if (-not (Test-Path $cli)) {
      Change "install Ollama for $(Get-Cfg $cfg 'tower.agent_user' 'this user')" {
        $setup = Join-Path $env:TEMP 'OllamaSetup.exe'
        Invoke-WebRequest -Uri 'https://ollama.com/download/OllamaSetup.exe' -OutFile $setup -UseBasicParsing
        $sig = Get-AuthenticodeSignature $setup
        if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'Ollama') { Remove-Item $setup -Force; throw 'OllamaSetup.exe signature check failed' }
        Start-Process -FilePath $setup -ArgumentList '/VERYSILENT', '/NORESTART', '/SUPPRESSMSGBOXES' -Wait
        Remove-Item $setup -Force -ErrorAction SilentlyContinue
      }
    } else { Ok "installed ($cli)" }
    $up = $false
    try { $null = Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/version' -TimeoutSec 5; $up = $true } catch { }
    if (-not $up -and $script:Apply -and (Test-Path $app)) {
      Start-Process -FilePath $app -WindowStyle Hidden
      for ($i = 0; $i -lt 30 -and -not $up; $i++) { Start-Sleep -Seconds 2; try { $null = Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/version' -TimeoutSec 3; $up = $true } catch { } }
    }
    $have = @()
    if ($up) { try { $have = @((Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/tags' -TimeoutSec 5).models | ForEach-Object { $_.name }) } catch { } }
    foreach ($m in @(Get-Cfg $cfg 'ollama.models' @())) {
      if ($have -contains $m) { Ok "model $m present" }
      elseif ($script:Apply -and -not $up) { Warn "Ollama is not answering, so model $m was not downloaded. Run setup again after signing in." }
      else { Change "download model $m (several GB; can take a while)" { $r = Invoke-Native $cli @('pull', $m); if ($r.Code -ne 0) { Warn "ollama pull $m failed: $($r.Out)" } } }
    }
  } elseif (Want 'ollama') { Info ("no local model for profile '{0}'; Revado uses its hosted models" -f $prof) }

  # ---------------------------------------------------------- age key (decrypts this client's credential file)
  if (Want 'agekey') {
    Say 'Credential key (age)'
    $keyFile = Join-Path $CfgDir 'age.key'
    $age = Join-Path $BinDir 'age\age-keygen.exe'
    if (Test-Path $keyFile) {
      $pub = (Get-Content $keyFile | Where-Object { $_ -match '^# public key:' }) -replace '^# public key:\s*', ''
      Ok "key exists. Public key: $pub"
    } else {
      Change 'download age v1.3.2 (checksum pinned) and create this tower''s key' {
        $zip = Join-Path $BinDir 'age.zip'
        Download-Verified 'https://github.com/FiloSottile/age/releases/download/v1.3.2/age-v1.3.2-windows-amd64.zip' $zip 'f48d8f8f9ebe903ab5027ed067652f2cc1db94bc206976430133b905dcd8e8c7'
        Expand-Archive -Path $zip -DestinationPath $BinDir -Force
        Remove-Item $zip -Force
        [void](Invoke-Native $age @('-o', $keyFile))
        & icacls $keyFile /inheritance:r /grant '*S-1-5-18:F' '*S-1-5-32-544:F' | Out-Null
        $pub = (Get-Content $keyFile | Where-Object { $_ -match '^# public key:' }) -replace '^# public key:\s*', ''
        Say "  KEY   Send this public key to Revado: $pub" 'Cyan'
      }
    }
  }

  # ---------------------------------------------------------- watchdog
  if (Want 'watchdog') {
    Say 'Watchdog (every 5 minutes: restart what is down, ping Revado)'
    $src = Join-Path $ScriptDir 'watchdog.ps1'
    $dst = Join-Path $BinDir 'watchdog.ps1'
    $same = (Test-Path $dst) -and ((Get-FileHash $src).Hash -eq (Get-FileHash $dst).Hash)
    if ($same) { Ok 'watchdog.ps1 up to date' } else { Change "copy watchdog.ps1 to $BinDir" { Copy-Item $src $dst -Force } }

    $task = Get-ScheduledTask -TaskPath '\Revado\' -TaskName 'Watchdog' -ErrorAction SilentlyContinue
    if ($task) { Ok 'scheduled task \Revado\Watchdog exists' }
    else {
      Change 'register scheduled task \Revado\Watchdog (SYSTEM, at startup and every 5 minutes)' {
        $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$dst`""
        $t1 = New-ScheduledTaskTrigger -AtStartup
        $t2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
        $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 4) -MultipleInstances IgnoreNew
        Register-ScheduledTask -TaskPath '\Revado\' -TaskName 'Watchdog' -Action $act -Trigger @($t1, $t2) -Settings $set -User 'SYSTEM' -RunLevel Highest | Out-Null
      }
    }

    $user = Get-Cfg $cfg 'tower.agent_user' $null
    $ollamaExe = Get-Cfg $cfg 'ollama.app_exe' $null
    if (Get-Cfg $cfg 'ollama.enabled' $false) {
      $t = Get-ScheduledTask -TaskPath '\Revado\' -TaskName 'Start Ollama' -ErrorAction SilentlyContinue
      if ($t) { Ok 'scheduled task \Revado\Start Ollama exists' }
      elseif (-not $user -or -not $ollamaExe) { Warn 'set tower.agent_user and ollama.app_exe in client.json so the watchdog can restart Ollama' }
      else {
        Change "register \Revado\Start Ollama (runs in $user's session when the watchdog finds Ollama down)" {
          $act = New-ScheduledTaskAction -Execute $ollamaExe
          # A local account must be machine-qualified (BILAL\bilal) or Register-ScheduledTask rejects it.
          $qual = if ($user.Contains('\')) { $user } else { "$env:COMPUTERNAME\$user" }
          $tr = New-ScheduledTaskTrigger -AtLogOn -User $qual
          $pr = New-ScheduledTaskPrincipal -UserId $qual -LogonType Interactive -RunLevel Limited
          Register-ScheduledTask -TaskPath '\Revado\' -TaskName 'Start Ollama' -Action $act -Trigger $tr -Principal $pr | Out-Null
        }
      }
    }
    if (-not (Get-Cfg $cfg 'heartbeat_url' $null)) { Info 'no heartbeat address yet; the watchdog logs locally until Revado sets one' }
  }

  # ---------------------------------------------------------- practice (read only): hours, chairs, open-times source
  if (Want 'practice') {
    Say 'Practice hours and chairs'
    $practice = $null
    try { $practice = (& (Join-Path $ScriptDir 'Discover-Practice.ps1')) | ConvertFrom-Json } catch { Warn "could not read the practice software: $($_.Exception.GetType().Name)" }
    if ($practice) {
      $practice.notes | ForEach-Object { Info $_ }
      if ($practice.hours -and $practice.hours.start) {
        $dn = @{ 1 = 'Mon'; 2 = 'Tue'; 3 = 'Wed'; 4 = 'Thu'; 5 = 'Fri'; 6 = 'Sat'; 7 = 'Sun' }
        $br = (@($practice.hours.breaks) | ForEach-Object { $_ -join '-' }) -join ', '
        Ok ("{0}: {1} {2}-{3}{4}{5}" -f $practice.pms, ((@($practice.hours.days) | ForEach-Object { $dn[[int]$_] }) -join ','), $practice.hours.start, $practice.hours.end,
          $(if ($br) { ", break $br" } else { '' }), $(if (@($practice.hours.occasional_days).Count) { "; sometimes " + (@($practice.hours.occasional_days) -join ',') } else { '' }))
      } else { Info "practice software: $($practice.pms); hours not read" }
      foreach ($k in @($practice.kinds)) { Info ("{0}: chair {1}, {2} min ({3:P0} of {4} visits)" -f $k.kind, (@($k.ops) -join ','), $k.minutes, [double]$k.share, $k.appointments) }
      $pj = Join-Path $CfgDir 'practice.json'
      Change "save what was found to $pj (hours, chairs, appointment-type counts; no patients)" {
        if (-not (Test-Path $CfgDir)) { New-Item -ItemType Directory -Path $CfgDir -Force | Out-Null }
        $practice | ConvertTo-Json -Depth 8 | Set-Content -Path $pj -Encoding UTF8
        # A starting point for the open-times job (Revado's agents\openslots); Revado checks it before turning the job on.
        if ($practice.hours -and $practice.hours.start -and @($practice.kinds).Count) {
          $sugg = [ordered]@{ clinic_id = (Get-Cfg $cfg 'revado.clinic_id' $null); url = (Get-Cfg $cfg 'revado.url' $null); source = "$($practice.pms)-tower"
            horizon_days = 21; us_holidays = $true; closed_dates = @()
            hours = [ordered]@{ days = @($practice.hours.days); start = $practice.hours.start; end = $practice.hours.end; breaks = @($practice.hours.breaks) }
            kinds = @($practice.kinds | ForEach-Object { [ordered]@{ kind = $_.kind; label = ''; ops = @($_.ops); minutes = [int]$_.minutes; step_minutes = [int]$_.minutes } }) }
          $sugg | ConvertTo-Json -Depth 6 | Set-Content -Path (Join-Path $CfgDir 'openslots.suggested.json') -Encoding UTF8
        }
      }
      # Send it with the enrollment so Revado can set the clinic's hours and the open-times job without a call.
      if ($script:EnrollCode -and $script:Apply) {
        try {
          $body = @{ computer = $env:COMPUTERNAME; practice = $practice } | ConvertTo-Json -Depth 8
          Invoke-RestMethod -Uri ("{0}/{1}/practice" -f $EnrollUrl.TrimEnd('/'), $script:EnrollCode) -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 30 | Out-Null
          Ok 'sent the practice hours and chairs to Revado'
        } catch { Info "could not send the practice hours to Revado ($($_.Exception.Message)); Revado reads $pj over SSH instead" }
      } else { ManualStep "Revado: compare $pj with the practice's website, set the clinic hours, and turn on the open-times job." }
    }
  }

  # ---------------------------------------------------------- antivirus (some block Revado's scripts)
  if (Want 'antivirus') {
    Say 'Antivirus'
    $av = @(Get-CimInstance -Namespace root/SecurityCenter2 -ClassName AntivirusProduct -ErrorAction SilentlyContinue | ForEach-Object { $_.displayName })
    if (-not $av) { Info 'no antivirus reported by Windows Security Center' }
    foreach ($a in $av) {
      if ($a -match 'Defender') { Ok $a }
      else {
        Warn "$a is installed. Some antivirus products (Norton 360 among them) stop new scripts from being written to C:\ProgramData\Revado."
        ManualStep "In $a, allow (exclude) the folder C:\ProgramData\Revado so the watchdog and Revado's agents can run."
      }
    }
    if ($script:Apply -and (Want 'watchdog') -and -not (Test-Path (Join-Path $BinDir 'watchdog.ps1'))) { Warn 'watchdog.ps1 is not in the bin folder; an antivirus probably blocked or removed it' }
  }
}

Invoke-AllSteps

if ($Mode -eq 'Ask' -and $script:Planned.Count -gt 0) {
  Write-Host ''
  $answer = Read-Host ("Apply these {0} changes now? Type YES to continue" -f $script:Planned.Count)
  if ($answer -eq 'YES') {
    $script:Apply = $true
    $script:Planned.Clear(); $script:Manual.Clear(); $script:Problems.Clear()
    Invoke-AllSteps
  } else { Say 'Nothing changed.' 'Yellow' }
}

# ---------------------------------------------------------------- summary
Write-Host ''
Say 'Summary' 'Cyan'
if (-not $script:Apply -and $script:Planned.Count -gt 0) { Say ("  {0} change(s) planned. Run with -Mode Apply to make them." -f $script:Planned.Count) }
if ($script:Problems.Count -gt 0) { Say ("  {0} warning(s):" -f $script:Problems.Count) 'Yellow'; $script:Problems | ForEach-Object { Say "    - $_" 'Yellow' } }
if ($script:Manual.Count -gt 0) { Say '  Steps for a person:' 'Cyan'; $script:Manual | Select-Object -Unique | ForEach-Object { Say "    - $_" 'Cyan' } }
Say "  Log: $script:LogFile"
Remove-Item $script:ResolvedCfg -ErrorAction SilentlyContinue

