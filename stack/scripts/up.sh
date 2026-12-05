#!/usr/bin/env bash
# Start the stack. Refuses to start if the disk is not mounted or is the wrong disk.
set -euo pipefail
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"

load_env
require_disk

for _ in $(seq 1 60); do
  docker info >/dev/null 2>&1 && break
  sleep 2
done
docker info >/dev/null 2>&1 || die "Docker is not running"

for d in $DATA_DIRS; do
  [ -d "$DATA_ROOT/$d" ] || die "Missing $DATA_ROOT/$d. Run scripts/init.sh"
done
[ -s "$DATA_ROOT/synapse/signing.key" ] || die "No Synapse signing key. Run scripts/init.sh"

# Backup (profile backup): only if the matrix-backup partition is mounted, otherwise it would write to the system disk
if [[ ",${COMPOSE_PROFILES:-}," == *,backup,* ]]; then
  BACKUP_ROOT="${BACKUP_DIR:-/mnt/matrix-backup}"
  if mountpoint -q "$BACKUP_ROOT"; then
    [ -f "$BACKUP_ROOT/.backup-marker" ] || echo matrix-backup > "$BACKUP_ROOT/.backup-marker"
    export BACKUP_ROOT
  else
    echo "WARNING: the backup profile is enabled, but $BACKUP_ROOT is not mounted — backup is off for this run" >&2
    COMPOSE_PROFILES=$(echo ",$COMPOSE_PROFILES," | sed 's/,backup,/,/; s/^,//; s/,$//')
    export COMPOSE_PROFILES
  fi
fi

cd "$STACK_DIR"
docker compose up -d --remove-orphans
echo "Stack started."
