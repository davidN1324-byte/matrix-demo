#!/usr/bin/env bash
# Diagnostics of the matrix stack (read-only). [Home]: bash $DATA_ROOT/stack/scripts/check.sh
# [ OK ] fine, [FAIL] broken, [ !! ] attention, [ -- ] skipped. What to do on [FAIL]: docs/ops/troubleshooting.md
set -uo pipefail
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"
load_env

FAILS=0
ok()   { printf '[ OK ] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*"; FAILS=$((FAILS+1)); }
warn() { printf '[ !! ] %s\n' "$*"; }
skip() { printf '[ -- ] %s\n' "$*"; }
D="$DOMAIN"
pub() { curl -s --max-time 15 -o /dev/null -w '%{http_code}' "$@"; }

echo "== Disk"
if mountpoint -q "$DATA_ROOT" && [ "$(cat "$DATA_ROOT/.disk-marker" 2>/dev/null)" = "${DISK_MARKER:-x}" ]; then
  ok "disk $DATA_ROOT mounted, marker matches ($(df -h "$DATA_ROOT" | awk 'NR==2 {print $5 " used"}'))"
else
  fail "disk $DATA_ROOT is not mounted or the marker does not match"
fi

echo "== Containers"
if ! docker info >/dev/null 2>&1; then
  fail "Docker is not available"
else
  for s in db synapse mas authentik-server authentik-worker element-web lk-jwt-service caddy wireguard; do
    cid="$(cid_of "$s")"
    if [ -z "$cid" ]; then fail "$s is not running"; continue; fi
    st="$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}} {{.RestartCount}}' "$cid")"
    set -- $st
    case "$1 ${2:-}" in
      "running unhealthy") fail "$s: running, but the health check fails" ;;
      running*) if [ "${3:-0}" -gt 3 ] 2>/dev/null; then warn "$s: running, restarts: $3"; else ok "$s"; fi ;;
      *) fail "$s: $1" ;;
    esac
  done
  r="$(docker ps -a -q --filter label=com.docker.compose.project=matrix --filter label=com.docker.compose.service=render | head -n1)"
  if [ -n "$r" ] && [ "$(docker inspect -f '{{.State.ExitCode}}' "$r")" = 0 ]; then ok "render: configs rendered"
  else fail "render: config rendering failed (docker logs ${r:-matrix-render-1})"; fi
  r="$(docker ps -a -q --filter label=com.docker.compose.project=matrix --filter label=com.docker.compose.service=db-init | head -n1)"
  if [ -n "$r" ] && [ "$(docker inspect -f '{{.State.ExitCode}}' "$r")" = 0 ]; then ok "db-init: database authentik ready"
  else fail "db-init: database authentik not created (docker logs ${r:-matrix-db-init-1})"; fi
fi

echo "== Tunnel wg1 and LiveKit on the VPS"
cid="$(cid_of wireguard)"
if [ -n "$cid" ] && docker exec "$cid" sh /entrypoint.sh health; then ok "wg1: connected to VPS 10.9.0.1"
else fail "wg1: no connection to the VPS (docker logs matrix-wireguard-1; on the VPS: sudo matrix-check)"; fi
cc="$(cid_of caddy)"
if [ -n "$cc" ] && docker exec "$cc" wget -q -T 5 -O - http://wireguard:7880/ >/dev/null 2>&1; then ok "LiveKit (VPS 10.9.0.1:7880) responds through the tunnel"
else fail "LiveKit on the VPS does not respond through the tunnel (on the VPS: systemctl status livekit; ufw allow in on wg1 … 7880)"; fi

