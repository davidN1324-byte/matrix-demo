#!/usr/bin/env bash
# Full removal of the matrix stack AT HOME (Windows/WSL and Linux). Removes ONLY what belongs to matrix:
#   - containers, networks and volumes of the Docker project matrix (label com.docker.compose.project=matrix);
#   - stack images (own matrix-* and images of matrix services, if nothing else uses them);
#   - ALL content of the matrix partition (/mnt/wsl/matrix or /mnt/matrix), except lost+found:
#     databases, chats, files, keys, .env, stack/. The partition itself (and its label) stays;
#   - with --with-backup: the content of the matrix-backup partition (restic snapshots);
#   - Linux: matrix-stack.service, /etc/matrix-stack.conf, /mnt/matrix* lines in /etc/fstab (copy: fstab.matrix-*.bak).
# Other projects on the same PC (e.g. a Nextcloud stack) are not touched: everything is found by matrix labels and names.
#
# [Home], root (inside mx; Windows: in wsl -d selfhosted). Take the script from the project folder, not from the disk:
#   bash <PROJECT>/host/uninstall-home.sh                 — show what would be removed (changes nothing)
#   bash <PROJECT>/host/uninstall-home.sh --yes           — remove (asks for confirmation with the word DELETE)
#   bash <PROJECT>/host/uninstall-home.sh --yes --with-backup
# Then Windows: PowerShell (admin) .\stop.ps1 (detaches the disk), the selfhosted distro is shared — keep it.
# VPS: vps/matrix-vps-uninstall.sh. Details: docs/ops/uninstall.md
set -euo pipefail

