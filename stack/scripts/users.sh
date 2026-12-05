#!/usr/bin/env bash
# Members and invitations ([Home], root). docs/stack/users.md, docs/stack/passkeys.md
# Login through Authentik (https://id.DOMAIN): passkey, or password + second factor.
# New members only by invitation; the Matrix account is created on the first login.
#
#   bash users.sh invite create [--days D] [--multi]  — invitation link (default: for 1 person, 2 days)
#   bash users.sh invite list                         — active invitations
#   bash users.sh invite revoke <ID>                  — revoke an invitation
#   bash users.sh user add <name>       — create a member without an invitation, issue a temporary password
#   bash users.sh user reset <name>     — lost phone/key: new temporary password, all keys and codes deleted,
#                                         Matrix sessions ended. On login the person sets up a second factor again
#   bash users.sh user lock <name>      — close login and end all sessions
#   bash users.sh user unlock <name>
#   bash users.sh user delete <name>    — delete for good: login closed, Matrix account deactivated (leaves all rooms);
#                                         the name stays reserved (the @name address is never reissued)
#   bash users.sh user purge <name>     — erase completely, the name is free again (Synapse and MAS — directly in the DB, with a dump)
#   bash users.sh user release <name>   — give a deleted member's name to someone else: checks room rights, then purge
#   bash users.sh user purge-undo <name> — restore the Synapse and MAS databases from the dump of the last purge of this name
#   bash users.sh user reserve-freed    — reserve names of deactivated accounts that have no Authentik record
#   bash users.sh logins [N]            — latest logins in Authentik: time, name, IP (default 20)
#   bash users.sh user list             — members: active, second factor, last login
#   bash users.sh blocks [clear [name|IP]] — brute-force protection: who is blocked (login "Not Found"), lift a block
#   bash users.sh migrate               — once: Authentik accounts for everyone who already has a Matrix account
#   bash users.sh admin-token           — administrator token for the panel http://127.0.0.1:8088 (profile admin)
#   bash users.sh bot setup             — enable the admin bot (docs/stack/admin-bot.md): account, token, profile bot
#   bash users.sh bot totp <name>       — code for a bot administrator (app Aegis / Google Authenticator)
#   bash users.sh bot status            — is the bot running, who has a code, latest actions
#   bash users.sh bot trust-reset <name> — an administrator reset encryption keys in Element: accept the new ones
set -euo pipefail
# shellcheck disable=SC1091
. "$(dirname "$0")/lib.sh"
load_env
command -v jq >/dev/null || die "jq is required (apt install jq)"

usage() { sed -n '2,28p' "$0"; exit 2; }
temp_password() { openssl rand -base64 24 | tr -d '/+=' | cut -c1-20; }
BOT_USER=adminbot
check_name() {
  [[ "$1" =~ ^[a-z0-9][a-z0-9._-]{1,31}$ ]] || die "name: 2–32 characters, lowercase Latin letters, digits, . _ -"
  [ "$1" != "$BOT_USER" ] || die "'$BOT_USER' is the admin bot's service account: bash $0 bot status"
}
ENROLL_SLUG=matrix-enrollment

# Bot administrators from BOT_ADMINS (comma-separated): one per line
bot_admins() { tr ',' '\n' <<< "${BOT_ADMINS:-}" | tr -d ' ' | sed '/^$/d'; }
need_bot_admin() {
  check_name "$1"
  bot_admins | grep -qx "$1" || die "'$1' is not in BOT_ADMINS ($(bot_admins | paste -sd, -)). Add: bash $STACK_DIR/scripts/keys.sh set BOT_ADMINS"
}

# Authentik user ID (pk) by name; empty — no such user
ak_user_pk() { ak_api GET "/core/users/?username=$1" | jq -r '.results[0].pk // empty'; }
need_user() {
  local pk; pk="$(ak_user_pk "$1")"; [ -n "$pk" ] || die "Authentik has no member '$1' (users.sh user list)"
  ! ak_is_deleted "$1" || die "'$1' is deleted, the name is reserved (to give it to someone else: bash $0 user release $1)"
  echo "$pk"
}
# A deleted member's name is never reissued: Authentik keeps an inactive record with the path
# users/deleted — the name is taken (enrollment and user add refuse it), and the (deactivated) Matrix account goes
# to nobody. Otherwise a new person with the same name would get the previous @name address and its room rights.
# The name is freed by user release (checks room rights, then purge). The bot (bot/adminbot/names.py) does the same.
DELETED_PATH=users/deleted
ak_is_deleted() { ak_api GET "/core/users/?username=$1" | jq -e --arg p "$DELETED_PATH" '.results[0].path == $p' >/dev/null 2>&1; }
# "Name taken" record for a name without an Authentik record (e.g. deactivated directly in MAS)
ak_placeholder() {
  ak_api POST /core/users/ "$(jq -nc --arg u "$1" --arg p "$DELETED_PATH" \
    '{username:$u, name:($u + " (deleted)"), is_active:false, path:$p, type:"internal"}')" >/dev/null
}
# Authentik member -> "name taken" record: keys and codes deleted, random password, login closed. ak_reserve PK NAME
ak_reserve() {
  local pk="$1" name="$2"
  ak_wipe_devices "$pk" >/dev/null
  ak_api POST "/core/users/$pk/set_password/" "$(jq -nc --arg p "$(temp_password)$(temp_password)" '{password:$p}')" >/dev/null
  ak_api PATCH "/core/users/$pk/" "$(jq -nc --arg n "$name (deleted)" --arg p "$DELETED_PATH" '{is_active:false, path:$p, name:$n}')" >/dev/null
}