echo "== Public addresses (via the VPS)"
command -v curl >/dev/null || { skip "no curl (apt install curl)"; }
if command -v curl >/dev/null; then
  c="$(pub "https://matrix.$D/_matrix/client/versions")"; [ "$c" = 200 ] && ok "https://matrix.$D: Synapse" || fail "https://matrix.$D/_matrix/client/versions: HTTP $c"
  wk="$(curl -s --max-time 15 "https://$D/.well-known/matrix/client")"
  case "$wk" in *rtc_foci*matrix.$D*|*matrix.$D*rtc_foci*) ok "https://$D/.well-known/matrix/client (server, login, calls)" ;;
    *) fail "https://$D/.well-known/matrix/client: missing or wrong response" ;; esac
  c="$(pub "https://auth.$D/.well-known/openid-configuration")"; [ "$c" = 200 ] && ok "https://auth.$D: MAS" || fail "https://auth.$D: HTTP $c"
  c="$(pub "https://id.$D/-/health/live/")"; case "$c" in 200|204) ok "https://id.$D: Authentik (passkey login)" ;; *) fail "https://id.$D/-/health/live/: HTTP $c (DNS id.$D, VPS stream-sni.d/matrix.conf)" ;; esac
  # Login for a new device: the login flow must start (otherwise Authentik answers "Not Found" to a login from the app)
  st="$(curl -s --max-time 15 "https://id.$D/api/v3/flows/executor/matrix-authentication/" | jq -r '.component // empty' 2>/dev/null)"
  case "$st" in
    ak-stage-identification) ok "login from a new device: the login page opens" ;;
    ak-stage-access-denied) fail "login from a new device is closed (Not Found): brute-force protection? bash $STACK_DIR/scripts/users.sh blocks; lift: blocks clear" ;;
    *) warn "login from a new device: could not check (response: ${st:-none})" ;;
  esac
  c="$(pub "https://id.$D/application/o/matrix/.well-known/openid-configuration")"; [ "$c" = 200 ] && ok "Authentik: Matrix application for MAS" || fail "Authentik: Matrix application not configured (HTTP $c): post-install.sh"
  echo "   login: LOGIN_MODE=${LOGIN_MODE:-passkey}$( [ "${LOGIN_MODE:-passkey}" = both ] && echo ' — old MAS passwords still work (docs/stack/passkeys.md)')"
  c="$(pub "https://matrix.$D/config.json")"; [ "$c" = 200 ] && ok "https://matrix.$D: Element Web" || fail "https://matrix.$D/config.json: HTTP $c"
  c="$(pub "https://chat.$D/")"; [ "$c" = 302 ] && ok "https://chat.$D -> matrix.$D (alias)" || warn "https://chat.$D/: HTTP $c (expected 302 to matrix.$D)"
  # call server for new clients (MSC4143): without login — 401, so the path is enabled; 404 — Synapse without msc4143_enabled
  c="$(pub "https://matrix.$D/_matrix/client/unstable/org.matrix.msc4143/rtc/transports")"
  [ "$c" = 401 ] && ok "https://matrix.$D: rtc/transports (calls in new Element)" \
    || fail "https://matrix.$D/…/msc4143/rtc/transports: HTTP $c (expected 401; the Synapse config is outdated — render and restart synapse)"
  c="$(pub "https://rtc.$D/livekit/jwt/healthz")"; [ "$c" = 200 ] && ok "https://rtc.$D/livekit/jwt: lk-jwt-service" || fail "https://rtc.$D/livekit/jwt/healthz: HTTP $c"
  # the app asks the same way (POST without data): not 404 — the fallback leave timer is 1 hour instead of 18 s (docs/ops/calls.md)
  c="$(pub -X POST "https://rtc.$D/livekit/jwt/delegate_delayed_leave")"
  [ "$c" = 404 ] && ok "calls: a vanished participant leaves by the app timer (about 18 s)" \
    || fail "https://rtc.$D/livekit/jwt/delegate_delayed_leave: HTTP $c (expected 404; restart the stack — Caddyfile)"
  echo "== Closed from outside"
  c="$(pub "https://matrix.$D/_matrix/federation/v1/version")"; [ "$c" = 404 ] && ok "federation closed" || fail "federation answers from outside: HTTP $c"
  c="$(pub "https://matrix.$D/_synapse/admin/v1/server_version")"; [ "$c" = 404 ] && ok "Synapse admin API closed" || fail "Synapse admin API from outside: HTTP $c"
  c="$(pub "https://auth.$D/api/admin/v1/users")"; [ "$c" = 404 ] && ok "MAS admin API closed" || fail "MAS admin API from outside: HTTP $c"
  c="$(pub -H "Authorization: Bearer x" "https://id.$D/api/v3/core/users/")"; c2="$(pub -H "Authorization: bearer x" "https://id.$D/api/v3/core/users/")"
  [ "$c" = 403 ] && [ "$c2" = 403 ] && ok "Authentik token API closed from outside" || fail "Authentik token API from outside: HTTP $c / $c2 (bearer)"
  # /if/admin/ is reachable from the internet (by design: notifications instead of a tunnel). The akadmin password is in .env and in backups,
  # and the second factor is set up by whoever logs in first: without its own key/code akadmin is protected only by the password
  akpk="$(ak_api GET "/core/users/?username=akadmin" 2>/dev/null | jq -r '.results[0].pk // empty' 2>/dev/null)"
  akdev="$( [ -n "$akpk" ] && ak_api GET "/authenticators/admin/all/?user=$akpk" 2>/dev/null \
    | jq -r '[(.results? // .)[] | select(.confirmed != false)] | length' 2>/dev/null)"
  case "$akdev" in
    ''|*[!0-9]*) warn "akadmin: could not check the second factor (Authentik API)" ;;
    0) warn "akadmin has no second factor: log in at https://id.$D/if/admin/ (keys.sh authentik), set up a passkey or an app and change the password (docs/stack/security.md)" ;;
    *) ok "akadmin: second factor set up ($akdev)" ;;
  esac
