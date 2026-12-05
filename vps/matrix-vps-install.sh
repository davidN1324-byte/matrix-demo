#!/usr/bin/env bash
# Installs the matrix stack's parts on the VPS (Debian/Ubuntu). ONLY ADDS: existing files are never overwritten.
#   - packages if missing: nginx + stream module, wireguard-tools, ufw, curl
#   - tunnel wg1 (own key, 10.9.0.0/24, UDP 51821); other WireGuard interfaces are not touched
#   - nginx stream on :443 with routing by name (SNI):
#       * the VPS has no SNI router yet -> /etc/nginx/matrix-stream.conf + /etc/nginx/stream-sni.d/ (standalone)
#       * another project already routes :443 through /etc/nginx/stream-sni.d -> only our routes are added (shared)
#     routes of this project: /etc/nginx/stream-sni.d/matrix.conf
#   - LiveKit (binary + systemd), /etc/livekit/livekit.yaml
#   - ufw rules, commands matrix-keys and matrix-check
# If a file already exists and differs, <file>.new is placed next to it and the original stays (compare: diff).
#
# [PC -> VPS]: scp -r vps <USER>@<VPS_IP>:~/matrix-vps
# [VPS]:       sudo bash ~/matrix-vps/matrix-vps-install.sh <DOMAIN> [--dry-run]
# Full guide: docs/public/vps.md
set -euo pipefail

LIVEKIT_VERSION=1.13.11
LIVEKIT_SHA256=1e9ee90ca301e1842b2887fc77cb122759756a9c8aeb4334ee91de3325ec43fb   # livekit_${VER}_linux_amd64.tar.gz

HERE="$(cd "$(dirname "$0")" && pwd)"
die() { echo "ERROR: $*" >&2; exit 1; }
DOMAIN="${1:-}"; DRY=""; [ "${2:-}" = --dry-run ] && DRY=1
[[ "$DOMAIN" =~ ^[a-z0-9.-]+\.[a-z]+$ ]] || die "name the domain: sudo bash $0 example.com [--dry-run]"
[ "$(id -u)" = 0 ] || die "run with sudo"
[ "$(uname -m)" = x86_64 ] || die "only amd64 is supported"

say() { echo "  $*"; }
do_() { if [ -n "$DRY" ]; then say "[dry-run] $*"; else "$@"; fi; }
TS="$(date +%F-%H%M%S)"

# Place a file: missing — install; identical — skip; different — <file>.new (the original is not touched)
place() { # source destination mode [owner]
  local src="$1" dst="$2" mode="$3" own="${4:-root:root}"
  if [ ! -e "$dst" ]; then
    say "new file: $dst"
    [ -n "$DRY" ] || install -D -m "$mode" -o "${own%%:*}" -g "${own##*:}" "$src" "$dst"
  elif cmp -s "$src" "$dst"; then
    say "unchanged: $dst"
  else
    say "DIFFERS: $dst — original kept, new version: $dst.new (diff $dst $dst.new)"
    [ -n "$DRY" ] || install -m "$mode" -o "${own%%:*}" -g "${own##*:}" "$src" "$dst.new"
  fi
}
# The project's own commands (matrix-keys, matrix-check): the new version goes in at once, the old one — <file>.bak-<date>
place_own() { # source destination mode
  local src="$1" dst="$2" mode="$3"
  if [ -e "$dst" ] && ! cmp -s "$src" "$dst"; then
    say "update: $dst (old version: $dst.bak-$TS)"
    [ -n "$DRY" ] || { cp -p "$dst" "$dst.bak-$TS"; install -m "$mode" -o root -g root "$src" "$dst"; rm -f "$dst.new"; }
  else
    place "$src" "$dst" "$mode"
  fi
}
render() { sed -e "s/<DOMAIN>/$DOMAIN/g" -e "s/<VPS_PUBLIC_IP>/$VPS_IP/g" "$1"; }

STREAM_CONF=/etc/nginx/matrix-stream.conf
STREAM_MARK="include $STREAM_CONF;  # added by matrix-vps-install.sh"
SNI_DIR=/etc/nginx/stream-sni.d

echo "== Checks"
VPS_IP="$(ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')"
[ -n "$VPS_IP" ] || die "could not determine the VPS IPv4"
say "VPS IPv4: $VPS_IP, domain: $DOMAIN${DRY:+ (dry run — nothing is changed)}"
ip -4 addr show | grep -q '10\.9\.0\.' && ! ip link show wg1 >/dev/null 2>&1 && die "subnet 10.9.0.0/24 is already used by another interface"

