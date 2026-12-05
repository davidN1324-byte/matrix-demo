#!/usr/bin/env bash
# Removes the matrix stack's parts from the VPS — exactly what matrix-vps-install.sh added:
#   - tunnel wg1 (wg-quick@wg1, /etc/wireguard/wg1.conf, keys matrix-vps.*); other WireGuard interfaces are not touched
#   - nginx stream routes: /etc/nginx/stream-sni.d/matrix.conf (then nginx -t and reload; on error the file comes back)
#   - the nginx stream set up by this project (/etc/nginx/matrix-stream.conf and its include line in nginx.conf) —
#     only if no other routes remain in /etc/nginx/stream-sni.d (other services may still use it)
#   - LiveKit: service, /etc/livekit, /opt/livekit, user livekit
#   - ufw rules ONLY with the comment "matrix …"
#   - matrix-keys, matrix-check, /etc/matrix-vps.conf, /etc/sysctl.d/60-matrix-livekit.conf
# Installed packages (nginx, wireguard-tools, ufw) and all other files stay.
#
# [VPS]: sudo bash ~/matrix-vps/matrix-vps-uninstall.sh          — show what would be removed (changes nothing)
#        sudo bash ~/matrix-vps/matrix-vps-uninstall.sh --yes    — remove
# Details: docs/ops/uninstall.md
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
DO=""; case "${1:-}" in --yes) DO=1 ;; "") ;; *) sed -n '2,15p' "$0"; exit 2 ;; esac
[ "$(id -u)" = 0 ] || die "run with sudo"
say() { echo "  $*"; }

STREAM_CONF=/etc/nginx/matrix-stream.conf
STREAM_MARK="include $STREAM_CONF;  # added by matrix-vps-install.sh"
SNI_DIR=/etc/nginx/stream-sni.d

echo "Mode: ${DO:+REMOVAL}${DO:-dry run (nothing is changed; to remove: --yes)}"

# matrix files and folders (with the .new variants install left when files differed)
FILES=(
  "$SNI_DIR/matrix.conf" "$SNI_DIR/matrix.conf.new"
  /etc/wireguard/wg1.conf /etc/wireguard/matrix-vps.key /etc/wireguard/matrix-vps.pub
  /etc/systemd/system/livekit.service /etc/systemd/system/livekit.service.new
  /etc/livekit /opt/livekit
  /usr/local/sbin/matrix-keys /usr/local/sbin/matrix-keys.new
  /usr/local/sbin/matrix-check /usr/local/sbin/matrix-check.new
  /etc/matrix-vps.conf /etc/matrix-vps.conf.new
  /etc/sysctl.d/60-matrix-livekit.conf /etc/sysctl.d/60-matrix-livekit.conf.new
)
shopt -s nullglob
FILES+=("$SNI_DIR"/matrix.conf.bak-* /usr/local/sbin/matrix-keys.bak-* /usr/local/sbin/matrix-check.bak-*)
others=()
for f in "$SNI_DIR"/*.conf; do [ "$(basename "$f")" = matrix.conf ] || others+=("$f"); done
shopt -u nullglob

echo "== Found"
found=()
for f in "${FILES[@]}"; do [ -e "$f" ] && { found+=("$f"); say "$f"; }; done
[ ${#found[@]} -gt 0 ] || say "(no matrix files)"
stream=""
if grep -qsF "$STREAM_MARK" /etc/nginx/nginx.conf; then
  if [ ${#others[@]} -eq 0 ]; then stream=1; say "nginx stream of this project: $STREAM_CONF and its include line in nginx.conf"
  else say "nginx stream of this project is kept: other routes use it (${others[*]})"; fi
fi
for u in livekit wg-quick@wg1; do systemctl is-enabled --quiet "$u" 2>/dev/null && say "service: $u"; done
id livekit >/dev/null 2>&1 && say "user: livekit"
# Numbers of ufw rules with the matrix comment (in reverse order: numbers shift on deletion)
mapfile -t rules < <(ufw status numbered 2>/dev/null | grep -E '# matrix( |$)' | sed -n 's/^\[ *\([0-9]*\)\].*/\1/p' | sort -rn)
ufw status numbered 2>/dev/null | grep -E '# matrix( |$)' | sed 's/^/  ufw: /' || true

if [ -z "$DO" ]; then
  echo; echo "Dry run: nothing removed. To remove: sudo bash $0 --yes"; exit 0
fi
read -rp "Remove everything listed? Type DELETE: " a; [ "$a" = DELETE ] || { echo "Cancelled."; exit 1; }

echo "== Services"
systemctl disable --now livekit 2>/dev/null || true
systemctl disable --now wg-quick@wg1 2>/dev/null || true
ip link show wg1 >/dev/null 2>&1 && ip link del wg1 || true

echo "== nginx"
if [ -e "$SNI_DIR/matrix.conf" ] || [ -n "$stream" ]; then
  bak="$(mktemp -d)"
  cp -p /etc/nginx/nginx.conf "$bak/"; [ -e "$SNI_DIR/matrix.conf" ] && cp -p "$SNI_DIR/matrix.conf" "$bak/"
  rm -f "$SNI_DIR/matrix.conf"
  if [ -n "$stream" ]; then
    grep -vxF "$STREAM_MARK" /etc/nginx/nginx.conf > "$bak/nginx.conf.new" && cat "$bak/nginx.conf.new" > /etc/nginx/nginx.conf
    rm -f "$STREAM_CONF"; rmdir "$SNI_DIR" 2>/dev/null || true
  fi
  if nginx -t 2>/dev/null; then
    systemctl reload nginx; say "matrix routes removed${stream:+, nginx stream removed}, nginx reloaded"
  else
    cp -p "$bak/nginx.conf" /etc/nginx/nginx.conf; mkdir -p "$SNI_DIR"
    [ -e "$bak/matrix.conf" ] && cp -p "$bak/matrix.conf" "$SNI_DIR/matrix.conf"
    [ -z "$stream" ] || cp -p "$(dirname "$0")/nginx-stream.conf" "$STREAM_CONF" 2>/dev/null || true
    die "nginx -t fails without the matrix files — they were restored, nginx was not reloaded. Check: nginx -t"
  fi
  rm -rf "$bak"
fi

echo "== ufw"
for n in "${rules[@]}"; do ufw --force delete "$n" >/dev/null && say "rule $n deleted"; done

echo "== Files"
for f in "${found[@]}"; do rm -rf "$f" && say "removed $f"; done
systemctl daemon-reload
id livekit >/dev/null 2>&1 && userdel livekit && say "user livekit removed"

echo
echo "Done. No matrix parts are left on the VPS."
echo "Hosting panel firewall (443/tcp, 51821/udp, 7881/tcp, 7882/udp, 3478/udp) and Cloudflare DNS records — by hand (docs/ops/uninstall.md)."