main() {
  local DO="" BACKUP=""
  for a in "$@"; do
    case "$a" in
      --yes) DO=1 ;;
      --with-backup) BACKUP=1 ;;
      *) sed -n '2,17p' "$0"; exit 2 ;;
    esac
  done
  [ "$(id -u)" = 0 ] || die "run as root: inside mx (Windows: in wsl -d selfhosted)"

  local WSL=""; grep -qi microsoft /proc/version 2>/dev/null && WSL=1
  local DATA BK
  if [ -n "$WSL" ]; then DATA=/mnt/wsl/matrix; BK=/mnt/wsl/matrix-backup; else DATA=/mnt/matrix; BK=/mnt/matrix-backup; fi

  echo "Mode: ${DO:+REMOVAL}${DO:-dry run (nothing is changed; to remove: --yes)}"
  echo

  # --- What is removed ---
  local have_docker=""; command -v docker >/dev/null && docker info >/dev/null 2>&1 && have_docker=1
  local cids="" nets="" vols="" imgs=""
  if [ -n "$have_docker" ]; then
    cids="$(docker ps -aq --filter label=com.docker.compose.project=matrix)"
    nets="$(docker network ls -q --filter label=com.docker.compose.project=matrix)"
    vols="$(docker volume ls -q --filter label=com.docker.compose.project=matrix)"
    # The stack's own images and service images used only by matrix.
    # Shared ones (postgres, alpine, caddy, curl) are left alone: other projects may use them.
    imgs="$(docker images --format '{{.Repository}}:{{.Tag}}' | grep -E \
      '^(matrix-(render|caddy|wireguard|backup|invite-bot|admin-bot|element-web|mas)|matrixdotorg/synapse|ghcr\.io/element-hq/(matrix-authentication-service|lk-jwt-service)|vectorim/element-web|etkecc/synapse-admin|ghcr\.io/goauthentik/server):' || true)"
  fi
  echo "== Docker"
  if [ -z "$have_docker" ]; then
    echo "  Docker is not available — skipping (Windows: Docker Desktop integration with the matrix distro)"
  else
    echo "  containers: $(count "$cids")  $(names_of "$cids")"
    echo "  networks:   $(count "$nets")"
    echo "  volumes:    $(count "$vols")  (these are only volume definitions; the data is on the partition, below)"
    echo "  images:     $(count "$imgs")"; [ -z "$imgs" ] || echo "$imgs" | sed 's/^/              /'
  fi

  echo "== matrix partition: $DATA"
  local data_ok=""
  if check_part "$DATA" matrix; then
    data_ok=1
    echo "  ALL content will be removed ($(du -sh "$DATA" 2>/dev/null | cut -f1)), except lost+found:"
    find "$DATA" -mindepth 1 -maxdepth 1 ! -name lost+found -printf '    %f\n' | sort
  fi

  echo "== matrix-backup partition: $BK"
  local bk_ok=""
  if [ -z "$BACKUP" ]; then
    echo "  left alone (to remove the snapshots too: --with-backup)"
  elif check_part "$BK" matrix-backup; then
    bk_ok=1
    echo "  ALL content will be removed ($(du -sh "$BK" 2>/dev/null | cut -f1)), except lost+found"
  fi

  if [ -z "$WSL" ]; then
    echo "== Linux: autostart and fstab"
    [ -e /etc/systemd/system/matrix-stack.service ] && echo "  /etc/systemd/system/matrix-stack.service"
    [ -e /etc/matrix-stack.conf ] && echo "  /etc/matrix-stack.conf"
    grep -nE '[[:space:]]/mnt/matrix(-backup)?[[:space:]]' /etc/fstab | sed 's/^/  fstab: /' || true
  fi

  if [ -z "$DO" ]; then
    echo; echo "Dry run: nothing removed. To remove: bash $0 --yes${BACKUP:+ --with-backup}"
    exit 0
  fi

  echo
  echo "WARNING: chats, files, accounts and server keys will be deleted WITHOUT any way to restore them"
  [ -n "$bk_ok" ] && echo "         together with the backup on matrix-backup."
  local a; read -rp "Type DELETE to continue: " a
  [ "$a" = DELETE ] || { echo "Cancelled."; exit 1; }

  # --- Removal ---
  if [ -n "$have_docker" ]; then
    echo "== Docker"
    if [ -n "$cids" ]; then docker rm -f $cids >/dev/null && echo "  containers removed"; fi
    if [ -n "$nets" ]; then docker network rm $nets >/dev/null && echo "  networks removed"; fi
    if [ -n "$vols" ]; then docker volume rm $vols >/dev/null && echo "  volumes removed"; fi
    local i
    for i in $imgs; do docker rmi "$i" >/dev/null 2>&1 && echo "  image $i removed" || echo "  image $i kept (in use)"; done
    docker builder prune -f --filter label=com.docker.compose.project=matrix >/dev/null 2>&1 || true
  fi
  if [ -z "$WSL" ]; then
    echo "== Linux: autostart"
    systemctl disable --now matrix-stack.service 2>/dev/null || true
    rm -f /etc/systemd/system/matrix-stack.service /etc/matrix-stack.conf
    systemctl daemon-reload
  fi
  if [ -n "$data_ok" ]; then
    echo "== matrix partition"
    find "$DATA" -mindepth 1 -maxdepth 1 ! -name lost+found -exec rm -rf {} +
    echo "  cleared: $DATA"
  fi
  if [ -n "$bk_ok" ]; then
    echo "== matrix-backup partition"
    find "$BK" -mindepth 1 -maxdepth 1 ! -name lost+found -exec rm -rf {} +
    echo "  cleared: $BK"
  fi
  if [ -z "$WSL" ] && grep -qE '[[:space:]]/mnt/matrix(-backup)?[[:space:]]' /etc/fstab; then
    local bak; bak="/etc/fstab.matrix-$(date +%F-%H%M%S).bak"
    cp /etc/fstab "$bak"
    sed -i -E '\#[[:space:]]/mnt/matrix(-backup)?[[:space:]]#d' /etc/fstab
    systemctl daemon-reload
    echo "  /etc/fstab: matrix lines removed (copy: $bak). Partitions stay mounted until a reboot or umount."
  fi

  echo
  echo "Done. Home is clean."
  if [ -n "$WSL" ]; then
    echo "Next in PowerShell (admin), folder <PROJECT>\\host\\windows:"
    echo "  .\\stop.ps1                       — detach the disk, remove %ProgramData%\\matrix-run"
    echo "  the selfhosted distro is shared with other projects — keep it; remove the mx function from ~/.bashrc"
  fi
  echo "VPS: bash ~/matrix-vps/matrix-vps-uninstall.sh (docs/ops/uninstall.md)"
}

die() { echo "ERROR: $*" >&2; exit 1; }
count() { [ -z "$1" ] && echo 0 || echo "$1" | wc -l; }
names_of() { [ -z "$1" ] || docker inspect -f '{{.Name}}' $1 2>/dev/null | tr -d / | tr '\n' ' '; }

# A partition may be wiped if: it is a mount point, the label matches (if visible), it is not another stack's partition
check_part() { # path label
  local p="$1" label="$2" dev l
  if ! mountpoint -q "$p"; then echo "  not mounted — skipping (Windows: .\\start.ps1 -MountOnly)"; return 1; fi
  dev="$(findmnt -no SOURCE "$p")"
  l="$(blkid -s LABEL -o value "$dev" 2>/dev/null || true)"
  if [ -n "$l" ] && [ "$l" != "$label" ]; then echo "  REFUSED: the partition label is '$l', expected '$label' — not touching it"; return 1; fi
  local n
  for n in /mnt/wsl/nextcloud /mnt/wsl/nextcloud-backup /mnt/nextcloud /mnt/nextcloud-backup; do
    if mountpoint -q "$n" && [ "$(findmnt -no SOURCE "$n")" = "$dev" ]; then
      echo "  REFUSED: $dev is another stack's partition ($n) — not touching it"; return 1
    fi
  done
  if [ -e "$p/nextcloud" ] || [ -e "$p/stack/nextcloud" ]; then echo "  REFUSED: looks like another stack's partition (Nextcloud) — not touching it"; return 1; fi
  return 0
}

main "$@"
