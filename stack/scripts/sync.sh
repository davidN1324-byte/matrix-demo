#!/usr/bin/env bash
# Brings a new project version into your copy without manual merging: new and changed files, new .env settings.
# Run FROM THE NEW COPY of the project. Two modes:
#
#   1) Installation on the data disk ($DATA_ROOT/stack): stack/ files, .env, migrations. [Home], root:
#        export DATA_ROOT=/mnt/wsl/matrix   (Linux: /mnt/matrix)
#        bash <PROJECT>/stack/scripts/sync.sh [--dry-run]
#
#   2) Your whole project folder (stack/, host/, vps/, docs/ …), e.g. D:\matrix\matrix-demo:
#        bash <NEW>/stack/scripts/sync.sh --to <PROJECT> [--dry-run]     (e.g. --to /mnt/d/matrix/matrix-demo)
#
#   --dry-run   only show what would change
#
# Nothing is lost:
#   - an archive of the target folder is made before any change;
#   - .env values are not changed, only new variables are added (with default values);
#   - a file you changed yourself is not overwritten: the new version is placed next to it as <file>.new.
# Image version updates are separate: scripts/update.sh.
# Full guide: docs/stack/project-update.md
set -euo pipefail

STACK_SRC="$(cd "$(dirname "$0")/.." && pwd)"
DRY=false
TO=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=true ;;
    --to) TO="${2:-}"; shift ;;
    *) echo "Unknown option: $1 (see the top of the file)" >&2; exit 1 ;;
  esac
  shift
done

