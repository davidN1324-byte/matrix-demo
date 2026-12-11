#Requires -RunAsAdministrator
# Stops the matrix containers and unmounts ONLY the matrix and matrix-backup partitions.
# The disk may be shared with another project: it is detached from WSL only if nothing else on it is mounted
# (another stack still running — the disk stays attached and is not affected).
# Run BEFORE shutting down or rebooting into Linux (PowerShell as administrator): .\stop.ps1

. (Join-Path $PSScriptRoot 'config.ps1')

# Program output (wsl.exe with WSL_UTF8=1, bash in WSL, docker) is UTF-8. Without this PowerShell and the console
# read it in the old console code page and non-ASCII text is garbled. The previous encoding is restored in Finish.
$PrevOutputEncoding = [Console]::OutputEncoding
[Console]::OutputEncoding = [Text.Encoding]::UTF8

function Step([string]$m) { Write-Host "==> $m" -ForegroundColor Cyan }
function Test-Docker { docker info *> $null; return ($LASTEXITCODE -eq 0) }
function Finish([int]$code) {
  Write-Host ''
  Read-Host 'Press Enter to close the window' | Out-Null
  [Console]::OutputEncoding = $PrevOutputEncoding
  exit $code
}
function Fail([string]$m) { Write-Host "ERROR: $m" -ForegroundColor Red; Finish 1 }

# $true — the disk is mounted at /mnt/wsl/$MountName, $false — not, $null — could not check
# (no WSL distro available). /mnt/wsl is shared by all distros.
function Test-WslMount([string]$name = $MountName) {
  foreach ($d in @('', $Distro)) {
    $wslArgs = @()
    if ($d) { $wslArgs += '-d', $d }
    $wslArgs += '-e', 'grep', '-qs', " /mnt/wsl/$name ", '/proc/mounts'
    wsl.exe @wslArgs *> $null
    if ($LASTEXITCODE -eq 0) { return $true }
    if ($LASTEXITCODE -eq 1) { return $false }
  }
  return $null
}

# bash script as root in the project's distro (via base64: quotes and newlines survive); the exit code is the result
function Invoke-WslRoot([string]$script) {
  if (-not $StackDistro) { $StackDistro = 'selfhosted' }
  $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($script -replace "`r", '')))
  $cmd = 'f=$(mktemp); echo ' + $b64 + ' | base64 -d > $f; bash $f </dev/null; r=$?; rm -f $f; exit $r'
  wsl.exe -d $StackDistro -u root -e bash -c $cmd | Out-Host
  return $LASTEXITCODE
}

# Unmount /mnt/wsl/matrix-backup and /mnt/wsl/matrix from inside WSL. Code: 0 — unmounted and nothing else on the disk
# is mounted (may be detached); 3 — other partitions of the disk are mounted (another project) — do not touch the disk;
# 2 — the partition is busy.
$UmountOwn = @'
for m in /mnt/wsl/__NAME__-backup /mnt/wsl/__NAME__; do
  if mountpoint -q "$m"; then
    umount "$m" 2>/dev/null || { echo "    busy: $m"; exit 2; }
    echo "    unmounted: $m"
  fi
done
dev=$(readlink -f /dev/disk/by-label/__NAME__ 2>/dev/null)
[ -b "$dev" ] || dev=$(blkid -L __NAME__ 2>/dev/null)
[ -n "$dev" ] && [ -b "$dev" ] || exit 0
base=$(echo "$dev" | sed -E 's/p?[0-9]+$//')
others=$(awk -v b="$base" '$1 ~ ("^" b "p?[0-9]+$") { print "      " $1 " -> " $2 }' /proc/mounts)
if [ -n "$others" ]; then echo "    also mounted on this disk:"; echo "$others"; exit 3; fi
exit 0
'@
$UmountOwn = $UmountOwn -replace '__NAME__', $MountName

$dockerOk = (Get-Command docker -ErrorAction SilentlyContinue) -and (Test-Docker)
$composeArgs = @('compose', '--project-directory', $Run, '-f', "$Run\docker-compose.yml", '--env-file', "$Run\.env")
$env:DATA_ROOT = "/mnt/wsl/$MountName"   # needed only to parse the compose file

