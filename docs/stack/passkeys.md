# Passkey login and second factor

[← Contents](../../README.md) · Back: [Members](users.md) · Next: [Security](security.md)

Matrix login goes through **Authentik** (`https://id.<DOMAIN>`), which runs at home in the same stack.
Element and MAS (Matrix Authentication Service) are standard; MAS delegates login to Authentik as an upstream OIDC provider.

```
Element (phone, PC, matrix.<DOMAIN>) ──► id.<DOMAIN> (Authentik): username, then
      has a passkey -> only the passkey (fingerprint / face / PIN), no password asked
      no passkey    -> password + authenticator-app code or recovery code
      ◄── back to Element (MAS on auth.<DOMAIN> is passed through without pages)
```
Whoever has a passkey logs in **only with the passkey**: password and codes do not work for them. The fallback is a second
passkey on another device; if all are lost — `users.sh user reset`.

| Login method | Password guessing | Password leak | Phishing site |
| --- | --- | --- | --- |
| **Passkey** (main) | nothing to guess | nothing to leak | **does not work**: the key is bound to `id.<DOMAIN>` |
| Password + app code | attempt limits + a strong password | useless without the code | a code can be phished, so this is the fallback |
| Password + recovery code | the same | the same | one-time, last resort only |

A passkey is stored on the device (iPhone/Mac — iCloud Keychain, Android — Google, Windows — Windows Hello, or a hardware
key such as a YubiKey) and never leaves it. The server keeps only the public part: a stolen database gives nothing.

**Authentik configures itself** from `stack/authentik/blueprints/matrix.yaml`: login flow, invitation-only enrollment,
the "Matrix" application for MAS, the user settings flow. Nothing has to be configured by hand in the panel.

How the pieces fit:
- The MAS upstream provider asks for `max_age=60`: Authentik never silently reuses a session older than a minute, so
  every new Matrix login is confirmed with a key or password.
- MAS creates the Matrix account on the first login, with the localpart = Authentik username (`on_conflict: set`).
- The `matrix` application in Authentik is closed to `akadmin` (the panel administrator cannot log in to Matrix).

## Every day

| What | How |
| --- | --- |
| Invite someone | **[Home]** `users.sh invite create`: a link for one person, valid 2 days. More days: `--days 7`; for a group: `--multi` |
| List / revoke invitations | `users.sh invite list` / `users.sh invite revoke <ID>` |
| Add a second passkey (PC, second phone, YubiKey) | the person: `https://id.<DOMAIN>/if/user/` -> "MFA devices" -> add. **Recommended for everyone**: losing one device does not lock them out |
| Recovery codes | the same page: "Static tokens" — a new set; print it or keep it in a password manager |
| Change the password | the same page: "Change password" |
| Lost phone, no second key or codes | **[Home]** `users.sh user reset <name>`: new temporary password, all keys and codes deleted, Matrix sessions ended. On login the person sets up a passkey again |
| Lock | `users.sh user lock <name>` (Authentik and Matrix, all sessions ended); undo: `user unlock` |

## Authentik panel

`https://id.<DOMAIN>/if/admin/`, login `akadmin`. The initial password: **[Home]** `bash $DATA_ROOT/stack/scripts/keys.sh authentik`.
On the first login the panel requires a second factor: set up **two passkeys** (phone and PC) and change the password.
`akadmin` is a service account: it cannot log in to Matrix. `users.sh` covers everyday administration.

Do not change in the panel what `matrix.yaml` defines (flows `matrix-*`, the Matrix application): Authentik re-applies
the file and restores its values.

## Brute-force protection

- **Authentik:**
  - 5 wrong passwords in a row end the login attempt.
  - IP reputation: after a series of failures the login flow is closed for that IP (the page shows "Not Found") and opens
    again over time. `users.sh blocks` shows who is blocked, `users.sh blocks clear <name|IP>` lifts it.
  - Without the second factor a password gives nothing.
- **Password strength** at enrollment: at least 12 characters, zxcvbn score >= 3.
- **The Authentik token API is closed from outside** (Caddy answers 403); `users.sh` talks to it from inside Docker.

## Importing existing password accounts (`LOGIN_MODE=both`)

If the server already has Matrix accounts with MAS passwords (for example, it ran without Authentik before), move them
without anyone losing access:

1. `keys.sh set LOGIN_MODE` -> `both` and restart: MAS passwords and Authentik both work.
2. **[Home]** `bash $DATA_ROOT/stack/scripts/users.sh migrate` — creates an Authentik account with the same name and a
   temporary password for everyone who already exists in Matrix. Hand the passwords over in person.
3. Each person signs in with "Sign in with a passkey", uses the temporary password, sets up a passkey — and is in the
   **same** Matrix account (MAS links it by name), chats intact.
4. When `users.sh user list` shows a second factor for everyone: `keys.sh set LOGIN_MODE` -> `passkey` and restart.

> **Why `migrate` comes before any invitation.** MAS links an Authentik login to an existing Matrix account **by name**
> (`on_conflict: set`). If an existing member had no Authentik account yet, a newcomer with an invitation could register
> that name and get into their chats. `migrate` reserves all existing names in Authentik first.

If something does not work: [troubleshooting.md](../ops/troubleshooting.md), section "Login through Authentik".