fi

echo "== Certificates (Let's Encrypt, no self-signed)"
if command -v openssl >/dev/null; then
  for n in "$D" "matrix.$D" "auth.$D" "chat.$D" "rtc.$D" "id.$D"; do
    info="$(echo | timeout 15 openssl s_client -servername "$n" -connect "$n:443" 2>/dev/null | openssl x509 -noout -issuer -enddate 2>/dev/null)"
    if [ -z "$info" ]; then fail "$n: no TLS (DNS, VPS stream-sni.d/matrix.conf, tunnel)"; continue; fi
    end="$(echo "$info" | sed -n 's/^notAfter=//p')"
    days=$(( ( $(date -d "$end" +%s) - $(date +%s) ) / 86400 ))
    case "$info" in
      *STAGING*|*"(STAGING)"*) warn "$n: STAGING certificate (test, untrusted): ACME_CA -> production (docs/public/certificates.md)" ;;
      *"Let's Encrypt"*) if [ "$days" -lt 14 ]; then warn "$n: certificate expires in $days days"; else ok "$n: Let's Encrypt, $days more days"; fi ;;
      *) fail "$n: issuer is not Let's Encrypt: $(echo "$info" | sed -n 's/^issuer=//p')" ;;
    esac
  done
else
  skip "no openssl"
fi

echo "== Modules"
if [[ ",${COMPOSE_PROFILES:-}," == *,backup,* ]]; then
  st="$(cat "$DATA_ROOT/dumps/.backup-state" 2>/dev/null)"
  if [ -z "$st" ]; then warn "backup: no snapshots yet"
  else
    case "$st" in *error*) fail "backup: $st" ;; *) ok "backup: $st" ;; esac
  fi
else skip "backup disabled"; fi
if [[ ",${COMPOSE_PROFILES:-}," == *,bot,* ]]; then
  cid="$(cid_of admin-bot)"
  if [ -z "$cid" ]; then fail "admin bot is not running (docker logs matrix-admin-bot-1; users.sh bot status)"
  else
    case "$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$cid")" in
      "running healthy") ok "admin bot: running (users.sh bot status)" ;;
      "running starting") warn "admin bot: starting" ;;
      *) fail "admin bot: not syncing with Synapse (docker logs --tail 30 matrix-admin-bot-1; \"Synapse is not responding, waiting\" — check Synapse above)" ;;
    esac
  fi
else skip "admin bot disabled"; fi

echo
[ "$FAILS" -eq 0 ] && echo "Result: all good." || echo "Result: problems: $FAILS. See docs/ops/troubleshooting.md"
exit $(( FAILS > 0 ))
