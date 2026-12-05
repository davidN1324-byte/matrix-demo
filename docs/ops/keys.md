# Keys and secrets

[← Contents](../../README.md)

All secrets are generated on the home machine by `init.sh` and stored on the data partition — none are in the
repository (`.env.example` holds only `CHANGE_ME` placeholders).

| What | Where it is stored | How to create / change | If lost |
| --- | --- | --- | --- |
| DB passwords, Synapse/MAS secrets, LiveKit key/secret | `$DATA_ROOT/stack/.env` | `init.sh` (only `CHANGE_ME` values) | restore from backup |
| `MAS_ENCRYPTION_SECRET` | `.env` | `init.sh`; **do not change** | encrypted MAS fields become unreadable |
| Synapse signing key | `$DATA_ROOT/synapse/signing.key` | `init.sh` | clients stop trusting the server — only from backup |
| MAS signing keys | `$DATA_ROOT/secrets/mas-keys/` | `init.sh` | everyone has to log in again |
| `CF_API_TOKEN` | `.env` (home only) | Cloudflare; `keys.sh set CF_API_TOKEN` | a new token |
| wg1: home key | `.env` `WG_PRIVATE_KEY` | `keys.sh wireguard` -> on the VPS `matrix-keys home-peer` | a new key |
| wg1: VPS key | `/etc/wireguard/matrix-vps.key` | `matrix-keys wireguard` -> at home `keys.sh set WG_VPS_PUBLIC_KEY` | a new key |
| LiveKit key/secret | `.env` + `/etc/livekit/livekit.yaml` | `keys.sh vps` -> `matrix-keys livekit <key> <secret>` | |
| MAS admin API client | `.env` `MAS_ADMIN_CLIENT_ID/SECRET` | `init.sh` | `users.sh` stops working — restore from backup |
| Authentik secrets (`AUTHENTIK_SECRET_KEY`, `AUTHENTIK_DB_PASSWORD`, `MAS_UPSTREAM_CLIENT_SECRET`) | `.env` | `init.sh`; **do not change** | restore from backup |
| `AUTHENTIK_BOOTSTRAP_TOKEN` (Authentik API for `users.sh`) | `.env` + Authentik database | on Authentik's first start; **do not change** | `users.sh` stops working — restore from backup |
| `akadmin` password | Authentik; the initial one — `.env` `AUTHENTIK_BOOTSTRAP_PASSWORD` | `keys.sh authentik`; change it in the panel | log in with akadmin's passkey; otherwise from backup |
| Members' passkeys and codes | members' devices (the server keeps only public parts) | the members: `https://id.<DOMAIN>/if/user/` | `users.sh user reset <name>` |
| Invitations | Authentik database | `users.sh invite create` | `users.sh invite revoke`, create a new one |
| `LOGIN_MODE` | `.env` | `keys.sh set LOGIN_MODE` (`passkey` / `both`) | |
| `RESTIC_PASSWORD` | `.env` + **a copy outside the PC** | `keys.sh set RESTIC_PASSWORD` | the backup cannot be restored |
| Admin bot: `BOT_ADMINS` | `.env` | `keys.sh set BOT_ADMINS`, restart | |
| Admin bot: `BOT_AUTODELETE_MIN` (auto-deletion, minutes; 0 — off) | `.env` | `keys.sh set BOT_AUTODELETE_MIN`, restart | |
| Admin bot: token, encryption keys | `$DATA_ROOT/bot` (`token`, `crypto.db`, `recovery-key`), `.env` `BOT_PICKLE_KEY` (**do not change**) | `users.sh bot setup` / `init.sh` | restore from backup; otherwise delete `$DATA_ROOT/bot/token` and `$DATA_ROOT/bot/*.db`, then `users.sh bot setup` and restart: a new bot device |
| Admin bot: administrators' codes (TOTP) | `$DATA_ROOT/bot/totp/<name>` + the administrator's app | `users.sh bot totp <name>` | `users.sh bot totp <name>` again |

Commands: at home `keys.sh` (without arguments — a list without values), on the VPS `matrix-keys`.
After changing `.env`: Windows `stop.ps1` + `start.ps1`, Linux `systemctl restart matrix-stack`.
