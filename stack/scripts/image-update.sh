#!/usr/bin/env bash
# New image versions: fixes (X.Y.Z -> X.Y.Z+1) are installed automatically, bigger updates — with consent.
# Before installing — a dump of all databases; after — check.sh; new errors appeared — the previous versions come back.
# A rollback of Synapse, MAS or Authentik restores its database from that dump too: the new version has already migrated the
# schema and the old one does not start on it (Authentik: "Unsupported downgrade"). Writes made after the update (minutes) are lost.
#   bash image-update.sh               Linux by hand: check, ask about big ones, install, verify (root required)
#   bash image-update.sh --auto        Linux service after start (project-sync.sh): fixes only, big ones — to the log
#   check | apply patch|all | verify | rollback   steps for start.ps1 (Windows: it does the restart)
#   restore-db synapse|mas|authentik [dump]     by hand: one database from the pre-update dump (default: the latest)
# Versions are written to .env (SYNAPSE_IMAGE= …): project files stay unchanged. A project update with a newer version
# clears an outdated value by itself (clean). Details: docs/stack/update.md
set -uo pipefail
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"
load_env
cd "$STACK_DIR" || exit 1
ST="$DATA_ROOT/status"; mkdir -p "$ST"
PLAN="$ST/image-update.plan"; PREV="$ST/image-update.prev"; BEFORE="$ST/image-update.before"; LOG="$ST/image-update.log"
note() { echo "   $*"; echo "$(date -u '+%F %T') $*" >> "$LOG"; }

