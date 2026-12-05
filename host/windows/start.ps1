#Requires -RunAsAdministrator
# Attaches the ext4 disk (matrix partition) through WSL and starts the matrix stack in Docker Desktop.
# Run (PowerShell as administrator):
#   .\start.ps1              disk + containers
#   .\start.ps1 -MountOnly   only attach the disk (first installation)
#   .\start.ps1 -NoSync      do not check the project folder for a new version
#   .\start.ps1 -PostInstall / -NoPostInstall   run / do not run post-install.sh without asking
# If the disk is not found, Docker does not see it or the marker does not match, containers are NOT started.
# New version in the project folder (stack\VERSION newer than on the disk): sync.sh moves it to the disk
# before the start ($ProjectSync in config.ps1: ask — ask, auto — without asking, off — do not check).
# After the containers start it asks whether to run post-install.sh (after a project update Enter = yes,
# otherwise Enter = no): if you already ran it by hand, there is no need to repeat it.
param([switch]$MountOnly, [switch]$NoSync, [switch]$PostInstall, [switch]$NoPostInstall, [switch]$NoImageUpdate)

. (Join-Path $PSScriptRoot 'config.ps1')

# Program output (wsl.exe with WSL_UTF8=1, bash in WSL, docker) is UTF-8. Without this PowerShell and the console
# read it in the old console code page and non-ASCII text is garbled. The previous encoding is restored in Finish.
$PrevOutputEncoding = [Console]::OutputEncoding
[Console]::OutputEncoding = [Text.Encoding]::UTF8

function Finish([int]$code) {
  Write-Host ''
  Read-Host 'Press Enter to close the window' | Out-Null
  [Console]::OutputEncoding = $PrevOutputEncoding
  exit $code
}
function Fail([string]$m) { Write-Host "ERROR: $m" -ForegroundColor Red; Finish 1 }
function Step([string]$m) { Write-Host "==> $m" -ForegroundColor Cyan }
function Test-Docker { docker info *> $null; return ($LASTEXITCODE -eq 0) }

# Project version YYYY.MM.DD-N -> a number for comparison; $null if the format differs
function Get-VersionKey([string]$v) {
  if ($v -notmatch '^(\d{4})\.(\d{2})\.(\d{2})(?:-(\d+))?$') { return $null }
  $n = 0
  if ($Matches[4]) { $n = [int]$Matches[4] }
  return ([int64]($Matches[1] + $Matches[2] + $Matches[3])) * 1000 + $n
}

# bash script as root in the project's distro (via base64: quotes and newlines survive)
function Invoke-WslRoot([string]$script) {
  $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($script -replace "`r", '')))
  # The script goes to a temp file and runs with empty input (no quotes inside: PowerShell 5 mangles them).
  # -e (--exec): bash runs directly. With "--" the line is first parsed by the default WSL shell,
  # which substitutes $f, $? and $r before bash does — the command breaks.
  # Output goes straight to the screen, otherwise it would end up in the function's return value.
  $cmd = 'f=$(mktemp); echo ' + $b64 + ' | base64 -d > $f; bash $f </dev/null; r=$?; rm -f $f; exit $r'
  # (output encoding UTF-8 is set at the top of the file)
  wsl.exe -d $StackDistro -u root -e bash -c $cmd | Out-Host
  return $LASTEXITCODE
}

# .env from the disk into the local copy $Run (after image-update.sh: it has new image versions); permissions as on start
function Copy-EnvToRun {
  $c = (docker run -d --mount "type=bind,source=$DiskRoot,target=/d,readonly" alpine sleep 60 | Out-String).Trim()
  if ($c) {
    docker cp "${c}:/d/stack/.env" "$Run\.env" | Out-Null
    docker rm -f $c | Out-Null
    icacls "$Run\.env" /inheritance:r /grant:r '*S-1-5-32-544:F' '*S-1-5-18:F' | Out-Null
  }
}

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

