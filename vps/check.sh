#!/usr/bin/env bash
# /usr/local/sbin/matrix-check — diagnostics of the matrix stack on the VPS (sudo, read-only).
set -uo pipefail
FAILS=0
WARNS=0
ok()   { printf '[ OK ] %s\n' "$*"; }
fail() { printf '[FAIL] %s\n' "$*"; FAILS=$((FAILS+1)); }
warn() { printf '[ !! ] %s\n' "$*"; WARNS=$((WARNS+1)); }
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 2; }
DOMAIN="$(sed -n 's/^DOMAIN=//p' /etc/matrix-vps.conf 2>/dev/null)"
VPS_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')"
LK=/etc/livekit/livekit.yaml

echo "== System"
for u in wg-quick@wg1 livekit nginx; do
  systemctl is-enabled --quiet "$u" 2>/dev/null && ok "$u starts at boot" || fail "$u is not enabled at boot (systemctl enable $u)"
done
systemctl is-active --quiet nginx && ok "nginx running" || fail "nginx is not running (journalctl -u nginx -n 50)"
[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = yes ] && ok "time synchronized (NTP)" \
  || warn "time is not synchronized (timedatectl): a wrong clock breaks TLS and login"
use="$(df -P / | awk 'NR==2 {gsub(/%/,""); print $5}')"
[ "${use:-0}" -lt 90 ] && ok "disk /: ${use}% used" || warn "disk /: ${use}% used (logs: journalctl --vacuum-size=200M)"
pending="$(ls -1 /etc/livekit/livekit.yaml.new /etc/systemd/system/livekit.service.new /usr/local/sbin/matrix-keys.new \
  /usr/local/sbin/matrix-check.new /etc/matrix-vps.conf.new 2>/dev/null)"
[ -z "$pending" ] && ok "no pending .new files from matrix-vps-install.sh" \
  || warn "new versions wait for a manual comparison (diff <file> <file>.new): $(echo $pending)"

echo "== Tunnel wg1"
if ip link show wg1 >/dev/null 2>&1; then
  h="$(wg show wg1 latest-handshakes 2>/dev/null | awk 'NR==1 {print $2}')"
  if [ -n "$h" ] && [ "$h" -gt 0 ] && [ $(( $(date +%s) - h )) -lt 180 ]; then ok "wg1: home connected ($(( $(date +%s) - h )) s ago)"
  elif grep -q '^\[Peer\]' /etc/wireguard/wg1.conf; then fail "wg1: no fresh handshake with home (stack running at home? keys match? cloud firewall 51821/udp?)"
  else fail "wg1: home key not set (matrix-keys home-peer <key>)"; fi
else
  fail "no wg1 interface (systemctl status wg-quick@wg1)"
fi
if timeout 5 bash -c '</dev/tcp/10.9.0.2/8443' 2>/dev/null; then ok "Caddy at home (10.9.0.2:8443) responds"; else fail "Caddy at home (10.9.0.2:8443) unreachable"; fi

echo "== nginx"
[ -f /etc/nginx/stream-sni.d/matrix.conf ] && ok "routes /etc/nginx/stream-sni.d/matrix.conf" || fail "no /etc/nginx/stream-sni.d/matrix.conf"
nginx -t >/dev/null 2>&1 && ok "nginx -t" || fail "nginx -t: configuration error"
grep -q ':443 ' <<<"$(ss -ltn)" && ok "TCP 443 listening (SNI router)" || fail "nothing listens on TCP 443 (nginx stream: matrix-vps-install.sh)"

