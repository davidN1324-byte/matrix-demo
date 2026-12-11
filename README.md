# Self-hosted Matrix messenger behind a VPS

A private, invitation-only messenger for family and friends: end-to-end encrypted chats, 1:1 and group voice/video
calls and screen sharing — running on a **home PC**, reachable from the internet **only through a small VPS**.

## The service

**Why it exists.** Everyday conversations with family and friends usually live on platforms we do not control: the
provider stores the messages, links accounts to phone numbers, and can change its rules, show ads or shut a service
down. I wanted one private channel for the people close to me, where the data stays with us and the service keeps
working on our terms.

**What it offers to its members:**
- chats, voice and video calls, group calls and screen sharing in standard apps (Element on phones, desktops and in
  the browser) — nothing custom to install;
- end-to-end encryption by default: not even the server can read the messages;
- membership by personal invitation only, and every login protected by passkeys or two-factor authentication (2FA);
- no phone number, no email, no ads, no tracking — and no federation with other servers: it is a closed circle.

**How it is run.** The server lives on a home computer; a small rented VPS only forwards encrypted traffic and stores
nothing. Running a service for other people means being responsible for it, so operations are part of the design:
- administration is done with command-line scripts on the server: members, invitations, keys, backups, checks;
- an optional **admin bot** in an encrypted chat adds a quick way to react from a phone (invite, lock an account,
  end sessions) and **reports problems** as they happen: a failed or missing backup, a service that stopped
  responding, an administrator login, someone trying to guess passwords, a new member;
- data is backed up every hour, updates are checked and rolled back automatically if something breaks, and one
  command verifies the whole chain from the disk to the public endpoints.

**Who it is for.** A small group — family and friends, up to a few dozen people. The same setup suits any small team
that wants its own private communication channel without depending on a third-party platform.

## How it is built

