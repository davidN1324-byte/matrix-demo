# Troubleshooting

[← Contents](../../README.md)

First: **[Home]** `bash $DATA_ROOT/stack/scripts/check.sh` and **[VPS]** `sudo matrix-check`. Logs: `docker logs matrix-<service>-1`.

| What you see | Where it breaks | What to do |
| --- | --- | --- |
| the stack does not start: "Disk not mounted" / "marker" | disk | attach the `matrix` partition; is it the right disk |
| `render: config rendering failed` | `.env` | `docker logs matrix-render-1` — which variable is empty; `init.sh` |
| sites do not open, no wg1 handshake | tunnel | [wireguard.md](../public/wireguard.md) |
| `matrix-check`: Caddy at home unreachable | Caddy | `docker logs matrix-caddy-1` (Caddyfile error, no `CF_API_TOKEN`) |
| `matrix-check`: nothing listens on TCP 443 | VPS nginx | `sudo nginx -t`, `journalctl -u nginx -n 50`; run `matrix-vps-install.sh` again ([vps.md](../public/vps.md)) |
| browser: untrusted certificate | staging | [certificates.md](../public/certificates.md) |
| invitation: "link invalid" / no form | invitation | `users.sh invite list`: expired or already used — `invite create` |
| enrollment: the password is rejected | strength | at least 12 characters, zxcvbn >= 3: a phrase of several words |
| enrollment: "name is reserved" / invalid name | name | lowercase Latin letters, digits, `. _ -`; not `admin…`; a deleted member's name is taken |
| forgot the password / lost the phone | | `users.sh user reset <name>` (there is no email) |
| `users.sh`: "could not get an admin API token" | MAS | `docker logs matrix-mas-1`; `MAS_ADMIN_CLIENT_*` in `.env` match `config/mas/config.yaml` (restart) |
| `https://auth.<DOMAIN>/account/` -> "Sign out", but Element stays online; or the page opens again at once | MAS | by design: the button signs out only from **the account page in this browser**, Element devices are separate sessions. Sign out a device: Element -> Settings -> Sessions -> session -> "Sign out"; all others — "Sign out of all other sessions". A member everywhere: bot `logout <name>`. The page opened again without a question — the login was less than a minute ago (Authentik `max_age: 60`); later it asks for the passkey |
| Matrix login: "Upstream account provider returned "ivan" as username, but this user already has an existing link to this provider" | MAS | the name `ivan` belonged to a deleted member: such names are never reissued. A different name for the person (delete their Authentik record, invite again); or free the name: **[Home]** `users.sh user release ivan` (checks the previous owner's room rights) |
| calls | | [calls.md](calls.md) |
| passkey setup fails, Authentik log `error parsing asn1 value … signature_alg` | device | the device's key manager (Windows Hello with TPM, Samsung Pass, some hardware keys) sends an attestation certificate this Authentik version cannot parse. Choose another manager: Android — "Google Password Manager", Windows — "iPhone, iPad or Android device" (phone QR code), iPhone — "Passwords / Keychain". Or "Authenticator app" |
| login: a "Not Found" page, log `Flow not applicable to current user` (`matrix-authentication`) | brute-force protection | after a series of failed logins, login from that IP is closed: `users.sh blocks`, lift — `users.sh blocks clear <name\|IP>` |
| the admin bot is silent, "unverified device", no invitation | bot | [admin-bot.md](../stack/admin-bot.md#if-it-does-not-work), `users.sh bot status` |
| "unable to decrypt" old messages on a new device | keys are with the person | verify the login from an old device or with the recovery key |

Resilience: containers `restart: unless-stopped`; when the tunnel drops, messages queue in the apps and go out later;
LiveKit and the tunnel on the VPS are systemd services with restarts; the admin bot notifies when Synapse, MAS or
Authentik stop responding.

## Login through Authentik

| What you see | Cause | What to do |
| --- | --- | --- |
| after "Sign in" in Element a MAS error "upstream provider" / "discovery" | MAS cannot reach `https://id.<DOMAIN>` | `post-install.sh` -> the "MAS -> Authentik" line. Staging certificate -> production (step 13 of [clean-install.md](../clean-install.md)); `docker logs --tail 30 matrix-mas-1` |
| Authentik: "Flow does not apply to current user" / no access to Matrix | logged in as `akadmin` | members log in to Matrix; `akadmin` is only for the panel |
| `id.<DOMAIN>/application/o/authorize/…`: **Not Found** after failed attempts | brute-force protection: the IP's reputation reached -5 (log: `Flow not applicable`) | **[Home]** `users.sh blocks` — who is blocked; `users.sh blocks clear <name or IP>` — open. Otherwise it reopens by itself within a day |
| Authentik: "Failed to authenticate" | wrong name or password | the name as in `users.sh user list` (without `@` and `:<DOMAIN>`); type the password instead of pasting it with a space; after several `user reset` only the last one works |
| Authentik login works, MAS: the account is deactivated | the name belonged to a deleted member (`user delete`), and the "name taken" record was removed by hand in Authentik | the bot restores the record within a minute; a different name for the person (or `users.sh user release <name>`) |
| after login MAS: "account already exists" | the name exists in Matrix with another link | `users.sh user list`; see [passkeys.md](../stack/passkeys.md) (`migrate`) |
| `auth.<DOMAIN>/account/sessions/browsers`: deleted a browser session, but it is back | the deletion worked, but the browser is still logged in to Authentik (`id.`) and MAS let it in again — a **new** session | sign out of Authentik too: `https://id.<DOMAIN>/if/user/` -> "Sessions" -> delete that browser's session; or `users.sh user lock <name>` (all sessions) -> `user unlock`. A browser session opens only the account page, not the chats |
| the phone does not offer a passkey | no key manager | iPhone: iCloud Keychain; Android: Google Password Manager; or log in with password + app code |
| `users.sh`: "Authentik API … HTTP 403" | API token | `AUTHENTIK_BOOTSTRAP_TOKEN` is applied only on Authentik's **first** start: if `.env` changed — restore the value from the backup |
| `post-install.sh`: configuration not applied | an error in `matrix.yaml` | `docker logs matrix-authentik-worker-1 2>&1 \| grep -i blueprint \| tail`; panel -> Customization -> Blueprints |
| `check.sh`: `LOGIN_MODE=both` | a migration from MAS passwords is not finished | [passkeys.md](../stack/passkeys.md#importing-existing-password-accounts-login_modeboth) |
