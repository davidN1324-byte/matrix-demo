#!/usr/bin/env bash
# Backup management ([Home], root). Snapshots are made by the backup container (profile backup). docs/stack/backup.md
#   bash backup.sh                      — status and list of snapshots
#   bash backup.sh now                  — snapshot now
#   bash backup.sh check                — repository integrity check
#   bash backup.sh restore <path> [snapshot]  — files from a snapshot into $DATA_ROOT/restore/<date>/ (overwrites nothing)
#   bash backup.sh restore-all [snapshot]     — FULL restore: data + synapse, mas, authentik databases
# <path> inside the snapshot: /data/synapse/media_store/…, /data/stack/.env, /data/dumps/synapse-db.sql.gz …
set -euo pipefail
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"
[ "$(id -u)" = 0 ] || die "run as root"
load_env
require_disk

BROOT="${BACKUP_DIR:-}"
if [ -z "$BROOT" ]; then
  for p in /mnt/matrix-backup /mnt/wsl/matrix-backup; do mountpoint -q "$p" && { BROOT=$p; break; }; done
fi
[ -n "$BROOT" ] && [ -f "$BROOT/.backup-marker" ] || die "matrix-backup partition not found (BACKUP_DIR in .env or /mnt/matrix-backup)"
[ -n "${RESTIC_PASSWORD:-}" ] || die "RESTIC_PASSWORD is empty in .env"

# restic from the backup container image (nothing to install on the host); disk data is read-only
restic() {
  docker run --rm -i -e RESTIC_PASSWORD -e RESTIC_REPOSITORY=/backup/restic -e RESTIC_CACHE_DIR=/backup/cache \
    -v "$BROOT:/backup" -v "$DATA_ROOT/restore:/restore" --entrypoint restic matrix-backup:1 "$@"
}
mkdir -p "$DATA_ROOT/restore"

cmd="${1:-status}"
case "$cmd" in
status)
  echo "State: $(cat "$DATA_ROOT/dumps/.backup-state" 2>/dev/null || echo 'no snapshots yet')"
  echo "(run_time result snapshot_time fingerprint used_% prune_day)"
  restic snapshots --compact
  ;;
now)
  cid="$(cid_of backup)"; [ -n "$cid" ] || die "the backup container is not running (COMPOSE_PROFILES=…,backup)"
  docker exec "$cid" bash /usr/local/bin/backupd.sh now
  ;;
snapshots) restic snapshots ;;
check) restic check ;;
restore)
  [ -n "${2:-}" ] || die "backup.sh restore <path> [snapshot]"
  dst="/restore/$(date +%F-%H%M%S)"
  restic restore "${3:-latest}" --target "$dst" --include "$2"
  echo "Restored to $DATA_ROOT/restore/${dst#/restore/} (the original is untouched)."
  ;;
restore-all)
  snap="${2:-latest}"
  echo "WARNING: the stack's data and databases will be replaced by snapshot $snap. The current state is saved as a snapshot first (if backup works)."
  read -rp "Type RESTORE to continue: " a; [ "$a" = RESTORE ] || exit 1
  cid="$(cid_of backup)"; [ -n "$cid" ] && docker exec "$cid" bash /usr/local/bin/backupd.sh now || true
  dst="/restore/full-$(date +%F-%H%M%S)"
  restic restore "$snap" --target "$dst"
  src="$DATA_ROOT/restore/${dst#/restore/}/data"
  [ -d "$src/synapse" ] || die "the snapshot has no /data/synapse"
  cd "$STACK_DIR"
  echo "== Stopping services (except db)"
  docker compose stop synapse mas authentik-server authentik-worker admin-bot backup lk-jwt-service caddy || true
  echo "== Files"
  for d in synapse secrets; do
    [ -d "$src/$d" ] && rsync -a --delete "$src/$d/" "$DATA_ROOT/$d/"
  done
  # /data/authentik in the snapshot = $DATA_ROOT/authentik/data (may be absent in older snapshots)
  [ -d "$src/authentik" ] && mkdir -p "$DATA_ROOT/authentik/data" && rsync -a --delete "$src/authentik/" "$DATA_ROOT/authentik/data/"
  # /data/bot — admin bot (may be absent in older snapshots)
  [ -d "$src/bot" ] && mkdir -p "$DATA_ROOT/bot" && rsync -a --delete "$src/bot/" "$DATA_ROOT/bot/" && chown -R 10001:10001 "$DATA_ROOT/bot"
  ensure_dirs
  chown -R 991:991 "$DATA_ROOT/synapse"
  chown -R 1000:1000 "$DATA_ROOT/authentik/data"
  echo "== Databases"
  db="$(cid_of db)"; [ -n "$db" ] || die "the db container is not running"
  for n in synapse mas authentik; do
    f="$src/dumps/$n-db.sql.gz"
    # older snapshots may have no Authentik dump: its database is left as is
    if [ "$n" = authentik ] && [ ! -s "$f" ]; then echo "   authentik: no dump in the snapshot (older snapshot) — the current one is kept"; continue; fi
    [ -s "$f" ] || die "no $n dump in the snapshot"
    docker exec -i "$db" psql -v ON_ERROR_STOP=1 -U postgres -q -c "DROP DATABASE IF EXISTS \"$n\" WITH (FORCE)" \
      -c "CREATE DATABASE \"$n\" OWNER \"$n\" TEMPLATE template0 ENCODING 'UTF8' LC_COLLATE 'C' LC_CTYPE 'C'"
    gunzip -c "$f" | docker exec -i "$db" psql -v ON_ERROR_STOP=1 -q -U "$n" -d "$n" >/dev/null
    echo "   $n: restored"
  done
  echo "Done. .env from the snapshot: $src/stack/.env (compare with the current one; database passwords must match)."
  echo "Start: Windows — stop.ps1 + start.ps1; Linux — systemctl restart matrix-stack"
  ;;
*) sed -n '2,9p' "$0"; exit 2 ;;
esac
