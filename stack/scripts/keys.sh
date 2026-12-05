#!/usr/bin/env bash
# Keys and secrets of the matrix stack ([Home], root). docs/ops/keys.md
#   bash keys.sh                    # list: what is set (without values) and where it comes from
#   bash keys.sh set <KEY>          # set a .env value (hidden input for passwords/tokens)
#   bash keys.sh wireguard          # new home key for tunnel wg1 -> public key goes to the VPS
#   bash keys.sh vps                # what to enter on the VPS: wg1 public key, LiveKit key and secret
#   bash keys.sh authentik          # Authentik panel login: akadmin and its initial password
# After changing .env: Windows — stop.ps1 + start.ps1, Linux — systemctl restart matrix-stack.
set -euo pipefail
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"
[ "$(id -u)" = 0 ] || die "run as root"
load_env

valid_wg_key() { [[ "$1" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw480]=$ ]]; }
# WireGuard public key (X25519) from the private key using openssl, without wg
wg_pub() {
  { printf '\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x6e\x04\x22\x04\x20'; printf '%s' "$1" | base64 -d; } \
    | openssl pkey -inform DER -pubout -outform DER | tail -c 32 | base64
}
restart_hint() {
  if is_wsl; then echo "Apply: PowerShell (admin) .\\stop.ps1, then .\\start.ps1"
  else echo "Apply: systemctl restart matrix-stack"; fi
}

KEYS="CF_API_TOKEN|Cloudflare -> My Profile -> API Tokens (Zone DNS Edit); keys.sh set CF_API_TOKEN
WG_PRIVATE_KEY|keys.sh wireguard
WG_VPS_PUBLIC_KEY|on the VPS: sudo matrix-keys show; keys.sh set WG_VPS_PUBLIC_KEY
WG_ENDPOINT|IP VPS:51821; keys.sh set WG_ENDPOINT
LIVEKIT_API_KEY|init.sh; the same in /etc/livekit/livekit.yaml on the VPS (keys.sh vps)
LIVEKIT_API_SECRET|init.sh; the same on the VPS (keys.sh vps)
RESTIC_PASSWORD|make one up and store it OUTSIDE the PC; keys.sh set RESTIC_PASSWORD
POSTGRES_PASSWORD|init.sh (changing: docs/ops/keys.md)
MAS_ENCRYPTION_SECRET|init.sh; DO NOT CHANGE
SYNAPSE_MACAROON_SECRET|init.sh
LOGIN_MODE|passkey (Authentik only) or both (old MAS passwords too); keys.sh set LOGIN_MODE
AUTHENTIK_SECRET_KEY|init.sh / migration; DO NOT CHANGE
AUTHENTIK_BOOTSTRAP_PASSWORD|initial akadmin password: keys.sh authentik
AUTHENTIK_BOOTSTRAP_TOKEN|Authentik API token for users.sh; DO NOT CHANGE
MAS_UPSTREAM_CLIENT_SECRET|init.sh / migration; DO NOT CHANGE
BOT_ADMINS|who controls the admin bot (comma-separated names); keys.sh set BOT_ADMINS, then users.sh bot setup
BOT_PICKLE_KEY|init.sh / migration; DO NOT CHANGE (bot encryption keys)
BOT_AUTODELETE_MIN|auto-delete messages in the bot chat, minutes (0 — off); keys.sh set BOT_AUTODELETE_MIN"

cmd="${1:-list}"
case "$cmd" in
list)
  echo "Key | state | source"
  while IFS='|' read -r k src; do
    v="${!k:-}"
    case "$v" in ''|CHANGE_ME) st="empty" ;; *) st="set" ;; esac
    printf '%-30s %-6s %s\n' "$k" "$st" "$src"
  done <<< "$KEYS"
  echo
  echo "Synapse signing key: $DATA_ROOT/synapse/signing.key ($( [ -s "$DATA_ROOT/synapse/signing.key" ] && echo present || echo MISSING ))"
  echo "MAS keys: $DATA_ROOT/secrets/mas-keys ($( [ -s "$DATA_ROOT/secrets/mas-keys/rsa.pem" ] && echo present || echo MISSING ))"
  ;;
