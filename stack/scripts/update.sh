#!/usr/bin/env bash
# Image update ([Home], root). Versions are pinned in docker-compose.yml and change with a project update
# (sync.sh: docs/stack/project-update.md). This script: database dump -> pull/build images -> restart.
# docs/stack/update.md
set -euo pipefail
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"
[ "$(id -u)" = 0 ] || die "run as root"
load_env
require_disk
cd "$STACK_DIR"

db="$(cid_of db)"
if [ -n "$db" ]; then
  f="$DATA_ROOT/dumps/before-update-$(date +%F-%H%M).sql.gz"
  echo "== Dump of all databases: $f"
  (umask 077; docker exec "$db" pg_dumpall -U postgres | gzip -n > "$f.tmp") && mv "$f.tmp" "$f" || die "pg_dumpall failed"
  ls -1t "$DATA_ROOT"/dumps/before-update-*.sql.gz 2>/dev/null | tail -n +4 | xargs -r rm -f   # keep 3
else
  echo "== DB is not running: dump skipped"
fi

echo "== Pulling images"
docker compose pull --ignore-buildable
echo "== Building own images (caddy, wireguard, render, backup, admin-bot — enabled profiles)"
docker compose build --pull

if is_wsl; then
  echo
  echo "Images are ready. Restart the stack: PowerShell (admin) .\\stop.ps1, then .\\start.ps1"
  echo "Then: bash $STACK_DIR/scripts/check.sh"
else
  docker compose up -d --remove-orphans
  echo "Done. Check: bash $STACK_DIR/scripts/check.sh"
fi
echo "Rollback: docs/stack/update.md (\"If it does not work after an update\")."