# @name rights in rooms where someone is still present (sql/rights-synapse-user.sql): lines "kind, room_id, name, level" separated by \x1f.
# Rights are stored per address: purge does not erase them — a new person with the same name would get them. syn_rights MXID
syn_rights() {
  local db; db="$(cid_of db)"; [ -n "$db" ] || { echo "the db container is not running" >&2; return 1; }
  docker exec -i "$db" psql -X -q -tA -F $'\x1f' -v ON_ERROR_STOP=1 -U postgres -d synapse -v mxid="$1" \
    < "$STACK_DIR/sql/rights-synapse-user.sql"
}
# Print rights from syn_rights; exit code 1 — there are rights (level/creator), a ban is informational only
show_rights() {
  local kind rid rname lvl bad=0
  while IFS=$'\x1f' read -r kind rid rname lvl; do
    [ -n "$rid" ] || continue
    case "$kind" in
      level)   echo "   ${rname:-unnamed} ($rid): level $lvl"; bad=1 ;;
      creator) echo "   ${rname:-unnamed} ($rid): CREATOR of a version 12 room — these rights cannot be removed"; bad=1 ;;
      ban)     echo "   ${rname:-unnamed} ($rid): banned (a new person cannot enter until the ban is lifted)" ;;
    esac
  done <<<"$1"
  return "$bad"
}

# Create an Authentik user with a temporary password; prints the password
ak_create_user() {
  local name="$1" pk pw
  pk="$(ak_api POST /core/users/ "$(jq -nc --arg u "$name" '{username:$u, name:$u, is_active:true, path:"users/matrix", type:"internal"}')" \
        | jq -r '.pk')" || return 1
  pw="$(temp_password)"
  ak_api POST "/core/users/$pk/set_password/" "$(jq -nc --arg p "$pw" '{password:$p}')" >/dev/null || return 1
  echo "$pw"
}

# Delete all passkeys, authenticator apps and recovery codes of the user
ak_wipe_devices() {
  local pk="$1" n=0 model id
  while IFS=$'\t' read -r model id; do
    [ -n "$id" ] || continue
    # authentik_stages_authenticator_webauthn.webauthndevice -> webauthn
    model="${model#authentik_stages_authenticator_}"; model="${model%%.*}"
    ak_api DELETE "/authenticators/admin/$model/$id/" >/dev/null && n=$((n+1))
  done < <(ak_api GET "/authenticators/admin/all/?user=$pk" | jq -r '.[] | [.meta_model_name, (.pk|tostring)] | @tsv')
  echo "$n"
}