Built on [Synapse](https://github.com/element-hq/synapse), [Matrix Authentication Service](https://github.com/element-hq/matrix-authentication-service),
[Authentik](https://goauthentik.io), [Element](https://element.io) and [LiveKit](https://livekit.io), glued together
with Docker Compose, Caddy, WireGuard and nginx — plus a set of operations scripts and an admin bot written for this project.

```mermaid
flowchart LR
    subgraph Clients
        A[Element X / Web / Desktop]
    end
    subgraph VPS["VPS (public IPv4)"]
        N[nginx stream :443<br/>SNI routing, no TLS termination]
        L[LiveKit SFU<br/>media UDP 7882 · TCP 7881 · TURN 3478]
        W1[WireGuard wg1<br/>10.9.0.1]
    end
    subgraph Home["Home PC (Windows 11 + WSL or Debian) — no open ports"]
        WG[wireguard container<br/>10.9.0.2]
        C[Caddy<br/>Let's Encrypt via DNS-01]
        S[Synapse]
        M[MAS]
        K[Authentik]
        E[Element Web]
        J[lk-jwt-service]
        B[Admin bot]
        P[(PostgreSQL)]
        R[restic backup]
    end
    A -- HTTPS 443 --> N
    A -- call media --> L
    N -- PROXY protocol --> W1
    W1 == WireGuard ==> WG
    WG --> C
    C --> S & M & K & E & J
    J -. signalling .-> WG
    WG == wg1 ==> L
    S & M & K --> P
    B --> S & M & K
```

## Highlights

- **No inbound ports at home.** The home side dials out to the VPS over WireGuard. The VPS routes TLS by SNI with nginx
  `stream` and never decrypts it; certificates and private keys stay at home. PROXY protocol preserves real client IPs,
  accepted only from the tunnel container.
- **Passkey-first login.** MAS delegates to Authentik (upstream OIDC). Users with a passkey log in with it only; others
  need password + TOTP/recovery code. Invitation-only enrollment, IP-reputation brute-force protection, names of
  deleted users are never reissued — and a `release` command frees one safely after checking room power levels in the
  Synapse database. The whole Authentik setup is declarative (one blueprint file).
- **Calls that work on mobile.** Element Call (MatrixRTC) with LiveKit on the VPS: media goes straight to the VPS,
  signalling goes through the tunnel; Synapse advertises the call transport (MSC4143) and cleans up vanished
  participants (delayed events).
- **Optional admin bot in an encrypted chat** (Python, mautrix + olm) for quick response from a phone, alongside the
  scripts: invitations, members, locks, sessions and brute-force blocks. Commands require a cross-signed device, a TOTP code, and a typed confirmation for
  anything destructive; unencrypted reactions are used only for navigation. Notifications for new members, services
  going down, backup problems, admin logins and brute force. Unit-tested logic, hardened container.
- **Operations built in.** One-command install on the VPS (idempotent, `--dry-run`, never overwrites foreign files),
  a `check.sh` / `matrix-check` pair that verifies everything from disk to TLS to the call path, hourly restic backups
  with full restore, project updates that preserve local edits (`.new` files, `.env` merging, migrations), and image
  updates with a database dump, before/after checks and automatic rollback (image version and database together).
- **Data safety.** All data on a dedicated ext4 partition; containers refuse to start if the partition or its marker
  is missing, so nothing is ever written to the system disk by mistake.

## Tech stack

| Area | Components |
| --- | --- |
| Matrix | Synapse 1.165, Matrix Authentication Service 1.29, Element Web 1.12, Element X / Desktop |
| Identity | Authentik 2026.11 (WebAuthn passkeys, TOTP, invitations, reputation policy), configured by blueprint |
| Calls | Element Call (MatrixRTC), LiveKit 1.13 (SFU + TURN/UDP), lk-jwt-service |
| Edge | Caddy 2.11 (+ caddy-dns/cloudflare, DNS-01), nginx stream (SNI) on the VPS, WireGuard |
| Data | PostgreSQL 16, restic |
| Automation | Bash, PowerShell (Windows host), systemd (Linux host and VPS), Python 3.12 (admin bot) |
| Hosts | Windows 11 + WSL2 + Docker Desktop, or Debian + Docker Engine; VPS: Debian/Ubuntu |

## Repository layout

```
stack/                      everything that runs at home (copied to the data partition)
  docker-compose.yml        all services, networks (internal backend), bind volumes on the data partition
  .env.example              settings; secrets are generated by scripts/init.sh, never committed
  templates/                Synapse, MAS and Element configs, rendered on every start by render/
  caddy/                    Caddyfile: sites, closed paths, PROXY protocol, internal-only endpoints
  authentik/blueprints/     the complete Authentik configuration (flows, policies, OIDC provider)
  wireguard/                tunnel container with a minimal forwarding firewall
  bot/                      admin bot (adminbot/) and its unit tests (tests/)
  backup/                   restic backup daemon
  scripts/                  init, up/down, check, keys, users, backup, update, sync, image-update
  sql/                      read-only room-rights query and user purge for Synapse and MAS
  migrations/               one-time changes for existing installations (applied by sync.sh)
vps/                        VPS installer/uninstaller, nginx stream + SNI route, LiveKit config and unit, checks
host/windows/               start.ps1 / stop.ps1: attach the disk to WSL, start Docker Desktop and the stack
host/linux/                 Docker install, fstab + systemd service, project sync on start
docs/                       installation guide and topic docs
```

## Quick start

You need: a domain on Cloudflare, a VPS with a public IPv4 (Debian/Ubuntu, amd64), and at home a disk with an ext4
partition labelled `matrix` (plus `matrix-backup` for backups).

1. **DNS:** A records `@ matrix auth chat rtc turn id` -> VPS IP, proxy off; a Cloudflare API token for DNS-01.
2. **Home:** copy `stack/` to the data partition and run `bash stack/scripts/init.sh example.com` — it generates every
   password and key into `.env`. Set the Cloudflare token and a WireGuard key with `keys.sh`.
3. **VPS:** `sudo bash vps/matrix-vps-install.sh example.com` — nginx SNI router, WireGuard, LiveKit, ufw rules; then
   exchange keys with `matrix-keys` / `keys.sh`.
4. **Start:** `start.ps1` (Windows) or `systemctl start matrix-stack` (Linux), then `post-install.sh` and `check.sh`.
5. **Invite people:** `users.sh invite create` — or from Element through the admin bot.

The full step-by-step guide, with what you should see after each step and what to do if you don't:
**[docs/clean-install.md](docs/clean-install.md)**.

## Documentation

| Topic | Files |
| --- | --- |
| Installation | [clean-install.md](docs/clean-install.md) · [windows/](docs/windows/install.md) ([shared WSL distro](docs/windows/selfhosted-distro.md), [every day](docs/windows/daily.md), [isolation](docs/windows/isolation.md)) · [linux/](docs/linux/install.md) |
| Public side | [DNS](docs/public/dns.md) · [VPS](docs/public/vps.md) · [WireGuard](docs/public/wireguard.md) · [certificates](docs/public/certificates.md) |
| Stack | [first setup](docs/stack/first-setup.md) · [members](docs/stack/users.md) · [passkeys](docs/stack/passkeys.md) · [security](docs/stack/security.md) · [admin bot](docs/stack/admin-bot.md) · [backup](docs/stack/backup.md) · [image updates](docs/stack/update.md) · [project updates](docs/stack/project-update.md) |
| Operations | [keys](docs/ops/keys.md) · [calls](docs/ops/calls.md) · [troubleshooting](docs/ops/troubleshooting.md) · [uninstall](docs/ops/uninstall.md) |
| For members | [how to connect](docs/clients/README.md) |
| History | [changelog](docs/changelog.md) |

## Cheat sheet

| What | Command (at home: `bash $DATA_ROOT/stack/scripts/…`) |
| --- | --- |
| Start / stop | Windows: `.\start.ps1` / `.\stop.ps1`; Linux: `systemctl start\|stop matrix-stack` |
| Check home / VPS | `check.sh` / `sudo matrix-check` |
| Invitation | `users.sh invite create` (1 person, 2 days; `--days 7`, `--multi`); `invite list`; `invite revoke <ID>` |
| Lost phone / password | `users.sh user reset <name>` |
| Lock / unlock | `users.sh user lock <name>` / `users.sh user unlock <name>` |
| Admin bot | `users.sh bot setup`, `bot totp <name>`, `bot status` |
| Change a setting | `keys.sh set <KEY>` |
| Backup | `backup.sh` (`now`, `check`, `restore`, `restore-all`) |
| Remove everything | home `host/uninstall-home.sh`, VPS `vps/matrix-vps-uninstall.sh` |

## Tests

```bash
cd stack/bot && python3 -m unittest discover -s tests     # admin bot logic: TOTP, gate, parsing, menus, notifications, cleanup
```
CI (`.github/workflows/ci.yml`) runs the bot tests, a syntax check of every shell script and `docker compose config`.

## Notes

- Federation is deliberately disabled: this is a closed server for a small group.
- Domain, IPs and names in the docs are placeholders (`example.com`, `203.0.113.10` from the documentation range).
