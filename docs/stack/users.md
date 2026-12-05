# Members and invitations

[← Contents](../../README.md) · Back: [First setup](first-setup.md) · Next: [Passkeys](passkeys.md)

Registration is **invitation-only**: you create a link, the person opens it, chooses a name and a password and sets up
a passkey or an authenticator app. Without a link nobody can register. The server has no email.
Login and the second factor: [passkeys.md](passkeys.md).

## Invitations, [Home]
```bash
S=$DATA_ROOT/stack/scripts
bash $S/users.sh invite create                 # one person, 2 days
bash $S/users.sh invite create --days 7        # one person, a week
bash $S/users.sh invite create --multi --days 1   # several people for a day (revoke it afterwards)
bash $S/users.sh invite list                   # active ones
bash $S/users.sh invite revoke <ID>            # revoke: registered members stay
```
A link like `https://id.<DOMAIN>/if/flow/matrix-enrollment/?itoken=…` is a pass. Hand it over in person or in a secure
chat, never publish it. A single-person invitation stops working **when an account is created with it**, not when the
link is opened: a typo, a restart, a closed tab — the same link keeps working until it expires. If two people use one
link, only the first gets an account (the invitation is deleted atomically by the `matrix-enrollment-invite-once` policy).

**A mistake on the login page** (wrong second-factor method, wrong action) — the footer link **"Start over"** cancels what
was started and opens login again. Chose "passkey" but wanted an app (or the other way round) — the footer link
**"Other sign-in method"** shows the choice again (after enrollment or login; if not logged in, login opens).

## Members, [Home]
```bash
bash $S/users.sh user list            # name, active, second factor (passkey / app / recovery), last login
bash $S/users.sh user add ivan        # without an invitation: temporary password; sets up a passkey on login
bash $S/users.sh user reset ivan      # lost phone: new password, keys and codes deleted, sessions ended
bash $S/users.sh user lock ivan       # abuse / stolen phone: login closed, sessions ended
bash $S/users.sh user unlock ivan
bash $S/users.sh user delete ivan     # for good: login closed, removed from rooms; the name stays reserved
bash $S/users.sh user release ivan    # give a deleted member's name to someone else (see below)
bash $S/users.sh user purge ivan      # erase completely, as if never there (see below)
bash $S/users.sh blocks               # brute-force protection: who is blocked after wrong passwords
bash $S/users.sh blocks clear alice   # lift a block (name or IP)
bash $S/users.sh logins               # latest logins in Authentik: time, name, IP
bash $S/users.sh user reserve-freed   # reserve names of deactivated accounts that have no Authentik record
bash $S/users.sh admin-token          # token for the Synapse admin panel
```
The same actions (except `purge`) are available from Element through the admin bot: [admin-bot.md](admin-bot.md).

Hand temporary passwords over in person. The person can change it at `https://id.<DOMAIN>/if/user/`.
The Matrix account (`@ivan:<DOMAIN>`) appears on the first login.

`user delete` asks for the name as confirmation and cannot be undone: the Authentik login is closed (keys and codes
deleted), and `@ivan:<DOMAIN>` leaves all rooms, its sessions and devices (encryption keys) are wiped. **The name `ivan`
stays reserved:** Authentik keeps an inactive record (path `users/deleted`, hidden from `user list`), and enrollment and
`user add` refuse that name. Otherwise a new person would get the previous `@ivan:<DOMAIN>` address — together with its
moderator and administrator rights in rooms — and would look like the previous owner to everyone.
A member who never logged in to Matrix (no address yet) is deleted completely — the name is free.
To give a deleted member's name to someone else — `user release` (below).
The person may come back — use `user lock` instead of deleting.

### Give a deleted member's name to someone else (`user release`)

Moderator and administrator rights are stored in each room **per address** `@nickname:<DOMAIN>`, not in the account:
neither `user delete` nor `user purge` erases them. A new `nickname` would get them as soon as they are invited to such a room.
`user release nickname` first looks for rooms (with someone still in them) where `@nickname` still has rights:
- **a level above the default** — another room administrator demotes `@nickname` in Element: Room settings -> Roles &
  Permissions -> `@nickname` -> "Default". Then `user release nickname` again;
- **no other administrator in the room** — the rights cannot be removed: Synapse's `make_room_admin` works only through
  an administrator who is in the room now, and the deleted member has left all rooms;
- **creator of a version 12 room** — creator rights are not part of the power levels and can never be removed.

In the last two cases — a different name for the new person (or the members move to a new room and nobody stays in the
old one). Bans of `@nickname` are shown for information: the new person cannot enter those rooms until the ban is lifted.
No rights — `user release` runs the full deletion (`user purge`, below), and the name is free. A member who never
logged in to Matrix — the name is freed at once. The check only reads the Synapse database (`stack/sql/rights-synapse-user.sql`).

History stays: old messages of the previous `nickname` are shown under the same address, and in old chats the new
person cannot be told apart from the previous one (those who verified the previous one see "keys changed"). Warn the contacts.

The **same** person came back — the rights and the history are theirs: `user purge nickname`, then `user add nickname`.

### Full deletion (`user purge`)

Erases the person from Authentik, MAS and Synapse directly in the databases: the name `ivan` can be issued again.
Room rights (per address) are **not** erased: if there are any, `purge` lists them and suggests `user release` — use that
for a different person. Synapse and MAS stop for about a minute; before deleting, a database dump is saved to
`$DATA_ROOT/dumps/before-purge-ivan-<date>-{mas,synapse}.sql.gz`. Confirmation — type `DELETE ivan`.

The dump keeps everything about the person (for `purge-undo`) and also goes into the backup. To erase all traces, delete
`$DATA_ROOT/dumps/before-purge-ivan-*` by hand; the backup drops them by itself after `BACKUP_KEEP_HOURS` (48 h).

Changed your mind — **[Home]** `bash $S/users.sh user purge-undo ivan`: the Synapse and MAS databases go back to the dump
taken before the deletion (everything that changed in Matrix since then is rolled back too), then `users.sh user add ivan`.

## Change a password

- **A member / your `ADMIN_USER`:** log in at `https://id.<DOMAIN>/if/user/` -> "Change password". Passkeys stay.
- **Forgot the password and has no passkey:** `users.sh user reset <name>` (new temporary password; keys and codes deleted).
- **`akadmin` (Authentik panel):** log in at `https://id.<DOMAIN>/if/user/` as `akadmin` -> "Change password".
  `keys.sh authentik` shows only the **initial** password; after a change it no longer works.

## Lost phone

1. If there is a second passkey (or, without passkeys, recovery codes) — the person logs in with it and removes the lost
   device at `https://id.<DOMAIN>/if/user/`. No administrator needed.
2. Otherwise — `users.sh user reset <name>`: hand over the new temporary password, the person sets up a new key on login.
3. The phone may be in someone else's hands — first `users.sh user lock <name>` (its Element sessions end).
4. Chat history on the new device is unlocked with the Element **recovery key**. Only the person has it; the server does not.

## Synapse admin panel

`keys.sh set COMPOSE_PROFILES` (add `admin`), restart. On this PC: `http://127.0.0.1:8088`,
server address `http://127.0.0.1:8088`, login with the token from `users.sh admin-token`. From outside, the panel and
the admin API are closed. Authentik panel (`akadmin`): [passkeys.md](passkeys.md#authentik-panel).