services_of() {
  case "$1" in
    SYNAPSE_IMAGE) echo "pull synapse" ;;
    AUTHENTIK_IMAGE) echo "pull authentik-server authentik-worker" ;;
    LKJWT_IMAGE) echo "pull lk-jwt-service" ;;
    SYNAPSE_ADMIN_IMAGE) echo "pull synapse-admin" ;;
    ELEMENT_IMAGE) echo "pull element-web" ;;
    MAS_IMAGE) echo "pull mas" ;;
    RESTIC_IMAGE) echo "build backup" ;;
  esac
}
db_of() {   # the service's database (a version downgrade only together with it)
  case "$1" in SYNAPSE_IMAGE) echo synapse ;; MAS_IMAGE) echo mas ;; AUTHENTIK_IMAGE) echo authentik ;; esac
}
default_of() { grep -ohE "\\\$\\{$1:-[^}\"]+" docker-compose.yml | head -n1 | sed -E "s/^\\\$\\{$1:-//"; }
newer() { local a="${1##*:}" b="${2##*:}"; a="${a#v}"; b="${b#v}"; [ "$a" != "$b" ] && [ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -n1)" = "$b" ]; }

# A .env value not newer than the project version (the project was updated) — remove it: the project version applies
clean() {
  local var val def
  for var in SYNAPSE_IMAGE MAS_IMAGE ELEMENT_IMAGE AUTHENTIK_IMAGE LKJWT_IMAGE SYNAPSE_ADMIN_IMAGE RESTIC_IMAGE; do
    val="$(sed -n "s/^$var=//p" .env | tail -n1)"; [ -n "$val" ] || continue
    def="$(default_of "$var")"
    if [ -n "$def" ] && ! newer "$def" "$val"; then set_env "$var" ""; note "$var: the project already has $def — value $val removed"; fi
  done
}

check() {   # table and plan; 0 — nothing to install, 10 — fixes only, 11 — big ones too
  clean
  bash "$STACK_DIR/scripts/versions.sh" --plan "$PLAN"
  grep -q '|big$' "$PLAN" 2>/dev/null && return 11
  grep -q '|patch$' "$PLAN" 2>/dev/null && return 10
  return 0
}

dump_all() {
  local db f
  db="$(cid_of db)"
  [ -n "$db" ] || { note "the database is not running: no dump — update cancelled"; return 1; }
  mkdir -p "$DATA_ROOT/dumps"; f="$DATA_ROOT/dumps/before-image-update-$(date +%F-%H%M).sql.gz"
  (umask 077; docker exec "$db" pg_dumpall -U postgres | gzip -n > "$f.tmp") && mv "$f.tmp" "$f" \
    || { rm -f "$f.tmp"; note "database dump failed — update cancelled"; return 1; }
  ls -1t "$DATA_ROOT"/dumps/before-image-update-*.sql.gz 2>/dev/null | tail -n +4 | xargs -r rm -f   # keep 3
  echo "$f" > "$ST/image-update.dump"; note "dump of all databases: $f"
}

apply() {   # patch | all: database dump, check.sh "before", .env, pull/build. 0 — installed, 3 — nothing, 1 — error (nothing changed)
  local mode="$1" line var name old new kind act svc
  [ -s "$PLAN" ] || return 3
  : > "$PREV"; local todo=()
  while IFS='|' read -r var name old new kind; do
    [ "$kind" = patch ] || [ "$mode" = all ] || continue
    todo+=("$var|$name|$old|$new")
  done < "$PLAN"
  [ ${#todo[@]} -gt 0 ] || return 3
  dump_all || return 1
  bash "$STACK_DIR/scripts/check.sh" 2>&1 | grep '^\[FAIL\]' | LC_ALL=C sort -u > "$BEFORE" || true
  for line in "${todo[@]}"; do
    IFS='|' read -r var name old new <<<"$line"
    echo "$var=$(sed -n "s/^$var=//p" .env | tail -n1)" >> "$PREV"
    set_env "$var" "$new"
  done
  for line in "${todo[@]}"; do
    IFS='|' read -r var name old new <<<"$line"
    read -r act svc <<<"$(services_of "$var")"
    note "$name: ${old##*:} -> ${new##*:} (downloading)"
    if [ "$act" = pull ]; then docker compose pull -q $(services_of "$var" | cut -d' ' -f2-) || { rollback_env; note "$name: download failed — versions unchanged"; return 1; }
    else docker compose build --pull "$svc" || { rollback_env; note "$name: build failed — versions unchanged"; return 1; }; fi
  done
  return 0
}

rollback_env() { local kv; [ -s "$PREV" ] || return 0; while IFS= read -r kv; do set_env "${kv%%=*}" "${kv#*=}"; done < "$PREV"; }

# One database from a pg_dumpall dump (the section '-- Database "<name>" dump': CREATE DATABASE, owner, contents).
# The services of that database are stopped; the caller starts them (start.ps1 / up.sh). 0 — restored
restore_db() {
  local n="$1" f="${2:-}" db sql svc
  case "$n" in synapse) svc="synapse" ;; mas) svc="mas" ;; authentik) svc="authentik-server authentik-worker" ;;
    *) note "restore-db: unknown database '$n' (synapse, mas, authentik)"; return 1 ;; esac
  [ -n "$f" ] || f="$(cat "$ST/image-update.dump" 2>/dev/null)"
  [ -s "$f" ] || { note "$n: no database dump ($f) — database not restored"; return 1; }
  db="$(cid_of db)"; [ -n "$db" ] || { note "$n: the db container is not running — database not restored"; return 1; }
  sql="$(mktemp)"; chmod 600 "$sql"
  gunzip -c "$f" | awk -v n="$n" '
    $0 == "-- Database \"" n "\" dump" { p = 1 }
    p && /^-- Database ".*" dump$/ && $0 != "-- Database \"" n "\" dump" { exit }
    /^-- PostgreSQL database cluster dump complete/ { exit }
    p' > "$sql"
  if ! grep -q "^CREATE DATABASE \"\?$n\"\? " "$sql" || ! grep -q '^.connect .*'"$n" "$sql"; then
    rm -f "$sql"; note "$n: the dump $f has no such database — not restored"; return 1
  fi
  note "$n: restoring the database from $f (services $svc stopped)"
  # shellcheck disable=SC2086
  docker compose stop $svc >/dev/null 2>&1 || true
  if docker exec -i "$db" psql -v ON_ERROR_STOP=1 -q -U postgres -d postgres -c "DROP DATABASE IF EXISTS \"$n\" WITH (FORCE)" >/dev/null \
     && docker exec -i "$db" psql -v ON_ERROR_STOP=1 -q -U postgres -d postgres < "$sql" >/dev/null; then
    rm -f "$sql"; note "$n: database restored"; return 0
  fi
  rm -f "$sql"; note "$n: database restore FAILED — the dump is intact: $f (docs/stack/update.md, \"Databases\")"; return 1
}

