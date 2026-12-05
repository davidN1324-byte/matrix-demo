#!/bin/sh
# Configs from templates: /templates/*.tmpl + .env variables -> /out/{synapse,mas,element}.
# Only the ${VARIABLES} listed below are substituted: MAS Jinja templates ({{ user.sub }}) are left alone.
# Run by the render service (docker-compose.yml) on every up; an error = the stack does not start.
set -eu
die() { echo "ERROR render: $*" >&2; exit 1; }

VARS="DOMAIN ADMIN_USER SYNAPSE_DB_PASSWORD MAS_DB_PASSWORD SYNAPSE_MACAROON_SECRET SYNAPSE_FORM_SECRET
MAS_SYNAPSE_SECRET MAS_ENCRYPTION_SECRET MAS_ADMIN_CLIENT_ID MAS_ADMIN_CLIENT_SECRET MAS_UPSTREAM_ID MAS_UPSTREAM_CLIENT_ID
MAS_UPSTREAM_CLIENT_SECRET MAX_UPLOAD_MB"
for v in $VARS; do
  eval "val=\${$v:-}"
  [ -n "$val" ] || die "$v is empty in .env (scripts/init.sh)"
  [ "$val" != CHANGE_ME ] || die "$v = CHANGE_ME: run scripts/init.sh"
done
case "$MAX_UPLOAD_MB" in *[!0-9]*) die "MAX_UPLOAD_MB: '$MAX_UPLOAD_MB' is not a number" ;; esac
printf '%s' "$MAS_ENCRYPTION_SECRET" | grep -Eq '^[0-9a-f]{64}$' || die "MAS_ENCRYPTION_SECRET must be 64 hex characters"
printf '%s' "$MAS_UPSTREAM_ID" | grep -Eq '^[0-9A-HJKMNP-TV-Z]{26}$' || die "MAS_UPSTREAM_ID must be a ULID (26 characters)"

# Login mode: passkey — only through Authentik; both — old MAS passwords as well (while members are migrated)
case "${LOGIN_MODE:-passkey}" in
  passkey) MAS_PASSWORDS_ENABLED=false ;;
  both)    MAS_PASSWORDS_ENABLED=true ;;
  *) die "LOGIN_MODE: '$LOGIN_MODE' — allowed: passkey or both" ;;
esac
export MAS_PASSWORDS_ENABLED

# File retention (MEDIA_RETENTION_DAYS empty = forever)
if [ -n "${MEDIA_RETENTION_DAYS:-}" ]; then
  case "$MEDIA_RETENTION_DAYS" in *[!0-9]*) die "MEDIA_RETENTION_DAYS: '$MEDIA_RETENTION_DAYS' is not a number" ;; esac
  MEDIA_RETENTION_BLOCK="media_retention:
  local_media_lifetime: ${MEDIA_RETENTION_DAYS}d
  remote_media_lifetime: ${MEDIA_RETENTION_DAYS}d"
else
  MEDIA_RETENTION_BLOCK="# media_retention: not set (MEDIA_RETENTION_DAYS empty) — files are kept forever"
fi
export MEDIA_RETENTION_BLOCK
LIST=""
for v in $VARS MEDIA_RETENTION_BLOCK MAS_PASSWORDS_ENABLED; do LIST="$LIST \${$v}"; done

render() { # template output owner mode
  tmp="$2.tmp"
  envsubst "$LIST" < "/templates/$1" > "$tmp"
  chown "$3" "$tmp"; chmod "$4" "$tmp"
  mv -f "$tmp" "$2"
}

# Synapse (UID 991)
render homeserver.yaml.tmpl /out/synapse/homeserver.yaml 991:991 640
cp /templates/log.yaml /out/synapse/log.yaml && chown 991:991 /out/synapse/log.yaml && chmod 644 /out/synapse/log.yaml

# MAS (UID 65532): config and signing keys from $DATA_ROOT/secrets/mas-keys (created by init.sh)
[ -s /secrets/mas-keys/rsa.pem ] && [ -s /secrets/mas-keys/ec.pem ] || die "no MAS keys in secrets/mas-keys (scripts/init.sh)"
render mas-config.yaml.tmpl /out/mas/config.yaml 65532:65532 600
mkdir -p /out/mas/keys
cp /secrets/mas-keys/rsa.pem /secrets/mas-keys/ec.pem /out/mas/keys/
chown -R 65532:65532 /out/mas/keys; chmod 700 /out/mas/keys; chmod 600 /out/mas/keys/*

# Element Web (served by Caddy)
render element-config.json.tmpl /out/element/config.json 0:0 644

echo "Configs rendered: synapse, mas, element (DOMAIN=$DOMAIN, login: ${LOGIN_MODE:-passkey})"