# The matrix and matrix-backup partitions may be on a disk SHARED with another project: if the disk is already attached
# to WSL (by that project or an earlier run), a second wsl --mount is not needed — mount our partition from inside WSL by its ext4 label.
# Partition label = mount point name (matrix, matrix-backup). /mnt/wsl is shared by all distros and Docker Desktop.
function Mount-ByLabel([string]$name) {
  # 0 — /mnt/wsl/<name> = the partition labelled <name>; 1 — the partition is not visible (disk not attached to WSL) or an error.
  # If ANOTHER partition is mounted there (e.g. another project's partition because of a wrong number) — unmounts it.
  $sh = @'
d=$(readlink -f /dev/disk/by-label/__NAME__ 2>/dev/null)
[ -b "$d" ] || d=$(blkid -L __NAME__ 2>/dev/null)
m=/mnt/wsl/__NAME__
if mountpoint -q "$m"; then
  [ -n "$d" ] && [ "$(readlink -f "$(findmnt -no SOURCE "$m")")" = "$d" ] && exit 0
  echo "    another partition is mounted at $m ($(findmnt -no SOURCE "$m")) — unmounting"
  umount "$m" || exit 1
fi
[ -n "$d" ] && [ -b "$d" ] || exit 1
mkdir -p "$m"
mount -t ext4 "$d" "$m"
'@
  return (Invoke-WslRoot ($sh -replace '__NAME__', $name))
}

if (-not $DiskSerial) {
  Get-Disk | Format-Table Number, FriendlyName, SerialNumber, @{n = 'GB'; e = { [math]::Round($_.Size / 1GB) } } -AutoSize
  Fail 'Enter the disk serial number in config.ps1 ($DiskSerial).'
}

# 1. Disk
Step 'Looking for the disk by serial number'
$disk = Get-Disk | Where-Object { $_.SerialNumber -and $_.SerialNumber.Trim() -eq $DiskSerial } | Select-Object -First 1
if (-not $disk) { Fail "No disk with serial number $DiskSerial found. Containers are not started." }
if ($disk.IsSystem -or $disk.IsBoot) { Fail 'This is the system disk. Stopped.' }
$Drive = "\\.\PHYSICALDRIVE$($disk.Number)"

# First — our own partition by label (the disk is already attached by another project or an earlier run). If that fails —
# attach the disk (wsl --mount), then by label again: so /mnt/wsl/matrix is always the matrix partition, even if $Partition is wrong.
Step "Mounting the partition labelled $MountName as /mnt/wsl/$MountName"
$mountFailed = $false
if ((Mount-ByLabel $MountName) -ne 0) {
  Step "Attaching $Drive to WSL (partition $Partition)"
  wsl.exe --mount $Drive --partition $Partition --type ext4 --name $MountName
  $mountFailed = ($LASTEXITCODE -ne 0)
  if ($mountFailed) { Write-Warning 'wsl --mount returned an error. Checking below.' }
  [void](Mount-ByLabel $MountName)
}
$mounted = Test-WslMount
if ($mounted -eq $false) {
  if ($mountFailed) {
    Fail "The partition is not mounted at /mnt/wsl/$MountName. The partition label must be '$MountName', the number — `$Partition in config.ps1. Other partitions on this disk are left alone (no wsl --unmount / --shutdown)."
  }
  Fail "The disk is not mounted at /mnt/wsl/$MountName (check the partition number `$Partition in config.ps1)."
}

# 1a. Backup partition (optional, $BackupPartition in config.ps1). An error does not block the start.
if (-not $StackDistro) { $StackDistro = 'matrix' }
$BackupMountName = 'matrix-backup'
if ($BackupPartition -and [int]$BackupPartition -gt 0) {
  $bDrive = $Drive
  $sameDisk = (-not $BackupDiskSerial) -or ($BackupDiskSerial -eq $DiskSerial)
  if (-not $sameDisk) {
    $bDisk = Get-Disk | Where-Object { $_.SerialNumber -and $_.SerialNumber.Trim() -eq $BackupDiskSerial } | Select-Object -First 1
    if (-not $bDisk) { Write-Warning "Backup disk $BackupDiskSerial not found: backup unavailable, the stack starts anyway." ; $bDrive = $null }
    elseif ($bDisk.IsSystem -or $bDisk.IsBoot) { Write-Warning 'The backup disk is the system disk. Skipping.'; $bDrive = $null }
    else { $bDrive = "\\.\PHYSICALDRIVE$($bDisk.Number)" }
  }
  if ($bDrive -and (Test-WslMount $BackupMountName) -ne $true) {
    Step "Attaching the backup partition: $bDrive (partition $BackupPartition) as /mnt/wsl/$BackupMountName"
    if ($sameDisk) {
      # The same disk is already attached (matrix data or another project): the second partition — from inside WSL by label
      [void](Mount-ByLabel $BackupMountName)
    } else {
      wsl.exe --mount $bDrive --partition $BackupPartition --type ext4 --name $BackupMountName *> $null
      if ((Test-WslMount $BackupMountName) -ne $true) { [void](Mount-ByLabel $BackupMountName) }
    }
    if ((Test-WslMount $BackupMountName) -eq $true) {
      Write-Host "    backup: /mnt/wsl/$BackupMountName"
    } else {
      Write-Warning "The backup partition is not attached (partition $BackupPartition — ext4? right number?). The stack starts, backup unavailable."
    }
  }
}

