#!/usr/bin/env bash
# Linux: new project version -> the installed stack on the disk when the stack starts (like start.ps1 on Windows).
# Called by systemd (matrix-stack.service, created by host/linux/setup-linux.sh):
#   ExecStartPre  …/project-sync.sh pre    before start: if stack/VERSION in the project folder is newer than on the disk — sync.sh
#   ExecStartPost …/project-sync.sh post   after start: post-install.sh if sync.sh ran before
# Settings: /etc/matrix-stack.conf
#   PROJECT_DIR   project folder (written by setup-linux.sh — the folder it was run from)
#   PROJECT_SYNC  auto — update (default); check — only report to the log; off — do not check
#   IMAGE_UPDATE  auto — after start, new image versions: fixes install themselves, big ones go to the log
#                 (install: sudo bash $DATA_ROOT/stack/scripts/image-update.sh); off — do not check
# Errors do not block the start: the stack starts with the installed version, the reason is in journalctl -u matrix-stack.
# Runs from the project folder, not from the disk: sync.sh overwrites the scripts on the disk.
set -uo pipefail

CONF=/etc/matrix-stack.conf
# shellcheck disable=SC1090
[ -r "$CONF" ] && . "$CONF"
PROJECT_DIR="${PROJECT_DIR:-}"
PROJECT_SYNC="${PROJECT_SYNC:-auto}"
IMAGE_UPDATE="${IMAGE_UPDATE:-auto}"
DATA_ROOT="${DATA_ROOT:-/mnt/matrix}"
FLAG=/run/matrix-stack.synced

log() { echo "project-sync: $*"; }
# Version YYYY.MM.DD-N -> a number for comparison
key() {
  [[ "$1" =~ ^([0-9]{4})\.([0-9]{2})\.([0-9]{2})(-([0-9]+))?$ ]] || return 1
  echo $(( 10#${BASH_REMATCH[1]}${BASH_REMATCH[2]}${BASH_REMATCH[3]} * 1000 + 10#${BASH_REMATCH[5]:-0} ))
}

case "${1:-pre}" in
  pre)
    rm -f "$FLAG"
    [ "$PROJECT_SYNC" != off ] || exit 0
    if [ -z "$PROJECT_DIR" ] || [ ! -f "$PROJECT_DIR/stack/VERSION" ]; then
      log "project folder not found (PROJECT_DIR=${PROJECT_DIR:-empty} in $CONF): new version check skipped"
      exit 0
    fi
    new=$(tr -d '\r\n ' < "$PROJECT_DIR/stack/VERSION")
    old=$(tr -d '\r\n ' < "$DATA_ROOT/stack/VERSION" 2>/dev/null || true)
    nk=$(key "$new") || { log "could not parse version '$new' in $PROJECT_DIR/stack/VERSION: check skipped"; exit 0; }
    ok=$(key "$old") || ok=0
    [ "$nk" -gt "$ok" ] || exit 0
    log "$PROJECT_DIR has a new version $new (on the disk: ${old:-none})"
    if [ "$PROJECT_SYNC" != auto ]; then
      log "PROJECT_SYNC=$PROJECT_SYNC: not updating. By hand: sudo bash $PROJECT_DIR/stack/scripts/sync.sh, then sudo systemctl restart matrix-stack"
      exit 0
    fi
    if MATRIX_SYNC_CALLER=matrix-stack.service DATA_ROOT="$DATA_ROOT" bash "$PROJECT_DIR/stack/scripts/sync.sh" </dev/null; then
      touch "$FLAG"
      log "the stack on the disk is updated to $new. \"What to do\" items are in the output above (journalctl -u matrix-stack -b)"
    else
      log "ERROR: sync.sh failed, starting the installed version ${old:-?}. Details above; by hand: sudo bash $PROJECT_DIR/stack/scripts/sync.sh"
    fi
    ;;
  post)
    if [ -f "$FLAG" ]; then
      rm -f "$FLAG"
      log "project updated: post-install.sh"
      DATA_ROOT="$DATA_ROOT" bash "$DATA_ROOT/stack/scripts/post-install.sh" </dev/null \
        || log "post-install.sh failed: sudo -i, then bash $DATA_ROOT/stack/scripts/post-install.sh"
    fi
    # New image versions — a separate background systemd job: the stack start does not wait for it (DB dump, download, check
    # may take longer than TimeoutStartSec). Log: journalctl -u matrix-image-update
    if [ "$IMAGE_UPDATE" = auto ] && [ -f "$DATA_ROOT/stack/scripts/image-update.sh" ]; then
      systemd-run --no-block --collect --unit=matrix-image-update -E DATA_ROOT="$DATA_ROOT" \
        /bin/bash "$DATA_ROOT/stack/scripts/image-update.sh" --auto >/dev/null 2>&1 \
        && log "new image versions: checking in the background (journalctl -u matrix-image-update)" \
        || log "the new image version check was not started (already running?)"
    fi
    ;;
  *) echo "Usage: $0 pre|post" >&2; exit 1 ;;
esac
exit 0
