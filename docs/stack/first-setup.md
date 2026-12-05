# First setup

[← Contents](../../README.md) · Next: [Members and invitations](users.md)

The stack is running, `post-install.sh` has run, `check.sh` shows no `[FAIL]`, certificates are production (not staging).

## 1. Your account

`post-install.sh` created the administrator `ADMIN_USER` (`@admin-xxxxxx:<DOMAIN>`) in Authentik and printed a
**temporary password**. Lost it: **[Home]** `bash $DATA_ROOT/stack/scripts/users.sh user reset <ADMIN_USER>`.

1. Sign in to Element ([clients/](../clients/README.md)): server `<DOMAIN>` -> "Sign in" -> `id.<DOMAIN>` opens ->
   name `ADMIN_USER` and the temporary password.
2. Authentik asks for a **second factor**: choose "passkey" (fingerprint, face or PIN of the phone/PC).
   If the device cannot do that — an authenticator app (Aegis, Google Authenticator).
3. You are back in Element. Open `https://id.<DOMAIN>/if/user/`:
   - change the temporary password;
   - add a **second passkey** on another device (phone + PC): with a passkey, login is passkey-only — the password and
     recovery codes no longer work for you, and the only fallback is the second passkey.
4. Element offers to **save a recovery key** — store it outside the phone (password manager, paper):
   without it, chat history cannot be decrypted on a new device.

This is a service account. For everyday use it is nicer to register yourself with an invitation (item 3) under a normal name.

Authentik panel: `https://id.<DOMAIN>/if/admin/`, name `akadmin`, initial password — `keys.sh authentik`.
On the first login set up a passkey there too and change the password ([passkeys.md](passkeys.md#authentik-panel)).

## 2. Test calls

Call from a phone (mobile data, not home Wi-Fi) to the computer: voice, video, screen sharing from the computer.
Group call: a room with 3+ members -> the video call button. Problems: [ops/calls.md](../ops/calls.md).

## 3. The first invitation

**[Home]**
```bash
bash $DATA_ROOT/stack/scripts/users.sh invite create
```
Send the link to the person together with the guide [clients/](../clients/README.md).
With the link they choose a name and a password and set up a passkey (if the device cannot — an authenticator app
and recovery codes). Then they land in the chat right away.
The link is for one person and valid for 2 days. Details: [users.md](users.md).

## 4. Admin bot (optional)

Invitations and members right from Element, on a phone: [admin-bot.md](admin-bot.md#enable). It is enabled separately
and off by default.
