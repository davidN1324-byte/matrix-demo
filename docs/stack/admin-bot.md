# Admin bot in Element

[← Contents](../../README.md) · Back: [Security](security.md)

The bot `@adminbot:<DOMAIN>` is a private encrypted chat in Element through which an administrator does the same as
`users.sh`: invitations, member list, locking, password resets, deletion, sessions, brute-force blocks.
It works from a phone or a PC, no terminal needed.

```
Administrator's Element ──► encrypted room ──► admin-bot container (home, backend network: no internet, no ports)
                                                  ├─► Authentik API: invitations, members, brute-force blocks
                                                  └─► MAS admin API: locking, sessions, deactivation
```

Implementation: Python 3.12 + [mautrix](https://github.com/mautrix/python) with end-to-end encryption (python-olm),
code in `stack/bot/adminbot/`, network-free logic covered by unit tests (`stack/bot/tests/`). The container runs with a
read-only filesystem, no capabilities, `no-new-privileges`, as UID 10001.

## Protection

A command runs only if **everything** matches:

| Layer | What is checked |
| --- | --- |
| Who | the sender is in `BOT_ADMINS` in `.env`. Everyone else gets no reply at all |
| Where | the bot's private room with that administrator; if a stranger appears, commands are refused |
| Which device | the message is encrypted, and the Element session is **verified** by you (cross-signing, as for reading old chats). A new unverified login gives no control |
| Code | the bot is closed until a **6-digit code** from an authenticator app arrives (a separate entry, not the Authentik one). A code opens the bot for **15 minutes**; the same code never works twice |
| Code guessing | 3 wrong codes -> the bot is closed for that administrator for 15 minutes, the other administrators get a warning |
| Dangerous actions | `add`, `reset`, `unlock`, `delete` run after a **`yes`** reply within 60 seconds. From menu buttons **everything** that changes something needs confirmation (also `lock`, `logout`, `revoke`, `unblock`) |
| Buttons | Element sends reactions **unencrypted** (Element X, Web and Desktop all do), so a tap is only navigation and reading: menu, lists, card, status. The bot's replies are readable only by your verified devices anyway. A change is confirmed by a **message** `yes` or ✅ (encrypted, device checked), not by a reaction. The bot must be opened with a code; a menu lives 15 minutes and works only for whoever received it |
| Temporary passwords | the bot deletes a message with a password after 10 minutes |
| Hands off itself | the bot does not change bot administrators, `ADMIN_USER`, `akadmin` or itself: only `users.sh` on the server can |
| Audit log | every action goes to `$DATA_ROOT/bot/audit.log` (who, what, result); `users.sh bot status` shows the latest |

A stolen phone with Element open gives no control: the authenticator-app code is needed too. What the bot deliberately
cannot do: `user purge` (it stops Synapse), change administrators, keys, the VPS.

## Enable

1. Every future bot administrator has logged in to Matrix (Element) at least once: the bot writes only to existing accounts.
2. **[Home]** who controls the bot:
   ```bash
   S=$DATA_ROOT/stack/scripts
   bash $S/keys.sh set BOT_ADMINS          # e.g.: admin-1a2b3c,alice
   ```
3. **[Home]** bot account, token, profile `bot`:
   ```bash
   bash $S/users.sh bot setup
   ```
4. **[Home]** a code for each administrator (a QR code is shown; without `qrencode` — a key to enter by hand):
   ```bash
   apt install -y qrencode        # once, for the QR code
   bash $S/users.sh bot totp alice
   ```
   In the app (Aegis, Google Authenticator, 2FAS): "+" -> scan the QR. An entry `adminbot-<DOMAIN>` appears.
   Clear the screen afterwards (`clear`): the key must not stay visible.
5. **[Windows]** `.\stop.ps1`, then `.\start.ps1` (post-install `n`).
   Linux: `systemctl restart matrix-stack`. The first build of the bot image takes 1–3 minutes.
6. **Element:** within a minute an invitation from **"Admin bot"** (avatar — a robot head) arrives — accept it. The bot says hello.
7. Make sure your session is verified: Element -> Settings -> Sessions -> current session "Verified".
   If not — "Verify" (with another device or the recovery key).
8. Send the code from the app -> "🔓 Open for 15 minutes" and a menu with buttons (below). Command list: `help`.

Check: **[Home]** `bash $S/users.sh bot status` (container `running healthy`, every administrator has "code: yes" and a
room) and `check.sh` — the line "admin bot: running".

## Buttons (reactions)

After the code the bot sends a menu with reactions under it. **Tap a reaction** — the bot answers with the next step.
Typed commands keep working.

```
🔓 Open for 15 minutes.
📨 invite            -> 1️⃣ 1 person, 2 days · 2️⃣ 1 person, 7 days · 3️⃣ several people, 7 days
👥 users             -> a table of 8 people: 1️⃣…8️⃣ — card, ◀️ ▶️ — pages
                        card: 📱 sessions · 🚪 logout · 🔒 lock / 🔓 unlock · 🔑 reset · 🗑️ delete
📋 invites           -> 1️⃣… — revoke
🛡️ blocks            -> 🧹 lift all blocks
🩺 status            -> 🔄 refresh
🔒 close
🏠 — the menu again (under every reply)
```

Before a change the bot asks "⚠️ Run 'lock ivan'?" — **send as a message** `yes` or ✅ within 60 seconds. Cancel — the ❌
reaction under the request. A ✅ **reaction** cannot confirm, on phones too: Element does not encrypt reactions, and
someone with access to the server could forge one.
A menu older than 15 minutes or from before a bot restart does not work: the bot replies "⌛ This menu has expired" with 🏠.
New menu: `menu`.

## Commands

Case does not matter.

| Command | What it does |
| --- | --- |
| `help` (`?`) | command list |
| `menu` | the menu with reaction buttons |
| `invite [days] [multi]` | invitation link: by default for 1 person, 2 days; `invite 7`, `invite 1 multi` |
| `invites` / `revoke <ID>` | active links / revoke |
| `qr <ID>` | the invitation's QR code as an image — point a phone camera at it (like the link: show in person, do not publish). Under the `invite` reply — the 📷 button |
| `users [page]` | name, active, second factor (passkey / app / recovery), last login; 8 per page |
| `user <name>` | card: login, Matrix, sessions, second factor — and action buttons |
| `sessions <name>` | the member's Matrix devices |
| `logout <name>` | end all sessions (login stays) |
| `lock <name>` | close login and end sessions — at once, without confirmation |
| `unlock <name>` ⚠️ | restore login |
| `add <name>` ⚠️ | a member without an invitation: temporary password (the message is deleted after 10 minutes) |
| `reset <name>` ⚠️ | lost phone: new password, keys and codes deleted, sessions ended |
| `delete <name>` ⚠️ | for good, like `users.sh user delete`: login closed, removed from rooms; the name stays reserved (to give it to someone else — `users.sh user release` on the server: it checks room rights). Once a minute the bot reserves names of deleted members that have no Authentik record |
| `blocks` / `unblock <name\|IP\|all>` | who is blocked after wrong passwords / lift |
| `status` | are Synapse, MAS, Authentik responding |
| `clear` | delete all messages in the chat with the bot, **notifications too**; the bot stays open. Message only, no button |
| `close` | close the bot now, without waiting 15 minutes |

⚠️ — the bot asks "Run …?", send `yes` or ✅ as a message within 60 seconds (a ✅ reaction does not count);
any other message or the ❌ reaction cancels.

## Notifications

The bot writes to **all** administrators from `BOT_ADMINS` by itself (in their rooms; no code needed). Checked once a minute.

| Message | When |
| --- | --- |
| 👤 New member: 'ivan' (button 👤 — card) | a member appeared in Authentik (invitation, `add`, `users.sh`) |
| ❌ Synapse / MAS / Authentik is not responding -> ✅ up again (how long it was down) | 2 failed checks in a row (≈2 minutes): an ordinary restart raises no alarm. If Synapse is down, the message arrives when it is back |
| ❌ Backup failed: reason -> ✅ succeeds again | the result of each backup (profile `backup`) |
| ⚠️ Backup has not run since … | longer than two intervals (`BACKUP_INTERVAL_MIN`) + 30 minutes. After a start the bot waits 30 minutes for the first backup check, after the PC slept — an interval + 30 minutes; a backup error is reported at once. Without the `matrix-backup` partition the backup profile is off for that run — and there are no backup notifications |
| 🔑 Authentik administrator login 'akadmin' / `ADMIN_USER` from IP … | logins of these accounts (panel `/if/admin/`, Matrix login). One login gives several events in Authentik — the bot writes one message per "name + IP" and does not repeat it for 10 minutes |
| 🛡️ Login closed after wrong passwords: 'ivan' from IP … | the score reached -5. Many names at once — one "looks like brute force" message. If what was typed is not a member name (spaces, `;`, `$`, capitals …), the bot neither shows it nor puts it into a command: nobody can smuggle their own command into a root terminal. Look at `blocks`, and do not copy names from there into a terminal |

Under alarm notifications (❌ ⚠️ 🔑 🛡️, 3 wrong codes) the bot immediately sends a **reply** — a service message
"🛠 On the server …" with ready-made commands (with the real path to `stack/scripts`), for example:

```
🔑 Authentik administrator login 'admin-1a2b3c' from IP 203.0.113.7 … If it was not you — commands below.
  └ 🛠 On the server (Windows: wsl -d selfhosted, then mx; Linux: mx):
    # latest logins: time, name, IP
    bash /mnt/wsl/matrix/stack/scripts/users.sh logins
    # not you: new password, delete keys and codes of 'admin-1a2b3c', end sessions
    bash /mnt/wsl/matrix/stack/scripts/users.sh user reset admin-1a2b3c
```

After a restart the bot neither repeats old notifications nor misses new ones (state — `$DATA_ROOT/bot/notify.json`).
The very first check (a minute after enabling) remembers all members; those registered in the last 15 minutes are still
reported. Whether the checks run — the `status` command: the line "Notifications: last check …".
The bot reads the backup result from `$DATA_ROOT/status/backup` (only a time and ok/error; database dumps are not available to the bot).

## Auto-deletion of messages

To keep the history clean (and codes, replies, links out of the chat), the bot deletes messages in its rooms by itself —
both its own and yours (commands, codes, reactions):

| What | When it is deleted |
| --- | --- |
| commands, codes, replies, menus, reactions | after `BOT_AUTODELETE_MIN` minutes (default **30**) |
| `close` / 🔒 | **at once**, everything except notifications; only "🔒 Bot closed" stays |
| notifications (❌ ⚠️ 🔑 🛡️ 👤 ✅) and the reply with commands | after a day — so they are not missed; read them — delete at once: `clear` |
| `clear` | **at once** everything, notifications too, only in your chat with the bot |
| a message with a temporary password | after 10 minutes; if that fails — retried every 2 minutes for a day |

A pass runs 5 minutes after the previous one, the first 2 minutes after the bot starts (it reads the whole history). A
message usually goes within `BOT_AUTODELETE_MIN` + 5 minutes. While the PC is off, nothing is deleted. With many old
messages, the first 10 go at once, then about one every 3 seconds (100 — about 5 minutes): the Synapse rate limit is
shared with the bot's replies.

**Old messages are not deleted?** Send `status`: the "Auto-deletion" line — check time, how many were deleted and how
many failed. Reason — **[Home]** `docker logs --since 24h matrix-admin-bot-1 2>&1 | grep -E 'auto-deletion|deletion'`.
Notifications are kept for a day — that is not an error (to delete earlier — `clear`). If you left the room and the bot
created a new one, it cannot clean the old one (it left it): delete it in Element. Change the period:
**[Home]** `keys.sh set BOT_AUTODELETE_MIN` (15, 30, … up to 1440; `0` — never), restart the stack.

`clear` works when the bot is opened with a code, also with `BOT_AUTODELETE_MIN=0`. Only what arrived **before** the
`clear` itself is deleted: a newer notification stays. Other administrators keep their copies of notifications, and
`audit.log` keeps its records. There is deliberately no button: reactions are not encrypted, and a forged one could wipe a
break-in notification. Deleted messages cannot be restored.

Element shows "Message deleted" in place of a deleted one. To hide it: Element Web / Desktop -> Settings -> Preferences ->
"Show a placeholder for removed messages" — off. In Element X the placeholders cannot be turned off.

## Maintenance

| What | How |
| --- | --- |
| Add / remove an administrator | `keys.sh set BOT_ADMINS` (the whole list again), `users.sh bot totp <name>` for a new one, restart the stack |
| Lost the phone with the code app | **[Home]** `users.sh bot totp <name>` -> "Create a new one" `y`: the old code stops working |
| You reset your encryption keys in Element ("Reset keys", a new device without the old ones) | the bot stops trusting your devices: "⛔ … unverified device". **[Home]** `users.sh bot trust-reset <name>` |
| Where the bot's data lives | `$DATA_ROOT/bot` (UID 10001 only): `token`, encryption keys (`crypto.db`), codes (`totp/`), `audit.log`. The backup has everything except the log |
| Turn it off | `keys.sh set COMPOSE_PROFILES` — remove `bot`, restart. To revoke the token completely: **[Home]** `docker exec matrix-mas-1 mas-cli manage --config /config/config.yaml kill-sessions adminbot` and `rm $DATA_ROOT/bot/token` (to enable again — `users.sh bot setup`) |

## If it does not work

| Symptom | What to do |
| --- | --- |
| No invitation from the bot | `users.sh bot status`: is the container running? room "none yet" — the administrator has never logged in to Matrix; log in and wait up to 10 minutes. Logs: `docker logs --tail 30 matrix-admin-bot-1` |
| The bot is silent | `users.sh bot status` -> container; is your name in `BOT_ADMINS`? Are you writing in the "Admin bot" room, not another one? |
| "Unable to decrypt" on the bot's replies | your current session is not verified: the bot encrypts replies only for verified devices. Verify the session (step 7) |
| "⛔ … unverified device" | the same: verify the session; if keys were reset — `users.sh bot trust-reset <name>` |
| "No code set up" | `users.sh bot totp <name>` |
| No buttons under a message | the bot hit the Synapse message limit (many taps in a row): wait half a minute and type `menu` or a command |
| No 🔑 about an administrator login | **[Home]** `users.sh logins`: is that login there and with which name. The bot reports only `akadmin` and `ADMIN_USER`, not other bot administrators |
| No notifications | `status` -> the "Notifications" line: last check time (not older than 2 minutes) and errors. Logs: `docker logs matrix-admin-bot-1 2>&1 \| grep notification` |
| "⌛ This menu has expired" | the menu is older than 15 minutes or the bot restarted: tap 🏠 or type `menu` |
| "❌ Wrong code" with a correct code | the phone clock: turn on "Network time". A code is valid 30 seconds (±30) |
| "⛔ 3 wrong codes" | wait 15 minutes; if it was not you — `users.sh user lock <name>` on the server and `users.sh bot totp <name>` |
| `admin bot: not syncing` in `check.sh` | `docker logs --tail 50 matrix-admin-bot-1`: "no … token" — `users.sh bot setup`; "BOT_ADMINS … empty" — `keys.sh set BOT_ADMINS`; "Synapse is not responding, waiting…" — the bot is fine and continues by itself once Synapse answers: see `docker ps` and `docker logs --tail 50 matrix-synapse-1` |