if ($MountOnly) {
  if ($null -eq $mounted) {
    Write-Warning "Could not check the mount: no WSL distro available. Check /mnt/wsl/$MountName by hand."
  } else {
    Write-Host "`nDisk attached: /mnt/wsl/$MountName (inside any WSL distro)." -ForegroundColor Green
  }
  Finish 0
}

if (-not (Get-Command docker -ErrorAction SilentlyContinue)) { Fail 'docker not found. Install Docker Desktop.' }

# 2. Docker Desktop (after the disk is attached)
if (-not (Test-Docker)) {
  Step 'Starting Docker Desktop'
  # through explorer, so Docker Desktop runs as the normal user, not as administrator
  Start-Process explorer.exe -ArgumentList "`"$DockerDesktopExe`""
  for ($i = 0; $i -lt 90 -and -not (Test-Docker); $i++) { Start-Sleep -Seconds 2 }
  if (-not (Test-Docker)) { Fail 'Docker did not start within 3 minutes.' }
}

# 3. Docker must see the disk, and the marker must be on it. Both known paths are tried.
Step 'Checking that Docker sees the disk and the marker is in place'
$DiskRoot = $null
$seen = ''
foreach ($p in @("/mnt/wsl/$MountName", "/run/desktop/mnt/host/wsl/$MountName")) {
  $out = docker run --rm --mount "type=bind,source=$p,target=/d,readonly" alpine cat /d/.disk-marker 2>$null
  $out = ($out | Out-String).Trim()
  if ($LASTEXITCODE -eq 0 -and $out) { $DiskRoot = $p; $seen = $out; break }
}
if (-not $DiskRoot) {
  Fail "Docker does not see the disk or it has no .disk-marker (project not installed yet? see docs/windows/install.md). If Docker Desktop was started BEFORE the disk was attached: Quit Docker Desktop, 'wsl --shutdown', and start.ps1 again."
}
Write-Host "    path for Docker: $DiskRoot"

# 3a. New version in the project folder -> the installed stack on the disk (sync.sh), before copying and starting
$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$syncMode = if ($ProjectSync) { "$ProjectSync".ToLower() } else { 'ask' }
if ($NoSync) { $syncMode = 'off' }
$synced = $false
$projVerFile = Join-Path $ProjectRoot 'stack\VERSION'
if ($syncMode -ne 'off' -and (Test-Path $projVerFile)) {
  $projVer = (Get-Content $projVerFile -Raw).Trim()
  $diskVer = (docker run --rm --mount "type=bind,source=$DiskRoot,target=/d,readonly" alpine cat /d/stack/VERSION 2>$null | Out-String).Trim()
  $pk = Get-VersionKey $projVer
  $dk = Get-VersionKey $diskVer
  if ($null -eq $pk) {
    Write-Warning "Could not parse the version in $projVerFile ('$projVer'): update check skipped."
  } elseif ($null -eq $dk -or $pk -gt $dk) {
    if (-not $diskVer) { $diskVer = 'none' }
    Step "The project folder has a new version: $projVer (on the disk: $diskVer)"
    Write-Host "    Project folder: $ProjectRoot"
    $doSync = $true
    if ($syncMode -eq 'ask') {
      $a = Read-Host '    Update the installed stack (sync.sh)? [Y/n]'
      $doSync = ($a -eq '' -or $a -match '^[yY]')
    }
    if ($doSync) {
      # The project folder is attached in WSL temporarily and read-only (works after WSL isolation too,
      # docs/windows/isolation.md). sync.sh makes an archive itself and does not touch your edits and .env.
      $winPath = $ProjectRoot -replace "'", "'\''"
      $code = Invoke-WslRoot @"
set -e
m=/mnt/matrix-project
mkdir -p "`$m"
if mountpoint -q "`$m"; then umount "`$m"; fi
mount -t drvfs '$winPath' "`$m" -o ro
trap 'umount "`$m"' EXIT
MATRIX_SYNC_CALLER=start.ps1 DATA_ROOT=/mnt/wsl/$MountName bash "`$m/stack/scripts/sync.sh"
"@
      if ($code -ne 0) {
        Fail "sync.sh failed (message above). The stack on the disk was not started. To start the previous version without updating: .\start.ps1 -NoSync"
      }
      $synced = $true
    } else {
      Write-Host '    Skipped. Starting the installed version.'
    }
  }
}

