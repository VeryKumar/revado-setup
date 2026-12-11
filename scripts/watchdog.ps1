<#
  Revado watchdog. Runs as SYSTEM at startup and every 5 minutes (registered by Install-RevadoTower.ps1).
  1. Restarts Tailscale, RustDesk and sshd if they are stopped.
  2. Asks the agent user's session to start Ollama if it is not answering.
  3. Checks the Open Dental database server is reachable.
  4. Pings heartbeat_url (healthchecks.io) with a short status: no patient data, only names of checks and numbers.
  5. Sends the same status to Revado (revado.heartbeat_url) with this computer's device token, when it was set up
     with a setup code. The token is in config\device.token, encrypted for this machine (DPAPI); Revado can revoke it.
  Logs to C:\ProgramData\Revado\logs\watchdog-YYYYMM.log and keeps three months.
#>
$ErrorActionPreference = 'Continue'
$Root = Join-Path $env:ProgramData 'Revado'
$cfg = $null
try { $cfg = Get-Content (Join-Path $Root 'config\client.json') -Raw | ConvertFrom-Json } catch { }
$logDir = Join-Path $Root 'logs'
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
$log = Join-Path $logDir ("watchdog-{0:yyyyMM}.log" -f (Get-Date))
Get-ChildItem $logDir -Filter 'watchdog-*.log' | Where-Object { $_.LastWriteTime -lt (Get-Date).AddMonths(-3) } | Remove-Item -Force -ErrorAction SilentlyContinue

$status = [ordered]@{}
$problems = New-Object System.Collections.ArrayList

function Check-Service([string]$name, [string]$label) {
  $s = Get-Service -Name $name -ErrorAction SilentlyContinue
  if (-not $s) { $status[$label] = 'missing'; [void]$problems.Add("$label missing"); return }
  if ($s.Status -ne 'Running') {
    try { Start-Service -Name $name -ErrorAction Stop; Start-Sleep -Seconds 3; $s.Refresh() } catch { }
    if ($s.Status -eq 'Running') { $status[$label] = 'restarted' } else { $status[$label] = 'down'; [void]$problems.Add("$label down") }
  } else { $status[$label] = 'ok' }
}

function Test-Port([string]$h, [int]$port, [int]$ms = 3000) {
  $c = New-Object System.Net.Sockets.TcpClient
  try { $ar = $c.BeginConnect($h, $port, $null, $null); return ($ar.AsyncWaitHandle.WaitOne($ms) -and $c.Connected) }
  catch { return $false } finally { $c.Close() }
}

# 1. services
Check-Service 'Tailscale' 'tailscale'
Check-Service 'RustDesk' 'rustdesk'
Check-Service 'sshd' 'ssh'

$ts = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
if (Test-Path $ts) {
  try {
    $st = (& $ts status --json 2>$null) | ConvertFrom-Json
    $status['tailscale_state'] = $st.BackendState
    if ($st.BackendState -ne 'Running') { [void]$problems.Add("tailscale state $($st.BackendState)") }
    if ($st.Self.KeyExpiry) {
      $days = [math]::Floor(([datetime]$st.Self.KeyExpiry - (Get-Date)).TotalDays)
      $status['tailscale_key_days_left'] = $days
      if ($days -lt 30) { [void]$problems.Add("tailscale key expires in $days days") }
    }
  } catch { $status['tailscale_state'] = 'unknown' }
}

# 2. Ollama (runs in the agent user's session, so ask that session to start it)
if ($cfg -and $cfg.ollama -and $cfg.ollama.enabled) {
  $up = $false
  try { $null = Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/version' -TimeoutSec 5; $up = $true } catch { }
  if ($up) { $status['ollama'] = 'ok' }
  else {
    & schtasks.exe /Run /TN '\Revado\Start Ollama' 2>&1 | Out-Null
    Start-Sleep -Seconds 20
    try { $null = Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/version' -TimeoutSec 5; $up = $true } catch { }
    if ($up) { $status['ollama'] = 'restarted' } else { $status['ollama'] = 'down'; [void]$problems.Add('ollama down (is the agent user signed in?)') }
  }
}

# 3. Open Dental database server
if ($cfg -and $cfg.opendental -and $cfg.opendental.db_host) {
  $port = 3306; if ($cfg.opendental.db_port) { $port = [int]$cfg.opendental.db_port }
  if (Test-Port $cfg.opendental.db_host $port) { $status['opendental_db'] = 'ok' }
  else { $status['opendental_db'] = 'unreachable'; [void]$problems.Add('Open Dental database unreachable') }
}

# 4. machine
$c = Get-PSDrive -Name C
$status['disk_free_pct'] = [math]::Round(100 * $c.Free / ($c.Used + $c.Free))
if ($status['disk_free_pct'] -lt 10) { [void]$problems.Add("disk $($status['disk_free_pct'])% free") }
$os = Get-CimInstance Win32_OperatingSystem
$status['uptime_hours'] = [math]::Round(((Get-Date) - $os.LastBootUpTime).TotalHours, 1)
$status['reboot_pending'] = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
$session = (Get-CimInstance Win32_ComputerSystem).UserName
$status['desktop_signed_in'] = [bool]$session
if ($cfg -and $cfg.tower -and $cfg.tower.agent_user -and -not $session) { [void]$problems.Add('nobody signed in to the desktop') }

$status['problems'] = @($problems)
$line = "{0:s} {1}" -f (Get-Date), ($status | ConvertTo-Json -Compress)
Add-Content -Path $log -Value $line

# 5. heartbeat: /fail tells healthchecks.io something is wrong; silence for 15 minutes tells it the tower is gone
if ($cfg -and $cfg.heartbeat_url) {
  $url = $cfg.heartbeat_url.TrimEnd('/')
  if ($problems.Count -gt 0) { $url = "$url/fail" }
  try { Invoke-RestMethod -Uri $url -Method Post -Body ($status | ConvertTo-Json -Compress) -ContentType 'application/json' -TimeoutSec 10 | Out-Null }
  catch { Add-Content -Path $log -Value ("{0:s} heartbeat failed: {1}" -f (Get-Date), $_.Exception.Message) }
}

# 6. Revado: the same status, with this computer's own device token (Device setup page shows it; revocable there)
$tokFile = Join-Path $Root 'config\device.token'
if ($cfg -and $cfg.revado -and $cfg.revado.heartbeat_url -and (Test-Path $tokFile)) {
  try {
    Add-Type -AssemblyName System.Security
    $tok = [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($tokFile), $null, [Security.Cryptography.DataProtectionScope]::LocalMachine))
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-RestMethod -Uri $cfg.revado.heartbeat_url -Method Post -Headers @{ Authorization = "Bearer $tok" } -Body ($status | ConvertTo-Json -Compress) -ContentType 'application/json' -TimeoutSec 10 | Out-Null
  } catch { Add-Content -Path $log -Value ("{0:s} Revado report failed: {1}" -f (Get-Date), $_.Exception.Message) }
}
