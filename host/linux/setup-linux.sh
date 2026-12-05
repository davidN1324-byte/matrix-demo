#!/usr/bin/env bash
# One-time setup on Linux (Debian): disk auto-mount + stack autostart.
# Run: sudo ./setup-linux.sh [PARTITION_LABEL]   (default matrix)
set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "Run as root: sudo $0"; exit 1; }

LABEL="${1:-matrix}"
MNT=/mnt/matrix
# Project folder = where this script is run from (<PROJECT>/host/linux/setup-linux.sh)
PROJECT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
CONF=/etc/matrix-stack.conf

DEV="$(blkid -L "$LABEL" || true)"
[ -n "$DEV" ] || { echo "No partition labelled $LABEL found (e2label /dev/sdXN $LABEL)."; exit 1; }
[ "$(blkid -s TYPE -o value "$DEV")" = ext4 ] || { echo "$DEV is not ext4"; exit 1; }
UUID="$(blkid -s UUID -o value "$DEV")"

mkdir -p "$MNT"
if ! grep -qs "[[:space:]]$MNT[[:space:]]" /etc/fstab; then
  echo "UUID=$UUID $MNT ext4 defaults,nofail,x-systemd.device-timeout=10s 0 2" >> /etc/fstab
  echo "Added to /etc/fstab (by UUID, nofail)."
fi
systemctl daemon-reload
mountpoint -q "$MNT" || mount "$MNT"

# Backup partition (optional): ext4 labelled matrix-backup -> /mnt/matrix-backup (docs/stack/backup.md)
BDEV="$(blkid -L matrix-backup || true)"
if [ -n "$BDEV" ]; then
  BMNT=/mnt/matrix-backup
  mkdir -p "$BMNT"
  if ! grep -qs "[[:space:]]$BMNT[[:space:]]" /etc/fstab; then
    echo "UUID=$(blkid -s UUID -o value "$BDEV") $BMNT ext4 defaults,nofail,x-systemd.device-timeout=10s 0 2" >> /etc/fstab
    echo "Backup partition $BDEV added to /etc/fstab -> $BMNT."
  fi
  systemctl daemon-reload
  mountpoint -q "$BMNT" || mount "$BMNT" || echo "Could not mount $BMNT (ext4?)."
else
  echo "No partition labelled matrix-backup — backup is not set up (docs/stack/backup.md)."
fi

# New project version on stack start (host/linux/project-sync.sh). Your own values in the file are not overwritten.
if [ ! -f "$CONF" ]; then
  cat > "$CONF" <<CONF_EOF
# Settings of matrix-stack.service (host/linux/setup-linux.sh). Full guide: docs/linux/install.md
# Project folder: on stack start a new version is taken from it (stack/VERSION newer than on the disk)
PROJECT_DIR="$PROJECT_DIR"
# auto — update the stack on the disk (sync.sh) on start; check — only report to the log; off — do not check
PROJECT_SYNC=auto
CONF_EOF
  echo "Created $CONF (PROJECT_DIR=$PROJECT_DIR, PROJECT_SYNC=auto)."
else
  grep -q '^PROJECT_DIR=' "$CONF" || echo "PROJECT_DIR=\"$PROJECT_DIR\"" >> "$CONF"
  grep -q '^PROJECT_SYNC=' "$CONF" || echo 'PROJECT_SYNC=auto' >> "$CONF"
  echo "$CONF already exists, your values are kept: $(grep -E '^PROJECT_(DIR|SYNC)=' "$CONF" | tr '\n' ' ')"
fi

cat > /etc/systemd/system/matrix-stack.service <<EOF
[Unit]
Description=Matrix stack (docker compose)
# Does not start if the disk is not mounted
RequiresMountsFor=$MNT
Requires=docker.service
Wants=network-online.target
After=docker.service network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
# PROJECT_DIR, PROJECT_SYNC: new project version on start (host/linux/project-sync.sh)
EnvironmentFile=-$CONF
# via bash: scripts on the disk may lack the exec bit (copied from Windows, archives)
# "-": a failed project update does not block starting the installed version
ExecStartPre=-/bin/bash \${PROJECT_DIR}/host/linux/project-sync.sh pre
ExecStart=/bin/bash $MNT/stack/scripts/up.sh
ExecStartPost=-/bin/bash \${PROJECT_DIR}/host/linux/project-sync.sh post
ExecStop=/bin/bash $MNT/stack/scripts/down.sh
# with a margin: sync.sh and post-install.sh after a project update
TimeoutStartSec=900

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable matrix-stack.service
echo "Done. Disk: $DEV -> $MNT. Autostart enabled (matrix-stack.service)."
echo "If $MNT/stack does not exist yet, copy the stack/ folder there and run scripts/init.sh."
