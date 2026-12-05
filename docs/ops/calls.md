# Calls: how they work and what to do if they do not connect

[← Contents](../../README.md)

All calls are **Element Call (MatrixRTC)**: 1:1, group, screen sharing. Legacy Matrix calls (coturn) are not used:
Element X does not support them, and two kinds of calls in one network means calls that "do not arrive".

```
App ── https://<DOMAIN>/.well-known/matrix/client ──► rtc_foci: https://rtc.<DOMAIN>/livekit/jwt
    ── rtc.<DOMAIN>/livekit/jwt (home, lk-jwt-service: checks the participant through Synapse openid) ──► LiveKit token
    ── wss://rtc.<DOMAIN>/livekit/sfu (home Caddy ══ wg1 ══► VPS LiveKit :7880) — signalling
    ── media: UDP 7882 -> VPS (main path) | TCP 7881 | TURN UDP 3478 (turn.<DOMAIN> -> VPS)
```
Media is encrypted by the participants; LiveKit forwards packets without decrypting them.
Synapse advertises the same LiveKit service through `matrix_rtc.transports` (MSC4143) for new clients, and delayed
events (MSC4140) remove a participant who vanished from a call.

## Step-by-step check

1. **[Home]** `check.sh`: `LiveKit … responds through the tunnel`, `rtc.<DOMAIN>/livekit/jwt` — OK, certificates not STAGING.
2. **[VPS]** `sudo matrix-check`: LiveKit running, ports listening, `node_ip` = VPS IP, DNS `turn.` -> VPS, ufw,
   signalling through the tunnel, UDP buffer.
3. Cloud firewall: 7881/tcp, 7882/udp, 3478/udp.
4. **[VPS]** during a call: `journalctl -u livekit -f` — participants connecting, `ICE` over UDP.
5. A call "connects forever" only from one network (office, hotel) — UDP is closed there: TCP 7881 remains;
   if that is closed too, TURN/TLS on 443 would be needed, which this version does not have (see "Roadmap").
   `dig +short turn.<DOMAIN> @1.1.1.1` -> VPS IP (an A record without the Cloudflare proxy).

| Symptom | Cause |
| --- | --- |
| "Server is not configured for Element Call", `MISSING_MATRIX_RTC_TRANSPORT` | Synapse without `matrix_rtc.transports`: re-render the config (restart the stack), restart Element |
| "Calls are not supported" / no button | `.well-known/matrix/client` without `rtc_foci`; the old "Element" app instead of Element X |
| error getting a token | `rtc.<DOMAIN>/livekit/jwt` unreachable; staging certificate; LiveKit key/secret at home differ from the VPS |
| connects and drops after ~30 s | UDP 7882 closed (cloud firewall/ufw); wrong `node_ip` in `/etc/livekit/livekit.yaml` |
| no video but audio (or the other way round) | the client's network; retry over mobile data |
| on mobile data or foreign Wi-Fi: silence for ~30 s, slow or no reconnection | the network interferes with UDP. If both UDP and TCP 7881 are closed — TURN/TLS on 443 is needed (roadmap). Make sure `turn.tls_port` is **not** set: LiveKit would hand out a dead `turns:` address |
| after a call the call screen "hangs", a participant stays in the call | the phone dropped off the network and did not send "left": `check.sh` must show "a vanished participant leaves by the app timer" (Caddy answers 404 to `delegate_delayed_leave`, so apps use the short timer) |
| "Failed to create call … only for authorized users" | LiveKit answered 404: the call room is gone (closed 20 s after everyone left, `auto_create: false`). Close the app completely, wait 30 s, call again. Do not enable `auto_create: true`: users of other servers could create rooms |
| audio stutters, "poor connection" | a weak network of one participant, or media goes over TCP 7881 instead of UDP 7882 — see "Quality" |

## Quality

**[VPS]** during a call, 1–2 minutes:
```bash
sudo journalctl -u livekit --since "5 min ago" --no-pager | grep -iE "ice|candidate|connection quality|tcp|turn|reconnect"
top -bn1 | head -15                 # VPS CPU; traffic: vnstat -l (if installed, quit with Ctrl+C)
```
- `poor` / `lost` in `connection quality` for one participant — their network (Wi-Fi far from the router, weak 4G).
- `tcpdump -ni any udp port 7882`: replies `Out IP 10.x.x.x.7882` (a tunnel address, not the public one) — `livekit.yaml`
  lacks `rtc.ips.excludes` (see `vps/livekit.yaml.example`).
- `tcp` or `turn` candidates instead of `udp` — the client's network cuts UDP: over TCP audio stutters on losses; check the
  cloud firewall (7882/udp) and another network.
- `livekit-server` at 100 % CPU — the VPS is too small for the number of video participants.

## Load

The server forwards each participant's stream to the others. 720p video ≈ 1–1.5 Mbit/s per stream; for 6 people with
video the VPS uplink is ≈ 30–45 Mbit/s — for a VPS with 1–2 vCPU that is the comfort limit: groups up to ~8 people with
video. Monthly traffic: `vnstat` on the VPS. `participant_limit` in Element Web is 10 (`templates/element-config.json.tmpl`).

## Roadmap (not implemented)

1. **TURN/TLS on 443** for networks where both UDP and TCP 7881 are closed: the call looks like ordinary HTTPS.
   nginx stream on the VPS already shares 443 by name (SNI) — add `turn.<DOMAIN> -> 127.0.0.1:5349` to
   `stream-sni.d/matrix.conf`; LiveKit terminates TLS itself (`turn.tls_port: 5349`, `cert_file`, `key_file`,
   `external_tls: false`). Needs a Let's Encrypt certificate for `turn.<DOMAIN>` on the VPS (the Cloudflare token stays
   at home: issue at home and copy, or HTTP-01 on the VPS) and PROXY protocol support (`turn.proxy_protocol`).
2. **lk-jwt-service as an application service**: server-side handling of "left the call" and a check that the
   participant is a member of the room.
3. **A private call report**: who connected, how fast, over which path (UDP / TCP / TURN), reconnections — from the
   LiveKit log, without recording conversations, IPs, names or IDs.