die() { echo "ERROR: $*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }
run() { if $DRY; then :; else "$@"; fi; }

if [ -n "$TO" ]; then
  # --- Mode 2: the whole project folder ---
  MODE=project
  [ -d "$TO" ] || die "folder $TO does not exist"
  SROOT="$(cd "$STACK_SRC/.." && pwd)"
  DROOT="$(cd "$TO" && pwd)"
  [ -f "$SROOT/stack/docker-compose.yml" ] || die "$SROOT does not look like the project folder (no stack/docker-compose.yml)"
  [ -d "$DROOT/stack" ] || [ -d "$DROOT/host" ] || die "$DROOT does not look like the project folder (no stack/ or host/). Name the folder that holds stack/, host/, docs/"
  ENV_FILE="$DROOT/stack/.env"
  EXAMPLE="$SROOT/stack/.env.example"
  VER_OLD_FILE="$DROOT/stack/VERSION"; VER_NEW_FILE="$SROOT/stack/VERSION"
  CHANGELOG="$SROOT/docs/changelog.md"
  # Files with your settings: not overwritten without a baseline copy (.upstream)
  USER_FILES_RE='^(host/windows/config\.ps1)$'
else
  # --- Mode 1: installation on the data disk ---
  MODE=disk
  [ "$(id -u)" = 0 ] || die "installation on the disk: run as root (Linux: sudo -i; WSL: wsl -d matrix -u root), then export DATA_ROOT=… and bash …/sync.sh. To update the project folder: --to <folder>"
  if [ -z "${DATA_ROOT:-}" ]; then
    # DATA_ROOT is not set (new session, sudo): look for a mounted disk with the stack installed.
    # Linux /mnt/matrix, Windows (WSL) /mnt/wsl/matrix. The disk marker is checked below.
    for c in /mnt/matrix /mnt/wsl/matrix; do
      if mountpoint -q "$c" && [ -f "$c/stack/.env" ]; then DATA_ROOT="$c"; break; fi
    done
    DATA_ROOT="${DATA_ROOT:-/mnt/matrix}"
    echo "DATA_ROOT is not set, using $DATA_ROOT" >&2
  fi
  SROOT="$STACK_SRC"
  DROOT="$DATA_ROOT/stack"
  mountpoint -q "$DATA_ROOT" || die "$DATA_ROOT is not a mount point: the disk is not mounted (in WSL first: export DATA_ROOT=/mnt/wsl/matrix; not via sudo). To update the project folder: --to <folder>"
  [ -f "$DROOT/.env" ] || die "$DROOT/.env not found: the project is not installed yet (first installation: init.sh)"
  [ -w "$DROOT/.env" ] || die "no access to $DROOT/.env: run with sudo"
  [ -f "$SROOT/docker-compose.yml" ] || die "$SROOT does not look like the project's stack/ folder"
  marker=$(sed -n 's/^DISK_MARKER=//p' "$DROOT/.env" | head -n1)
  { [ -n "$marker" ] && [ "$(cat "$DATA_ROOT/.disk-marker" 2>/dev/null)" = "$marker" ]; } \
    || die "the disk marker does not match $DROOT/.env: is the wrong disk mounted?"
  ENV_FILE="$DROOT/.env"
  EXAMPLE="$SROOT/.env.example"
  VER_OLD_FILE="$DROOT/VERSION"; VER_NEW_FILE="$SROOT/VERSION"
  CHANGELOG="$SROOT/../docs/changelog.md"
  USER_FILES_RE='^$'   # there are no user settings files inside stack/
fi

[ "$(cd "$DROOT" && pwd -P)" != "$(cd "$SROOT" && pwd -P)" ] || die "this is the same folder: run sync.sh from the NEW copy of the project"
crlf=$(grep -rlI $'\r' "$STACK_SRC" --include='*.sh' --include='*.php' --include='*.yml' --include='*.yaml' \
         --include='*.conf' --include='*.caddy' --include='Caddyfile' --include='.env.example' 2>/dev/null | head -n3 || true)
[ -z "$crlf" ] || die "the new copy has Windows line endings (CRLF), bash cannot run them: $crlf
  Git on Windows: git config --global core.autocrlf false, then git clone again (the project has .gitattributes)"

old_ver=$(cat "$VER_OLD_FILE" 2>/dev/null || echo "unversioned")
new_ver=$(cat "$VER_NEW_FILE" 2>/dev/null || echo "?")
$DRY && say "== DRY RUN: nothing is changed =="
say "Now: $old_ver  ->  new version: $new_ver"
say "From: $SROOT"
say "To:   $DROOT"

ts=$(date +%Y%m%d-%H%M%S)
BK=""

# --- 1. Archive --------------------------------------------------------------
if ! $DRY; then
  if [ "$MODE" = disk ]; then
    mkdir -p "$DATA_ROOT/dumps"
    BK="$DATA_ROOT/dumps/stack-$ts.tar.gz"
    tar -czf "$BK" -C "$DATA_ROOT" stack
    chmod 600 "$BK" 2>/dev/null || true
    ls -1t "$DATA_ROOT"/dumps/stack-*.tar.gz 2>/dev/null | tail -n +11 | xargs -r rm -f
  else
    BK="$(dirname "$DROOT")/$(basename "$DROOT")-backup-$ts.tar.gz"
    tar -czf "$BK" --exclude=./.git -C "$DROOT" .
  fi
  say "Archive before changes: $BK"
fi

# --- 2. Files ----------------------------------------------------------------
# Not copied: your secrets and service files
skip_rel() {
  case "$1" in
    .git/*|.upstream/*|*.new|.env|stack/.env|.migrations|stack/.migrations|*/.upstream/*|stack/tests/*.conf) return 0 ;;
  esac
  return 1
}
added=(); updated=(); kept=(); conflicts=(); removed=(); orphans=()
# cp preserving permissions; on Windows drives (/mnt/d) permissions are not kept — plain copy
copy_to() { run mkdir -p "$(dirname "$2")"; $DRY || cp --preserve=mode "$1" "$2" 2>/dev/null || cp "$1" "$2"; }

while IFS= read -r -d '' f; do
  rel=${f#"$SROOT"/}
  skip_rel "$rel" && continue
  d="$DROOT/$rel"; b="$DROOT/.upstream/$rel"
  if [ ! -e "$d" ]; then
    copy_to "$f" "$d"; added+=("$rel")
  elif cmp -s "$f" "$d"; then
    :                                                                 # already identical
  elif [ -f "$b" ]; then
    if cmp -s "$d" "$b"; then copy_to "$f" "$d"; updated+=("$rel")   # you did not change it: update
    elif cmp -s "$f" "$b"; then kept+=("$rel")                        # changed by you, unchanged in the new version
    else copy_to "$f" "$d.new"; conflicts+=("$rel"); fi               # changed by you and by the new version
  elif [[ $rel =~ $USER_FILES_RE ]]; then
    copy_to "$f" "$d.new"; conflicts+=("$rel")                        # no baseline copy: do not risk it
  else
    copy_to "$f" "$d"; updated+=("$rel")
  fi
done < <(find "$SROOT" -type f ! -path '*/.git/*' -print0 | sort -z)

# Files removed from the project: deleted only if you did not change them
if [ -d "$DROOT/.upstream" ]; then
  while IFS= read -r -d '' b; do
    rel=${b#"$DROOT/.upstream"/}
    [ -e "$SROOT/$rel" ] && continue
    d="$DROOT/$rel"
    [ -f "$d" ] || continue
    if cmp -s "$d" "$b"; then run rm -f "$d"; removed+=("$rel"); else orphans+=("$rel"); fi
  done < <(find "$DROOT/.upstream" -type f -print0 | sort -z)
fi

# New baseline copy (the next run uses it to detect your edits)
if ! $DRY; then
  rm -rf "$DROOT/.upstream"; mkdir -p "$DROOT/.upstream"
  tar -C "$SROOT" --exclude=./.git --exclude=./.env --exclude=./stack/.env --exclude=./.upstream --exclude=./stack/.upstream \
      --exclude=./.migrations --exclude=./stack/.migrations --exclude='*.new' -cf - . | tar -C "$DROOT/.upstream" -xf -
  chmod -R go-rwx "$DROOT/.upstream" 2>/dev/null || true
fi

# --- 3. .env -----------------------------------------------------------------
newkeys=""; unknown=()
if [ -f "$ENV_FILE" ]; then
  existing=$(sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$ENV_FILE" | tr '\n' ' ')
  envadd=$(awk -v keys="$existing" '
    BEGIN { n = split(keys, a, " "); for (i = 1; i <= n; i++) have[a[i]] = 1 }
    /^[[:space:]]*#/ { buf = buf $0 "\n"; next }
    /^[A-Za-z_][A-Za-z0-9_]*=/ {
      k = $0; sub(/=.*/, "", k)
      if (!(k in have)) { printf "%s%s\n", buf, $0; have[k] = 1 }
      buf = ""; next
    }
    { buf = "" }' "$EXAMPLE" | tr -d '\r')
  newkeys=$(printf '%s\n' "$envadd" | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*=.*\)/\1/p')
  if [ -n "$newkeys" ] && ! $DRY; then
    # if your .env has Windows line endings, the additions get them too
    if grep -q $'\r' "$ENV_FILE"; then
      printf '\n# === Added by sync.sh %s (version %s): check the values ===\n%s\n' "$ts" "$new_ver" "$envadd" | sed 's/$/\r/' >> "$ENV_FILE"
    else
      printf '\n# === Added by sync.sh %s (version %s): check the values ===\n%s\n' "$ts" "$new_ver" "$envadd" >> "$ENV_FILE"
    fi
    chmod 600 "$ENV_FILE" 2>/dev/null || true
  fi
  example_keys=" $(sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$EXAMPLE" | tr '\n' ' ') "
  for k in $existing; do case "$example_keys" in *" $k "*) ;; *) unknown+=("$k") ;; esac; done
