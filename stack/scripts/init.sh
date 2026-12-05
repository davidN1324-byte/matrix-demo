#!/usr/bin/env bash
# One-time preparation: .env with passwords and keys (Authentik too), disk marker, folders, Synapse and MAS signing keys.
# Run as root with the disk mounted ([Home]): bash $DATA_ROOT/stack/scripts/init.sh <DOMAIN>
# $DATA_ROOT: Windows (WSL) /mnt/wsl/matrix, Linux /mnt/matrix — export DATA_ROOT=… before running.
# Safe to run again: never overwrites anything that exists.
set -euo pipefail
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"

[ "$(id -u)" = 0 ] || die "Run as root: Windows — wsl -d matrix -u root, Linux — sudo -i; then export DATA_ROOT=… and bash $0"
command -v openssl >/dev/null || die "openssl is required (apt install openssl)"

rand() { openssl rand -hex "${1:-24}"; }

cd "$STACK_DIR"
if [ ! -f .env ]; then
  cp .env.example .env
  chmod 600 .env
  echo "Created .env."
fi

# Domain: the first argument or a question — only while it is empty (it must not change after the first start)
if grep -q '^DOMAIN=$' .env; then
  d="${1:-}"
  [ -n "$d" ] || read -rp "Your domain (user IDs become @name:DOMAIN), e.g. example.com: " d
  [[ "$d" =~ ^[a-z0-9.-]+\.[a-z]+$ ]] || die "invalid domain: '$d' (lowercase, e.g. example.com)"
  sed -i "s|^DOMAIN=.*|DOMAIN=$d|" .env
  echo "Domain: $d"
fi

# Passwords and secrets: only CHANGE_ME values (values already set are left alone)
for k in POSTGRES_PASSWORD SYNAPSE_DB_PASSWORD MAS_DB_PASSWORD SYNAPSE_MACAROON_SECRET \
         SYNAPSE_FORM_SECRET MAS_SYNAPSE_SECRET MAS_ADMIN_CLIENT_SECRET LIVEKIT_API_SECRET; do
  grep -q "^$k=CHANGE_ME$" .env && sed -i "s|^$k=.*|$k=$(rand 24)|" .env
done
fill_authentik_secrets
fill_bot_secrets
grep -q '^MAS_ENCRYPTION_SECRET=CHANGE_ME$' .env && sed -i "s|^MAS_ENCRYPTION_SECRET=.*|MAS_ENCRYPTION_SECRET=$(rand 32)|" .env
grep -q '^LIVEKIT_API_KEY=CHANGE_ME$' .env && sed -i "s|^LIVEKIT_API_KEY=.*|LIVEKIT_API_KEY=matrix-$(rand 4)|" .env
# Administrator name: not "admin" (it is the first one attackers try)
grep -q '^ADMIN_USER=$' .env && sed -i "s|^ADMIN_USER=.*|ADMIN_USER=admin-$(rand 3)|" .env

load_env
[ -z "${SUDO_USER:-}" ] || mountpoint -q "$DATA_ROOT" \
  || die "$DATA_ROOT is not a mount point. sudo loses DATA_ROOT: log in as root (Windows: wsl -d matrix -u root), export DATA_ROOT=/mnt/wsl/matrix, then bash $0"
mountpoint -q "$DATA_ROOT" || die "$DATA_ROOT is not a mount point. Mount the disk first (the partition labelled matrix)."
[[ "$ADMIN_USER" =~ ^[a-z0-9._=-]+$ ]] || die "ADMIN_USER: only lowercase Latin letters, digits and . _ = -"

# Disk marker
if [ -f "$DATA_ROOT/.disk-marker" ]; then
  m="$(cat "$DATA_ROOT/.disk-marker")"
  if [ -z "${DISK_MARKER:-}" ]; then
    sed -i "s|^DISK_MARKER=.*|DISK_MARKER=$m|" .env
  elif [ "$DISK_MARKER" != "$m" ]; then
    die "The marker on the disk does not match .env. Is this a different disk?"
  fi
else
  m="$(rand 16)"
  echo "$m" > "$DATA_ROOT/.disk-marker"
  sed -i "s|^DISK_MARKER=.*|DISK_MARKER=$m|" .env
  echo "Created the disk marker."
fi

ensure_dirs

# Synapse signing key (ed25519): format "ed25519 <id> <seed without =>". LOSING IT = clients stop trusting the server
if [ ! -s "$DATA_ROOT/synapse/signing.key" ]; then
  seed="$(openssl genpkey -algorithm ed25519 -outform DER | tail -c 32 | base64 | tr -d '=\n')"
  echo "ed25519 a_$(rand 2) $seed" > "$DATA_ROOT/synapse/signing.key"
  chown 991:991 "$DATA_ROOT/synapse/signing.key"; chmod 600 "$DATA_ROOT/synapse/signing.key"
  echo "Created the Synapse signing key."
fi

# MAS signing keys (RSA is required by OIDC, plus EC P-256)
k="$DATA_ROOT/secrets/mas-keys"
if [ ! -s "$k/rsa.pem" ]; then
  (umask 077; openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$k/rsa.pem" 2>/dev/null)
  echo "Created the RSA key for MAS."
fi
if [ ! -s "$k/ec.pem" ]; then
  (umask 077; openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$k/ec.pem" 2>/dev/null)
  echo "Created the EC key for MAS."
fi

# Initial state for sync.sh and migrations
if [ ! -f "$STACK_DIR/.migrations" ]; then
  find "$STACK_DIR/migrations" -maxdepth 1 -name '*.sh' -printf '%f\n' 2>/dev/null | sort > "$STACK_DIR/.migrations"
fi
if [ ! -d "$STACK_DIR/.upstream" ]; then
  mkdir -p "$STACK_DIR/.upstream"
  tar -C "$STACK_DIR" --exclude=./.env --exclude=./.upstream --exclude=./.migrations -cf - . | tar -C "$STACK_DIR/.upstream" -xf -
  chmod -R go-rwx "$STACK_DIR/.upstream"
fi

echo
echo "Done. Administrator: $ADMIN_USER (@$ADMIN_USER:$DOMAIN)"
echo "Next — docs/clean-install.md, steps 8–11 (a new .env = new keys: the VPS must be updated):"
echo "  8.  bash $STACK_DIR/scripts/keys.sh set CF_API_TOKEN     (Cloudflare token)"
echo "      bash $STACK_DIR/scripts/keys.sh set ACME_CA          (first https://acme-staging-v02.api.letsencrypt.org/directory)"
echo "      bash $STACK_DIR/scripts/keys.sh wireguard            (new home tunnel key)"
echo "      bash $STACK_DIR/scripts/keys.sh vps                  (ready-made commands for the VPS)"
echo "  9.  [VPS] sudo matrix-keys home-peer …  and  sudo matrix-keys livekit …   (from the keys.sh vps output)"
echo "      [VPS] sudo matrix-keys show                          (VPS public key)"
echo "  10. bash $STACK_DIR/scripts/keys.sh set WG_VPS_PUBLIC_KEY and set WG_ENDPOINT (VPS_IP:51821)"
echo "  11. [Windows] .\\start.ps1 -> \"Run post-install.sh?\" y; [Linux] bash $STACK_DIR/scripts/up.sh && bash $STACK_DIR/scripts/post-install.sh"
echo "      (login through Authentik needs a DNS record id.$DOMAIN and production certificates — steps 2 and 13)"