# 4. Local copy of the project (compose cannot run from a network path: relative bind mounts do not work)
Step 'Copying the project from the disk to a local folder'
if (Test-Path $Run) { Remove-Item $Run -Recurse -Force }
New-Item -ItemType Directory -Force $Run | Out-Null
# copied with Docker (docker cp), without \\wsl.localhost network paths
$cid = (docker run -d --mount "type=bind,source=$DiskRoot,target=/d,readonly" alpine sleep 120 | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or -not $cid) { Fail 'Could not start a temporary container to copy the project.' }
docker cp "${cid}:/d/stack/." $Run
$cpCode = $LASTEXITCODE
docker rm -f $cid | Out-Null
if ($cpCode -ne 0 -or -not (Test-Path "$Run\.env") -or -not (Test-Path "$Run\docker-compose.yml")) {
  Fail "Could not copy the project from the disk (no $DiskRoot/stack/.env or docker-compose.yml). Was the project copied to the disk and init.sh run? See docs/windows/install.md, step 4."
}
# passwords: .env is readable only by Administrators and SYSTEM (compose runs as administrator);
# the other files (Caddyfile etc.) must be readable by Docker Desktop, which runs as the normal user
icacls "$Run\.env" /inheritance:r /grant:r '*S-1-5-32-544:F' '*S-1-5-18:F' | Out-Null
$m = Select-String -Path "$Run\.env" -Pattern '^DISK_MARKER=(.+)$' | Select-Object -First 1
if (-not $m -or $m.Matches[0].Groups[1].Value.Trim().Trim('"', "'") -ne $seen) { Fail 'The disk marker does not match .env. This is the wrong disk.' }

# 5. Start
Step 'Starting containers'
$env:DATA_ROOT = $DiskRoot     # overrides DATA_ROOT from .env (on Linux it is /mnt/matrix)
$profiles = Select-String -Path "$Run\.env" -Pattern '^COMPOSE_PROFILES=(.*)$' | Select-Object -First 1
# Backup (profile backup): only if the backup partition is attached and Docker sees it — otherwise the container
# would write to the system disk. No partition: the profile is off for this run, the stack starts.
$profList = @()
if ($profiles) { $profList = $profiles.Matches[0].Groups[1].Value.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ } }
if ($profList -contains 'backup') {
  $BackupRoot = $null
  if ((Test-WslMount $BackupMountName) -eq $true) {
    [void](Invoke-WslRoot "m=/mnt/wsl/$BackupMountName; mountpoint -q `$m && { [ -f `$m/.backup-marker ] || echo matrix-backup > `$m/.backup-marker; }")
    foreach ($p in @("/mnt/wsl/$BackupMountName", "/run/desktop/mnt/host/wsl/$BackupMountName")) {
      docker run --rm --mount "type=bind,source=$p,target=/b,readonly" alpine test -f /b/.backup-marker 2>$null
      if ($LASTEXITCODE -eq 0) { $BackupRoot = $p; break }
    }
  }
  if ($BackupRoot) {
    $env:BACKUP_ROOT = $BackupRoot
    Write-Host "    backup: backup container, partition $BackupRoot"
  } else {
    $env:COMPOSE_PROFILES = ($profList | Where-Object { $_ -ne 'backup' }) -join ','
    Write-Warning "The backup profile is enabled, but the backup partition is not attached (`$BackupPartition in config.ps1). Backup is off for this run."
  }
}
$compose = @('compose', '--project-directory', $Run, '-f', "$Run\docker-compose.yml", '--env-file', "$Run\.env")

$resolved = docker @compose config | Out-String
if ($resolved -notmatch [regex]::Escape("$DiskRoot/postgres")) {
  Fail "Compose parsed the disk paths wrong (expected $DiskRoot/postgres). Show the output: docker compose --project-directory `"$Run`" -f `"$Run\docker-compose.yml`" --env-file `"$Run\.env`" config"
}

$up = @('up', '-d', '--remove-orphans')
# After an update — recreate the containers. If the stack was already running (start.ps1 without stop.ps1), compose does not
# see that a mounted file changed (Caddyfile etc.), and the container keeps the old one
if ($synced) { $up += '--force-recreate' }
docker @compose @up
if ($LASTEXITCODE -ne 0) { Fail 'docker compose up failed.' }

