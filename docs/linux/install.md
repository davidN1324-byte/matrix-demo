# Linux (Debian): installation

[← Contents](../../README.md)

> **The installation order is in [clean-install.md](../clean-install.md).** On Linux the host steps (2–5 and 11) are
> replaced by this page; DNS, VPS, keys and checks are the same.

Partitions: ext4 labelled `matrix` (and optionally `matrix-backup`), e.g. `mkfs.ext4 -L matrix /dev/sdX1`.

**[Home]** (`sudo -i`), from `<PROJECT>`:
```bash
bash host/linux/install-docker-debian.sh          # if Docker is not installed yet
apt install -y curl openssl jq rsync
bash host/linux/setup-linux.sh                    # partition labelled matrix -> /mnt/matrix, matrix-backup -> /mnt/matrix-backup,
                                                  # service matrix-stack.service, /etc/matrix-stack.conf
grep -q '^export DATA_ROOT=' /root/.bashrc || echo 'export DATA_ROOT=/mnt/matrix' >> /root/.bashrc
export DATA_ROOT=/mnt/matrix
mkdir -p $DATA_ROOT/stack
tar -C stack --exclude=./.env --exclude=./.upstream --exclude=./.migrations --exclude='*.new' -cf - . | tar -C $DATA_ROOT/stack -xf -
bash $DATA_ROOT/stack/scripts/init.sh example.com
```
Keys — [clean-install, step 8](../clean-install.md#step-8-home-keys--wsl-matrix). Start:
```bash
systemctl start matrix-stack
bash $DATA_ROOT/stack/scripts/post-install.sh
bash $DATA_ROOT/stack/scripts/check.sh
```
`matrix-stack.service` starts the stack at boot (only if the disk is mounted) and, on each start, brings in a newer
project version from `<PROJECT>` (`PROJECT_SYNC` in `/etc/matrix-stack.conf`) and checks image updates in the background.

A disk moved from Windows works unchanged (the same `.env`; `DATA_ROOT` comes from `.env`).
Do not attach the partition to Windows and Linux at the same time.
