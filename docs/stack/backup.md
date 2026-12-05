# Backup

[← Contents](../../README.md)

The `backup` container (profile `backup`) takes a **restic** snapshot to the **`matrix-backup`** partition
every `BACKUP_INTERVAL_MIN` (60) minutes when something changed, and at least once every `BACKUP_FORCE_HOURS` (24) hours.
Snapshots of the last `BACKUP_KEEP_HOURS` (48) hours are kept. The repository is encrypted with `RESTIC_PASSWORD`.
Change detection: file ctimes since the last snapshot plus a fingerprint of the databases (tables that change by
themselves — presence, stream positions, sessions — are ignored), so an idle server does not produce snapshots.

**What is saved:** dumps of the `synapse`, `mas`, `authentik` databases; chat files and the Synapse **signing key**
(`synapse/`); `stack/` with `.env`; `secrets/` (MAS keys); `config/`; `authentik/data/`; `bot/` (admin bot: encryption
keys and codes, without `audit.log`; bot changes alone do not trigger a snapshot — they go into the next one).
End-to-end encryption keys of conversations are kept by the members (recovery key), not on the server.

**Limitations:** if the backup partition is on the same physical disk, it does not protect against a disk failure, theft
or ransomware on the PC. Snapshots are kept `BACKUP_KEEP_HOURS` (48) hours: damage noticed later cannot be fixed from the
backup. Keep a second copy elsewhere: from time to time copy the restic repository (`/mnt/matrix-backup/restic`) to a
separate medium (it is encrypted; password — `RESTIC_PASSWORD`), or use `restic copy` to a remote repository.

## Enable

```bash
bash $DATA_ROOT/stack/scripts/keys.sh set RESTIC_PASSWORD     # a long password; store it OUTSIDE this PC
bash $DATA_ROOT/stack/scripts/keys.sh set COMPOSE_PROFILES    # add backup
```
Windows: `$BackupPartition` in `config.ps1` (the partition is attached as `/mnt/wsl/matrix-backup`).
Linux: `setup-linux.sh` has already added `/mnt/matrix-backup` to fstab. Restart the stack.
Without the mounted partition the profile is turned off for that run (backup never writes to the system disk).
The partition must be ext4 labelled `matrix-backup`; the start scripts put a `.backup-marker` file on it, and the backup
refuses to write to a folder without that marker.

## Check

```bash
S=$DATA_ROOT/stack/scripts
bash $S/backup.sh            # status and list of snapshots
bash $S/backup.sh now        # snapshot now
bash $S/backup.sh check      # repository integrity
bash $S/backup.sh restore /data/stack/.env      # test restore into $DATA_ROOT/restore/<date>/
```

## Restore

- Single files: `backup.sh restore <path> [snapshot]` — into `$DATA_ROOT/restore/…`, the original is untouched.
- Everything (data + three databases): `backup.sh restore-all [snapshot]` — asks for confirmation, takes a safety
  snapshot first, stops the services (except `db`), restores files and databases. Then restart the stack and `check.sh`.
- New disk: mount the `matrix` partition, copy the project, `init.sh` with **the same `.env`** from the snapshot
  (`backup.sh restore /data/stack/.env` from another copy), start the stack, `restore-all`.
