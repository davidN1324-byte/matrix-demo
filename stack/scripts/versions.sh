#!/usr/bin/env bash
# Are there new stable image versions — only from the Docker registries (Docker Hub, ghcr.io) Docker pulls from.
# Installs nothing itself. Installing is done by scripts/image-update.sh (called by start.ps1 and the Linux service).
#   bash versions.sh                 table: yours -> new, what will be done
#   bash versions.sh --plan FILE     the same + a plan for image-update.sh in FILE (lines VARIABLE|name|was|image:tag|patch|big)
# Current version: the .env value (set by image-update.sh), otherwise the project version from docker-compose.yml.
# LIVEKIT_CURRENT — LiveKit version on the VPS (start.ps1 takes it from vps/matrix-vps-install.sh): reported only.
# Registry did not answer — the line says "not checked". Exit code is always 0.
set -uo pipefail
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"
PLAN=""; [ "${1:-}" = --plan ] && PLAN="${2:?--plan FILE}"
[ -f "$STACK_DIR/.env" ] && load_env 2>/dev/null

S="$STACK_DIR"
STABLE='^v?[0-9]+(\.[0-9]+)+$'   # version numbers only: no rc, beta, sha-…, latest
default_of() { grep -ohE "\\\$\\{$1:-[^}\"]+" "$S/docker-compose.yml" | head -n1 | sed -E "s/^\\\$\\{$1:-//"; }
image_of() { local v="${!1:-}"; [ -n "$v" ] && echo "$v" || default_of "$1"; }   # VAR -> image:tag
plain() { sed -E 's#^(version/|v)##' <<<"$1"; }
minor() { plain "$1" | cut -d. -f1-2; }

hub_tags() {
  curl -fsS --max-time 10 "https://hub.docker.com/v2/namespaces/$1/repositories/$2/tags?page_size=100&ordering=last_updated" 2>/dev/null \
    | jq -r '.results[]?.name' 2>/dev/null
}
ghcr_tags() {   # anonymous read token, the whole list page by page (MAS has thousands of build tags)
  local tok last="" page
  tok="$(curl -fsS --max-time 10 "https://ghcr.io/token?scope=repository:$1:pull" 2>/dev/null | jq -r '.token // empty' 2>/dev/null)"
  [ -n "$tok" ] || return 0
  for _ in $(seq 1 20); do
    page="$(curl -fsS --max-time 15 -H "Authorization: Bearer $tok" \
      "https://ghcr.io/v2/$1/tags/list?n=1000${last:+&last=$last}" 2>/dev/null | jq -r '.tags[]?' 2>/dev/null)"
    [ -n "$page" ] || return 0
    printf '%s\n' "$page"
    [ "$(wc -l <<<"$page")" -lt 1000 ] && return 0
    last="$(tail -n1 <<<"$page")"
  done
}
tags_of() {   # image without tag -> tags
  case "$1" in
    ghcr.io/*) ghcr_tags "${1#ghcr.io/}" ;;
    */*) hub_tags "${1%%/*}" "${1#*/}" ;;
    *) hub_tags library "$1" ;;
  esac
}
newest_tag() { grep -E "$STABLE" | awk '{t=$0; sub(/^v/,"",t); print t "\t" $0}' | sort -V -k1,1 | tail -n1 | cut -f2; }
newer() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" = "$2" ]; }

# .env variable (empty — report only) | name | image (for "report only") | release notes (the link is not fetched)
rows=(
  "SYNAPSE_IMAGE|Synapse||https://github.com/element-hq/synapse/releases"
  "MAS_IMAGE|MAS||https://github.com/element-hq/matrix-authentication-service/releases"
  "ELEMENT_IMAGE|Element Web||https://github.com/element-hq/element-web/releases"
  "AUTHENTIK_IMAGE|Authentik||https://github.com/goauthentik/authentik/releases"
  "LKJWT_IMAGE|lk-jwt-service||https://github.com/element-hq/lk-jwt-service/releases"
  "SYNAPSE_ADMIN_IMAGE|synapse-admin||https://github.com/etkecc/synapse-admin/releases"
  "RESTIC_IMAGE|restic (backup)||https://github.com/restic/restic/releases"
  "|LiveKit (VPS)|livekit/livekit-server:${LIVEKIT_CURRENT:-}|https://github.com/livekit/livekit/releases"
)

found=(); failed=(); plan=()
for r in "${rows[@]}"; do
  IFS='|' read -r var name img notes <<<"$r"
  [ -n "$var" ] && img="$(image_of "$var")"
  repo="${img%:*}"; cur="${img##*:}"
  [ -n "$repo" ] && [ -n "$cur" ] && [ "$repo" != "$img" ] || continue
  tag="$(tags_of "$repo" | newest_tag)"
  if [ -z "$tag" ]; then failed+=("$name"); continue; fi
  newer "$(plain "$cur")" "$(plain "$tag")" || continue
  if [ -z "$var" ]; then what="report only (update on the VPS together with the project)"; kind=""
  elif [ "$(minor "$cur")" = "$(minor "$tag")" ]; then what="installs automatically (fixes)"; kind=patch
  else what="will ask (big update)"; kind=big; fi
  found+=("$name|$(plain "$cur")|$(plain "$tag")|$what|$notes")
  [ -n "$kind" ] && plan+=("$var|$name|$img|$repo:$tag|$kind")
done
# Caddy is pinned as X.Y (2.11-alpine, built with a plugin): only report a new X.Y
cad="$(grep -ohE 'caddy:[0-9]+\.[0-9]+-alpine' "$S/caddy/Dockerfile" | head -n1 | sed -E 's/caddy:|-alpine//g')"
if [ -n "$cad" ]; then
  new="$(hub_tags library caddy | grep -E '^[0-9]+\.[0-9]+-alpine$' | sed 's/-alpine//' | sort -V | tail -n1)"
  if [ -z "$new" ]; then failed+=("Caddy")
  elif newer "$cad" "$new"; then found+=("Caddy|$cad|$new|report only (together with the project)|https://github.com/caddyserver/caddy/releases"); fi
fi

if [ ${#found[@]} -gt 0 ]; then
  echo "[ .. ] New image versions available:"
  for f in "${found[@]}"; do IFS='|' read -r name cur new what notes <<<"$f"; printf '       %-16s %-12s -> %-12s %s\n' "$name" "$cur" "$new" "$what"; done
  echo "       What's new: links in docs/stack/update.md (\"New image versions\")"
else
  echo "[ OK ] Image versions: no new stable versions"
fi
[ ${#failed[@]} -eq 0 ] || echo "[ !! ] Not checked (no internet or a Docker registry did not answer): ${failed[*]}"
if [ -n "$PLAN" ]; then
  : > "$PLAN"
  for p in "${plan[@]}"; do echo "$p" >> "$PLAN"; done
fi
exit 0
