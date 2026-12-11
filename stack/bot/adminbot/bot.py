"""Admin bot: an encrypted private room with each administrator from BOT_ADMINS.

A command runs only if EVERYTHING matches:
  1. the sender is an administrator from BOT_ADMINS, the room is their room with the bot, nobody else is in it;
  2. the message is encrypted, and the sender's device is verified by the sender (cross-signing, "verified session");
  3. the bot is opened with an authenticator-app code (TOTP, 15 minutes); 3 wrong codes — closed for 15 minutes, the others are notified;
  4. a dangerous action is confirmed with a "yes" message (or ✅) within 60 seconds.
Reaction buttons (menus.py): Element X (matrix-rust-sdk) and Element Web/Desktop (matrix-js-sdk) send reactions unencrypted,
so a tap is only navigation and reading (bot replies are readable only by verified devices anyway). Any
change waits for a "yes" / ✅ message (it is encrypted). Under a request the bot puts only ❌ (cancel); a ✅ reaction
would count only if it arrived encrypted from a verified device.
Messages from others get no reply.
The bot declines invitations to other rooms."""

from __future__ import annotations

import asyncio
import hashlib
import html
import json
import logging
import os
import time
from pathlib import Path

import aiohttp
from mautrix.client import Client, InternalEventType
from mautrix.crypto import OlmMachine
from mautrix.crypto.store.asyncpg import PgCryptoStateStore, PgCryptoStore
from mautrix.api import Method, Path as ApiPath
from mautrix.errors import MatrixConnectionError, MatrixRequestError, MLimitExceeded, MNotFound
from mautrix.crypto.attachments import encrypt_attachment
from mautrix.types import (
    EventType,
    ImageInfo,
    MediaMessageEventContent,
    Format,
    InReplyTo,
    RelatesTo,
    TextMessageEventContent,
    MessageEvent,
    ReactionEvent,
    MessageType,
    RelationType,
    RoomCreatePreset,
    StateEvent,
    TrustState,
    UserID,
)
from mautrix.util.async_db import Database

from . import cleanup, commands, menus, notify, totp, waiting
from .actions import Actions, Refused, Reply
from .backends import MAS, ApiError, Authentik, health
from .gate import Gate

log = logging.getLogger("adminbot")
DATA = Path(os.environ.get("BOT_DATA", "/data"))
HEARTBEAT = Path("/tmp/heartbeat")
BOT_USER = "adminbot"
BOT_NAME = "Admin bot"  # name in Element and room name
AVATAR = Path(__file__).with_name("avatar.png")  # bot avatar (a robot head), set on start if changed
MAX_AGE_MS = 120_000  # old commands (sent while the bot was off) are not executed
ROOM_CHECK_SEC = 600
REDACT_AFTER_SEC = 600
REDACT_RETRY_SEC = 120  # a temporary password was not deleted — retry in 2 minutes
WATCH_SEC = 60  # notifications: checked once a minute
CLEAN_SEC = 5 * 60  # auto-deletion: a pass over room histories every 5 minutes
BACKUP_STATUS = Path("/status/backup")  # written by backupd.sh (result only, no secrets); read-only for the bot
MIN_TRUST = TrustState.CROSS_SIGNED_TOFU


def _env(name: str) -> str:
    v = os.environ.get(name, "").strip()
    if not v or v == "CHANGE_ME":
        raise SystemExit(f"ERROR: {name} is empty (users.sh bot setup)")
    return v


class Store:
    """Small state files in /data (volume $DATA_ROOT/bot)."""

    def __init__(self, root: Path) -> None:
        self.root = root

    def _read(self, name: str, default):
        try:
            return json.loads((self.root / name).read_text())
        except (OSError, ValueError):
            return default

    def _write(self, name: str, value) -> None:
        tmp = self.root / f".{name}.tmp"
        tmp.write_text(json.dumps(value, ensure_ascii=False))
        os.chmod(tmp, 0o600)
        tmp.replace(self.root / name)

    rooms = property(lambda self: self._read("rooms.json", {}))

    def set_rooms(self, rooms: dict) -> None:
        self._write("rooms.json", rooms)

    def avatar(self) -> dict:
        return self._read("avatar.json", {})

    def set_avatar(self, value: dict) -> None:
        self._write("avatar.json", value)

    def notify_state(self) -> dict:
        return self._read("notify.json", {})

    def set_notify_state(self, value: dict) -> None:
        self._write("notify.json", value)

    def alerts(self) -> dict:
        return self._read("alerts.json", {})

    def set_alerts(self, value: dict) -> None:
        self._write("alerts.json", value)

    def redactions(self) -> list:
        return self._read("redact.json", [])

    def set_redactions(self, items: list) -> None:
        self._write("redact.json", items)

    def totp_secret(self, admin: str) -> str | None:
        try:
            s = (self.root / "totp" / admin).read_text().strip()
            return s or None
        except OSError:
            return None

    def audit(self, admin: str, action: str, result: str) -> None:
        p = self.root / "audit.log"
        try:
            if p.exists() and p.stat().st_size > 5_000_000:
                p.replace(self.root / "audit.log.1")
            line = json.dumps({"time": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "admin": admin,
                               "action": action, "result": result}, ensure_ascii=False)
            with open(p, "a", encoding="utf-8") as f:
                f.write(line + "\n")
            os.chmod(p, 0o600)
        except OSError:
            log.exception("audit.log: write failed")


