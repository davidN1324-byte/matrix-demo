# VPS: what the matrix stack installs

[← Contents](../../README.md) · Back: [DNS](dns.md) · Next: [Tunnel wg1](wireguard.md)

> **The installation order is in [clean-install.md](../clean-install.md).** This page has the details.

The VPS is the only public entry point. It holds no Matrix data: it forwards encrypted HTTPS home through WireGuard
and runs LiveKit (call media). Requirements: Debian or Ubuntu, amd64, a public IPv4, root via `sudo`.

`vps/matrix-vps-install.sh` **only adds** — it never overwrites existing files. If one of its files already exists and
differs, `<file>.new` appears next to it (compare: `diff <file> <file>.new`) and the original stays.

| What | Where | Why |
| --- | --- | --- |
| Packages (if missing) | `nginx`, `libnginx-mod-stream`, `wireguard-tools`, `ufw`, `curl` (apt) | |
| SNI router on :443 | `/etc/nginx/matrix-stream.conf` + one `include` line in `nginx.conf` — **only if the VPS has none yet** | passes TLS by name, without decrypting it, with PROXY protocol |
| nginx routes | `/etc/nginx/stream-sni.d/matrix.conf` | 6 names -> `10.9.0.2:8443` (Caddy at home) |
| Tunnel **wg1** | `/etc/wireguard/wg1.conf`, key `matrix-vps.key`; 10.9.0.1/24, UDP 51821 | a dedicated link home; does not touch other WireGuard interfaces |
| LiveKit | `/opt/livekit`, `/etc/livekit/livekit.yaml`, `livekit.service` | call media server (binary + systemd, no containers) |
| ufw | 443/tcp (own SNI router only), 51821/udp, 7881/tcp, 7882/udp, 3478/udp — open; 7880 — only `on wg1 from 10.9.0.2`; 5349 closed | |
| UDP buffer | `/etc/sysctl.d/60-matrix-livekit.conf`: `net.core.rmem_max = 5000000` (only if lower now) | LiveKit: fewer lost packets in calls |
| Commands | `/usr/local/sbin/matrix-keys`, `matrix-check` (own files — updated at once, old copy `.bak-<date>`), `/etc/matrix-vps.conf` | |

## Standalone or shared port 443

Port 443 on the VPS is shared by name (SNI): nginx `stream` reads the site name from the TLS handshake and forwards the
whole connection, so several services can live behind one IP. The installer detects three cases:

| Case | What it does |
| --- | --- |
| **No SNI router yet** (fresh VPS) | installs nginx + stream module, writes `/etc/nginx/matrix-stream.conf` (from `vps/nginx-stream.conf`), appends `include /etc/nginx/matrix-stream.conf;  # added by matrix-vps-install.sh` to `nginx.conf` (backup `nginx.conf.bak-<date>`), opens 443/tcp. Stops if something else already listens on 443 |
| **Another project routes :443 through `/etc/nginx/stream-sni.d/`** | only adds `matrix.conf` to that folder; 443 stays that project's business |
| **Set up by this project earlier** | updates `matrix.conf` only |

Names not listed in `stream-sni.d` are refused, so the VPS does not answer for unknown names. To add another service
later, put a file with `name address:port;` lines into `/etc/nginx/stream-sni.d/` and reload nginx.

## Why LiveKit runs on the VPS

Call media goes straight to the VPS: no detour through home, and group calls are not limited by the home upload speed.
Media is encrypted by the participants (Element Call E2EE) — the VPS sees only encrypted packets.
Signalling and certificates stay at home: Caddy (`rtc.<DOMAIN>/livekit/sfu`) -> wg1 -> `10.9.0.1:7880`. Port 7880 listens
only on `127.0.0.1` and `10.9.0.1`, so it is not reachable from the internet even without ufw.

## Installation

**[PC -> VPS]** `scp -r vps <USER>@<VPS_IP>:~/matrix-vps`

**[VPS]**
```bash
sudo bash ~/matrix-vps/matrix-vps-install.sh example.com --dry-run
sudo bash ~/matrix-vps/matrix-vps-install.sh example.com
```
The script checks that the names from `matrix.conf` are not used in other `stream-sni.d` files and runs `nginx -t` before a
reload (on failure the previous files come back). LiveKit is downloaded from GitHub and verified by sha256 (version and
checksum are at the top of the script). Re-running is safe.

If `ufw` is inactive, the script adds the rules but does not enable it (that could lock you out). Allow SSH, then enable:
```bash
sudo ufw allow OpenSSH && sudo ufw enable
```

**Hosting panel firewall** (if enabled, inbound): add `443/tcp`, `51821/udp`, `7881/tcp`, `7882/udp`, `3478/udp`.

Keys (after the home part is prepared, [clean-install, step 8](../clean-install.md#step-8-home-keys--wsl-matrix)):
```bash
sudo matrix-keys show                          # VPS public key for WG_VPS_PUBLIC_KEY, WG_ENDPOINT
sudo matrix-keys home-peer <home key>          # at home: keys.sh wireguard
sudo matrix-keys livekit <key> <secret>        # at home: keys.sh vps
```

## Check

```bash
sudo matrix-check
```
`matrix-check` (read-only): autostart of wg1/LiveKit/nginx, time (NTP), disk space, pending `.new` files; something
listens on 443; tunnel and Caddy at home; LiveKit — ports, answer on 7880 and only on loopback + tunnel, `node_ip` = VPS IP,
`livekit.yaml` permissions, errors in the last hour, UDP buffer; ufw; DNS of all names -> VPS IP (grey cloud); through
this VPS's nginx — Synapse, Authentik, MAS, `.well-known` with `rtc_foci`, call tokens and the full signalling loop
(VPS -> home -> wg1 -> LiveKit). `[FAIL]` — a problem, `[ !! ]` — a warning.

## Removal

```bash
sudo bash ~/matrix-vps/matrix-vps-uninstall.sh          # dry run: shows what would be removed
sudo bash ~/matrix-vps/matrix-vps-uninstall.sh --yes    # remove (type DELETE)
```
It removes exactly what the installer added, including the nginx stream it set up — unless other routes in
`stream-sni.d` still use it. Packages stay. Details: [ops/uninstall.md](../ops/uninstall.md).