# Possible compose project names: from the compose file (name: or the $Run folder name), the folder name, 'matrix'.
# Determined BEFORE $Run is deleted — needed to force-remove containers.
$projects = @('matrix', (Split-Path $Run -Leaf).ToLower())
if ($dockerOk -and (Test-Path "$Run\docker-compose.yml")) {
  try {
    $name = (docker @composeArgs config --format json 2>$null | Out-String | ConvertFrom-Json).name
    if ($name) { $projects = @($name) + $projects }
  } catch { }
}
$projects = $projects | Select-Object -Unique

# 1. Containers
if ($dockerOk) {
  Step 'Stopping containers'
  $failed = $false
  if (Test-Path "$Run\docker-compose.yml") {
    docker @composeArgs down
    $failed = ($LASTEXITCODE -ne 0)
  } else {
    foreach ($p in $projects) {
      docker compose -p $p down
      if ($LASTEXITCODE -ne 0) { $failed = $true }
    }
  }
  if ($failed) { Fail 'containers did not stop. NOT detaching the disk.' }
} else {
  Write-Host 'Docker is not running, containers are already stopped.'
}

# 2. Remove the local copy (it holds the passwords from .env)
if (Test-Path $Run) { Remove-Item $Run -Recurse -Force -ErrorAction SilentlyContinue }

# 3. Unmount only our own partitions; detach the disk only if nobody else needs it
Step 'Unmounting the matrix and matrix-backup partitions'
$code = Invoke-WslRoot $UmountOwn
if ($code -eq 2) {
  # Instead of wsl --shutdown: force-remove only the project's containers and try again
  Write-Warning 'The partition is busy. Force-removing only the matrix containers and retrying.'
  if ((Get-Command docker -ErrorAction SilentlyContinue) -and (Test-Docker)) {
    foreach ($p in $projects) {
      $ids = docker ps -aq --filter "label=com.docker.compose.project=$p"
      if ($ids) { docker rm -f $ids | Out-Null }
    }
  }
  Start-Sleep -Seconds 3
  $code = Invoke-WslRoot $UmountOwn
  if ($code -eq 2) { Fail 'the matrix partition is still busy (backup running? a terminal open in /mnt/wsl/matrix?). NOT stopping WSL — run stop.ps1 again.' }
}
if ($code -eq 3) {
  Write-Host '    The disk stays attached to WSL: other partitions on it are in use (another project). Leaving them alone.'
  Write-Host "`nDone. matrix stopped. Before rebooting into Linux, stop the other project as well." -ForegroundColor Green
  Finish 0
}
if ($code -ne 0) { Fail "could not check the partitions (code $code). NOT detaching the disk." }

# Our partitions are unmounted, nothing else on the disk — detaching the disk from WSL
if (-not $DiskSerial) { Fail '$DiskSerial is not set in config.ps1 — no idea which disk to detach.' }
$disk = Get-Disk | Where-Object { $_.SerialNumber -and $_.SerialNumber.Trim() -eq $DiskSerial } | Select-Object -First 1
if (-not $disk) { Write-Warning "Disk $DiskSerial not found — nothing to detach."; Finish 0 }
Step 'Nothing else is mounted on the disk — detaching it from WSL'
wsl.exe --unmount "\\.\PHYSICALDRIVE$($disk.Number)" | Out-Host
if ($LASTEXITCODE -ne 0) { Write-Host '    The disk was not attached to WSL (or is already detached).' }
if ($BackupDiskSerial -and $BackupDiskSerial -ne $DiskSerial) {
  $bDisk = Get-Disk | Where-Object { $_.SerialNumber -and $_.SerialNumber.Trim() -eq $BackupDiskSerial } | Select-Object -First 1
  if ($bDisk) { wsl.exe --unmount "\\.\PHYSICALDRIVE$($bDisk.Number)" | Out-Host }
}

Write-Host "`nDone. The disk can be used in Linux, or the computer can be shut down." -ForegroundColor Green
Finish 0
