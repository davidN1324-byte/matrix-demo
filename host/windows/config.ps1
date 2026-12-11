# Settings for start.ps1 and stop.ps1. Fill in once.

# Serial number of the disk with the matrix partitions. The disk may be SHARED with other projects (e.g. partitions 1–2
# of another stack, 3–4 matrix): start/stop.ps1 mount and unmount only their own partitions, by the ext4 LABELS matrix and matrix-backup.
# Find it (PowerShell as administrator):
#   Get-Disk | Format-List Number, FriendlyName, SerialNumber, Size
$DiskSerial = ''          # enter the SerialNumber from Get-Disk above, e.g. 'ABC123XYZ'

# Number of the matrix partition: needed only to attach the disk to WSL if it is not attached yet.
# Which partition gets mounted is decided by the label (matrix), so a wrong number never mounts another project's partition.
$Partition = 1

# The disk appears in WSL as /mnt/wsl/<MountName>; Docker Desktop sees this path
$MountName = 'matrix'

# Backup partition (ext4, label matrix-backup, docs/stack/backup.md). 0 = none. Mounted in WSL as /mnt/wsl/matrix-backup.
# Partition number: Get-Partition -DiskNumber <disk number> | Format-Table PartitionNumber, Size. Mounted by label.
$BackupPartition = 2
# Serial number of the disk with this partition; empty = the same disk as the data ($DiskSerial)
$BackupDiskSerial = ''

# Fallback WSL distro to check whether the disk is mounted (the default distro is tried first).
# docker-desktop is available while Docker Desktop is running.
$Distro = 'docker-desktop'

# Temporary local copy of the project (compose runs from here), deleted by stop.ps1.
# .env in it is readable only by Administrators and SYSTEM; other files inherit ProgramData permissions
# (Docker Desktop, running as a normal user, must read them).
$Run = "$env:ProgramData\matrix-run"

# wsl.exe output in UTF-8 (otherwise UTF-16 shows up "with spaces")
$env:WSL_UTF8 = '1'

$DockerDesktopExe = "$env:ProgramFiles\Docker\Docker\Docker Desktop.exe"

# The shared WSL distro of all self-hosted projects: sync.sh and post-install.sh run in it as root
# (docs/windows/selfhosted-distro.md).
$StackDistro = 'selfhosted'

# New version in the project folder on start.ps1 (stack\VERSION newer than on the disk):
#   'ask'  — ask and move it to the disk with sync.sh;  'auto' — without asking;  'off' — do not check
$ProjectSync = 'ask'