group="${1:-}"; cmd="${2:-}"
case "$group" in
invite)
  shift 2 || usage
  case "$cmd" in
  create)
    days=2; single=true
    while [ $# -gt 0 ]; do
      case "$1" in
        --days) days="${2:?}"; shift 2 ;;
        --multi) single=false; shift ;;
        *) usage ;;
      esac
    done
    [[ "$days" =~ ^[0-9]+$ && "$days" -ge 1 && "$days" -le 90 ]] || die "--days: 1 to 90"
    flow="$(ak_api GET "/flows/instances/$ENROLL_SLUG/" | jq -r '.pk // empty')" \
      || die "enrollment flow $ENROLL_SLUG not found: has Authentik finished configuring? (post-install.sh)"
    [ -n "$flow" ] || die "enrollment flow $ENROLL_SLUG not found (post-install.sh)"
    # for 1 person — once-…: consumed when the account is created (blueprint, matrix-enrollment-invite-once)
    if $single; then name="once-$(date +%Y%m%d)-$(openssl rand -hex 3)"; else name="invite-$(date +%Y%m%d)-$(openssl rand -hex 3)"; fi
    exp="$(date -u -d "+$days days" +%Y-%m-%dT%H:%M:%SZ)"
    id="$(ak_api POST /stages/invitation/invitations/ \
          "$(jq -nc --arg n "$name" --arg e "$exp" --arg f "$flow" \
               '{name:$n, expires:$e, single_use:false, flow:$f, fixed_data:{}}')" | jq -r '.pk')" \
      || die "could not create the invitation"
    echo "Invitation (hand it over in person or in a secure chat):"
    echo "  https://id.$DOMAIN/if/flow/$ENROLL_SLUG/?itoken=$id"
    if $single; then echo "  for 1 person, valid $days days (until $exp) or until someone registers with it"; else echo "  for several people, valid $days days (until $exp) — revoke it when everyone has registered"; fi
    echo "  revoke: bash $0 invite revoke $id"
    echo "Guide for the member: docs/clients/README.md"
    ;;
  list)
    ak_api GET "/stages/invitation/invitations/?page_size=200" | jq -r '
      ["ID","EXPIRES","SINGLE-USE","NAME"],
      (.results[] | [.pk, (.expires // "-" | .[0:16]), (if .single_use or ((.name // "") | startswith("once-")) then "yes" else "no" end), (.name // "-")])
      | @tsv' | table
    ;;
  revoke)
    [ $# -eq 1 ] || usage
    [[ "$1" =~ ^[0-9a-f-]{36}$ ]] || die "invitation ID — from invite list (36 characters)"
    ak_api DELETE "/stages/invitation/invitations/$1/" >/dev/null || die "invitation $1 not found"
    echo "Invitation revoked. Members who already registered stay."
    ;;
  *) usage ;;
  esac
  ;;
token)
  die "MAS registration tokens were replaced by Authentik invitations: bash $0 invite create"
  ;;
user)
  shift 2 || usage
  case "$cmd" in
  add)
    [ $# -eq 1 ] || usage
    check_name "$1"
    mdeact="$(mas_api GET "/api/admin/v1/users/by-username/$1" 2>/dev/null | jq -r '.data.attributes.deactivated_at // empty' 2>/dev/null || true)"
    if [ -n "$mdeact" ] || ak_is_deleted "$1"; then
      die "'$1' is a deleted member's name and is never reissued (a new person would get its address and room rights). Pick another name — or free it: bash $0 user release $1"
    fi
    [ -z "$(ak_user_pk "$1")" ] || die "'$1' already exists in Authentik (new password: bash $0 user reset $1)"
    pw="$(ak_create_user "$1")" || die "could not create '$1' in Authentik"
    echo "Created '$1' (@$1:$DOMAIN appears on the first login). Temporary password (hand it over in person):"
    echo "  $pw"
    echo "First login: https://matrix.$DOMAIN -> Sign in -> name and this password -> set up a passkey."
    echo "Then change the password and create recovery codes: https://id.$DOMAIN/if/user/"
    ;;
  reset|reset-password)
    [ $# -eq 1 ] || usage
    check_name "$1"; pk="$(need_user "$1")"
    n="$(ak_wipe_devices "$pk")"
    pw="$(temp_password)"
    ak_api POST "/core/users/$pk/set_password/" "$(jq -nc --arg p "$pw" '{password:$p}')" >/dev/null || die "could not change the password"
    mas_cli manage kill-sessions "$1" >/dev/null 2>&1 || true
    echo "'$1': deleted keys and codes: $n, Matrix sessions ended."
    echo "New temporary password (hand it over in person): $pw"
    echo "On login the person sets up a passkey or an app again. Old encrypted chats — with the Element recovery key."
    ;;
  lock)
    [ $# -eq 1 ] || usage
    check_name "$1"; pk="$(need_user "$1")"
    ak_api PATCH "/core/users/$pk/" '{"is_active":false}' >/dev/null || die "Authentik: could not lock"
    mas_cli manage lock-user "$1" >/dev/null 2>&1 || true
    mas_cli manage kill-sessions "$1" >/dev/null 2>&1 || true
    echo "'$1' locked (Authentik and Matrix), sessions ended."
    ;;
  unlock)
    [ $# -eq 1 ] || usage
    check_name "$1"; pk="$(need_user "$1")"
    ak_api PATCH "/core/users/$pk/" '{"is_active":true}' >/dev/null || die "Authentik: could not unlock"
    mas_cli manage unlock-user "$1" >/dev/null 2>&1 || true
    echo "'$1' unlocked."
    ;;
  delete)
    [ $# -eq 1 ] || usage
    check_name "$1"
    [ "$1" != "$ADMIN_USER" ] || die "'$1' is the service administrator (ADMIN_USER) and cannot be deleted"
    pk="$(need_user "$1")"
    mu="$(mas_api GET "/api/admin/v1/users/by-username/$1" 2>/dev/null)"
    mid="$(echo "$mu" | jq -r '.data.id // empty' 2>/dev/null)"
    mdeact="$(echo "$mu" | jq -r '.data.attributes.deactivated_at // empty' 2>/dev/null)"
    echo "Delete '$1' for good:"
    if [ -n "$mid" ]; then
      echo "  - Authentik: login closed, passkeys and codes deleted;"
      echo "  - Matrix: @$1:$DOMAIN leaves all rooms, sessions and devices are deleted, irreversible."
      echo "    The name '$1' stays reserved: the address @$1:$DOMAIN is never issued to anyone else"
      echo "    (to give the name to someone else: bash $0 user release $1 — checks room rights)."
    else
      echo "  - Authentik: the account is deleted;"
      echo "  - Matrix: there is no account (never logged in) — the name '$1' is freed completely."
    fi
    echo "  Close login temporarily (reversible): bash $0 user lock $1"
    read -r -p "To confirm, type the name '$1': " ans
    [ "$ans" = "$1" ] || die "cancelled"
    if [ -z "$mid" ]; then
      ak_api DELETE "/core/users/$pk/" >/dev/null || die "Authentik: could not delete '$1'"
      echo "   Authentik: '$1' deleted, the name is free."
      exit 0
    fi
    # Matrix first: if deactivation fails, the Authentik login stays (repeat the command)
    if [ -z "$mdeact" ]; then
      mas_cli manage kill-sessions "$1" >/dev/null 2>&1 || true
      out="$(mas_api POST "/api/admin/v1/users/$mid/deactivate")"
      echo "$out" | jq -e '.data.attributes.deactivated_at != null' >/dev/null 2>&1 \
        || die "MAS did not deactivate @$1:$DOMAIN, Authentik untouched: $(echo "$out" | head -c 300)"
      echo "   Matrix: @$1:$DOMAIN deactivated."
    fi
    ak_reserve "$pk" "$1" || die "Authentik: could not close '$1' — repeat: bash $0 user delete $1"
    echo "   Authentik: login for '$1' closed, keys and codes deleted. The name stays reserved."
    ;;
  free-deleted)
    die "names of deleted members are not freed automatically: bash $0 user reserve-freed; to free one — bash $0 user release <name>"
    ;;
  reserve-freed)
    # 1) deactivated without an Authentik record — a "name taken" record (the bot does this by itself every minute)
    mus="$(mas_api GET "/api/admin/v1/users?page[first]=1000")" || die "MAS admin API does not respond"
    n=0
    while read -r u; do
      [ -n "$u" ] && [ "$u" != "$BOT_USER" ] && [ "$u" != "$ADMIN_USER" ] || continue
      [ -z "$(ak_user_pk "$u")" ] || continue
      ak_placeholder "$u" && { echo "   $u: deleted — name reserved"; n=$((n+1)); }
    done < <(jq -r '.data[] | .attributes | select(.deactivated_at != null) | .username' <<<"$mus")
    # 2) ownerless: the Matrix account is active, but has neither an Authentik link nor an Authentik record.
    #    A member with an old MAS password who has not been migrated to Authentik yet looks the same (users.sh migrate)
    cand=()
    while IFS=$'\t' read -r mid u; do
      [ -n "$u" ] && [ "$u" != "$BOT_USER" ] && [ "$u" != "$ADMIN_USER" ] || continue
      [ -z "$(ak_user_pk "$u")" ] || continue
      links="$(mas_api GET "/api/admin/v1/upstream-oauth-links?filter[user]=$mid&page[first]=1" | jq -r '.data | length' 2>/dev/null)"
      [ "$links" = 0 ] && cand+=("$mid"$'\t'"$u")
    done < <(jq -r '.data[] | select(.attributes.deactivated_at == null) | [.id, .attributes.username] | @tsv' <<<"$mus")
    echo "\"Name taken\" records added for deleted members: $n."
    if [ ${#cand[@]} -eq 0 ]; then echo "No ownerless names."; exit 0; fi
    echo "Matrix accounts without an owner (the name was freed after a member was deleted):"
    for c in "${cand[@]}"; do echo "   @${c#*$'\t'}:$DOMAIN"; done
    echo "They will be deactivated and their names reserved. If one of them is an ACTIVE member with an old"
    echo "MAS password (not migrated to Authentik yet) — cancel and run: bash $0 migrate"
    read -r -p "To confirm, type: RESERVE > " ans
    [ "$ans" = "RESERVE" ] || die "cancelled"
    for c in "${cand[@]}"; do
      mid="${c%%$'\t'*}"; u="${c#*$'\t'}"
      mas_api POST "/api/admin/v1/users/$mid/deactivate" | jq -e '.data.attributes.deactivated_at != null' >/dev/null 2>&1 \
        || { echo "   $u: MAS did not deactivate — skipped" >&2; continue; }
      ak_placeholder "$u" && echo "   $u: deactivated, name reserved"
    done
    ;;
  purge)
    [ $# -eq 1 ] || usage
    check_name "$1"
    [ "$1" != "$ADMIN_USER" ] || die "'$1' is the service administrator (ADMIN_USER) and cannot be deleted"
    name="$1"; mxid="@$name:$DOMAIN"; sql="$STACK_DIR/sql"
    db="$(cid_of db)"; syn="$(cid_of synapse)"; mas="$(cid_of mas)"
    [ -n "$db" ] && [ -n "$syn" ] && [ -n "$mas" ] || die "db, synapse and mas must be running"
    if rights="$(syn_rights "$mxid")" && [ -n "$rights" ]; then
      echo "WARNING: $mxid still has rights in rooms (stored per address, purge does not erase them):"
      show_rights "$rights" || true
      echo "A new person named '$name' would get them. To give the name to someone else safely: bash $0 user release $name"
      echo
    fi
    cat <<EOT
Erase '$name' ($mxid) COMPLETELY, the name becomes free again:
  - Authentik: account, passkeys, codes;
  - MAS: account, sessions, link to Authentik;
  - Synapse: account, profile, devices, encryption keys, settings.
Room history stays: old messages from $mxid remain visible to the other members.
If a new person takes the name, in old chats they cannot be told apart from the previous $name
(contacts who verified the old one will see a "keys changed" warning).
Synapse and MAS will be stopped for about a minute. A database dump goes to $DATA_ROOT/dumps/ first.
EOT
    read -r -p "To confirm, type: DELETE $name > " ans
    [ "$ans" = "DELETE $name" ] || die "cancelled"
    ts="$(date +%F-%H%M%S)"; dump="$DATA_ROOT/dumps/before-purge-$name-$ts"
    umask 077
    for d in mas synapse; do
      docker exec "$db" pg_dump -U postgres --no-owner -d "$d" | gzip -n > "$dump-$d.sql.gz" \
        || die "dump of database $d failed, nothing deleted"
    done
    echo "   database dump: $dump-{mas,synapse}.sql.gz"
    mas_cli manage kill-sessions "$name" >/dev/null 2>&1 || true
    docker stop -t 30 "$syn" "$mas" >/dev/null || die "could not stop synapse/mas"
    trap 'docker start "$mas" "$syn" >/dev/null 2>&1' EXIT
    # MAS first: if Synapse fails later, a new '$name' still does not get the old account
    docker exec -i "$db" psql -q -U postgres -d mas -v name="$name" < "$sql/purge-mas-user.sql" 2>&1 \
      | sed 's/^psql:[^ ]* NOTICE:  /   /' || die "MAS: deletion failed (no changes). Synapse and MAS are starting again"
    docker exec -i "$db" psql -q -U postgres -d synapse -v mxid="$mxid" -v localpart="$name" < "$sql/purge-synapse-user.sql" 2>&1 \
      | sed 's/^psql:[^ ]* NOTICE:  /   /' \
      || die "Synapse: deletion failed (MAS already erased). Restore everything: gunzip -c $dump-mas.sql.gz -> database mas (docs/stack/users.md)"
    docker start "$mas" "$syn" >/dev/null; trap - EXIT
    pk="$(ak_user_pk "$name")"
    if [ -n "$pk" ]; then ak_api DELETE "/core/users/$pk/" >/dev/null || echo "   Authentik: could not delete, repeat: bash $0 user purge $name"; fi
    echo "'$name' erased completely. Synapse and MAS are starting (up to a minute). The name is free: bash $0 user add $name"
    echo "Changed your mind (everything changed in Matrix after the deletion is rolled back too): bash $0 user purge-undo $name"
    ;;
  release)
    # Give a deleted member's name to ANOTHER person. Room rights are stored per @name address and purge does not
    # erase them: they must be removed first (demote in each room), then a full deletion (purge)
    [ $# -eq 1 ] || usage
    check_name "$1"
    [ "$1" != "$ADMIN_USER" ] || die "'$1' is the service administrator (ADMIN_USER)"
    name="$1"; mxid="@$name:$DOMAIN"
    mu="$(mas_api GET "/api/admin/v1/users/by-username/$name" 2>/dev/null || true)"
    mid="$(echo "$mu" | jq -r '.data.id // empty' 2>/dev/null)"
    mdeact="$(echo "$mu" | jq -r '.data.attributes.deactivated_at // empty' 2>/dev/null)"
    if [ -z "$mid" ]; then  # never logged in to Matrix: there was no address, no rights
      if ak_is_deleted "$name"; then
        ak_api DELETE "/core/users/$(ak_user_pk "$name")/" >/dev/null || die "Authentik: could not delete the record '$name'"
      elif [ -n "$(ak_user_pk "$name")" ]; then
        die "'$name' is an active member (has not logged in to Matrix yet). Delete: bash $0 user delete $name"
      fi
      echo "The name '$name' is free (it never existed in Matrix): bash $0 user add $name or an invitation."
      exit 0
    fi
    [ -n "$mdeact" ] || die "'$name' is an active Matrix member. First: bash $0 user delete $name"
    rights="$(syn_rights "$mxid")" || die "could not check room rights (synapse database)"
    if [ -n "$rights" ]; then
      echo "Rooms where $mxid still has power:"
      if ! show_rights "$rights"; then
        cat <<EOT

The name '$name' cannot be given to someone else yet: they would get these rights. What to do:
  - level: another room administrator demotes $mxid in Element — Room settings -> Roles & Permissions ->
    $mxid -> "Default" (Element X: Room settings -> Roles and permissions). Then again: bash $0 user release $name
  - if there is no other administrator in the room — the rights cannot be removed (Synapse make_room_admin works only
    through an administrator who is in the room now, and the deleted member has left all rooms);
  - creator of a version 12 room — the rights can never be removed.
  In the last two cases — a different name for the new person (or the members move to a new room and nobody stays in this one).
The same person came back — the rights are theirs: bash $0 user purge $name, then bash $0 user add $name.
EOT
        exit 1
      fi
      echo
    fi
    echo "$mxid has no rights in rooms — the name can go to a new person. Next — full deletion (purge)."
    exec bash "$0" user purge "$name"
    ;;
  purge-undo)
    [ $# -eq 1 ] || usage
    check_name "$1"
    dump="$(ls -1t "$DATA_ROOT"/dumps/before-purge-"$1"-*-mas.sql.gz 2>/dev/null | head -n1)"
    [ -n "$dump" ] || die "no dump for '$1' in $DATA_ROOT/dumps/"
    dump="${dump%-mas.sql.gz}"; [ -s "$dump-synapse.sql.gz" ] || die "missing $dump-synapse.sql.gz"
    db="$(cid_of db)"; syn="$(cid_of synapse)"; mas="$(cid_of mas)"
    [ -n "$db" ] && [ -n "$syn" ] && [ -n "$mas" ] || die "db, synapse and mas must be running"
    echo "Restore the Synapse and MAS databases to the state $(basename "$dump"):"
    echo "  everything that changed in Matrix since then (messages, rooms, logins) will be lost."
    echo "  The Authentik account is not restored: bash $0 user add $1 (same person, new temporary password)."
    read -r -p "To confirm, type: RESTORE $1 > " ans
    [ "$ans" = "RESTORE $1" ] || die "cancelled"
    docker stop -t 30 "$syn" "$mas" >/dev/null || die "could not stop synapse/mas"
    trap 'docker start "$mas" "$syn" >/dev/null 2>&1' EXIT
    for n in mas synapse; do
      docker exec -i "$db" psql -v ON_ERROR_STOP=1 -U postgres -q -c "DROP DATABASE IF EXISTS \"$n\" WITH (FORCE)" \
        -c "CREATE DATABASE \"$n\" OWNER \"$n\" TEMPLATE template0 ENCODING 'UTF8' LC_COLLATE 'C' LC_CTYPE 'C'" \
        || die "database $n was not recreated"
      gunzip -c "$dump-$n.sql.gz" | docker exec -i "$db" psql -v ON_ERROR_STOP=1 -q -U "$n" -d "$n" >/dev/null \
        || die "database $n was not restored — full rollback: backup.sh restore-all"
      echo "   $n: restored"
    done
    docker start "$mas" "$syn" >/dev/null; trap - EXIT
    echo "Done. Synapse and MAS are starting (up to a minute)."
    ;;
  list)
    tmpf="$(mktemp)"; trap 'rm -f "$tmpf"' EXIT
    printf 'NAME\tACTIVE\tSECOND FACTOR\tLAST LOGIN\n' > "$tmpf"
    while IFS=$'\t' read -r name pk active last; do
      f="$(ak_api GET "/authenticators/admin/all/?user=$pk" | jq -r '
             [.[] | .meta_model_name | sub("^authentik_stages_authenticator_"; "") | sub("\\..*$"; "")]
             | map({"webauthn":"passkey","totp":"app","static":"recovery"}[.] // .) | unique | join(",")')"
      printf '%s\t%s\t%s\t%s\n' "$name" "$active" "${f:-NONE}" "$last" >> "$tmpf"
    done < <(ak_api GET "/core/users/?type=internal&page_size=500&ordering=username" | jq -r '
               .results[] | select(.username != "akadmin" and .username != "adminbot" and .path != "users/deleted")
               | [.username, (.pk|tostring), (if .is_active then "yes" else "no" end), (.last_login // "-" | .[0:10])] | @tsv')
    table < "$tmpf"
    ;;
  *) usage ;;
  esac
  ;;
blocks)
  # Authentik reputation: failed login -1, successful +1. When the sum for an IP is <= -5 the login flow is closed for that IP
  # (the login page answers Not Found). The score is kept for a day (Authentik setting "Reputation expiry").
  shift 1
  scores="$(ak_api GET "/policies/reputation/scores/?page_size=500")" || die "could not get reputation scores"
  case "${1:-}" in
  "")
    echo "Score by IP and name (login is closed for an IP if the sum of its rows <= -5; the name is informational):"
    echo "$scores" | jq -r '["NAME","IP","SCORE","BLOCKED"],
      (.results[] | [.identifier, .ip, (.score|tostring), (if .score <= -5 then "YES" else "no" end)]) | @tsv' | table
    echo "Lift: bash $0 blocks clear <name|IP>   all: bash $0 blocks clear"
    ;;
  clear)
    who="${2:-}"; n=0
    while read -r id; do
      [ -n "$id" ] || continue
      ak_api DELETE "/policies/reputation/scores/$id/" >/dev/null && n=$((n+1))
    done < <(echo "$scores" | jq -r --arg w "$who" '.results[] | select($w == "" or .identifier == $w or .ip == $w) | .pk')
    echo "Records reset: $n. Logging in works again."
    ;;
  *) usage ;;
  esac
  ;;