# Who routes :443 by SNI: we (an earlier run), another project (shared) or nobody yet (standalone setup)
if grep -qsF "$STREAM_MARK" /etc/nginx/nginx.conf; then NGX=own
elif [ -d "$SNI_DIR" ] && grep -rqs --exclude-dir=stream-sni.d 'stream-sni.d' /etc/nginx/; then NGX=shared
else NGX=new; fi
case "$NGX" in
  own)    say "nginx stream: set up by this project earlier ($STREAM_CONF)" ;;
  shared) say "nginx stream: provided by another project ($SNI_DIR) — only the matrix routes are added" ;;
  new)    say "nginx stream: none yet — will be set up ($STREAM_CONF)"
          busy="$(ss -ltnpH 'sport = :443' 2>/dev/null || true)"
          [ -z "$busy" ] || die "port 443 is already in use and is not an SNI router this script knows:
$busy
Free port 443, or route it through nginx stream with the folder $SNI_DIR (docs/public/vps.md)" ;;
esac

echo "== Packages"
need=()
command -v wg >/dev/null || need+=(wireguard-tools)
command -v ufw >/dev/null || need+=(ufw)
command -v curl >/dev/null || need+=(curl)
if [ "$NGX" = new ]; then
  command -v nginx >/dev/null || need+=(nginx)
  # Debian/Ubuntu: the stream module is a separate package (nginx is built with --with-stream=dynamic)
  ls /etc/nginx/modules-enabled/*stream* >/dev/null 2>&1 || need+=(libnginx-mod-stream)
fi
if [ ${#need[@]} -eq 0 ]; then say "all present"
else
  command -v apt-get >/dev/null || die "missing: ${need[*]} — install them (this script supports apt-based systems)"
  say "installing: ${need[*]}"
  do_ apt-get update -q
  do_ env DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${need[@]}"
fi

echo "== WireGuard wg1"
if [ -e /etc/wireguard/wg1.conf ]; then
  say "unchanged: /etc/wireguard/wg1.conf already exists"
else
  if [ ! -s /etc/wireguard/matrix-vps.key ]; then
    say "new key: /etc/wireguard/matrix-vps.key"
    [ -n "$DRY" ] || (umask 077; mkdir -p /etc/wireguard; wg genkey > /etc/wireguard/matrix-vps.key; wg pubkey < /etc/wireguard/matrix-vps.key > /etc/wireguard/matrix-vps.pub)
  fi
  say "new file: /etc/wireguard/wg1.conf"
  if [ -z "$DRY" ]; then
    (umask 077; sed "s|<VPS_PRIVATE_KEY>|$(cat /etc/wireguard/matrix-vps.key)|" "$HERE/wg1.conf.example" > /etc/wireguard/wg1.conf)
  fi
fi
do_ systemctl enable --now wg-quick@wg1

echo "== nginx: routing by SNI on :443"
if [ "$NGX" = new ]; then
  do_ mkdir -p "$SNI_DIR"
  place "$HERE/nginx-stream.conf" "$STREAM_CONF" 644
  # stream { } must be at the top level of nginx.conf: one include line is appended (nginx.conf is backed up first)
  say "update: /etc/nginx/nginx.conf — appending: $STREAM_MARK (old version: nginx.conf.bak-$TS)"
  if [ -z "$DRY" ]; then
    cp -p /etc/nginx/nginx.conf "/etc/nginx/nginx.conf.bak-$TS"
    printf '\n%s\n' "$STREAM_MARK" >> /etc/nginx/nginx.conf
  fi
fi
tmp="$(mktemp)"; render "$HERE/nginx-sni-matrix.conf" > "$tmp"
for n in "$DOMAIN" "matrix.$DOMAIN" "auth.$DOMAIN" "chat.$DOMAIN" "rtc.$DOMAIN" "id.$DOMAIN"; do
  other="$(grep -ls "^[[:space:]]*$n[[:space:]]" "$SNI_DIR"/*.conf 2>/dev/null | grep -v '/matrix.conf$' || true)"
  [ -z "$other" ] || die "the name $n already exists in $other — check by hand, nothing changed"
done
# matrix.conf belongs to this project: a new version goes in at once, the old one is kept as a copy.
# If nginx -t fails, the old one comes back and nginx is not reloaded.
f="$SNI_DIR/matrix.conf"
if [ -e "$f" ] && ! cmp -s "$tmp" "$f"; then
  say "update: $f (old version: $f.bak-$TS)"
  if [ -z "$DRY" ]; then
    cp -p "$f" "$f.bak-$TS"; install -m 644 "$tmp" "$f"; rm -f "$f.new"
    nginx -t || { cp -p "$f.bak-$TS" "$f"; die "nginx -t failed with the new matrix.conf — the old version is back"; }
  fi
else
  place "$tmp" "$f" 644
fi
rm -f "$tmp"
if [ -z "$DRY" ]; then
  if ! nginx -t; then
    if [ "$NGX" = new ]; then
      cp -p "/etc/nginx/nginx.conf.bak-$TS" /etc/nginx/nginx.conf
      die "nginx -t failed — nginx.conf restored from nginx.conf.bak-$TS (is the stream module installed? libnginx-mod-stream)"
    fi
    die "nginx -t failed — see the output above"
  fi
  systemctl enable --now nginx >/dev/null 2>&1 || true
  systemctl reload nginx
else say "[dry-run] nginx -t && systemctl reload nginx"; fi

echo "== LiveKit $LIVEKIT_VERSION"
id livekit >/dev/null 2>&1 || do_ useradd --system --home /nonexistent --shell /usr/sbin/nologin livekit
bin="/opt/livekit/livekit-server-$LIVEKIT_VERSION"
if [ -x "$bin" ]; then
  say "unchanged: $bin"
else
  say "download and sha256 check: livekit_${LIVEKIT_VERSION}_linux_amd64.tar.gz"
  if [ -z "$DRY" ]; then
    d="$(mktemp -d)"
    curl -fsSL -o "$d/lk.tgz" "https://github.com/livekit/livekit/releases/download/v$LIVEKIT_VERSION/livekit_${LIVEKIT_VERSION}_linux_amd64.tar.gz"
    echo "$LIVEKIT_SHA256  $d/lk.tgz" | sha256sum -c --quiet - || die "sha256 mismatch — not installed"
    tar -xzf "$d/lk.tgz" -C "$d" livekit-server
    install -D -m 755 "$d/livekit-server" "$bin"
    rm -rf "$d"
  fi
fi
do_ ln -sfn "$bin" /opt/livekit/livekit-server
tmp="$(mktemp)"; render "$HERE/livekit.yaml.example" > "$tmp"
if [ -e /etc/livekit/livekit.yaml ]; then
  say "unchanged: /etc/livekit/livekit.yaml already exists (keys: matrix-keys livekit)"
else
  place "$tmp" /etc/livekit/livekit.yaml 640 root:livekit
fi
rm -f "$tmp"
place "$HERE/livekit.service" /etc/systemd/system/livekit.service 644
do_ systemctl daemon-reload
do_ systemctl enable livekit
if grep -q '<LIVEKIT_API_KEY>' /etc/livekit/livekit.yaml 2>/dev/null || [ -n "$DRY" ]; then
  say "LiveKit is not started yet: it needs a key and a secret — sudo matrix-keys livekit <key> <secret>"
else
  do_ systemctl restart livekit
fi

echo "== UDP buffer for LiveKit (net.core.rmem_max >= 5 MB — fewer lost packets in calls)"
if [ "$(sysctl -n net.core.rmem_max)" -ge 5000000 ]; then
  say "unchanged: net.core.rmem_max = $(sysctl -n net.core.rmem_max)"
else
  tmp="$(mktemp)"; printf '# matrix stack: UDP buffer for LiveKit (set by matrix-vps-install.sh)\nnet.core.rmem_max = 5000000\n' > "$tmp"
  place "$tmp" /etc/sysctl.d/60-matrix-livekit.conf 644
  rm -f "$tmp"
  do_ sysctl -q -p /etc/sysctl.d/60-matrix-livekit.conf
fi

echo "== ufw (rules are only added)"
# 443 belongs to whoever runs the SNI router: we add it only for our own nginx stream
[ "$NGX" = shared ] || do_ ufw allow 443/tcp comment 'matrix https'
do_ ufw allow 51821/udp comment 'matrix wg1'
do_ ufw allow 7881/tcp comment 'matrix livekit tcp'
do_ ufw allow 7882/udp comment 'matrix livekit udp'
do_ ufw allow 3478/udp comment 'matrix turn udp'
for p in 7880; do
  do_ ufw allow in on wg1 from 10.9.0.2 to any port "$p" proto tcp comment "matrix home -> $p"
done
if ! ufw status 2>/dev/null | grep -q '^Status: active'; then
  say "NOTE: ufw is inactive, so the rules have no effect yet. Make sure SSH is allowed first"
  say "      (sudo ufw allow OpenSSH), then: sudo ufw enable"
fi

echo "== Commands and checks"
place_own "$HERE/keys.sh" /usr/local/sbin/matrix-keys 755
place_own "$HERE/check.sh" /usr/local/sbin/matrix-check 755
if [ -z "$DRY" ]; then
  echo "DOMAIN=$DOMAIN" > /etc/matrix-vps.conf.tmp
  place /etc/matrix-vps.conf.tmp /etc/matrix-vps.conf 644
  rm -f /etc/matrix-vps.conf.tmp
fi

echo
echo "Done${DRY:+ (dry run)}. Next:"
echo "  1. Hosting panel firewall (if any): allow 443/tcp, 51821/udp, 7881/tcp, 7882/udp, 3478/udp"
echo "  2. VPS public key for home (WG_VPS_PUBLIC_KEY): sudo matrix-keys show"
echo "  3. Home key: sudo matrix-keys home-peer <key>   (at home: keys.sh wireguard)"
echo "  4. LiveKit: sudo matrix-keys livekit <key> <secret>   (at home: keys.sh vps)"
echo "  5. Check: sudo matrix-check"