class AdminBot:
    def __init__(self) -> None:
        self.domain = _env("DOMAIN")
        self.admins = [a.strip().lower() for a in _env("BOT_ADMINS").split(",") if a.strip()]
        bad = [a for a in self.admins if not commands.NAME_RE.match(a)]
        if bad:
            raise SystemExit(f"ERROR: BOT_ADMINS: invalid names {bad}")
        self.admin_user = os.environ.get("ADMIN_USER", "").strip()
        # path to the scripts on the server — for commands in notifications (the folder is not in the container)
        self.scripts = os.environ.get("HOST_DATA_ROOT", "").rstrip("/") + "/stack/scripts" \
            if os.environ.get("HOST_DATA_ROOT") else "$DATA_ROOT/stack/scripts"
        self.mxid = UserID(f"@{BOT_USER}:{self.domain}")
        self.store = Store(DATA)
        self.gate = Gate()
        self.menus = menus.MenuBook()
        self.confirm_eid: dict[str, str] = {}  # the "Run …?" message with ✅ ❌ for the pending action
        self.locks: dict[str, asyncio.Lock] = {a: asyncio.Lock() for a in self.admins}
        self.seen: dict[str, float] = {}
        self.warned: dict[str, float] = {}
        self.services = notify.ServiceWatch()
        self.renamed: set[str] = set()
        self.autodelete = cleanup.parse_minutes(os.environ.get("BOT_AUTODELETE_MIN"))  # 0 — off
        self.clean_locks: dict[str, asyncio.Lock] = {}
        self.close_waiting: dict[str, int] = {}  # how many `close` / `clear` wait or clean the room: the background pass yields
        self.clean_floor: dict[str, int] = {}  # pass boundary (ms); after the bot starts — the whole history
        self.last_clean: dict[str, tuple] = {}  # result of the last pass — for status
        self.msg_ts: dict[str, int] = {}  # time of the administrator's last message (ms) — the boundary for clear
        self.backup_quiet = 0.0
        self.prev_watch: float | None = None
        self.retry_at: dict[str, float] = {}  # event_id of a temporary password -> when to retry the deletion
        self.tasks: set[asyncio.Task] = set()  # references to background tasks: without them Python may collect them
        self.backup_on = "backup" in os.environ.get("BOT_PROFILES", "").split(",")
        try:
            self.backup_interval = max(5, int(os.environ.get("BACKUP_INTERVAL_MIN", "60")))
        except ValueError:
            self.backup_interval = 60

    def admin_of(self, user_id: str) -> str | None:
        for a in self.admins:
            if user_id == f"@{a}:{self.domain}":
                return a
        return None

    # ---------- start ----------
    async def run(self) -> None:
        token = (DATA / "token").read_text().strip() if (DATA / "token").exists() else ""
        if not token:
            raise SystemExit("ERROR: no $DATA_ROOT/bot/token — run: bash users.sh bot setup")
        self.http = aiohttp.ClientSession()
        self.actions = Actions(
            self.http,
            Authentik(self.http, _env("AUTHENTIK_TOKEN")),
            MAS(self.http, _env("MAS_ADMIN_CLIENT_ID"), _env("MAS_ADMIN_CLIENT_SECRET")),
            self.domain,
            protected={*self.admins, BOT_USER, "akadmin", *([self.admin_user] if self.admin_user else [])},
        )
        # One database for both stores: mautrix remembers the current connection in a variable shared by all databases
        # (conn_var), and a room-cache query inside key handling would go to the wrong file ("no such table: mx_user_profile").
        # The tables do not overlap (crypto_* and mx_*, own version tables). crypto.db holds the bot's keys, do not touch it.
        db = Database.create(f"sqlite:{DATA}/crypto.db", upgrade_table=PgCryptoStore.upgrade_table)
        await db.start()
        await PgCryptoStateStore.upgrade_table.upgrade(db)
        old_state = DATA / "state.db"
        for p in (old_state, *(DATA / f"state.db{x}" for x in ("-wal", "-shm"))):
            if p.exists():  # a separate file in older versions; only a cache, mautrix fetches the members again
                p.unlink()
        state_store = PgCryptoStateStore(db)
        crypto_store = PgCryptoStore(account_id=self.mxid, pickle_key=_env("BOT_PICKLE_KEY"), db=db)

        client = Client(mxid=self.mxid, base_url="http://synapse:8008", token=token,
                        state_store=state_store, sync_store=crypto_store)
        who = await waiting.until_ok(client.whoami, (MatrixConnectionError, aiohttp.ClientError, asyncio.TimeoutError),
                                     log, "Synapse")
        if who.user_id != self.mxid or not who.device_id:
            raise SystemExit(f"ERROR: the token belongs to {who.user_id}, expected {self.mxid}")
        client.device_id = who.device_id
        await crypto_store.open()
        stored = await crypto_store.get_device_id()
        if stored and stored != who.device_id:
            log.warning("New bot device (%s instead of %s): encryption keys are created anew", who.device_id, stored)
            await crypto_store.delete()
        await crypto_store.put_device_id(who.device_id)
        crypto = OlmMachine(client, crypto_store, state_store)
        crypto.share_keys_min_trust = MIN_TRUST  # replies are readable only by verified devices
        client.crypto = crypto
        client.encryption_blacklist = set()  # mautrix does not encrypt reactions by default; the bot's buttons are encrypted too
        await crypto.load()
        await crypto.share_keys()
        await self._cross_sign(crypto, who.device_id)
        self.client = client

        try:
            await client.set_displayname(BOT_NAME)
        except Exception:  # noqa: BLE001 — the name is not essential
            log.warning("could not set the bot name")
        await self._set_avatar(client)
        client.add_event_handler(EventType.ROOM_MESSAGE, self.on_message)
        client.add_event_handler(EventType.REACTION, self.on_reaction)
        client.add_event_handler(EventType.ROOM_MEMBER, self.on_member)
        client.add_event_handler(InternalEventType.SYNC_SUCCESSFUL, self.on_sync)
        sync = client.start(None)
        log.info("Bot %s (device %s) started, administrators: %s", self.mxid, who.device_id, ", ".join(self.admins))
        await asyncio.gather(sync, self._room_loop(), self._redact_loop(), self._watch_loop(), self._clean_loop())

    async def _set_avatar(self, client: Client) -> None:
        """Bot avatar — avatar.png from the image. Uploaded only if the file changed (sha256) or the avatar was
        changed/removed; otherwise every start would add a new image to media_store."""
        try:
            data = AVATAR.read_bytes()
            sha = hashlib.sha256(data).hexdigest()
            saved = self.store.avatar()
            try:
                current = await client.get_avatar_url(self.mxid)
            except MNotFound:
                current = None
            if current and saved.get("sha") == sha and saved.get("mxc") == current:
                return
            mxc = await client.upload_media(data, mime_type="image/png", filename="adminbot.png")
            await client.set_avatar_url(mxc)
            self.store.set_avatar({"sha": sha, "mxc": str(mxc)})
            log.info("Bot avatar updated")
        except Exception:  # noqa: BLE001 — the avatar is not essential
            log.warning("could not set the bot avatar", exc_info=True)

    async def _cross_sign(self, crypto: OlmMachine, device_id: str) -> None:
        """Sign our own device (otherwise Element with "verified sessions only" does not encrypt for the bot)."""
        mark = DATA / f"cross-signed-{device_id}"
        if mark.exists():
            return
        key_file = DATA / "recovery-key"
        try:
            if key_file.exists():
                await crypto.verify_with_recovery_key(key_file.read_text().strip())
            else:
                key = await crypto.generate_recovery_key()
                key_file.write_text(key)
                os.chmod(key_file, 0o600)
            mark.write_text("ok")
            log.info("Bot device signed (cross-signing)")
        except Exception:  # noqa: BLE001
            log.exception("bot cross-signing is not set up: the bot works, but Element may show \"not verified\"")

    async def on_sync(self, _data) -> None:
        HEARTBEAT.touch()

    # ---------- rooms ----------
    async def _room_loop(self) -> None:
        while True:
            try:
                await self.ensure_rooms()
            except Exception:  # noqa: BLE001
                log.exception("room check")
            await asyncio.sleep(ROOM_CHECK_SEC)

    async def ensure_rooms(self) -> None:
        rooms = dict(self.store.rooms)
        joined = set(await self.client.get_joined_rooms())
        for a in self.admins:
            uid = UserID(f"@{a}:{self.domain}")
            rid = rooms.get(a)
            if rid:
                ok = rid in joined
                if ok:
                    try:
                        m = await self.client.get_state_event(rid, EventType.ROOM_MEMBER, uid)
                        ok = m.membership.value in ("join", "invite")
                    except MNotFound:
                        ok = False
                if ok:
                    await self._rename_room(rid)
                    continue
                log.info("%s left room %s: creating a new one", a, rid)
                if rid in joined:
                    await self.client.leave_room(rid)
                rooms.pop(a, None)
            try:
                await self.client.get_profile(uid)
            except MNotFound:
                log.info("%s has not logged in to Matrix yet: the room will be created after the first login", uid)
                continue
            rid = await self.client.create_room(
                preset=RoomCreatePreset.PRIVATE, is_direct=True, invitees=[uid], name=BOT_NAME,
                topic="Member management. Start with the authenticator-app code (6 digits), then \"help\".",
                initial_state=[{"type": "m.room.encryption", "state_key": "",
                                "content": {"algorithm": "m.megolm.v1.aes-sha2"}}],
            )
            rooms[a] = rid
            log.info("Room for %s: %s", a, rid)
        self.store.set_rooms(rooms)

    async def _rename_room(self, rid: str) -> None:
        """Keep the room name equal to BOT_NAME (checked once per start)."""
        if rid in self.renamed:
            return
        self.renamed.add(rid)
        try:
            cur = await self.client.get_state_event(rid, EventType.ROOM_NAME)
            if getattr(cur, "name", None) != BOT_NAME:
                await self.client.send_state_event(rid, EventType.ROOM_NAME, {"name": BOT_NAME})
        except MNotFound:
            await self.client.send_state_event(rid, EventType.ROOM_NAME, {"name": BOT_NAME})
        except Exception:  # noqa: BLE001 — the name is not essential
            log.warning("could not rename room %s", rid)

    async def on_member(self, evt: StateEvent) -> None:
        membership = evt.content.membership.value
        admin = self.admin_of(evt.state_key)
        if admin and membership == "join" and evt.prev_content.membership.value != "join" \
                and self.store.rooms.get(admin) == evt.room_id \
                and evt.timestamp > time.time() * 1000 - MAX_AGE_MS:
            await self.say(evt.room_id, "Hello! This is the admin bot. Send the authenticator-app code (6 digits), "
                                        "then \"help\". Commands are accepted only from a verified device.")
            return
        if evt.state_key != self.mxid or membership != "invite":
            return
        # Only the bot creates rooms: decline any invitation
        log.info("Invitation from %s to %s declined", evt.sender, evt.room_id)
        try:
            await self.client.leave_room(evt.room_id)
        except Exception:  # noqa: BLE001
            pass

    # ---------- messages ----------
    async def send(self, room_id: str, reply: Reply, admin: str | None = None) -> str:
        eid = await self._retry(lambda: self.client.send_text(room_id, reply.plain(), html=reply.html()))
        if reply.image:
            await self._send_image(room_id, reply.image, reply.image_size)
        if reply.secret:
            items = self.store.redactions()
            items.append([room_id, eid, time.time() + REDACT_AFTER_SEC])
            self.store.set_redactions(items)
        if reply.menu and admin:
            self.menus.add(eid, admin, reply.menu)
            await self._react(room_id, eid, [k for k, _ in reply.menu])
        return eid

    async def _send_image(self, room_id: str, png: bytes, size: tuple[int, int]) -> str:
        """PNG as an encrypted file (the bot's rooms are encrypted): the server holds only ciphertext, the key is in the event,
        which auto-deletion removes later."""
        cipher, file = encrypt_attachment(png)
        file.url = await self.client.upload_media(cipher, mime_type="application/octet-stream", filename="invite-qr")
        w, h = size
        content = MediaMessageEventContent(msgtype=MessageType.IMAGE, body="invite-qr.png", file=file,
                                           info=ImageInfo(mimetype="image/png", size=len(png), width=w, height=h))
        return await self._retry(lambda: self.client.send_message(room_id, content))

    async def _retry(self, call):
        """Send; on a Synapse rate limit (e.g. clear is running) — wait and retry. On a limit the message was not sent."""
        for n in range(1, 6):
            try:
                return await call()
            except MLimitExceeded:
                await asyncio.sleep(2 * n)
        return await call()

    async def _react(self, room_id: str, eid: str, keys: list[str]) -> None:
        """Put the buttons. Hit the Synapse message limit — wait; if that fails — buttons as text in the message."""
        for key in keys:
            for attempt in range(3):
                try:
                    await self.client.react(room_id, eid, key)
                    break
                except MLimitExceeded:
                    await asyncio.sleep(2.5 * (attempt + 1))
            else:
                log.warning("reactions under %s not set (Synapse rate limit)", eid)
                return

    async def say(self, room_id: str, text: str) -> None:
        await self.send(room_id, Reply(text))

    async def _redact_loop(self) -> None:
        while True:
            done = set()
            for room_id, eid, due in self.store.redactions():
                if max(due, self.retry_at.get(eid, 0)) > time.time():
                    continue
                # Failed (Synapse not responding, rate limit) — retry for a day, then ordinary auto-deletion applies
                if await self._redact_one(room_id, eid, "temporary password") == cleanup.OK \
                        or time.time() - due > cleanup.ALERT_KEEP_SEC:
                    done.add(eid)
                    self.retry_at.pop(eid, None)
                else:
                    self.retry_at[eid] = time.time() + REDACT_RETRY_SEC
            if done:  # the list may have grown during deletion: read it again, no await between read and write
                self.store.set_redactions([i for i in self.store.redactions() if i[1] not in done])
            await asyncio.sleep(30)

    def _verified(self, evt: MessageEvent) -> bool:
        meta = evt.get("mautrix") or {}
        if not meta.get("was_encrypted") or meta.get("forwarded_keys"):
            return False
        return meta.get("trust_state", TrustState.UNVERIFIED) >= MIN_TRUST

    async def _room_is_private(self, room_id: str, admin: str) -> bool:
        members = set(await self.client.get_joined_members(room_id))
        return members <= {self.mxid, UserID(f"@{admin}:{self.domain}")}

    def _admin_event(self, evt) -> str | None:
        """A fresh event from an administrator in their room, not processed yet; otherwise None (others get no reply)."""
        if evt.sender == self.mxid or evt.timestamp < time.time() * 1000 - MAX_AGE_MS:
            return None
        admin = self.admin_of(evt.sender)
        if admin is None or self.store.rooms.get(admin) != evt.room_id or evt.event_id in self.seen:
            return None
        now = time.time()
        self.seen = {k: v for k, v in self.seen.items() if v > now - 600}
        self.seen[evt.event_id] = now
        return admin

    async def _trusted(self, evt, admin: str) -> bool:
        """Encrypted by a verified device, nobody extra in the room."""
        if not self._verified(evt):
            now = time.time()
            if self.warned.get(admin, 0) < now - 300:
                self.warned[admin] = now
                if not (evt.get("mautrix") or {}).get("was_encrypted"):
                    msg = "⛔ The command arrived unencrypted and was not executed. Update Element and try again."
                else:
                    msg = ("⛔ The command arrived from an unverified device and was not executed. "
                           "Verify this session in Element (Settings -> Sessions -> Verify) and try again.")
                await self.say(evt.room_id, msg)
            self.store.audit(admin, "unverified-device", "ignored")
            return False
        if not await self._room_is_private(evt.room_id, admin):
            await self.say(evt.room_id, "⛔ There are strangers in the room: commands are not accepted.")
            return False
        return True

    async def on_message(self, evt: MessageEvent) -> None:
        admin = self._admin_event(evt)
        if admin is None:
            return
        content = evt.content
        if content.msgtype != MessageType.TEXT or not content.body:
            return
        if content.relates_to and content.relates_to.rel_type == RelationType.REPLACE:
            return  # an edit of an old message — not a command
        if not await self._trusted(evt, admin):
            return
        async with self.locks[admin]:
            self.msg_ts[admin] = evt.timestamp
            await self.handle(admin, evt.room_id, content.body.strip())

    async def on_reaction(self, evt: ReactionEvent) -> None:
        admin = self._admin_event(evt)
        if admin is None:
            return
        rel = evt.content.relates_to
        if rel.rel_type != RelationType.ANNOTATION or not rel.event_id or not rel.key:
            return
        # No "unencrypted" warning: Element (both X and Web/Desktop) sends all reactions that way. Whether a tap is
        # trustworthy (strong) decides only whether it may confirm a change.
        strong = self._verified(evt)
        if not await self._room_is_private(evt.room_id, admin):
            return
        async with self.locks[admin]:
            await self.handle_reaction(admin, evt.room_id, rel.event_id, rel.key, strong)

    async def handle_reaction(self, admin: str, room_id: str, target: str, key: str, strong: bool) -> None:
        g = self.gate
        if not g.is_open(admin):
            await self._unlock(admin, room_id, "")  # "bot closed, send the code" (or how long to wait)
            return
        key = menus.norm(key)
        if target == self.confirm_eid.get(admin):
            if key not in (menus.norm(menus.YES), menus.norm(menus.NO)):
                return
            if key == menus.norm(menus.YES) and not strong and g.has_pending(admin):
                # Do not reset the pending action: one can still answer with text
                await self.say(room_id, "✋ A reaction cannot confirm: Element does not encrypt reactions, including on "
                               "phones. Send a normal message: yes or ✅")
                return
            del self.confirm_eid[admin]
            action = g.take_pending(admin)
            if key == menus.norm(menus.NO):
                await self.say(room_id, "Cancelled.")
            elif action is None:
                await self.say(room_id, "⌛ 60 seconds passed — the action was cancelled. Try again.")
            else:
                await self.execute(admin, room_id, action)
            return
        cmd = self.menus.get(target, admin, key)
        if cmd is menus.STALE:
            if key in (menus.norm(menus.YES), menus.norm(menus.NO)):
                await self.say(room_id, "⌛ This confirmation has expired. Repeat the action.")
            else:
                await self.send(room_id, Reply("⌛ This menu has expired (older than 15 minutes or the bot restarted). New one:",
                                               menu=[(menus.HOME, commands.Command("menu"))]), admin)
            return
        if cmd is None:
            return  # a reaction not from a menu — just a reaction
        if not strong and cmd.name == "invite":
            cmd = cmd.confirmed()  # creates a link: from an unencrypted tap — only with confirmation
        if g.has_pending(admin):  # a new tap cancels the pending confirmation
            g.take_pending(admin)
            self.confirm_eid.pop(admin, None)
        await self.dispatch(admin, room_id, cmd)

    async def handle(self, admin: str, room_id: str, text: str) -> None:
        g = self.gate
        if not g.is_open(admin):
            await self._unlock(admin, room_id, text)
            return
        if g.has_pending(admin):
            action = g.take_pending(admin)
            self.confirm_eid.pop(admin, None)
            if commands.is_yes(text) and action is not None:
                await self.execute(admin, room_id, action)
            else:
                await self.say(room_id, "Cancelled.")
            return
        try:
            cmd = commands.parse(text)
        except commands.ParseError as e:
            await self.say(room_id, f"❓ {e}")
            return
        await self.dispatch(admin, room_id, cmd)

    async def dispatch(self, admin: str, room_id: str, cmd: commands.Command) -> None:
        g = self.gate
        if cmd.name == "help":
            await self.send(room_id, Reply(commands.help_text() + f"\n\nThe bot stays open for {g.open_for(admin) // 60} more min.",
                                           menu=[(menus.HOME, commands.Command("menu"))]), admin)
        elif cmd.name == "menu":
            text, menu = menus.main_text(f"The bot stays open for {g.open_for(admin) // 60} more min.")
            await self.send(room_id, Reply(text, menu=menu), admin)
        elif cmd.name == "invite_menu":
            text, menu = menus.invite_text()
            await self.send(room_id, Reply(text, menu=menu), admin)
        elif cmd.name == "close":
            g.close(admin)
            self.menus.forget(admin)
            self.confirm_eid.pop(admin, None)
            if self.autodelete:
                closed_ms = int(time.time() * 1000)
                eid = await self.send(room_id, Reply("🔒 Bot closed, the chat history is being cleared (notifications stay). "
                                                     "To continue — the authenticator-app code."))
                self._spawn(self.clean_room(room_id, all_now=True, keep={eid}, before_ms=closed_ms))
            else:
                await self.say(room_id, "🔒 Bot closed. To continue — the authenticator-app code.")
        elif cmd.name == "clear":
            # The boundary is the time of the "clear" itself: a notification that arrived later may be unseen — it stays
            before = self.msg_ts[admin]
            self.menus.forget(admin)
            self.confirm_eid.pop(admin, None)
            self.store.audit(admin, "clear", "started")
            eid = await self.send(room_id, Reply("🧹 Deleting all messages in this chat, notifications too. The bot stays "
                                                 "open, menu: menu"))
            self._spawn(self._clear(room_id, eid, before))
        elif cmd.confirm:
            g.set_pending(admin, cmd)
            eid = await self.send(room_id, Reply(f"⚠️ Run '{cmd.title()}'?\nSend as a message: yes or ✅ (a ✅ reaction "
                                                 "does not count). Cancel: tap ❌ or wait 60 seconds."))
            self.confirm_eid[admin] = eid
            await self._react(room_id, eid, [menus.NO])  # no ✅: reactions are not encrypted, they cannot confirm
        else:
            await self.execute(admin, room_id, cmd)

    def _spawn(self, coro) -> None:
        task = asyncio.create_task(coro)
        self.tasks.add(task)
        task.add_done_callback(self.tasks.discard)

    async def _clear(self, room_id: str, eid: str, before_ms: int) -> None:
        ok = await self.clean_room(room_id, all_now=True, keep={eid}, before_ms=before_ms, alerts_too=True)
        if not ok:
            await self.say(room_id, "⚠️ Not everything could be deleted. Repeat clear in a few minutes.")

    async def _unlock(self, admin: str, room_id: str, text: str) -> None:
        secret = self.store.totp_secret(admin)
        if secret and not totp.valid_secret(secret):
            await self.say(room_id, f"🔒 The code file of '{admin}' is damaged. On the server: bash users.sh bot totp {admin}")
            return
        if not secret:
            await self.say(room_id, f"🔒 No code set up for '{admin}' yet. On the server: bash users.sh bot totp {admin}")
            return
        if not commands.is_code(text):
            wait = self.gate.lockout_for(admin)
            msg = f"⛔ Closed after wrong codes for {wait // 60 + 1} more min." if wait else \
                "🔒 Bot closed. Send the authenticator-app code (6 digits)."
            await self.say(room_id, msg)
            return
        r = self.gate.try_code(admin, secret, text.strip())
        if r.ok:
            self.store.audit(admin, "unlock", "ok")
            text, menu = menus.main_text("🔓 Open for 15 minutes. Close earlier: 🔒 or \"close\".")
            await self.send(room_id, Reply(text, menu=menu), admin)
        elif r.lockout_started:
            self.store.audit(admin, "unlock", "lockout")
            await self.say(room_id, "⛔ 3 wrong codes: the bot is closed for you for 15 minutes.")
            await self.notify_others(admin, notify.Alert(
                f"⚠️ Admin bot: 3 wrong codes from '{admin}'. Access for them is closed for 15 minutes. "
                "If it was not them — commands below.", notify.code_fix(admin)))
        elif r.locked_for:
            await self.say(room_id, f"⛔ Closed after wrong codes for {r.locked_for // 60 + 1} more min.")
        else:
            self.store.audit(admin, "unlock", "bad-code")
            await self.say(room_id, f"❌ Wrong code. Attempts left: {r.attempts_left}.")

    # ---------- notifications (notify.py) ----------
    async def notify_all(self, alert: notify.Alert, menu: list | None = None, skip: str | None = None) -> None:
        rooms = self.store.rooms
        for a in self.admins:
            if a != skip and rooms.get(a):
                try:
                    eid = await self.send(rooms[a], Reply(alert.text, menu=list(menu or [])), a)
                    self._keep_alert(eid)
                    if alert.fix:
                        self._keep_alert(await self.send_fix(rooms[a], eid, alert.fix))
                except Exception:  # noqa: BLE001 — Synapse unavailable: "up again" comes later
                    log.warning("notification %s not sent: %s", a, alert.text[:60])

    def _keep_alert(self, eid: str) -> None:
        """Auto-deletion keeps notifications for a day. Record right after sending (no await)."""
        self.store.set_alerts({**self.store.alerts(), eid: time.time()})

    async def send_fix(self, room_id: str, reply_to: str, lines: tuple[str, ...]) -> str:
        """Server commands — as a reply to the notification, a service message (m.notice), in a monospace block."""
        cmds = "\n".join(line.replace("{S}", self.scripts) for line in lines)
        head = "🛠 On the server (Windows: wsl -d selfhosted, then mx; Linux: mx):"
        content = TextMessageEventContent(
            msgtype=MessageType.NOTICE, body=f"{head}\n{cmds}", format=Format.HTML,
            formatted_body=f"{html.escape(head)}<pre><code>{html.escape(cmds)}</code></pre>")
        content.relates_to = RelatesTo(in_reply_to=InReplyTo(event_id=reply_to))
        return await self._retry(lambda: self.client.send_message(room_id, content))

    # ---------- auto-deletion (cleanup.py) ----------
    async def _clean_loop(self) -> None:
        if not self.autodelete:
            return
        await asyncio.sleep(120)
        while True:
            for rid in list(self.store.rooms.values()):
                await self.clean_room(rid)
            await asyncio.sleep(CLEAN_SEC)

    async def _redact_one(self, room_id: str, eid: str, reason: str) -> str:
        """One deletion -> result for cleanup.remove. Only the error code goes to the log, never the message text."""
        try:
            await self.client.redact(room_id, eid, reason=reason)
            return cleanup.OK
        except MNotFound:  # the message is already gone
            return cleanup.OK
        except MLimitExceeded:
            return cleanup.LIMIT
        except (MatrixConnectionError, asyncio.TimeoutError) as e:
            log.warning("deletion in %s: Synapse not responding (%s)", room_id, type(e).__name__)
            return cleanup.DOWN
        except MatrixRequestError as e:
            log.warning("deletion of %s in %s: HTTP %s %s", eid, room_id, e.http_status, e.errcode)
            return cleanup.DOWN if e.http_status in (502, 503, 504) else cleanup.ERROR
        except Exception as e:  # noqa: BLE001 — one message does not block the others
            log.warning("deletion of %s in %s: %s", eid, room_id, type(e).__name__)
            return cleanup.ERROR

    async def clean_room(self, room_id: str, all_now: bool = False, keep: set[str] = frozenset(),
                         before_ms: int | None = None, alerts_too: bool = False) -> bool:
        """-> whether everything was deleted. Delete outdated messages of a room (cleanup.py). One pass per room at a time: `close` and `clear` (all_now) wait
        for the background pass, which finishes early when it sees them waiting; the background pass skips a busy room."""
        lock = self.clean_locks.setdefault(room_id, asyncio.Lock())
        if lock.locked() and not all_now:
            return False
        if all_now:
            self.close_waiting[room_id] = self.close_waiting.get(room_id, 0) + 1
        try:
            async with lock:
                return await self._clean_pass(room_id, all_now, keep, before_ms, alerts_too)
        finally:
            if all_now:
                self.close_waiting[room_id] -= 1

    async def _clean_pass(self, room_id: str, all_now: bool, keep: set[str], before_ms: int | None,
                          alerts_too: bool) -> bool:
        now = time.time()
        # Auto-deletion is off (0): clear deletes only what was written before it, nothing "by age"
        after_sec = self.autodelete * 60 or float("inf")
        now_ms = int(now * 1000)
        # not newer than the usual boundary: the PC clock may have jumped forward and back
        floor = min(self.clean_floor.get(room_id, 0), cleanup.next_floor(now_ms, True, [], 0))

        async def fetch(token: str | None) -> dict:
            q = {"dir": "b", "limit": "500", **({"from": token} if token else {})}
            return await self.client.api.request(Method.GET, ApiPath.v3.rooms[room_id].messages, query_params=q)

        def pick(events: list[dict]) -> list[str]:  # the notification list — fresh for each page
            return cleanup.to_redact(events, now_ms, after_sec, self.store.alerts(), all_now, set(keep), before_ms,
                                     alerts_too)

        try:
            found, complete = await cleanup.collect(fetch, pick, floor)
            done = await cleanup.remove(
                found, lambda eid: self._redact_one(room_id, eid, "auto-deletion"), asyncio.sleep, paced=not all_now,
                stop=lambda: not all_now and self.close_waiting.get(room_id, 0) > 0)
            left = [ts for eid, ts in found.items() if eid not in done]
            self.clean_floor[room_id] = cleanup.next_floor(now_ms, complete, left, floor)
            self.last_clean[room_id] = (now, len(done), len(left), complete)
            if done or left or not complete:
                log.info("auto-deletion in %s: deleted %d, left %d%s", room_id, len(done), len(left),
                         "" if complete else ", history not read completely")
            # The list may have grown during the pass: read it again, no await between read and write
            alerts = self.store.alerts()
            fresh = {k: t for k, t in alerts.items() if now - t < cleanup.ALERT_KEEP_SEC + 3600}
            if len(fresh) != len(alerts):
                self.store.set_alerts(fresh)
            return complete and not left
        except Exception as e:  # noqa: BLE001
            self.last_clean[room_id] = (now, None, type(e).__name__, False)
            log.exception("auto-deletion in %s", room_id)
            return False

    def clean_status(self, room_id: str) -> str:
        if not self.autodelete:
            return "Auto-deletion: off (BOT_AUTODELETE_MIN=0)."
        last = self.last_clean.get(room_id)
        if not last:
            return "Auto-deletion: first check 2 minutes after the bot starts (or still running)."
        t, done, left, complete = last
        line = f"Auto-deletion ({self.autodelete} min, notifications — a day): checked {time.strftime('%H:%M UTC', time.gmtime(t))}"
        if done is None:
            return f"{line}, error {left}."
        return f"{line}, deleted {done}, not deleted {left}" + ("." if complete else ", history not read completely.")

    async def _watch_loop(self) -> None:
        await asyncio.sleep(60)  # let the services come up after a full start
        while True:
            try:
                await self.watch_once()
            except Exception:  # noqa: BLE001
                log.exception("notifications")
            await asyncio.sleep(WATCH_SEC)

    async def watch_once(self) -> None:
        """One check. Each part separately: an error in one does not affect the others, state is always saved."""
        now = time.time()
        self.backup_quiet = notify.backup_quiet(now, self.prev_watch, self.backup_quiet, self.backup_interval)
        self.prev_watch = now
        st = self.store.notify_state()
        msgs: list[tuple[notify.Alert, list]] = []
        errors: list[str] = []

        async def part(name: str, fn) -> None:
            try:
                await fn()
            except Exception as e:  # noqa: BLE001
                errors.append(f"{name}: {type(e).__name__}")
                log.warning("notifications, %s: %r", name, e)

        async def services() -> None:
            for name, ok, _info in await health(self.http):
                m = self.services.update(name, ok, now)
                if m:
                    msgs.append((m, []))

        async def users() -> None:
            current = await self.actions.users_joined()
            first = st.get("users") is None
            new, st["users"] = notify.new_users(st.get("users"), current, now)
            if first:
                log.info("notifications: first check, known members: %d", len(st["users"]))
            for u in new:
                msgs.append((notify.Alert(f"👤 New member: '{u}' (@{u}:{self.domain} — after the first Matrix login)."),
                             [("👤", commands.Command("card", (u,)))]))

        async def logins() -> None:
            watch = {"akadmin", *([self.admin_user] if self.admin_user else [])}
            texts, st["logins"], st["login_recent"] = notify.admin_logins(
                await self.actions.login_events(), st.get("logins"), watch, st.get("login_recent"), now)
            msgs.extend((t, []) for t in texts)

        async def locks() -> None:
            texts, st["locks"] = notify.lockouts(await self.actions.scores(), st.get("locks"))
            msgs.extend((t, [("🛡️", commands.Command("blocks"))]) for t in texts)

        async def backup() -> None:
            try:
                line = BACKUP_STATUS.read_text()
            except OSError:
                line = ""
            m, st["backup"] = notify.backup_event(st.get("backup") or {}, notify.parse_backup(line), now,
                                                  self.backup_interval, self.backup_quiet)
            if m:
                msgs.append((m, []))

        async def reserve() -> None:
            for name in await self.actions.reserve_deleted():
                log.info("deleted member's name '%s' reserved (record in Authentik)", name)
                self.store.audit("-", f"reserve-name {name}", "ok")

        await part("services", services)
        if self.services.fails.get("Authentik", 0) == 0:  # Authentik is down — there is already a message about it
            if self.services.fails.get("MAS", 0) == 0:
                await part("deleted names", reserve)
            await part("members", users)
            await part("logins", logins)
            await part("brute force", locks)
        if self.backup_on:
            await part("backup", backup)
        st["checked"] = now
        st["errors"] = errors
        self.store.set_notify_state(st)
        self.last_watch = (now, errors)
        for alert, menu in msgs:
            self.store.audit("-", "notify", alert.text[:80])
            await self.notify_all(alert, menu)

    def watch_status(self) -> str:
        if not getattr(self, "last_watch", None):
            return "Notifications: first check 1–2 minutes after the bot starts."
        t, errors = self.last_watch
        line = f"Notifications: last check {time.strftime('%H:%M:%S UTC', time.gmtime(t))}"
        return line + (f", errors: {', '.join(errors)}" if errors else ", no errors") + \
            (". Backup: watched." if self.backup_on else ". Backup: profile backup is off — not watched.")

    async def notify_others(self, admin: str, alert: notify.Alert) -> None:
        await self.notify_all(alert, skip=admin)

    async def execute(self, admin: str, room_id: str, cmd: commands.Command) -> None:
        fn = getattr(self.actions, cmd.name)
        try:
            reply = await fn(*cmd.args)
            if cmd.name == "status":
                reply.text += "\n" + self.watch_status() + "\n" + self.clean_status(room_id)
            self.store.audit(admin, cmd.describe(), "ok")
        except Refused as e:
            self.store.audit(admin, cmd.describe(), f"refused: {e}")
            reply = Reply(f"⛔ {e}")
        except ApiError as e:
            log.warning("%s: %s", cmd.describe(), e)
            self.store.audit(admin, cmd.describe(), f"error: {e}")
            reply = Reply(f"❌ Service error: {e}")
        except Exception as e:  # noqa: BLE001
            log.exception("%s", cmd.describe())
            self.store.audit(admin, cmd.describe(), f"error: {type(e).__name__}")
            reply = Reply(f"❌ Not done ({type(e).__name__}). Details: docker logs matrix-admin-bot-1")
        await self.send(room_id, reply, admin)


async def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    logging.getLogger("mau").setLevel(logging.WARNING)
    await AdminBot().run()
