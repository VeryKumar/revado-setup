<#
  Reads the practice's working hours and chairs from the practice software on this computer, so Revado can set the
  office hours and find open appointment times without anyone typing them in. Prints one JSON object.

  Read only: SELECT queries on aggregates (counts by weekday and hour, chair and appointment-type names). No patient
  is read, and nothing is written to the practice software. Windows PowerShell 5.1.

  Open Dental: uses Revado's read-only login when it is already on this computer (config\od_readonly.bin, sealed
  with DPAPI), otherwise Open Dental's own connection settings (FreeDentalConfig.xml). Other practice software is
  only detected and reported; its hours come from the website or the office.
#>
[CmdletBinding()]
param([int]$Days = 180)
$ErrorActionPreference = 'Stop'
$out = [ordered]@{ found_at = (Get-Date).ToString('s'); pms = 'none'; hours = $null; operatories = @(); kinds = @(); notes = @() }

function Note([string]$m) { $out.notes += $m }

$odDir = @("${env:ProgramFiles(x86)}\Open Dental", "$env:ProgramFiles\Open Dental") | Where-Object { Test-Path (Join-Path $_ 'OpenDental.exe') } | Select-Object -First 1
if (-not $odDir) {
  foreach ($p in @(@('dentrix', "${env:ProgramFiles(x86)}\Dentrix"), @('eaglesoft', 'C:\EagleSoft'), @('softdent', "${env:ProgramFiles(x86)}\SoftDent"))) {
    if (Test-Path $p[1]) { $out.pms = $p[0]; break }
  }
  if ($out.pms -eq 'none') { Note 'No practice software found on this computer. A cloud system (CareStack and similar) feeds open times from Revado''s side.' }
  else { Note "$($out.pms) found; reading its schedule is not built yet. Set hours from the website or the office." }
  $out | ConvertTo-Json -Depth 6 -Compress
  exit 0
}
$out.pms = 'opendental'

# Open Dental's dependencies resolve from its own folder (its app.config redirects versions; PowerShell has none).
$resolver = [ResolveEventHandler]{
  param($s, $e)
  $p = Join-Path $odDir ((New-Object Reflection.AssemblyName($e.Name)).Name + '.dll')
  if (Test-Path $p) { return [Reflection.Assembly]::LoadFrom($p) }
  return $null
}
[AppDomain]::CurrentDomain.add_AssemblyResolve($resolver)
try {
  Add-Type -AssemblyName System.Security
  [void][Reflection.Assembly]::LoadFrom((Join-Path $odDir 'MySqlConnector.dll'))
  $ro = Join-Path $env:ProgramData 'Revado\config\od_readonly.bin'
  if (Test-Path $ro) {
    $j = [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($ro), $null, 'LocalMachine')) | ConvertFrom-Json
    $c = @{ Server = $j.server; Database = $j.database; User = $j.user; Password = $j.password }; $how = 'revado read-only login'
  } else {
    [xml]$x = Get-Content (Join-Path $odDir 'FreeDentalConfig.xml')
    $d = $x.ConnectionSettings.DatabaseConnection
    $c = @{ Server = $d.ComputerName; Database = $d.Database; User = $d.User; Password = [string]$d.Password }; $how = 'Open Dental connection settings (SELECT only)'
  }
  $b = New-Object MySqlConnector.MySqlConnectionStringBuilder
  $b.Server = $c.Server; $b.Database = $c.Database; $b.UserID = $c.User; $b.Password = $c.Password
  $b.SslMode = [MySqlConnector.MySqlSslMode]::None; $b.AllowPublicKeyRetrieval = $true
  $cn = New-Object MySqlConnector.MySqlConnection($b.ConnectionString)
  $cn.Open()
  Note "read with the $how"
} catch {
  Note "Open Dental found but its database could not be read: $($_.Exception.GetType().Name). Hours come from the website or the office."
  $out | ConvertTo-Json -Depth 6 -Compress
  exit 0
}

