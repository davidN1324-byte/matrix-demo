#!/usr/bin/env bash
# First setup after the stack has started (safe to run again):
#   1. waits for Synapse, MAS and Authentik; checks that Authentik applied the configuration (authentik/blueprints/matrix.yaml);
#   2. creates the administrator $ADMIN_USER in Authentik (temporary password) — only if it does not exist yet;
#   3. checks login: MAS reaches Authentik at https://id.DOMAIN (production certificates required).
# [Home], root: bash $DATA_ROOT/stack/scripts/post-install.sh
set -uo pipefail
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"
load_env
command -v jq >/dev/null || die "jq is required (apt install jq)"

docker info >/dev/null 2>&1 || die "Docker is not available (Windows: Docker Desktop integration with the matrix distro)"
for s in synapse mas caddy authentik-server authentik-worker; do
  [ -n "$(cid_of "$s")" ] || die "Container $s is not running. Start the stack first (start.ps1 / systemctl start matrix-stack)"
done

echo "== Waiting for Synapse, MAS and Authentik (first start — up to 5 minutes: database migrations)"
ok=""; why=""; akerr="$(mktemp)"
for n in $(seq 1 60); do
  if ! timeout 15 docker exec "$(cid_of synapse)" curl -fsS --max-time 10 http://localhost:8008/health >/dev/null 2>&1; then
    why="Synapse does not respond (docker logs --tail 30 matrix-synapse-1)"
  elif ! timeout 30 docker exec "$(cid_of mas)" mas-cli manage --config /config/config.yaml --help >/dev/null 2>&1; then
    why="MAS does not respond (docker logs --tail 30 matrix-mas-1)"
  elif ! timeout 30 docker exec "$(cid_of authentik-server)" ak healthcheck >/dev/null 2>&1; then
    why="Authentik is starting (docker logs --tail 30 matrix-authentik-server-1)"
  elif ! ak_api GET /core/users/me/ >/dev/null 2>"$akerr"; then
    why="API Authentik: $(head -c 200 "$akerr")"
  else
    ok=1; break
  fi
  printf '   %2d/60: %s\n' "$n" "$why"
  sleep 5
done
rm -f "$akerr"
[ -n "$ok" ] || die "$why"
echo "   Synapse, MAS and Authentik are ready."

echo "== Authentik configuration (passkey login, invitations, Matrix application)"
# apply runs in the background (worker), and until it finishes status is from the PREVIOUS run. Done only if after our
# request last_applied changed and status = successful (the worker reads the file anew on every apply). last_applied_hash
# is not compared: since 2026.11 Authentik does not compute it from the file itself
bp=""; st=""; before=""; asked=""; applied=""
for n in $(seq 1 24); do
  bp="$(ak_api GET "/managed/blueprints/?path=custom/matrix.yaml" 2>/dev/null | jq -r '.results[0].pk // empty')"
  [ -z "$bp" ] && bp="$(ak_api GET "/managed/blueprints/?page_size=200" 2>/dev/null | jq -r '.results[] | select(.path | endswith("matrix.yaml")) | .pk' | head -n1)"
  if [ -n "$bp" ]; then
    info="$(ak_api GET "/managed/blueprints/$bp/" 2>/dev/null | jq -r '[.status, .last_applied] | map(. // "-") | join(" ")')"
    read -r st last <<<"$info"
    if [ -n "$asked" ] && [ "$st" = successful ] && [ "$last" != "$before" ]; then applied=1; break; fi
    # Apply now: on the very first start the Authentik signing key may appear after the configuration.
    # Once more — if after the request there was a new attempt that failed (or the previous file was applied)
    if [ -n "$last" ] && { [ -z "$asked" ] || [ "$last" != "$before" ]; }; then
      before="$last"
      if ak_api POST "/managed/blueprints/$bp/apply/" >/dev/null 2>&1; then asked=1; else asked=""; fi
    fi
  fi
  if [ -z "$bp" ]; then why="not found yet (the worker reads /blueprints/custom)"
  elif [ -z "$asked" ]; then why="apply request not accepted, retrying"
  elif [ "$st" = error ]; then why="the last attempt failed, applying again"
  else why="applying"; fi
  printf '   %2d/24: configuration %s\n' "$n" "$why"
  sleep 5
done
if [ -n "$applied" ]; then
  echo "   [OK] configuration applied"
