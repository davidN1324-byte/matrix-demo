#!/usr/bin/env bash
# backup container: a restic snapshot every BACKUP_INTERVAL_MIN minutes, only if something changed.
# Keeps snapshots of the last BACKUP_KEEP_HOURS hours (at least one). Full guide: docs/stack/backup.md
#
#   loop    (default) run on schedule
#   now     take a snapshot now, even without changes (backup.sh now)
#   health  Docker check: the last run is recent and without error
#
# Volumes (read-only): /data/synapse (chat files, signing key), /data/stack (.env), /data/config,
# /data/secrets (MAS keys), /data/authentik (Authentik files), /data/bot (admin bot); /data/dumps (DB dumps synapse, mas, authentik and state); /backup (matrix-backup partition: restic/ — repository, cache/ — restic cache).
set -uo pipefail

export RESTIC_REPOSITORY=/backup/restic RESTIC_CACHE_DIR=/backup/cache
KEEP_H="${BACKUP_KEEP_HOURS:-48}"
INT_MIN="${BACKUP_INTERVAL_MIN:-60}"
FORCE_H="${BACKUP_FORCE_HOURS:-24}"
MAX_PCT="${BACKUP_MAX_USE_PCT:-90}"
PRUNE_HOUR="${BACKUP_PRUNE_HOUR:-3}"          # UTC: once a day free the space of forgotten snapshots

STATE=/data/dumps/.backup-state   # "run_time result snapshot_time db_fingerprint used_% prune_day"
REF=/data/dumps/.backup-ref       # start time of the last snapshot (files with a newer ctime = changes)
DBS=(synapse mas authentik)
DUMPDIR=/data/dumps
SRC=(/data/synapse /data/stack /data/config /data/secrets /data/authentik)
# /data/bot (admin bot: encryption keys, codes) is saved in every snapshot but does not trigger a snapshot:
# its database changes on every sync with Synapse
PATHS=("${SRC[@]}" "$DUMPDIR")
[ -d /data/bot ] && PATHS+=(/data/bot)
# Service files that are recreated anyway — not saved
EXCL=(--exclude '/data/synapse/homeserver.pid' --exclude '*.log' --exclude '/data/dumps/.backup-*')

# Tables that change by themselves all the time (presence, login IPs, stream positions, tasks, sessions).
# Their changes do not trigger a snapshot; the daily snapshot (BACKUP_FORCE_HOURS) saves them anyway.
VOLATILE='^(user_ips|presence_stream|stream_positions|user_daily_visits|ui_auth_sessions.*|scheduled_tasks|worker_.*|device_lists_.*|federation_.*|.*_session.*|queue_jobs|queue_workers|access_tokens|compat_access_tokens|oauth2_access_tokens|authentik_events_.*|authentik_tasks_.*|authentik_core_authenticatedsession|django_.*|.*reputation.*)$'
log() { echo "$(date -u '+%Y-%m-%d %H:%M:%S') UTC  $*"; }
use_pct() { df --output=pcent /backup 2>/dev/null | tail -n1 | tr -dc '0-9'; }

run_epoch=0; status=none; snap_epoch=0; fp=""; prune_day=""
# shellcheck disable=SC2034
[ -r "$STATE" ] && read -r run_epoch status snap_epoch fp _pct prune_day < "$STATE"
save_state() {
  status="$1"
  printf '%s %s %s %s %s %s\n' "$(date +%s)" "$status" "${snap_epoch:-0}" "${fp:--}" "$(use_pct)" "${prune_day:--}" \
    > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"
  # The result — also for the admin bot ("backup failed" notification): only time and result, no dumps or secrets
  if [ -d /data/status ]; then
    cut -d' ' -f1-2 "$STATE" > /data/status/.backup.tmp && chmod 644 /data/status/.backup.tmp \
      && mv /data/status/.backup.tmp /data/status/backup
  fi
}
fail() { log "ERROR: $*"; save_state "error:$(echo "$*" | tr ' ' '_' | cut -c1-60)"; return 1; }

db_fingerprint() {
  local d out=""
  for d in "${DBS[@]}"; do
    out="$out$(psql -d "$d" -tAqc "SELECT coalesce(sum(n_tup_ins + n_tup_upd + n_tup_del), 0) FROM pg_stat_user_tables
              WHERE relname !~ '$VOLATILE'")-"
  done
  echo "${out%-}"
}

# Did files change since the last snapshot started (ctime cannot be faked by restoring an "old" date)
files_changed() {
  [ -f "$REF" ] || { echo yes; return; }
  find "${SRC[@]}" \( -name '*.log' -o -name homeserver.pid \) -prune \
    -o -cnewer "$REF" -print -quit 2>/dev/null
}