logins)
  n="${2:-20}"; [[ "$n" =~ ^[0-9]{1,3}$ ]] || die "N must be a number"
  ak_api GET "/events/events/?action=login&ordering=-created&page_size=$n" | jq -r '
    ["TIME (UTC)","NAME","IP"],
    (.results[] | [(.created // "-" | .[0:19] | sub("T"; " ")), (.user.username // "-"), (.client_ip // "-")]) | @tsv' | table \
    || die "could not get Authentik events"
  ;;
migrate)
  # Everyone who already has a Matrix account (MAS) gets an Authentik account with the same name and a temporary password.
  # On the first login through Authentik, MAS links it to the existing account (on_conflict: set): chats are kept.
  echo "== Matrix members without an Authentik account"
  mapfile -t names < <(mas_api GET "/api/admin/v1/users?page[first]=1000" \
                         | jq -r '.data[] | .attributes | select(.deactivated_at == null) | .username')
  [ ${#names[@]} -gt 0 ] || die "could not get the list of MAS members (admin API)"
  made=0
  for u in "${names[@]}"; do
    [ "$u" != "$BOT_USER" ] || continue
    if [ -n "$(ak_user_pk "$u")" ]; then echo "   $u: already exists"; continue; fi
    pw="$(ak_create_user "$u")" || { echo "   $u: NOT CREATED (see the output above)"; continue; }
    echo "   $u: created, temporary password: $pw"; made=$((made+1))
  done
  echo
  echo "Created: $made. Hand the passwords over in person. Everyone logs in as usual (https://matrix.$DOMAIN or Element X):"
  echo "  \"Sign in with a passkey\" -> name and temporary password -> set up a passkey -> old chats are still there."
  echo "When everyone is migrated: bash $STACK_DIR/scripts/keys.sh set LOGIN_MODE  (value passkey), then restart the stack."
  ;;
admin-token)
  echo "Token with Synapse administrator rights (do not store it; after use end the ADMINPANEL session: https://auth.$DOMAIN/account):"
  mas_cli manage promote-admin "$ADMIN_USER" >/dev/null 2>&1 || true
  mas_cli manage issue-compatibility-token "$ADMIN_USER" ADMINPANEL --yes-i-want-to-grant-synapse-admin-privileges 2>&1 | grep -o 'mct_[A-Za-z0-9_]*' | head -n1 \
    || die "could not issue a token (mas-cli issue-compatibility-token)"
  echo "Panel: profile admin (keys.sh set COMPOSE_PROFILES), http://127.0.0.1:8088, server http://127.0.0.1:8088, login with the token."
  ;;
bot)
  # Admin bot: docs/stack/admin-bot.md
  shift 1 || true; sub="${1:-status}"; bdir="$DATA_ROOT/bot"
  case "$sub" in
  setup)
    [ "$(id -u)" = 0 ] || die "run as root"
    [ -n "$(bot_admins)" ] || die "set the bot administrators first: bash $STACK_DIR/scripts/keys.sh set BOT_ADMINS (e.g. $ADMIN_USER,alice)"
    while read -r a; do check_name "$a"; done < <(bot_admins)
    grep -q '^BOT_PICKLE_KEY=CHANGE_ME$' "$STACK_DIR/.env" && fill_bot_secrets
    ensure_dirs
    echo "== Account @$BOT_USER:$DOMAIN"
    if mas_api GET "/api/admin/v1/users/by-username/$BOT_USER" 2>/dev/null | jq -e '.data.id' >/dev/null 2>&1; then
      echo "   already exists in MAS"
    else
      mas_cli manage register-user --yes --no-admin --display-name "Admin bot" "$BOT_USER" >/dev/null 2>&1 \
        || die "MAS: could not create $BOT_USER (docker logs matrix-mas-1)"
      echo "   created in MAS"
    fi
    # The name is also reserved in Authentik (login closed): otherwise a person named adminbot would log in to the bot's account
    # (MAS links accounts by name)
    if [ -z "$(ak_user_pk "$BOT_USER")" ]; then
      ak_api POST /core/users/ "$(jq -nc --arg u "$BOT_USER" '{username:$u, name:"Admin bot (service account, login closed)", is_active:false, path:"users/service", type:"internal"}')" >/dev/null \
        || die "Authentik: could not reserve the name $BOT_USER"
      echo "   name reserved in Authentik (login closed)"
    fi
    if [ -s "$bdir/token" ]; then
      echo "   token already exists"
    else
      tok="$(mas_cli manage issue-compatibility-token "$BOT_USER" 2>&1 | grep -o 'mct_[A-Za-z0-9_]*' | head -n1)"
      [ -n "$tok" ] || die "MAS: could not issue a token for the bot (mas-cli issue-compatibility-token)"
      (umask 077; printf '%s\n' "$tok" > "$bdir/token"); chown 10001:10001 "$bdir/token"
      echo "   token issued (stored in $bdir/token, for the bot only)"
    fi
    case ",${COMPOSE_PROFILES:-}," in
      *,bot,*) echo "   profile bot already enabled" ;;
      *) set_env COMPOSE_PROFILES "$(echo "${COMPOSE_PROFILES:-},bot" | sed 's/^,//')"; echo "   profile bot enabled (COMPOSE_PROFILES)" ;;
    esac
    echo
    echo "Next:"
    while read -r a; do
      if [ -s "$bdir/totp/$a" ]; then echo "  - $a: code already set up"; else echo "  - code for $a: bash $0 bot totp $a"; fi
    done < <(bot_admins)
    if is_wsl; then echo "  - restart: PowerShell (admin) .\\stop.ps1, then .\\start.ps1 (post-install: n)"
    else echo "  - restart: systemctl restart matrix-stack"; fi
    echo "  - an invitation from \"Admin bot\" appears in Element: accept it, send the code from the app, then \"help\"."
    ;;
  totp)
    [ "$(id -u)" = 0 ] || die "run as root"
    [ $# -eq 2 ] || usage
    name="$2"; need_bot_admin "$name"; ensure_dirs
    f="$bdir/totp/$name"
    if [ -s "$f" ]; then
      read -r -p "'$name' already has a code. Create a new one (the old one stops working)? [y/N] " a; [ "$a" = y ] || exit 0
    fi
    sec="$(head -c 20 /dev/urandom | base32 | tr -d '=\n')"
    (umask 077; printf '%s\n' "$sec" > "$f.tmp"); chown 10001:10001 "$f.tmp"; mv -f "$f.tmp" "$f"
    issuer="adminbot-$DOMAIN"
    uri="otpauth://totp/$issuer:$name?secret=$sec&issuer=$issuer&algorithm=SHA1&digits=6&period=30"
    echo "Admin bot code for '$name'. Add it to an app (Aegis, Google Authenticator, 2FAS):"
    if command -v qrencode >/dev/null 2>&1; then
      qrencode -t ansiutf8 "$uri"
    else
      echo "  (QR code: apt install qrencode and repeat; or enter the key manually)"
    fi
    echo "  manual key: $sec   (type TOTP, 6 digits, 30 seconds)"
    echo "This is NOT the same code as for the Authentik login: a separate entry for the bot only."
    echo "Do not keep the key in chats or notes; after adding it clear the screen: clear"
    ;;
  status)
    echo "== Admin bot @$BOT_USER:$DOMAIN"
    case ",${COMPOSE_PROFILES:-}," in *,bot,*) echo "   profile bot: enabled" ;; *) echo "   profile bot: disabled (bash $0 bot setup)" ;; esac
    cid="$(cid_of admin-bot)"
    if [ -n "$cid" ]; then echo "   container: $(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$cid")"
    else echo "   container: not running"; fi
    [ -s "$bdir/token" ] && echo "   token: present" || echo "   token: MISSING (bash $0 bot setup)"
    echo "== Administrators (BOT_ADMINS)"
    while read -r a; do
      room="$(jq -r --arg a "$a" '.[$a] // empty' "$bdir/rooms.json" 2>/dev/null || true)"
      printf '   %-20s code: %-4s room: %s\n' "$a" "$([ -s "$bdir/totp/$a" ] && echo yes || echo NO)" "${room:-none yet (appears after the first Matrix login)}"
    done < <(bot_admins)
    if [ -s "$bdir/audit.log" ]; then
      echo "== Latest actions ($bdir/audit.log)"
      tail -n 10 "$bdir/audit.log" | jq -r '"   \(.time)  \(.admin)  \(.action)  → \(.result)"' 2>/dev/null || true
    fi
    ;;
  trust-reset)
    [ $# -eq 2 ] || usage
    need_bot_admin "$2"
    cid="$(cid_of admin-bot)"; [ -n "$cid" ] || die "the admin-bot container is not running"
    echo "Accept the new encryption keys of '$2'? Only if $2 reset them in Element themselves (a new device without the old ones,"
    read -r -p "\"Reset keys\"). Otherwise it may be someone else logging in. [y/N] " a; [ "$a" = y ] || exit 0
    docker exec "$cid" python -m adminbot trust-reset "@$2:$DOMAIN"
    ;;
  *) usage ;;
  esac
  ;;
*) usage ;;
esac