else
  echo "   [FAIL] applying this version of the configuration was not confirmed (last status: ${st:-none}). Reason (changes nothing):"
  echo "          docker exec matrix-authentik-worker-1 ak apply_blueprint --dry-run custom/matrix.yaml 2>&1 | tail"
fi
key="$(ak_api GET "/providers/oauth2/?name=matrix-mas" 2>/dev/null | jq -r '.results[0].signing_key // empty')"
[ -n "$key" ] && echo "   [OK] the Matrix application signs logins with an RS256 key" \
              || echo "   [FAIL] the Matrix application has no signing key: run post-install.sh again in a minute"

echo "== Matrix administrator: @$ADMIN_USER:$DOMAIN"
if [ -n "$(ak_api GET "/core/users/?username=$ADMIN_USER" 2>/dev/null | jq -r '.results[0].pk // empty')" ]; then
  echo "   already exists in Authentik. Lost access: bash $STACK_DIR/scripts/users.sh user reset $ADMIN_USER"
elif out="$(timeout 120 bash "$STACK_DIR/scripts/users.sh" user add "$ADMIN_USER" 2>&1)"; then
  echo "$out" | sed 's/^/   /'
else
  echo "   Not created: $(echo "$out" | tail -n1)"
fi

echo "== \"Start over\" and \"Other method\" links on the id.$DOMAIN pages"
# A mistake during login, enrollment or second-factor setup can be fixed by the user (Authentik setting "footer_links",
# global; links of others are left alone):
#   "Start over" — cancel what was started (/flows/-/cancel/) and open login again;
#   "Other method" — cancel and choose a passkey or an app again (flow matrix-second-factor, blueprint)
LINKS='[{"name":"Start over","href":"/flows/-/cancel/?next=%2Fif%2Fflow%2Fmatrix-authentication%2F"},
        {"name":"Other sign-in method","href":"/flows/-/cancel/?next=%2Fif%2Fflow%2Fmatrix-second-factor%2F"}]'
if cur="$(ak_api GET /admin/settings/ 2>/dev/null)"; then
  if jq -e --argjson l "$LINKS" '[.footer_links[]? | select(. as $x | $l | index($x))] | length == ($l | length)' >/dev/null <<<"$cur"; then
    echo "   [OK] already present"
  elif body="$(jq -c --argjson l "$LINKS" \
                 '{footer_links: ([.footer_links[]? | select(.href as $h | [$l[].href] | index($h) | not)] + $l)}' <<<"$cur")" \
       && ak_api PATCH /admin/settings/ "$body" >/dev/null; then
    echo "   [OK] added"
  else
    echo "   [FAIL] not added: Authentik settings did not change (run post-install.sh again)"
  fi
else
  echo "   [FAIL] Authentik settings are not available (token AUTHENTIK_BOOTSTRAP_TOKEN?)"
fi

echo "== Login: MAS -> Authentik"
# The same path MAS uses: by the name id.DOMAIN through Caddy in the backend network, with certificate verification
net="$(backend_net 2>/dev/null)"
if [ -n "$net" ] && ensure_curl_image 2>/dev/null; then
  if err="$(timeout 40 docker run --rm --network "$net" "$CURL_IMAGE" -fsS --max-time 20 -o /dev/null \
             "https://id.$DOMAIN/application/o/matrix/.well-known/openid-configuration" 2>&1)"; then
    echo "   [OK] MAS reaches Authentik (https://id.$DOMAIN, trusted certificate)"
  else
    echo "   [FAIL] MAS cannot reach Authentik: $err"
    echo "          Staging certificate? Login through Authentik works only with production ones (docs/public/certificates.md)."
  fi
fi
echo "   Login mode: LOGIN_MODE=${LOGIN_MODE:-passkey}"
if [ "${LOGIN_MODE:-passkey}" = both ]; then
  echo "   Old MAS passwords still work. Migrating members: bash $STACK_DIR/scripts/users.sh migrate"
  echo "   Then: keys.sh set LOGIN_MODE (passkey) and restart. Details: docs/stack/passkeys.md"
fi

echo
echo "Invitation for a friend: bash $STACK_DIR/scripts/users.sh invite create"
echo "Authentik panel (akadmin): https://id.$DOMAIN/if/admin/ — password: bash $STACK_DIR/scripts/keys.sh authentik"
echo "Admin bot in Element (optional): docs/stack/admin-bot.md — bash $STACK_DIR/scripts/users.sh bot status"
echo "Next: docs/stack/first-setup.md"