free_space() {
  log "Partition is $(use_pct)% full (threshold $MAX_PCT%): deleting snapshots older than ${KEEP_H} h and freeing space"
  restic forget -q --host matrix --tag matrix --keep-within "${KEEP_H}h" --keep-last 1 || true
  restic prune -q || true
  prune_day=$(date -u +%F)
}

run_once() {
  local force="${1:-}" now start newfp changed pct rc
  [ -f /backup/.backup-marker ] \
    || { fail "no /backup/.backup-marker: the backup partition is not mounted — not writing to the system disk"; return; }
  [ -n "${RESTIC_PASSWORD:-}" ] || { fail "RESTIC_PASSWORD is empty in .env"; return; }
  if ! restic cat config >/dev/null 2>&1; then
    log "Creating the restic repository in /backup/restic"
    restic init -q || { fail "restic init failed (wrong RESTIC_PASSWORD for an existing repository?)"; return; }
  fi

  pct=$(use_pct)
  if [ "${pct:-0}" -ge "$MAX_PCT" ]; then
    free_space
    pct=$(use_pct)
    [ "$pct" -lt "$MAX_PCT" ] || { fail "the backup partition is $pct% full: there is more data than fits"; return; }
  fi

  now=$(date +%s)
  newfp=$(db_fingerprint) || { fail "the database is not available"; return; }
  changed=$(files_changed)
  if [ -z "$force" ] && [ -z "$changed" ] && [ "$newfp" = "$fp" ] && [ $(( now - snap_epoch )) -lt $(( FORCE_H * 3600 )) ]; then
    log "No changes — no snapshot needed"
    save_state skip
    return 0
  fi

  start=$now
  log "Snapshot: ${force:+(manual) }${changed:+files changed }$( [ "$newfp" != "$fp" ] && echo 'database changed')"
  local d
  for d in "${DBS[@]}"; do
    pg_dump --no-owner -d "$d" | gzip -n > "$DUMPDIR/$d-db.sql.gz.tmp" && mv "$DUMPDIR/$d-db.sql.gz.tmp" "$DUMPDIR/$d-db.sql.gz" \
      || { rm -f "$DUMPDIR/$d-db.sql.gz.tmp"; fail "pg_dump $d failed"; return; }
  done
  restic backup -q --host matrix --tag matrix "${EXCL[@]}" "${PATHS[@]}"
  rc=$?
  # 3 = snapshot created, but some files could not be read (e.g. deleted during the backup)
  [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ] || { fail "restic backup exited with code $rc"; return; }
  touch -d "@$start" "$REF"
  snap_epoch=$start; fp=$newfp

  # Snapshots older than KEEP_H hours before the latest are forgotten at once; space is freed once a day
  restic forget -q --host matrix --tag matrix --keep-within "${KEEP_H}h" --keep-last 1 \
    || log "warning: restic forget failed"
  if [ "$(date -u +%H)" -ge "$PRUNE_HOUR" ] && [ "$prune_day" != "$(date -u +%F)" ]; then
    log "Daily prune and repository check"
    restic prune -q || log "warning: restic prune failed"
    restic check -q || { fail "restic check: the repository is damaged"; return; }
    prune_day=$(date -u +%F)
  fi
  save_state "ok$([ "$rc" -eq 3 ] && echo -partial)"
  log "Done. Partition usage: $(use_pct)%"
}

locked() { exec 9>/tmp/backupd.lock; flock "$@" 9; }

case "${1:-loop}" in
  loop)
    log "Backup: every $INT_MIN min when changed, keep $KEEP_H h, forced every $FORCE_H h"
    sleep 300   # let the stack start
    while true; do
      ( locked; run_once ) || true
      [ -r "$STATE" ] && read -r run_epoch status snap_epoch fp _pct prune_day < "$STATE"
      step=$(( INT_MIN * 60 ))
      next=$(( ( $(date +%s) / step + 1 ) * step + 300 ))   # even intervals, +5 min
      sleep $(( next - $(date +%s) ))
    done
    ;;
  now)
    locked -w 3600 || { echo "Another backup did not finish within an hour"; exit 1; }
    run_once force
    ;;
  health)
    [ -r "$STATE" ] || exit 1
    read -r run_epoch status _ < "$STATE"
    [ $(( $(date +%s) - run_epoch )) -lt $(( INT_MIN * 120 + 900 )) ] && [ "${status%%:*}" != error ]
    ;;
  *) echo "Usage: backupd.sh loop|now|health" >&2; exit 1 ;;
esac