echo "== LiveKit"
systemctl is-active --quiet livekit && ok "livekit running ($(/opt/livekit/livekit-server --version 2>/dev/null | tail -n1))" || fail "livekit is not running (journalctl -u livekit -n 50)"
grep -q '<LIVEKIT_API_KEY>' "$LK" 2>/dev/null && fail "LiveKit keys not set (matrix-keys livekit …)"
for p in 7881 7880; do grep -q ":$p " <<<"$(ss -ltn)" && ok "TCP $p listening" || fail "TCP $p not listening"; done
for p in 7882 3478; do grep -q ":$p " <<<"$(ss -lun)" && ok "UDP $p listening" || fail "UDP $p not listening"; done
# 7880: only 127.0.0.1 and 10.9.0.1 (bind_addresses), not on all addresses
a7880="$(ss -ltnH 'sport = :7880' 2>/dev/null | awk '{print $4}' | sed 's/:7880$//' | sort -u | tr '\n' ' ')"
if grep -qvE '^(127\.0\.0\.1|10\.9\.0\.1)$' <<<"$(tr ' ' '\n' <<<"$a7880" | sed '/^$/d')"; then
  warn "7880 listens on: $a7880— only 127.0.0.1 and 10.9.0.1 are expected (bind_addresses in $LK)"
else
  ok "7880 only on 127.0.0.1 and 10.9.0.1"
fi
r="$(curl -s --max-time 5 http://127.0.0.1:7880/)"
[ "$r" = OK ] && ok "LiveKit responds on 127.0.0.1:7880" || fail "LiveKit does not respond on 127.0.0.1:7880 (journalctl -u livekit -n 50)"
# node_ip — the address LiveKit tells clients for media: if it differs from the VPS IP — a call without audio/video
nip="$(sed -n 's/^[[:space:]]*node_ip:[[:space:]]*\([0-9.]*\).*/\1/p' "$LK" 2>/dev/null)"
if [ -z "$nip" ]; then warn "node_ip is not set in $LK"
elif [ "$nip" = "$VPS_IP" ]; then ok "node_ip = IP VPS ($VPS_IP)"
else fail "node_ip in $LK = $nip, but the VPS IP = $VPS_IP: call media goes to the wrong place (fix node_ip, systemctl restart livekit)"; fi
# without the filter LiveKit answers clients over UDP from the tunnel address (10.9.0.1) — UDP fails, calls go over TCP
grep -q '^  ips:' "$LK" 2>/dev/null && grep -q '10\.0\.0\.0/8' "$LK" \
  && ok "LiveKit: media only from public addresses (ips.excludes)" \
  || fail "LiveKit: no ips.excludes — UDP replies leave from the tunnel address, calls over TCP (add rtc.ips.excludes, see vps/livekit.yaml.example)"
# tls_port without a working TURN/TLS: clients get a dead address turns:turn.DOMAIN:443
grep -qE '^  tls_port:[[:space:]]*[1-9]' "$LK" 2>/dev/null \
  && fail "LiveKit: turn.tls_port is set in $LK — phones get a dead TURN/TLS address on 443 (remove it, see vps/livekit.yaml.example)" \
  || ok "LiveKit: no dead TURN/TLS address handed to clients"
own="$(stat -c '%U:%G %a' "$LK" 2>/dev/null)"
[ "$own" = "root:livekit 640" ] && ok "$LK: root:livekit 640" || warn "$LK: $own (expected root:livekit 640 — chown root:livekit, chmod 640)"
n="$(journalctl -u livekit --since '-1h' -p err -q --no-pager 2>/dev/null | wc -l)"
[ "$n" -eq 0 ] && ok "LiveKit log for the last hour has no errors" || warn "LiveKit log for the last hour: $n errors (journalctl -u livekit --since -1h -p err)"
rmem="$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)"
[ "$rmem" -ge 5000000 ] 2>/dev/null && ok "UDP buffer net.core.rmem_max = $rmem" \
  || warn "UDP buffer net.core.rmem_max = $rmem: LiveKit recommends >= 5 MB, otherwise packet loss in group calls (docs/ops/calls.md)"

echo "== ufw"
r="$(ufw status 2>/dev/null)"
grep -q '^Status: active' <<<"$r" && ok "ufw enabled" || fail "ufw is disabled — the rules have no effect"
for p in 51821/udp 7881/tcp 7882/udp 3478/udp; do grep -q "^$p " <<<"$r" && ok "$p open" || fail "ufw: no rule for $p (matrix-vps-install.sh)"; done
for p in 7880; do
  grep -E "^$p/tcp on wg1 +ALLOW +10\.9\.0\.2" >/dev/null <<<"$r" && ok "$p only from wg1 from home" || fail "ufw: $p must be open only on wg1 from 10.9.0.2"
  grep -E "^$p(/tcp)? +ALLOW +Anywhere" >/dev/null <<<"$r" && fail "ufw: $p is open to everyone — close it (ufw delete …)"
