#!/usr/bin/env bash
# /usr/local/sbin/matrix-keys — keys of the matrix stack on the VPS (sudo). docs/ops/keys.md
#   matrix-keys show                      VPS public key for wg1 (at home: keys.sh set WG_VPS_PUBLIC_KEY) and status
#   matrix-keys home-peer <key>           home key for wg1 (at home: keys.sh wireguard) — replaces the previous [Peer]
#   matrix-keys livekit <key> <secret>    LiveKit key and secret (at home: keys.sh vps), restarts LiveKit
#   matrix-keys wireguard                 NEW VPS key for wg1 (the old one stops working at home)
set -euo pipefail
die() { echo "ERROR: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run with sudo"
CONF=/etc/wireguard/wg1.conf
LK=/etc/livekit/livekit.yaml
valid_wg_key() { [[ "$1" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw480]=$ ]]; }

case "${1:-show}" in
show)
  [ -s /etc/wireguard/matrix-vps.pub ] || die "no /etc/wireguard/matrix-vps.pub: run matrix-vps-install.sh"
  echo "VPS public key (wg1):    $(cat /etc/wireguard/matrix-vps.pub)"
  echo "WG_ENDPOINT for home:    $(ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p'):51821"
  if grep -q '^\[Peer\]' "$CONF" 2>/dev/null; then echo "Home key:                $(awk -F' *= *' '$1=="PublicKey"{print $2}' "$CONF")"
  else echo "Home key:                not set (matrix-keys home-peer <key>)"; fi
  grep -q '<LIVEKIT_API_KEY>' "$LK" 2>/dev/null && echo "LiveKit:                 keys not set (matrix-keys livekit …)" \
    || echo "LiveKit:                 key $(awk '/^keys:/{getline; sub(/:.*/,""); gsub(/ /,""); print}' "$LK" 2>/dev/null)"
  ;;
home-peer)
  k="${2:-}"; valid_wg_key "$k" || die "this is not a WireGuard key (44 base64 characters)"
  cp -a "$CONF" "$CONF.bak-$(date +%F-%H%M%S)"
  tmp="$(mktemp /etc/wireguard/.wg1.XXXXXX)"
  awk '/^\[Peer\]/{skip=1} /^\[Interface\]/{skip=0} !skip' "$CONF" | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}' > "$tmp"
  printf '\n[Peer]\n# Home: wireguard container of the matrix stack\nPublicKey  = %s\nAllowedIPs = 10.9.0.2/32\n' "$k" >> "$tmp"
  chmod 600 "$tmp"; mv "$tmp" "$CONF"
  wg syncconf wg1 <(wg-quick strip wg1)
  echo "Home key written, wg1 updated without a restart. Check in a minute: sudo wg show wg1"
  ;;
livekit)
  key="${2:-}"; sec="${3:-}"
  [[ "$key" =~ ^[A-Za-z0-9_-]{3,64}$ ]] && [[ "$sec" =~ ^[A-Za-z0-9_-]{32,128}$ ]] || die "matrix-keys livekit <key> <secret> (values at home: keys.sh vps)"
  cp -a "$LK" "$LK.bak-$(date +%F-%H%M%S)"
  tmp="$(mktemp /etc/livekit/.lk.XXXXXX)"
  awk -v k="$key" -v s="$sec" '/^keys:/{print; print "  " k ": " s; skip=1; next} skip && /^  /{next} {skip=0; print}' "$LK" > "$tmp"
  chown root:livekit "$tmp"; chmod 640 "$tmp"; mv "$tmp" "$LK"
  systemctl restart livekit
  sleep 2
  systemctl is-active --quiet livekit && echo "LiveKit restarted with the new key." || die "LiveKit did not start: journalctl -u livekit -n 50"
  ;;
wireguard)
  read -rp "New VPS key for wg1: home loses the connection until it updates WG_VPS_PUBLIC_KEY. Continue? [y/N] " a
  [ "$a" = y ] || exit 0
  cp -a "$CONF" "$CONF.bak-$(date +%F-%H%M%S)"
  (umask 077; wg genkey > /etc/wireguard/matrix-vps.key; wg pubkey < /etc/wireguard/matrix-vps.key > /etc/wireguard/matrix-vps.pub)
  sed -i "s|^PrivateKey *=.*|PrivateKey = $(cat /etc/wireguard/matrix-vps.key)|" "$CONF"
  systemctl restart wg-quick@wg1
  echo "New VPS public key: $(cat /etc/wireguard/matrix-vps.pub) -> at home keys.sh set WG_VPS_PUBLIC_KEY"
  ;;
*) sed -n '2,7p' "$0"; exit 2 ;;
esac
