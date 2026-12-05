# Security

[← Contents](../../README.md) · Next: [Admin bot](admin-bot.md)

## Network design

| Layer | What it gives |
| --- | --- |
| **No open ports at home** | home dials out to the VPS over WireGuard (`wg1`); the home router forwards nothing. Docker publishes only `127.0.0.1:8088` (admin panel, optional) |
| **TLS terminates at home** | the VPS routes by SNI and never sees plaintext or certificates; private keys stay in `$DATA_ROOT/caddy/data` |
| **Real client IPs** | nginx on the VPS adds PROXY protocol; Caddy accepts it only from the wireguard container (`172.31.0.11`), so nobody else can fake an address — rate limits and brute-force protection see real IPs |
| **Tunnel firewall** | the wireguard container forwards exactly two things (VPS -> Caddy:8443, containers -> LiveKit:7880); FORWARD policy DROP |
| **Internal network** | the database, Synapse API, MAS and Authentik sit on the `backend` Docker network (`internal: true`, no outbound access); the admin bot too |
| **Closed paths** | no federation (`/_matrix/federation`, `/.well-known/matrix/server` answer only containers); Synapse admin API, MAS admin API — 404 from outside; Authentik API with any `Authorization` header — 403 from outside |
| **LiveKit on the VPS** | the signalling port 7880 listens only on 127.0.0.1 and 10.9.0.1 (wg1) and is closed by ufw; TURN relays only to the VPS's own media ports |
| **Data on disk** | a disk marker guards against starting on the wrong disk; database dumps and secrets are root-only (700/600); the bot's keys only for its UID |

## Accounts

| Layer | What it gives |
| --- | --- |
| **Passkey** — the main login | Authentik (`id.<DOMAIN>`), WebAuthn with user verification (fingerprint, face, PIN). Nothing to guess or steal, does not work on a phishing site. Details: [passkeys.md](passkeys.md) |
| Password + second factor — only without a passkey | at enrollment the password is at least 12 characters, zxcvbn >= 3; a second factor is mandatory: an authenticator-app code (TOTP) or a one-time recovery code. With a passkey, password and codes do not work |
| Brute force | Authentik: 5 wrong passwords end the attempt; IP reputation closes login from an address after a series of failures; without the second factor a password is useless |
| Enrollment | invitation only (a single-use link with an expiry); `admin*` names are reserved; a deleted member's name stays taken — their `@name` address and room rights go to nobody; giving the name to someone else — `users.sh user release`: only if the address has no rights left in any room ([users.md](users.md#give-a-deleted-members-name-to-someone-else-user-release)) |
| E2EE | a new login cannot read old chats until it is verified from another device or with the recovery key; contacts see a warning about an unverified session |
| Sessions | MAS: a session idle for 90 days ends; people see and end their devices at `https://auth.<DOMAIN>/account`; the administrator — `users.sh user lock` |
| Admin bot (optional) | commands only from `BOT_ADMINS`, from a verified device, after an authenticator-app code (15 minutes, 3 errors — lockout); dangerous ones with confirmation. [admin-bot.md](admin-bot.md) |
| Authentik panel (`/if/admin/`) | reachable from the internet (the bot notifies about akadmin logins). Protection — the akadmin password **and** a second factor. The password from `.env` (`AUTHENTIK_BOOTSTRAP_PASSWORD`) is also in backups, and the second factor is set up by whoever logs in first: right after installation log in as akadmin (`keys.sh authentik`), set up a passkey and change the password. `check.sh` warns if akadmin has no second factor |
| Push notifications | go through the Element gateway -> Apple/Google **without text** (`include_content: false`): only "new message" is visible |
| Call media | encrypted by the participants (Element Call E2EE); the VPS sees only encrypted packets |

Advice for members:
- Two passkeys on different devices. Without passkeys (authenticator app) — recovery codes stored outside the phone.
- In Element: Settings -> Security -> "Never send encrypted messages to unverified sessions".
  Then even someone else's login does not receive your new messages.

What this does not protect against:
- A member's infected device.
- A person who forwards the conversation themselves.
- Metadata on the server (who is in which room with whom, when). It is your server, but this is in the database and the
  backup; the backup is encrypted with `RESTIC_PASSWORD`.
- Theft of the home PC itself: the `matrix` partition is not encrypted. Messages in encrypted chats stay unreadable.

## Known trade-offs

- The admin bot uses the Authentik bootstrap token (superuser). A scoped service-account token would limit the damage
  if the bot were compromised; the bot is isolated instead (backend network only, read-only filesystem, no capabilities).
- The login page shows a passkey step or a password step depending on the account, so usernames can be enumerated.
- A multi-use invitation that leaks lets strangers register until it expires; the bot notifies about every new member.
