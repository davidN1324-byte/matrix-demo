# Tunnel wg1 (home <-> VPS)

[← Contents](../../README.md) · Back: [VPS](vps.md) · Next: [Certificates](certificates.md)

> **The installation order is in [clean-install.md](../clean-install.md).** This page has the details.

A dedicated tunnel: own keys, subnet `10.9.0.0/24` (VPS `.1`, home `.2`), VPS port **51821/udp**.
At home it runs in the stack's `wireguard` container — no WireGuard app on Windows is needed, and the home router needs
no open ports: home dials out to the VPS.

```
VPS nginx (SNI) ──► 10.9.0.2:8443 ══ wg1 ══► wireguard container ──► caddy:8443 (PROXY protocol: real client IP)
caddy ──► wireguard:7880 ══ wg1 ══► VPS 10.9.0.1:7880: LiveKit (call signalling)
```
Everything else between the tunnel and the container network is dropped (iptables in the container, FORWARD policy DROP).
Caddy accepts PROXY protocol only from the wireguard container's fixed address, so nobody else can fake a client IP.

## Keys

**[Home]**
```bash
bash $DATA_ROOT/stack/scripts/keys.sh wireguard            # new home key -> public key on the screen
bash $DATA_ROOT/stack/scripts/keys.sh set WG_VPS_PUBLIC_KEY # on the VPS: sudo matrix-keys show
bash $DATA_ROOT/stack/scripts/keys.sh set WG_ENDPOINT       # <VPS_IP>:51821
```
**[VPS]** `sudo matrix-keys home-peer <home public key>`

Restart the stack, then check:
**[Home]** `docker logs $(docker ps -qf label=com.docker.compose.service=wireguard)` — the line "tunnel wg1: connected to the VPS".
**[VPS]** `sudo wg show wg1` — `latest handshake` under 2 minutes.

## If it does not work

| What you see | Where it breaks |
| --- | --- |
| no handshake | keys swapped (`keys.sh vps` at home <-> `matrix-keys show` on the VPS); cloud firewall without 51821/udp; wrong `WG_ENDPOINT` |
| handshake OK, sites do not open | `sudo matrix-check` -> "Caddy at home unreachable": the caddy container is down or the Caddyfile has an error (`docker logs matrix-caddy-1`) |
| small pages open, large files stall | MTU: `keys.sh set WG_MTU` = 1380 and `MTU = 1380` in `[Interface]` of `/etc/wireguard/wg1.conf` on the VPS |
| a call does not connect, chat works | [ops/calls.md](../ops/calls.md) |