done
grep -E "^5349(/tcp)? +ALLOW" >/dev/null <<<"$r" && fail "ufw: 5349 (TURN/TLS) is open but unused — close it"
printf '[ .. ] %s\n' "Hosting panel firewall (if any) is checked by hand: 443/tcp, 51821/udp, 7881/tcp, 7882/udp, 3478/udp"

if [ -n "$DOMAIN" ]; then
  echo "== DNS ($DOMAIN -> $VPS_IP, no Cloudflare proxy)"
  for n in "$DOMAIN" "matrix.$DOMAIN" "auth.$DOMAIN" "chat.$DOMAIN" "rtc.$DOMAIN" "id.$DOMAIN" "turn.$DOMAIN"; do
    a="$(getent ahostsv4 "$n" 2>/dev/null | awk '{print $1}' | sort -u | paste -sd, -)"
    if [ "$a" = "$VPS_IP" ]; then ok "$n → $a"
    elif [ -z "$a" ]; then fail "$n: no A record (Cloudflare -> DNS)"
    else fail "$n -> $a, not $VPS_IP (orange Cloudflare cloud? it must be grey, \"DNS only\")"; fi
  done

  echo "== From outside ($DOMAIN, through this VPS's nginx)"
  via() { curl -s --max-time 15 --resolve "$1:443:127.0.0.1" "${@:3}" "https://$1$2"; }
  c="$(via "matrix.$DOMAIN" /_matrix/client/versions -o /dev/null -w '%{http_code}')"
  [ "$c" = 200 ] && ok "https://matrix.$DOMAIN through nginx -> home" || fail "https://matrix.$DOMAIN through nginx: HTTP $c"
  grep -q "^[[:space:]]*id\.$DOMAIN[[:space:]]" /etc/nginx/stream-sni.d/matrix.conf 2>/dev/null \
    || fail "matrix.conf has no id.$DOMAIN (Authentik login): sudo bash ~/matrix-vps/matrix-vps-install.sh $DOMAIN"
  c="$(via "id.$DOMAIN" /-/health/live/ -o /dev/null -w '%{http_code}')"
  case "$c" in 200|204) ok "https://id.$DOMAIN through nginx -> home (Authentik)" ;; *) fail "https://id.$DOMAIN through nginx: HTTP $c" ;; esac
  c="$(via "auth.$DOMAIN" /.well-known/openid-configuration -o /dev/null -w '%{http_code}')"
  [ "$c" = 200 ] && ok "https://auth.$DOMAIN through nginx -> home (MAS)" || fail "https://auth.$DOMAIN through nginx: HTTP $c"
  wk="$(via "$DOMAIN" /.well-known/matrix/client)"
  case "$wk" in *rtc_foci*) ok "https://$DOMAIN/.well-known/matrix/client: has rtc_foci (calls)" ;;
    *) fail "https://$DOMAIN/.well-known/matrix/client without rtc_foci — apps will not show calls" ;; esac
  c="$(via "rtc.$DOMAIN" /livekit/jwt/healthz -o /dev/null -w '%{http_code}')"
  [ "$c" = 200 ] && ok "https://rtc.$DOMAIN/livekit/jwt: call tokens (home)" || fail "https://rtc.$DOMAIN/livekit/jwt/healthz: HTTP $c"
  # the full signalling loop: nginx -> wg1 -> Caddy at home -> wg1 -> LiveKit on this VPS
  r="$(via "rtc.$DOMAIN" /livekit/sfu/)"
  [ "$r" = OK ] && ok "https://rtc.$DOMAIN/livekit/sfu: home -> wg1 -> LiveKit (call signalling)" \
    || fail "https://rtc.$DOMAIN/livekit/sfu does not reach LiveKit (ufw 7880 on wg1; at home check.sh)"
fi
echo
if [ "$FAILS" -eq 0 ]; then echo "Result: all good (warnings: $WARNS)."; else echo "Result: problems: $FAILS, warnings: $WARNS."; fi
exit $(( FAILS > 0 ))
