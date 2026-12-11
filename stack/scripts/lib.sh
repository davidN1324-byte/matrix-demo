#!/usr/bin/env bash
# Shared functions. Sourced with: . "$(dirname "$0")/lib.sh"
STACK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

die() { echo "ERROR: $*" >&2; exit 1; }

# Reads .env. DATA_ROOT from the environment (set by the mx shell function: WSL /mnt/wsl/matrix) wins over the .env value.
load_env() {
  local override="${DATA_ROOT:-}"
  [ -f "$STACK_DIR/.env" ] || die ".env not found. Run scripts/init.sh"
  set -a
  # shellcheck disable=SC1091
  . "$STACK_DIR/.env"
  set +a
  if [ -n "$override" ]; then
    DATA_ROOT="$override"
  elif ! mountpoint -q "${DATA_ROOT:-/nonexistent}" && mountpoint -q "$(dirname "$STACK_DIR")"; then
    # DATA_ROOT is not set (new WSL session, sudo) and .env has a Linux path: use the disk this script is on
    DATA_ROOT="$(dirname "$STACK_DIR")"
    echo "DATA_ROOT is not set, using the disk with the script: $DATA_ROOT" >&2
  fi
}

# Containers start ONLY if the right disk is mounted.
require_disk() {
  mountpoint -q "$DATA_ROOT" \
    || die "Disk not mounted: $DATA_ROOT is not a mount point. Containers are not started."
  [ -n "${DISK_MARKER:-}" ] || die "DISK_MARKER is empty in .env. Run scripts/init.sh"
  [ -f "$DATA_ROOT/.disk-marker" ] || die "Disk marker ($DATA_ROOT/.disk-marker) not found. Is this the right disk?"
  [ "$(cat "$DATA_ROOT/.disk-marker")" = "$DISK_MARKER" ] \
    || die "Disk marker does not match .env. The wrong disk is mounted."
}

# Data folders on the disk with owners (init.sh, migrations). UIDs are fixed by the images:
# 999 postgres, 991 synapse, 65532 MAS, 1000 Authentik, 10001 admin bot.
DATA_DIRS="postgres synapse config/synapse config/mas config/element secrets secrets/mas-keys
caddy/data caddy/config logs/synapse logs/caddy dumps authentik/data bot bot/totp status"
ensure_dirs() {
  local d
  for d in $DATA_DIRS; do mkdir -p "$DATA_ROOT/$d"; done
  chown 999:999 "$DATA_ROOT/postgres"; chmod 700 "$DATA_ROOT/postgres"
  chown 991:991 "$DATA_ROOT/synapse" "$DATA_ROOT/config/synapse" "$DATA_ROOT/logs/synapse"
  chown 65532:65532 "$DATA_ROOT/config/mas"; chmod 700 "$DATA_ROOT/config/mas"
  chown root:root "$DATA_ROOT/secrets" "$DATA_ROOT/secrets/mas-keys"; chmod 700 "$DATA_ROOT/secrets" "$DATA_ROOT/secrets/mas-keys"
  chown 1000:1000 "$DATA_ROOT/authentik/data"; chmod 700 "$DATA_ROOT/authentik/data"
  # database dumps (passwords, tokens, messages from unencrypted rooms) — root only
  chown root:root "$DATA_ROOT/dumps"; chmod 700 "$DATA_ROOT/dumps"
  # admin bot: token, encryption keys, code secrets (TOTP) — the bot only
  chown 10001:10001 "$DATA_ROOT/bot" "$DATA_ROOT/bot/totp"; chmod 700 "$DATA_ROOT/bot" "$DATA_ROOT/bot/totp"
  # backup result for the admin bot (written by backup, read by the bot): only a time and "ok/error:…"
  chown root:root "$DATA_ROOT/status"; chmod 755 "$DATA_ROOT/status"
}

# Admin bot store key in .env: only a CHANGE_ME value is replaced (init.sh and migrations)
fill_bot_secrets() {
  local f="$STACK_DIR/.env"
  if grep -q '^BOT_PICKLE_KEY=CHANGE_ME$' "$f"; then sed -i "s|^BOT_PICKLE_KEY=.*|BOT_PICKLE_KEY=$(openssl rand -hex 32)|" "$f"; fi
}

# Authentik secrets in .env: only CHANGE_ME values are replaced (init.sh and migrations on update)
fill_authentik_secrets() {
  local f="$STACK_DIR/.env" k
  for k in AUTHENTIK_DB_PASSWORD AUTHENTIK_BOOTSTRAP_PASSWORD MAS_UPSTREAM_CLIENT_SECRET; do
    if grep -q "^$k=CHANGE_ME$" "$f"; then sed -i "s|^$k=.*|$k=$(openssl rand -hex 24)|" "$f"; fi
  done
  for k in AUTHENTIK_SECRET_KEY AUTHENTIK_BOOTSTRAP_TOKEN; do
    if grep -q "^$k=CHANGE_ME$" "$f"; then sed -i "s|^$k=.*|$k=$(openssl rand -hex 32)|" "$f"; fi
  done
}

# Container ID of a matrix project service (by compose labels: only the docker CLI is needed)
cid_of() {
  docker ps -q --filter label=com.docker.compose.project=matrix --filter "label=com.docker.compose.service=$1" | head -n1
}

