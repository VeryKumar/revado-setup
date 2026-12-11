<#
  Reads this computer's graphics cards and memory, and picks a local-model profile from config\profiles.json.
  Prints one line of JSON. Read only; changes nothing. Windows PowerShell 5.1.
  Win32_VideoController.AdapterRAM stops at 4 GB, so dedicated memory comes from nvidia-smi or the display
  driver's registry key (HardwareInformation.qwMemorySize) instead.
#>
[CmdletBinding()]
param([string]$ProfilesPath)
$ErrorActionPreference = 'Continue'
$here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $ProfilesPath) {
  $ProfilesPath = @((Join-Path $here 'profiles.json'), (Join-Path $here '..\config\profiles.json')) | Where-Object { Test-Path $_ } | Select-Object -First 1
}

$gpus = New-Object System.Collections.ArrayList
$smi = @("$env:SystemRoot\System32\nvidia-smi.exe", "$env:ProgramFiles\NVIDIA Corporation\NVSMI\nvidia-smi.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
if ($smi) {
  $rows = & $smi --query-gpu=name,memory.total --format=csv,noheader,nounits 2>$null
  foreach ($r in @($rows)) {
    $p = $r -split ','
    if ($p.Count -ge 2) { [void]$gpus.Add([ordered]@{ name = $p[0].Trim(); vendor = 'nvidia'; vram_gb = [math]::Round([double]$p[1].Trim() / 1024, 1) }) }
  }
}
if ($gpus.Count -eq 0) {
  $class = 'HKLM:\SYSTEM\ControlSet001\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}'
  Get-ChildItem $class -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^\d{4}$' } | ForEach-Object {
    $k = Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue
    if (-not $k.DriverDesc) { return }
    $bytes = $k.'HardwareInformation.qwMemorySize'
    if (-not $bytes) { $bytes = $k.'HardwareInformation.MemorySize'; if ($bytes -is [byte[]]) { $bytes = [BitConverter]::ToUInt32($bytes, 0) } }
    $vendor = switch -Regex ($k.DriverDesc) { 'NVIDIA' { 'nvidia' } 'AMD|Radeon' { 'amd' } 'Intel' { 'intel' } default { 'other' } }
    $gb = if ($bytes) { [math]::Round([double]$bytes / 1GB, 1) } else { 0 }
    # Integrated graphics borrow system memory; they do not count as a graphics card for the model.
    if ($vendor -eq 'intel' -and $k.DriverDesc -notmatch 'Arc') { $gb = 0 }
    if ($k.DriverDesc -match 'Microsoft Basic|Remote|Virtual|Mirage|Parsec|RustDesk') { return }
    [void]$gpus.Add([ordered]@{ name = $k.DriverDesc; vendor = $vendor; vram_gb = $gb })
  }
}

$ramGb = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1)
$cDrive = Get-PSDrive -Name C -ErrorAction SilentlyContinue
$freeGb = if ($cDrive) { [math]::Round($cDrive.Free / 1GB, 1) } else { 0 }
# Ollama runs on NVIDIA and recent AMD cards; other cards fall back to the processor.
$usable = @($gpus | Where-Object { $_.vendor -in @('nvidia', 'amd') } | Sort-Object { $_.vram_gb } -Descending)
$bestVram = if ($usable.Count) { [double]$usable[0].vram_gb } else { 0 }

$profile = $null
if ($ProfilesPath) {
  $profiles = (Get-Content $ProfilesPath -Raw | ConvertFrom-Json).profiles
  foreach ($p in $profiles) { if ($bestVram -ge $p.min_vram_gb -and $ramGb -ge $p.min_ram_gb) { $profile = $p; break } }
}

[ordered]@{
  gpus         = @($gpus)
  best_vram_gb = $bestVram
  ram_gb       = $ramGb
  c_free_gb    = $freeGb
  profile      = if ($profile) { $profile.name } else { 'cloud-only' }
  label        = if ($profile) { $profile.label } else { 'no profiles file' }
  models       = if ($profile) { @($profile.models) } else { @() }
} | ConvertTo-Json -Compress -Depth 4