fi

# --- 4. Migrations (disk installation only) ----------------------------------
todo=()
if [ "$MODE" = disk ]; then
  APPLIED="$DROOT/.migrations"
  for m in "$SROOT"/migrations/*.sh; do
    [ -e "$m" ] || continue
    n=$(basename "$m")
    grep -qxF "$n" "$APPLIED" 2>/dev/null || todo+=("$n")
  done
  if ! $DRY; then
    for n in "${todo[@]}"; do
      say "Migration $n …"
      DATA_ROOT="$DATA_ROOT" bash "$DROOT/migrations/$n" \
        || die "migration $n failed. Fix the cause and run sync.sh again (completed steps are not repeated). Rollback: archive $BK"
      printf '%s\n' "$n" >> "$APPLIED"
    done
  fi
fi

# --- Summary -----------------------------------------------------------------
list() { local t="$1"; shift; [ $# -gt 0 ] || return 0; say ""; say "$t:"; printf '  %s\n' "$@"; }
say ""
say "================ Summary ================"
list "New files" "${added[@]}"
list "Updated files" "${updated[@]}"
list "Removed from the project (you did not change them, deleted)" "${removed[@]}"
list "Your edits kept (the file did not change in the new version)" "${kept[@]}"
if [ ${#conflicts[@]} -gt 0 ]; then
  say ""; say "WARNING: the file differs from the new version and may contain your edits. Yours is kept, the new version is next to it (.new)."
  say "Compare, carry over what you need (or replace the file with .new), then delete .new:"
  for c in "${conflicts[@]}"; do say "  diff -u \"$DROOT/$c\" \"$DROOT/$c.new\""; done
fi
list "Removed from the project, but you changed them (kept; delete them yourself if not needed)" "${orphans[@]}"
if [ -n "$newkeys" ]; then
  say ""; say "New settings in $ENV_FILE (appended with default values; fill in empty ones if needed):"
  printf '%s\n' "$newkeys" | sed 's/^/  /'
fi
[ ${#unknown[@]} -eq 0 ] || { say ""; say ".env has variables that are not in the new version (left alone; outdated or yours):"; printf '  %s\n' "${unknown[@]}"; }
[ "$MODE" = disk ] && list "Migrations$($DRY && echo ' (will run)')" "${todo[@]}"
if [ -z "${added[*]}${updated[*]}${removed[*]}${conflicts[*]}${newkeys}${todo[*]}" ]; then say ""; say "No changes."; fi

if [ -f "$CHANGELOG" ] && [ "$old_ver" != "$new_ver" ]; then
  say ""; say "================ What's new ================"
  awk -v old="$old_ver" '/^## / { if ($2 == old) exit; p = 1 } p' "$CHANGELOG"
fi

if ! $DRY; then
  say ""
  if [ "$MODE" = disk ] && [ -n "${MATRIX_SYNC_CALLER:-}" ]; then
    # called on stack start (start.ps1 / host/linux/project-sync.sh): containers and post-install.sh come right after
    say "Next: $MATRIX_SYNC_CALLER starts the containers with the new version and runs (or offers) post-install.sh."
    say "Do the \"What to do\" items above, if any (e.g. files on the VPS)."
  elif [ "$MODE" = disk ]; then
    say "Next (apply the changes):"
    say "  Windows: PowerShell (admin) .\\stop.ps1, .\\start.ps1, then [Home]: bash $DROOT/scripts/post-install.sh"
    say "  Linux:   systemctl restart matrix-stack && bash $DROOT/scripts/post-install.sh"
    say "  Check: check.sh"
  else
    say "Project folder updated. If the stack is installed on the data disk, update it too (from this folder):"
    say "  [Home], root: export DATA_ROOT=/mnt/wsl/matrix   (Linux: /mnt/matrix)"
    say "              bash $DROOT/stack/scripts/sync.sh"
  fi
fi