function Q([string]$sql) {
  $cmd = $cn.CreateCommand(); $cmd.CommandText = $sql; $cmd.CommandTimeout = 120
  $r = $cmd.ExecuteReader(); $rows = New-Object System.Collections.ArrayList
  while ($r.Read()) { $o = [ordered]@{}; for ($i = 0; $i -lt $r.FieldCount; $i++) { $o[$r.GetName($i)] = $r.GetValue($i) }; [void]$rows.Add([pscustomobject]$o) }
  $r.Close(); return , $rows
}

try {
  # Hours: appointment starts by weekday and hour. A weekday is a working day when it has appointments on at least
  # half of its weeks and a quarter of the busiest weekday's volume (otherwise "occasional"); an hour is working when it has at least 25% of that weekday's busiest hour; a quiet hour
  # between working hours is a break (lunch).
  $weeks = [math]::Max(1, [math]::Floor($Days / 7))
  $byDay = Q "SELECT DAYOFWEEK(AptDateTime) dw, COUNT(DISTINCT DATE(AptDateTime)) days, COUNT(*) n FROM appointment WHERE AptStatus IN (1,2) AND AptDateTime BETWEEN DATE_SUB(NOW(), INTERVAL $Days DAY) AND NOW() GROUP BY dw"
  $byHour = Q "SELECT DAYOFWEEK(AptDateTime) dw, HOUR(AptDateTime) h, COUNT(*) n, MAX(HOUR(ADDTIME(TIME(AptDateTime), SEC_TO_TIME(LENGTH(Pattern)*300)))) end_h FROM appointment WHERE AptStatus IN (1,2) AND AptDateTime BETWEEN DATE_SUB(NOW(), INTERVAL $Days DAY) AND NOW() GROUP BY dw, h"
  $names = @{ 1 = 'sun'; 2 = 'mon'; 3 = 'tue'; 4 = 'wed'; 5 = 'thu'; 6 = 'fri'; 7 = 'sat' }
  $busiest = ($byDay | Measure-Object -Property n -Maximum).Maximum
  $perDay = [ordered]@{}; $open = @(); $openNames = @(); $occasional = @()
  foreach ($d in $byDay) {
    $dw = [int]$d.dw; $hrs = @($byHour | Where-Object { [int]$_.dw -eq $dw })
    $max = ($hrs | Measure-Object -Property n -Maximum).Maximum
    $work = @($hrs | Where-Object { [int]$_.n -ge [math]::Max(2, 0.25 * $max) } | ForEach-Object { [int]$_.h } | Sort-Object)
    $share = [math]::Round([int]$d.days / $weeks, 2)
    if (-not $work) { continue }
    $start = $work[0]; $last = $work[-1]
    $breaks = @(); for ($h = $start + 1; $h -lt $last; $h++) { if ($work -notcontains $h) { $breaks += , @(('{0:00}:00' -f $h), ('{0:00}:00' -f ($h + 1))) } }
    $perDay[$names[$dw]] = [ordered]@{ weeks_open = $share; start = ('{0:00}:00' -f $start); end = ('{0:00}:00' -f ($last + 1)); breaks = $breaks; appointments = [int]$d.n }
    $iso = if ($dw -eq 1) { 7 } else { $dw - 1 }
    if ($share -ge 0.5 -and [int]$d.n -ge 0.25 * $busiest) { $open += $iso; $openNames += $names[$dw] } elseif ($share -ge 0.1) { $occasional += $names[$dw] }
  }
  $main = @($openNames | ForEach-Object { $perDay[$_] })
  $hours = [ordered]@{ days = @($open | Sort-Object); by_weekday = $perDay; occasional_days = $occasional }
  if ($main) {
    $hours.start = ($main | ForEach-Object { $_.start } | Group-Object | Sort-Object Count -Descending | Select-Object -First 1).Name
    $hours.end = ($main | ForEach-Object { $_.end } | Group-Object | Sort-Object Count -Descending | Select-Object -First 1).Name
    $common = @($main | ForEach-Object { $_.breaks | ForEach-Object { $_ -join '-' } } | Group-Object | Where-Object { $_.Count -ge [math]::Ceiling($main.Count / 2) } | ForEach-Object { , @($_.Name -split '-') })
    $hours.breaks = $common
  }
  $hours.closed_weekdays = @(0..6 | Where-Object { $iso = if ($_ -eq 0) { 7 } else { $_ }; $open -notcontains $iso })  # Sunday = 0, as Revado's clinic settings
  $out.hours = $hours

  # Chairs and what is booked in each.
  $ops = Q "SELECT OperatoryNum op, OpName name, Abbrev abbrev, IsHygiene hygiene FROM operatory WHERE IsHidden = 0 ORDER BY ItemOrder"
  $use = Q "SELECT a.Op op, IFNULL(t.AppointmentTypeName, '') type, COUNT(*) n, ROUND(AVG(LENGTH(a.Pattern)*5)) minutes FROM appointment a LEFT JOIN appointmenttype t ON t.AppointmentTypeNum = a.AppointmentTypeNum WHERE a.AptStatus IN (1,2) AND a.AptDateTime > DATE_SUB(NOW(), INTERVAL $Days DAY) GROUP BY a.Op, type"
  foreach ($o in $ops) {
    $top = @($use | Where-Object { [int]$_.op -eq [int]$o.op } | Sort-Object { [int]$_.n } -Descending | Select-Object -First 5 | ForEach-Object { [ordered]@{ type = [string]$_.type; n = [int]$_.n; minutes = [int]$_.minutes } })
    $out.operatories += [ordered]@{ op = [int]$o.op; name = [string]$o.name; abbrev = [string]$o.abbrev; hygiene = [bool]$o.hygiene; booked = $top }
  }
  # Suggested kinds of visit: the chair that holds most of each kind's appointments.
  foreach ($k in @(@('consult', 'consult'), @('hygiene', 'hygiene|prophy|perio maint|recall|cleaning'), @('new-patient', 'new patient'))) {
    $rows = @($use | Where-Object { $_.type -match $k[1] })
    if (-not $rows) { continue }
    $total = ($rows | Measure-Object -Property n -Sum).Sum
    $best = $rows | Group-Object op | Sort-Object { ($_.Group | Measure-Object -Property n -Sum).Sum } -Descending | Select-Object -First 1
    $n = ($best.Group | Measure-Object -Property n -Sum).Sum
    $mins = [int](($best.Group | Sort-Object { [int]$_.n } -Descending | Select-Object -First 1).minutes)
    if ($mins -lt 15) { $mins = 60 }
    $out.kinds += [ordered]@{ kind = $k[0]; ops = @([int]$best.Name); minutes = $mins; share = [math]::Round($n / [math]::Max(1, $total), 2); appointments = [int]$total }
  }

  # Can Open Dental's own Slots API answer? It needs provider schedules; blockout-only offices need the open-times job.
  $prov = Q "SELECT COUNT(*) n FROM schedule WHERE SchedType = 1 AND SchedDate BETWEEN CURDATE() AND DATE_ADD(CURDATE(), INTERVAL 30 DAY)"
  $blk = Q "SELECT COUNT(*) n FROM schedule WHERE SchedType = 2 AND SchedDate BETWEEN CURDATE() AND DATE_ADD(CURDATE(), INTERVAL 30 DAY)"
  $hol = Q "SELECT COUNT(*) n FROM schedule WHERE SchedType = 0 AND Status = 1 AND SchedDate BETWEEN CURDATE() AND DATE_ADD(CURDATE(), INTERVAL 90 DAY)"
  $out.schedule = [ordered]@{ provider_schedules_30d = [int]$prov[0].n; blockouts_30d = [int]$blk[0].n; holidays_90d = [int]$hol[0].n }
  if ([int]$prov[0].n -eq 0) { Note 'No provider schedules: Open Dental''s Slots API returns nothing here, so the open-times job works times out from appointments and blockouts.' }
  if ([int]$hol[0].n -eq 0) { Note 'No holidays entered in Open Dental for the next 90 days: the open-times job skips US holidays; add office closures to closed_dates.' }
} finally { $cn.Close() }

$out | ConvertTo-Json -Depth 6 -Compress
