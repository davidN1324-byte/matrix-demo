# Changelog

[← Contents](../README.md)

Every change that matters for an installed system gets an entry here and a new date in `stack/VERSION`
(format `YYYY.MM.DD-N`). `sync.sh` shows the entries between your installed version and the new one, so each entry
ends with **What to do** — the manual steps, if any.

## 2026.12.11-1

**One shared WSL distro, `selfhosted`, for all self-hosted projects** instead of a distro per project. It mirrors the
Debian side: your user (uid 1000) in group `selfhosted` (GID 2001); updates, isolation and Docker integration are done
once. [windows/selfhosted-distro.md](windows/selfhosted-distro.md) replaces `windows/wsl-distro.md`.
**[Home] is now the `mx` function** in your `~/.bashrc` (Debian and WSL alike): `mx` opens a root shell with
`DATA_ROOT` and `PROJECT`, `mx <script> [args]` runs one script. No global `export DATA_ROOT` in `/root/.bashrc`.
`config.ps1`: `$StackDistro = 'selfhosted'`. The admin bot's "On the server" hint says `wsl -d selfhosted, then mx`.

**What to do:** Windows — create `selfhosted` if missing and add `mx` (selfhosted-distro.md); set
`$StackDistro = 'selfhosted'` in your own `config.ps1`; Docker Desktop WSL integration: `selfhosted` on, `matrix` off;
`.\stop.ps1`, `.\start.ps1` (rebuilds the bot), `mx check`; then `wsl --unregister matrix`.
Linux — add `mx`, remove the `export DATA_ROOT`/`PROJECT` lines from `/root/.bashrc`, restart `matrix-stack`.

## 2026.12.05-1

**Image updates report their result on Windows too.** Updated, not done, rolled back — the same for the Linux service
and `start.ps1` (new step `image-update.sh report <result>`). The result goes to the system journal
(`journalctl -t matrix-stack`) through `notify()` in `scripts/lib.sh` — a stub to plug a push service into.

What to do: update the project; **[Windows]** `.\stop.ps1`, `.\start.ps1`.

## 2026.12.04-2

**The admin bot leaves Authentik administrators alone.** `reset`, `lock`, `unlock`, `delete` refuse not only akadmin,
ADMIN_USER and the bot administrators but any Authentik superuser (`is_superuser`): a new temporary password and a
second-factor reset would open the `/if/admin/` panel. Those accounts — only `users.sh` on the server.

What to do: update the project; **[Windows]** `.\stop.ps1`, `.\start.ps1`.

## 2026.12.04-1

**The admin bot no longer crashes when Synapse is not responding at its startup.** After a Synapse restart (image
update, Docker or PC restart) the bot could start first, crash on its first request (`MatrixConnectionError: Cannot
connect to host synapse:8008`) and go into restarts with growing pauses — `check.sh` showed `[FAIL] admin bot: not
syncing with Synapse`. Now the bot logs "Synapse is not responding, waiting…" and continues by itself once Synapse answers.

**Changing the language in `id.<DOMAIN>/if/user/` (Update details) failed with `'ASGIRequest' object has no attribute
'tenant'`.** The form check (policy `matrix-user-settings-authorization`) used `request.http_request.tenant`, which
Authentik 2026.11 no longer has. The display name and language can be changed; the username cannot (it is the Matrix
address), as before.

What to do: update the project; **[Windows]** `.\stop.ps1`, `.\start.ps1` (Authentik applies the blueprint by itself).

## 2026.12.03-1

**First public release.**

- Synapse + Matrix Authentication Service + Element Web on a home PC (Windows 11 with WSL or Debian), one
  `docker-compose.yml`; all data on a dedicated ext4 partition, guarded by a disk marker.
- Internet access only through a VPS: nginx stream routes TLS by SNI over a WireGuard tunnel (`wg1`) to Caddy at
  home, without decrypting it; PROXY protocol keeps the real client IP. The VPS installer sets up nginx stream
  itself, or adds its routes to an existing SNI router.
- Login through Authentik: passkeys, or password + second factor; invitation-only enrollment; brute-force
  protection by IP reputation; names of deleted members are never reissued (`users.sh user release` frees one
  safely after checking room rights).
- Calls: Element Call with LiveKit on the VPS (TURN over UDP), tokens from lk-jwt-service at home.
- Admin bot in an encrypted Element chat: TOTP gate, verified devices only, confirmations, reaction menus,
  notifications (new members, services down, backup, admin logins, brute force), auto-deletion of its messages.
- Backups with restic to a second partition (hourly when changed), full restore script.
- Updates: `sync.sh` (project files, `.env` additions, migrations), `image-update.sh` (new image versions with a
  database dump, before/after checks and automatic rollback of the version together with its database).

**What to do:** nothing — a fresh installation follows [clean-install.md](clean-install.md).