# mas-cli inside the mas container: mas_cli manage <command> ... (--config is inserted after the first command)
mas_cli() {
  local cid; cid="$(cid_of mas)"
  [ -n "$cid" ] || { echo "The mas container is not running" >&2; return 1; }
  local first="$1"; shift
  docker exec -i "$cid" mas-cli "$first" --config /config/config.yaml "$@"
}

# WSL (Windows): the stack runs from a copy of start.ps1, restart with stop.ps1 + start.ps1
is_wsl() { grep -qi microsoft /proc/version 2>/dev/null; }

# Notification from scripts on the PC: a stub — writes to the system journal (journalctl -t matrix-stack).
# The place to plug in a push service. notify <title> <text> [priority]
notify() {
  logger -t matrix-stack -- "$1: $2" 2>/dev/null || true
}

# API calls from inside Docker: curl from a throwaway container in the backend network (mas and authentik images have no curl)
CURL_IMAGE=curlimages/curl:8.23.0
MAS_API_IMAGE=$CURL_IMAGE
backend_net() {
  local net
  net="$(docker network ls -q --filter label=com.docker.compose.project=matrix --filter label=com.docker.compose.network=backend | head -n1)"
  [ -n "$net" ] || { echo "The stack's backend network was not found: is the stack running?" >&2; return 1; }
  echo "$net"
}
ensure_curl_image() {
  # the image is pulled once (visible: otherwise the first call "hangs" silently)
  docker image inspect "$CURL_IMAGE" >/dev/null 2>&1 && return 0
  echo "Pulling $CURL_IMAGE (once)…" >&2
  timeout 300 docker pull -q "$CURL_IMAGE" >/dev/null || { echo "Could not pull $CURL_IMAGE" >&2; return 1; }
}

# MAS admin API (users.sh): mas_api METHOD PATH [JSON]. Token — client_credentials of the MAS_ADMIN_CLIENT_ID client. Response — JSON on stdout.
mas_api() {
  local method="$1" path="$2" body="${3:-}" net
  net="$(backend_net)" && ensure_curl_image || return 1
  # Secrets go through the environment (-e NAME without a value): they do not show in the docker run command line (ps)
  CID="$MAS_ADMIN_CLIENT_ID" CSEC="$MAS_ADMIN_CLIENT_SECRET" M="$method" P="$path" B="$body" \
  timeout 60 docker run --rm --network "$net" -e CID -e CSEC -e M -e P -e B \
    "$CURL_IMAGE" sh -c '
      t=$(curl -fsSg --max-time 15 -u "$CID:$CSEC" -d grant_type=client_credentials -d scope=urn:mas:admin http://mas:8080/oauth2/token \
          | sed -n "s/.*\"access_token\":\"\([^\"]*\)\".*/\1/p")
      [ -n "$t" ] || { echo "MAS: could not get an admin API token (client MAS_ADMIN_CLIENT_ID)" >&2; exit 1; }
      if [ -n "$B" ]; then
        curl -sSg --max-time 15 -X "$M" -H "Authorization: Bearer $t" -H "Content-Type: application/json" -d "$B" "http://mas:8080$P"
      else
        curl -sSg --max-time 15 -X "$M" -H "Authorization: Bearer $t" "http://mas:8080$P"
      fi' </dev/null
}

# Authentik API (users.sh, post-install.sh): ak_api METHOD PATH [JSON], PATH from /api/v3, e.g. /core/users/.
# Directly to authentik-server:9000 (not via Caddy: requests with a token are blocked from outside). Token — AUTHENTIK_BOOTSTRAP_TOKEN.
# HTTP error -> exit code != 0, response body on stderr.
ak_api() {
  local method="$1" path="$2" body="${3:-}" net
  net="$(backend_net)" && ensure_curl_image || return 1
  T="$AUTHENTIK_BOOTSTRAP_TOKEN" M="$method" P="$path" B="$body" \
  timeout 60 docker run --rm --network "$net" -e T -e M -e P -e B \
    "$CURL_IMAGE" sh -c '
      set -- -sSg --max-time 20 -X "$M" -H "Authorization: Bearer $T" -H "Accept: application/json" -o /tmp/r -w "%{http_code}"
      if [ -n "$B" ]; then c=$(curl "$@" -H "Content-Type: application/json" -d "$B" "http://authentik-server:9000/api/v3$P")
      else c=$(curl "$@" "http://authentik-server:9000/api/v3$P"); fi || exit 1
      case "$c" in 2??) cat /tmp/r 2>/dev/null; exit 0 ;; esac
      echo "Authentik API $M $P: HTTP $c $(head -c 400 /tmp/r 2>/dev/null)" >&2; exit 1' </dev/null
}

# .env value -> file (no quotes or spaces). set_env KEY VALUE
set_env() {
  local k="$1" v="$2" f="$STACK_DIR/.env"
  [[ "$v" =~ ^[A-Za-z0-9._~:/@+=,-]*$ ]] || die "$k: invalid characters in the value"
  if grep -q "^$k=" "$f"; then sed -i "s|^$k=.*|$k=$v|" "$f"; else echo "$k=$v" >> "$f"; fi
}

# Table from tab-separated lines: column if available (util-linux / bsdextrautils), otherwise as is
table() {
  if command -v column >/dev/null 2>&1; then column -t -s $'\t'; else tr '\t' '|' | sed 's/|/ | /g'; fi
}
