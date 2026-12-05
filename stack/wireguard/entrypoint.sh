#!/bin/sh
# wireguard container of the matrix stack: tunnel wg1, home 10.9.0.2 <-> VPS 10.9.0.1. docs/public/wireguard.md
# Separate from other tunnels on the VPS: own keys, subnet, VPS port 51821.
#
#   VPS -> 10.9.0.2:8443           -> Caddy (172.31.0.20:8443)       all public HTTPS
#   container -> wireguard:<port>  -> VPS 10.9.0.1:<port>            WG_VPS_PORTS: 7880 LiveKit signalling
#                                                                    (nothing else)
# Settings from .env: WG_PRIVATE_KEY, WG_VPS_PUBLIC_KEY, WG_ENDPOINT, WG_MTU.
set -eu

CADDY_IP=172.31.0.20
HOME_IP=10.9.0.2
VPS_IP=10.9.0.1

health() {
  h=$(wg show wg1 latest-handshakes 2>/dev/null | awk 'NR==1 { print $2 }')
  [ -n "$h" ] && [ "$h" -gt 0 ] && [ $(( $(date +%s) - h )) -lt 180 ]
}
if [ "${1:-}" = health ]; then health; exit $?; fi

die() { echo "ERROR: $*" >&2; exit 1; }
for v in WG_PRIVATE_KEY WG_VPS_PUBLIC_KEY WG_ENDPOINT; do
  eval "val=\${$v:-}"
  [ -n "$val" ] || die "$v is empty in .env (docs/public/wireguard.md)"
done

IPT=iptables
$IPT -t nat -S >/dev/null 2>&1 || IPT=iptables-legacy
$IPT -t nat -S >/dev/null 2>&1 || die "iptables does not work (cap_add: NET_ADMIN required)"

LAN_IF=$(ip -o route get "$CADDY_IP" | sed -n 's/.* dev \([^ ]*\).*/\1/p')
[ -n "$LAN_IF" ] || die "no route to $CADDY_IP: is the container in the frontend network?"

# --- Tunnel ---
ip link del wg1 2>/dev/null || true
ip link add wg1 type wireguard \
  || die "the kernel does not support WireGuard (ip link add type wireguard). Docker Desktop: update WSL (wsl --update)"
umask 077
cat > /tmp/wg1.conf <<EOC
[Interface]
PrivateKey = $WG_PRIVATE_KEY

[Peer]
PublicKey = $WG_VPS_PUBLIC_KEY
Endpoint = $WG_ENDPOINT
AllowedIPs = $VPS_IP/32
PersistentKeepalive = 25
EOC
wg setconf wg1 /tmp/wg1.conf
rm -f /tmp/wg1.conf
ip addr add "$HOME_IP/24" dev wg1
if [ -n "${WG_MTU:-}" ]; then
  case "$WG_MTU" in *[!0-9]*) die "WG_MTU: '$WG_MTU' is not a number" ;; esac
  ip link set wg1 mtu "$WG_MTU" || die "WG_MTU=$WG_MTU was rejected"
fi
ip link set wg1 up

# --- Forwarding: only what is listed, everything else is dropped ---
$IPT -P FORWARD DROP
$IPT -F FORWARD
$IPT -t nat -F PREROUTING
$IPT -t nat -F POSTROUTING
$IPT -A FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

# VPS -> Caddy:8443. Caddy sees this container's address (172.31.0.11), the real client IP comes via PROXY protocol
$IPT -t nat -A PREROUTING -i wg1 -p tcp --dport 8443 -j DNAT --to-destination "$CADDY_IP:8443"
$IPT -A FORWARD -i wg1 -o "$LAN_IF" -p tcp -d "$CADDY_IP" --dport 8443 -j ACCEPT
$IPT -t nat -A POSTROUTING -o "$LAN_IF" -d "$CADDY_IP" -p tcp --dport 8443 -j MASQUERADE

# Containers -> VPS: wireguard:<port> -> 10.9.0.1:<port>. The VPS sees the sender as 10.9.0.2
ports=$(printf '%s' "${WG_VPS_PORTS:-7880}" | tr ',' ' ')
for p in $ports; do
  case "$p" in ''|*[!0-9]*) die "WG_VPS_PORTS: '$p' is not a port number" ;; esac
  $IPT -t nat -A PREROUTING -i "$LAN_IF" -p tcp --dport "$p" -j DNAT --to-destination "$VPS_IP:$p"
  $IPT -A FORWARD -i "$LAN_IF" -o wg1 -p tcp -d "$VPS_IP" --dport "$p" -j ACCEPT
done
$IPT -t nat -A POSTROUTING -o wg1 -j MASQUERADE

echo "WireGuard wg1: $HOME_IP -> VPS $WG_ENDPOINT, home public key: $(wg show wg1 public-key)"
echo "Forwarding: VPS:8443 -> caddy ($CADDY_IP); containers -> wireguard:{$(printf '%s' "$ports" | tr ' ' ',')} -> VPS ($IPT)"

stop() { ip link del wg1 2>/dev/null || true; exit 0; }
trap stop TERM INT

last=""
while :; do
  if health; then s="connected to the VPS"; else s="NO connection to the VPS (handshake older than 3 minutes or none)"; fi
  [ "$s" = "$last" ] || { echo "$(date '+%F %T') tunnel wg1: $s"; last="$s"; }
  sleep 60 &
  wait $! || true
done