# post-install.sh: Authentik (configuration, administrator), check of the MAS -> Authentik login. Needed on the first installation and
# after a project update. Running it again is safe but takes time — hence the question.
if ($NoPostInstall) {
  $runPost = $false
} elseif ($PostInstall) {
  $runPost = $true
} elseif ($synced) {
  $a = Read-Host '    The project was updated. Run post-install.sh? [Y/n]'
  $runPost = ($a -eq '' -or $a -match '^[yY]')
} else {
  $a = Read-Host '    Run post-install.sh? Needed if you changed .env and have not run it yet [y/N]'
  $runPost = ($a -match '^[yY]')
}
if ($runPost) {
  Step 'post-install.sh'
  $code = Invoke-WslRoot "DATA_ROOT=/mnt/wsl/$MountName bash /mnt/wsl/$MountName/stack/scripts/post-install.sh"
  if ($code -ne 0) {
    Write-Warning "post-install.sh failed. Run it by hand: wsl -d $StackDistro -u root, then bash /mnt/wsl/$MountName/stack/scripts/post-install.sh"
  }
} elseif ($synced) {
  Write-Host "    post-install.sh skipped. Later: wsl -d $StackDistro -u root, then bash /mnt/wsl/$MountName/stack/scripts/post-install.sh" -ForegroundColor Yellow
}
if ($synced) {
  Write-Host '    Do the "What to do" items from the sync.sh output above (e.g. update files on the VPS).' -ForegroundColor Yellow
}

# New image versions (docs/stack/update.md): fixes install themselves, big ones with consent. Before installing —
# a database dump, after — check.sh; new errors — previous versions and their databases come back. A failed check does not block the start. -NoImageUpdate — skip
if (-not $NoImageUpdate) {
  Step 'New image versions'
  $lk = Select-String -Path (Join-Path $ProjectRoot 'vps\matrix-vps-install.sh') -Pattern '^LIVEKIT_VERSION=([0-9.]+)' -ErrorAction SilentlyContinue | Select-Object -First 1
  $lkv = if ($lk) { $lk.Matches[0].Groups[1].Value } else { '' }
  # Environment variables — before timeout (otherwise timeout takes "DATA_ROOT=…" for a command)
  $ev = "DATA_ROOT=/mnt/wsl/$MountName"
  $iu = "bash /mnt/wsl/$MountName/stack/scripts/image-update.sh"
  $code = Invoke-WslRoot "$ev LIVEKIT_CURRENT=$lkv timeout 180 $iu check"
  if ($code -eq 10 -or $code -eq 11) {
    $mode = 'patch'
    if ($code -eq 11) {
      $a = Read-Host '    Install the big updates too (list above)? A database dump first, then a check and rollback on error [y/N]'
      if ($a -match '^[yY]') { $mode = 'all' }
    }
    Write-Host '    Installing: database dump, downloading images…'
    $code = Invoke-WslRoot "$ev timeout 3600 $iu apply $mode"
    if ($code -eq 0) {
      Copy-EnvToRun
      docker @compose up -d --remove-orphans
      Write-Host '    Check after the update (up to 15 minutes)…'
      $code = Invoke-WslRoot "$ev timeout 1800 $iu verify"
      if ($code -ne 0) {
        Write-Warning 'Errors appeared after the update: restoring the previous versions.'
        [void](Invoke-WslRoot "$ev timeout 3600 $iu rollback")
        Copy-EnvToRun
        docker @compose up -d --remove-orphans
        Write-Warning "Rolled back: previous versions; databases of updated Synapse/MAS/Authentik restored from the pre-update dump. Log: /mnt/wsl/$MountName/status/image-update.log"
        [void](Invoke-WslRoot "$ev timeout 60 $iu report rolled-back")
      } else {
        Write-Host '    New versions installed, no errors.' -ForegroundColor Green
        [void](Invoke-WslRoot "$ev timeout 60 $iu report updated")
      }
    } elseif ($code -ne 3) {
      Write-Warning "Image update not done, versions unchanged. Log: /mnt/wsl/$MountName/status/image-update.log"
      [void](Invoke-WslRoot "$ev timeout 60 $iu report not-applied")
    }
  }
}

$dom = (Select-String -Path "$Run\.env" -Pattern '^DOMAIN=(.+)$' | Select-Object -First 1).Matches[0].Groups[1].Value.Trim()
Write-Host "`nDone. Matrix: https://matrix.$dom (only through the VPS). Check: wsl -d $StackDistro -u root, then bash /mnt/wsl/$MountName/stack/scripts/check.sh" -ForegroundColor Green
Write-Host 'Before shutting down or rebooting into Linux, run stop.ps1.'
Finish 0