rollback() {   # previous versions in .env; Synapse/MAS/Authentik databases from the dump; rebuild (old images are still on disk)
  rollback_env
  local kv var act svc n
  while IFS= read -r kv; do
    var="${kv%%=*}"; read -r act svc <<<"$(services_of "$var")"
    n="$(db_of "$var")"; [ -n "$n" ] && restore_db "$n"
    [ "$act" = build ] && docker compose build "$svc" >/dev/null 2>&1
  done < "$PREV"
  note "rollback: previous image versions, databases of the updated services from the dump $(cat "$ST/image-update.dump" 2>/dev/null)"
}

wait_up() {   # up to 10 minutes: Synapse, MAS, Authentik respond (a new version may have migrated its database)
  local s c i
  for i in $(seq 1 60); do
    c=0
    for s in synapse authentik-server; do
      [ "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$(cid_of "$s")" 2>/dev/null)" = healthy ] || c=1
    done
    for s in mas authentik-worker; do [ "$(docker inspect -f '{{.State.Status}}' "$(cid_of "$s")" 2>/dev/null)" = running ] || c=1; done
    [ "$c" = 0 ] && { sleep 20; return 0; }
    sleep 10
  done
  return 1
}

verify() {   # 0 — no new errors; 1 — there are some (printed and written to the log)
  wait_up || note "services did not come up within 10 minutes"
  local after new try l
  # Right after a new version starts, the Authentik worker is still migrating its database and applying the configuration —
  # login checks fail for a while. New [FAIL] lines — two more checks 90 s apart; roll back only if the errors remain
  for try in 1 2 3; do
    after="$(bash "$STACK_DIR/scripts/check.sh" 2>&1 | grep '^\[FAIL\]' | LC_ALL=C sort -u)"
    new="$(LC_ALL=C comm -13 "$BEFORE" <(printf '%s\n' "$after" | sed '/^$/d'))"
    [ -z "$new" ] && break
    while IFS= read -r l; do note "check $try/3: $l"; done <<<"$new"
    [ "$try" -lt 3 ] && sleep 90
  done
  if [ -n "$new" ]; then echo "$new" | sed 's/^/   /'; note "new errors after the update — rollback needed"; return 1; fi
  note "no new errors after the update"; return 0
}

# Notification about the result — the same for Linux (linux_run) and Windows (start.ps1): report <result>
report() {
  case "$1" in
    not-applied) notify "Matrix: image update not done" "Versions unchanged. Log: $LOG" 5 ;;
    updated) notify "Matrix: images updated" "$(grep -E ' -> ' "$LOG" 2>/dev/null | tail -n 5)" 2 ;;
    rolled-back) notify "Matrix: image update rolled back" "New check.sh errors — previous versions and databases from the dump. Log: $LOG" 8 ;;
    *) die "report: not-applied|updated|rolled-back" ;;
  esac
  return 0
}

linux_run() {   # Linux: does everything itself (restart via up.sh)
  local auto="$1" code mode=patch a
  is_wsl && die "on Windows image updates are done by start.ps1"
  [ "$(id -u)" = 0 ] || die "root required (sudo)"
  check; code=$?
  [ "$code" = 0 ] && return 0
  if [ "$code" = 11 ]; then
    if [ "$auto" = 1 ] || [ ! -t 0 ]; then
      echo "   Big updates are not installed automatically. To install: sudo bash $STACK_DIR/scripts/image-update.sh"
    else
      read -rp "   Install the big updates too (list above)? A database dump first, then a check and rollback on error [y/N] " a
      [[ "$a" =~ ^[yY] ]] && mode=all
    fi
  fi
  apply "$mode"; code=$?
  [ "$code" = 3 ] && return 0
  [ "$code" = 0 ] || { report not-applied; return 1; }
  bash "$STACK_DIR/scripts/up.sh" || true
  if ! verify; then
    rollback; bash "$STACK_DIR/scripts/up.sh" || true
    echo "   Rolled back: previous versions and their databases from the dump. Log: $LOG"
    report rolled-back
    return 1
  fi
  report updated
}

case "${1:-}" in
  "") linux_run 0 ;;
  --auto) linux_run 1 ;;
  check) check ;;
  apply) apply "${2:?patch|all}" ;;
  verify) verify ;;
  rollback) rollback ;;
  report) report "${2:-}" ;;
  restore-db) [ "$(id -u)" = 0 ] || die "root required (sudo)"; restore_db "${2:?synapse|mas|authentik}" "${3:-}" ;;
  *) die "usage: image-update.sh [--auto | check | apply patch|all | verify | rollback | report <result> | restore-db <database> [dump]]" ;;
esac