set)
  k="${2:-}"
  [[ "$k" =~ ^[A-Z_][A-Z0-9_]*$ ]] || die "name a key, e.g.: keys.sh set CF_API_TOKEN"
  grep -q "^$k=" "$STACK_DIR/.env.example" || die "key $k is not in .env.example"
  case "$k" in DATA_ROOT|DISK_MARKER|DOMAIN|ADMIN_USER|*_DB_PASSWORD|POSTGRES_PASSWORD|MAS_ENCRYPTION_SECRET|SYNAPSE_MACAROON_SECRET|AUTHENTIK_*|MAS_UPSTREAM_*|BOT_PICKLE_KEY)
    die "$k cannot be changed this way after installation (docs/ops/keys.md)" ;; esac
  case "$k" in
    LOGIN_MODE) read -rp "Login mode: passkey (Authentik only) or both (old MAS passwords too): " v
                [[ "$v" =~ ^(passkey|both)$ ]] || die "allowed: passkey or both" ;;
    BOT_ADMINS) echo "Admin bot administrators: Matrix names, comma-separated, without @ and domain (now: ${BOT_ADMINS:-nobody})."
                read -rp "E.g. $ADMIN_USER,alice (empty = nobody): " v
                v="$(echo "$v" | tr -d ' ' | tr 'A-Z' 'a-z')"
                [[ -z "$v" || "$v" =~ ^[a-z0-9][a-z0-9._-]{1,31}(,[a-z0-9][a-z0-9._-]{1,31})*$ ]] \
                  || die "names: lowercase Latin letters, digits, . _ - separated by commas" ;;
    BOT_AUTODELETE_MIN) read -rp "After how many minutes the bot deletes messages in its chat (0 — never, 5–1440; now ${BOT_AUTODELETE_MIN:-30}): " v
                [[ "$v" =~ ^[0-9]{1,4}$ ]] && { [ "$v" -eq 0 ] || { [ "$v" -ge 5 ] && [ "$v" -le 1440 ]; }; } \
                  || die "allowed: 0 or 5 to 1440" ;;
    *PASSWORD*|*TOKEN*|*KEY*|*SECRET*) read -rsp "New value for $k (input hidden; empty = remove): " v; echo ;;
    *) read -rp "New value for $k (empty = remove): " v ;;
  esac
  [[ -z "$v" || "$v" =~ ^[A-Za-z0-9._~:/@+=,-]+$ ]] || die "invalid characters: allowed are letters, digits and . _ ~ : / @ + = , -"
  set_env "$k" "$v"
  if [ -n "$v" ]; then echo "$k written to .env."; else echo "$k cleared in .env."; fi
  case "$k" in
    WG_VPS_PUBLIC_KEY) [ -z "$v" ] || valid_wg_key "$v" || echo "WARNING: does not look like a WireGuard key (44 base64 characters)" ;;
    WG_PRIVATE_KEY) [ -z "$v" ] || echo "Home public key: $(wg_pub "$v") (on the VPS: sudo matrix-keys home-peer <key>)" ;;
    LIVEKIT_*) echo "The same value must be on the VPS: bash $0 vps" ;;
    LOGIN_MODE) [ "$v" = passkey ] && echo "Old MAS passwords will stop working. Everyone migrated? bash $STACK_DIR/scripts/users.sh user list (everyone has a second factor)" ;;
    CF_API_TOKEN) echo "Revoke the old token in Cloudflare (My Profile -> API Tokens -> Delete)." ;;
    BOT_ADMINS) echo "Next: bash $STACK_DIR/scripts/users.sh bot setup (and bot totp <name> for each new one)" ;;
  esac
  restart_hint
  ;;
wireguard)
  command -v openssl >/dev/null || die "openssl is required"
  if [ -n "${WG_PRIVATE_KEY:-}" ]; then
    echo "A NEW home key for wg1 will be created. The tunnel will not work until the public key is entered on the VPS."
    read -rp "Continue? [y/N] " a; [ "$a" = y ] || exit 0
  fi
  pk="$(openssl rand -base64 32)"
  set_env WG_PRIVATE_KEY "$pk"
  pub="$(wg_pub "$pk")"
  echo
  echo "Home public key (wg1): $pub"
  echo "On the VPS: sudo matrix-keys home-peer $pub"
  restart_hint
  ;;
vps)
  echo "Values for the VPS (docs/public/vps.md):"
  [ -n "${WG_PRIVATE_KEY:-}" ] && echo "  home public key wg1:      $(wg_pub "$WG_PRIVATE_KEY")   -> sudo matrix-keys home-peer <key>"
  echo "  LiveKit:                  sudo matrix-keys livekit $LIVEKIT_API_KEY <secret>"
  echo "  LiveKit secret (copy it, do not publish it): $LIVEKIT_API_SECRET"
  ;;
authentik)
  echo "Authentik panel: https://id.$DOMAIN/if/admin/"
  echo "  name:     akadmin"
  echo "  password: $AUTHENTIK_BOOTSTRAP_PASSWORD   (initial; on first login — set up a passkey or an authenticator app)"
  echo "Changed the password in the panel? The initial one stays here, but it no longer works."
  echo "Members and invitations are easier with users.sh (docs/stack/users.md)."
  ;;
*)
  sed -n '2,8p' "$0"; exit 2 ;;
esac
