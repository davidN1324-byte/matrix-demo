# Windows: installation

[← Contents](../../README.md) · Back: [Shared WSL distro](selfhosted-distro.md) · Next: [Windows: every day](daily.md)

> **The installation order is in [clean-install.md](../clean-install.md).** This page has the details for steps 3–7.

## 0. The disk

The stack keeps all data on its own ext4 partitions, attached to WSL with `wsl --mount`:

| Label | Content | Size |
| --- | --- | --- |
| `matrix` | databases, media, configs, keys, `stack/` | 50 GB+ (media grows) |
| `matrix-backup` | restic snapshots (optional) | about the size of `matrix` |

They may sit on a disk shared with other partitions: `start.ps1`/`stop.ps1` mount and unmount only partitions with
**these labels**. Creating them (on a separate or empty disk — formatting erases it!) from **[Home]** after
`wsl --mount \\.\PHYSICALDRIVE<N> --bare`:
```bash
lsblk                                    # find the new disk, e.g. /dev/sdc
mkfs.ext4 -L matrix /dev/sdc1            # an existing empty partition
mkfs.ext4 -L matrix-backup /dev/sdc2
```
(Partition the disk first with Windows Disk Management or `fdisk` — leave the partitions unformatted for Windows.)
Then `wsl --unmount \\.\PHYSICALDRIVE<N>`.

## 1. Docker Desktop

Install Docker Desktop (WSL2 backend). Autostart can be off: `start.ps1` starts it itself.

## 2. config.ps1

**[PC, PowerShell]** in `<PROJECT>\host\windows`:
```powershell
Get-Disk | Format-Table Number, FriendlyName, SerialNumber, Size
Get-Partition -DiskNumber <N> | Format-Table PartitionNumber, Size
```
In `config.ps1`: `$DiskSerial` — the disk serial number; `$Partition` — the `matrix` partition number; `$BackupPartition`
— the `matrix-backup` one (the number is needed only to attach the disk the first time; which partition gets mounted is
decided by the label). Save the file as UTF-8 **with BOM**.

## 3. Attach the disk

```powershell
.\start.ps1 -MountOnly
```
The disk appears in WSL as `/mnt/wsl/matrix`.

## 4. Project to the disk and init.sh

**[Home]** (`wsl -d selfhosted`, then `mx`):
```bash
mkdir -p $DATA_ROOT/stack
tar -C $PROJECT/stack --exclude=./.env --exclude=./.upstream --exclude=./.migrations --exclude='*.new' -cf - . | tar -C $DATA_ROOT/stack -xf -
bash $DATA_ROOT/stack/scripts/init.sh example.com
```
Then the keys: [clean-install, step 8](../clean-install.md#step-8-home-keys--home).

## 5. First start

```powershell
.\start.ps1                  # answer "Run post-install.sh?" with y
```
`post-install.sh` creates the administrator and prints a temporary password. Check: **[Home]** `bash $DATA_ROOT/stack/scripts/check.sh`.
