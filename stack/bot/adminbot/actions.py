"""Bot actions — the same as users.sh (docs/stack/users.md), without purge: it stops Synapse."""

from __future__ import annotations

import asyncio
import html
import secrets
import string
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone

import aiohttp

from . import commands, menus, names, qrimg
from .backends import MAS, ApiError, Authentik, health
from .commands import Command

ENROLL_SLUG = "matrix-enrollment"
RESERVED = ("akadmin", "root", "matrix", "support", "system", "notices")
# A deleted member's name is never reissued (names.py): Authentik keeps a "name taken" record
DELETED_PATH = names.DELETED_PATH
HIDDEN = ("akadmin", "adminbot")


def visible(u: dict) -> bool:
    return u["username"] not in HIDDEN and u.get("path") != DELETED_PATH


@dataclass
class Reply:
    text: str
    pre: str = ""  # a table in a monospace font
    secret: bool = False  # temporary password: the message is deleted after 10 minutes
    image: bytes | None = None  # PNG after the text (invitation QR code), as an encrypted file
    image_size: tuple[int, int] = (0, 0)
    menu: list[tuple[str, Command]] = field(default_factory=list)  # reaction buttons (menus.py)

    def html(self) -> str:
        out = html.escape(self.text).replace("\n", "<br>")
        if self.pre:
            out += f"<pre><code>{html.escape(self.pre)}</code></pre>"
        return out

    def plain(self) -> str:
        return self.text + (f"\n{self.pre}" if self.pre else "")


class Refused(Exception):
    """The action is not performed: a clear reason for the administrator."""


def table(rows: list[list[str]]) -> str:
    if not rows:
        return ""
    w = [max(len(r[i]) for r in rows) for i in range(len(rows[0]))]
    return "\n".join("  ".join(c.ljust(w[i]) for i, c in enumerate(r)).rstrip() for r in rows)


def temp_password() -> str:
    alphabet = string.ascii_letters + string.digits
    return "".join(secrets.choice(alphabet) for _ in range(20))


class Actions:
    def __init__(
        self, session: aiohttp.ClientSession, ak: Authentik, mas: MAS, domain: str, protected: set[str]
    ) -> None:
        self.session, self.ak, self.mas, self.domain = session, ak, mas, domain
        # bot administrators, ADMIN_USER, the bot itself: they can be changed only with users.sh on the server
        self.protected = protected

    # --- Authentik ---
    async def _ak_user(self, name: str) -> dict | None:
        r = await self.ak.req("GET", f"/core/users/?username={name}")
        res = (r or {}).get("results") or []
        return res[0] if res else None

    async def _need_user(self, name: str) -> dict:
        u = await self._ak_user(name)
        if not u:
            raise Refused(f"Authentik has no member '{name}' (list: users)")
        if u.get("path") == DELETED_PATH:
            raise Refused(f"'{name}' is deleted; the name is reserved (to give it to someone else — users.sh user release on the server: it checks room rights)")
        # An Authentik administrator (not only akadmin): a new password and a second-factor reset would open /if/admin/
        if u.get("is_superuser"):
            raise Refused(f"'{name}' is an Authentik administrator: only users.sh on the server")
        return u

    async def _ak_names(self) -> set[str]:
        out, page = set(), 1
        while page:
            r = await self.ak.req("GET", f"/core/users/?page_size=500&page={page}") or {}
            out.update(u["username"] for u in r.get("results") or [])
            page = (r.get("pagination") or {}).get("next") or 0
        return out

    async def reserve_deleted(self) -> list[str]:
        """Accounts deactivated in MAS without an Authentik record get a "name taken" record (e.g. the Authentik record
        was removed by hand). Otherwise a new member with that name would get their Matrix account."""
        r = await self.mas.req("GET", "/api/admin/v1/users", params={"page[first]": "1000"})
        mas_users = (r or {}).get("data") or []
        if not any((d.get("attributes") or {}).get("deactivated_at") for d in mas_users):
            return []
        todo = names.to_reserve(mas_users, await self._ak_names(), {*HIDDEN, *self.protected})
        for name in todo:
            await self.ak.req("POST", "/core/users/", names.placeholder(name))
        return todo

    async def _reserve(self, u: dict) -> None:
        """Authentik member -> "name taken" record: login closed, keys and codes deleted, random password."""
        for d in await self._devices(u["pk"]):
            model = d["meta_model_name"].removeprefix("authentik_stages_authenticator_").split(".")[0]
            await self.ak.req("DELETE", f"/authenticators/admin/{model}/{d['pk']}/")
        await self._set_password(u["pk"])
        await self.ak.req("PATCH", f"/core/users/{u['pk']}/", {
            "is_active": False, "path": DELETED_PATH, "name": f"{u['username']} (deleted)"})

    def _guard(self, name: str) -> None:
        if name in self.protected:
            raise Refused(f"'{name}' is an administrator or a service account: only users.sh on the server")

    async def _devices(self, pk: int) -> list[dict]:
        return await self.ak.req("GET", f"/authenticators/admin/all/?user={pk}") or []

    async def _set_password(self, pk: int) -> str:
        pw = temp_password()
        await self.ak.req("POST", f"/core/users/{pk}/set_password/", {"password": pw})
        return pw

    async def _factors(self, pk: int) -> str:
        names = {"webauthn": "passkey", "totp": "app", "static": "recovery"}
        kinds = set()
        for d in await self._devices(pk):
            m = d.get("meta_model_name", "").removeprefix("authentik_stages_authenticator_").split(".")[0]
            kinds.add(names.get(m, m))
        return ",".join(sorted(kinds)) or "NONE"

    def _back(self, name: str) -> list[tuple[str, Command]]:
        return [("👤", Command("card", (name,))), (menus.HOME, Command("menu"))]

    async def _finish_matrix(self, name: str) -> int:
        mu = await self.mas.user(name)
        return await self.mas.finish_all_sessions(mu["id"]) if mu else 0

    # --- Invitations ---
    async def invite(self, days: int, multi: bool) -> Reply:
        flow = await self.ak.req("GET", f"/flows/instances/{ENROLL_SLUG}/")
        exp = datetime.now(timezone.utc) + timedelta(days=days)
        body = commands.invite_body(exp.strftime("%Y-%m-%dT%H:%M:%SZ"), multi, f"{exp:%Y%m%d}-{secrets.token_hex(3)}",
                                    flow["pk"])
        inv = await self.ak.req("POST", "/stages/invitation/invitations/", body)
        who = "for several people (revoke it when everyone has registered)" if multi else \
            "for 1 person (stops working once someone registers with it)"
        return Reply(
            f"Invitation {who}, valid {days} days (until {exp:%d.%m %H:%M} UTC).\n"
            f"Hand it over in person or in a secure chat; open it in a regular browser:\n"
            f"https://id.{self.domain}/if/flow/{ENROLL_SLUG}/?itoken={inv['pk']}\n"
            f"QR code for a phone camera: 📷 or qr {inv['pk']}\n"
            f"Revoke: revoke {inv['pk']}",
            menu=[("📷", Command("qr", (inv["pk"],))), (menus.HOME, Command("menu"))],
        )

    async def qr(self, inv_id: str) -> Reply:
        """QR code of an active invitation. Display only (changes nothing), hence also the 📷 button."""
        try:
            inv = await self.ak.req("GET", f"/stages/invitation/invitations/{inv_id}/")
        except ApiError as e:
            if e.status == 404:
                raise Refused("no such invitation, or it has already been used (list: invites)") from None
            raise
        exp = (inv.get("expires") or "")[:16].replace("T", " ")
        url = f"https://id.{self.domain}/if/flow/{ENROLL_SLUG}/?itoken={inv['pk']}"
        try:
            data, w, h = qrimg.png(url)
        except ImportError:
            raise Refused("the bot image has no segno: rebuild the stack (update.sh)") from None
        who = "for 1 person" if commands.invite_is_once(inv) else "for several people"
        return Reply(f"Invitation QR code {who}, valid until {exp or '—'} UTC. It is the same invitation as the link: "
                     f"show it in person, do not publish it. The message is deleted together with the chat history.",
                     image=data, image_size=(w, h), menu=[(menus.HOME, Command("menu"))])

    async def invites(self) -> Reply:
        r = await self.ak.req("GET", "/stages/invitation/invitations/?page_size=200")
        items = (r or {}).get("results") or []
        if not items:
            return Reply("No active invitations.", menu=[("📨", Command("invite_menu")), (menus.HOME, Command("menu"))])
        rows, menu = [["#", "ID", "EXPIRES", "ONCE"]], []
        for n, i in enumerate(items):
            num = str(n + 1) if n < len(menus.KEYCAPS) else "-"
            rows.append([num, i["pk"], (i.get("expires") or "-")[:16].replace("T", " "), "yes" if commands.invite_is_once(i) else "no"])
            if n < len(menus.KEYCAPS):
                menu.append((menus.KEYCAPS[n], Command("revoke", (i["pk"],), True)))
        menu.append((menus.HOME, Command("menu")))
        return Reply(f"Active invitations ({len(items)}). A number revokes it (with confirmation):", table(rows), menu=menu)

    async def revoke(self, inv_id: str) -> Reply:
        try:
            await self.ak.req("DELETE", f"/stages/invitation/invitations/{inv_id}/")
        except ApiError as e:
            if e.status == 404:
                raise Refused("no such invitation (list: invites)") from None
            raise
        return Reply("Invitation revoked. Members who already registered stay.",
                     menu=[("📋", Command("invites")), (menus.HOME, Command("menu"))])

    # --- Members ---
    async def users(self, page: int = 1) -> Reply:
        r = await self.ak.req("GET", "/core/users/?type=internal&page_size=500&ordering=username")
        users = [u for u in (r or {}).get("results") or [] if visible(u)]
        page, pages, a, b = menus.page_bounds(len(users), page)
        chunk = users[a:b]
        fs = await asyncio.gather(*(self._factors(u["pk"]) for u in chunk))
        rows, menu = [["#", "NAME", "ACTIVE", "2ND FACTOR", "LOGIN"]], []
        for n, (u, f) in enumerate(zip(chunk, fs)):
            rows.append([str(n + 1), u["username"], "yes" if u["is_active"] else "NO", f, (u.get("last_login") or "-")[:10]])
            menu.append((menus.KEYCAPS[n], Command("card", (u["username"],))))
        menu += menus.nav(page, pages, "users")
        where = f", page {page} of {pages}" if pages > 1 else ""
        hint = "A number opens the member card" + (", ◀️ ▶️ — pages" if pages > 1 else "") + \
            (f" (as text: users {page + 1})" if page < pages else "") + "."
        return Reply(f"Members ({len(users)}{where}). {hint}", table(rows), menu=menu)

    async def card(self, name: str) -> Reply:
        u = await self._need_user(name)
        f = await self._factors(u["pk"])
        mu = await self.mas.user(name)
        if not mu:
            matrix, n = "none (never logged in)", 0
        else:
            at = mu.get("attributes") or {}
            n = len(await self.mas.active_sessions(mu["id"])) if not at.get("deactivated_at") else 0
            matrix = "deactivated" if at.get("deactivated_at") else "locked" if at.get("locked_at") else "active"
        text = (f"👤 {name}\n"
                f"Login (Authentik): {'open' if u['is_active'] else 'CLOSED'}\n"
                f"Matrix @{name}:{self.domain}: {matrix}, active sessions: {n}\n"
                f"Second factor: {f}\n"
                f"Last login: {(u.get('last_login') or '-')[:16].replace('T', ' ')}")
        back = [("👥", Command("users", (1,))), (menus.HOME, Command("menu"))]
        if name in self.protected:
            return Reply(text + "\nAdministrator or service account: change only with users.sh on the server.",
                         menu=[("📱", Command("sessions", (name,))), *back])
        acts = [("📱", "sessions — devices", Command("sessions", (name,))),
                ("🚪", "logout — end all sessions", Command("logout", (name,), True))]
        if u["is_active"]:
            acts.append(("🔒", "lock — close login", Command("lock", (name,), True)))
        else:
            acts.append(("🔓", "unlock — restore login", Command("unlock", (name,), True)))
        acts += [("🔑", "reset — lost phone", Command("reset", (name,), True)),
                 ("🗑️", "delete — for good", Command("delete", (name,), True))]
        text += "\n\n" + menus.lines([(k, label) for k, label, _ in acts]) + "\n👥 users · 🏠 menu"
        return Reply(text, menu=[(k, c) for k, _, c in acts] + back)

    async def sessions(self, name: str) -> Reply:
        mu = await self.mas.user(name)
        if not mu:
            raise Refused(f"'{name}' has no Matrix account (never logged in)")
        kinds = {"compat-sessions": "app", "oauth2-sessions": "Element", "user-sessions": "browser"}
        rows = [["KIND", "DEVICE", "ACTIVITY", "IP"]]
        for kind, s in await self.mas.active_sessions(mu["id"]):
            a = s.get("attributes") or {}
            dev = a.get("human_name") or a.get("device_id") or (a.get("user_agent") or "-")[:30]
            rows.append([kinds[kind], str(dev)[:30], (a.get("last_active_at") or "-")[:16].replace("T", " "),
                         a.get("last_active_ip") or "-"])
        if len(rows) == 1:
            return Reply(f"'{name}' has no active sessions.", menu=self._back(name))
        return Reply(f"Sessions of '{name}' ({len(rows) - 1}). End all: logout {name}", table(rows),
                     menu=self._back(name))

    async def add(self, name: str) -> Reply:
        self._guard(name)
        if name.startswith("admin") or name in RESERVED:
            raise Refused("the name is reserved, choose another")
        mu = await self.mas.user(name)
        existing = await self._ak_user(name)
        if (existing and existing.get("path") == DELETED_PATH) or \
                (mu and (mu.get("attributes") or {}).get("deactivated_at")):
            raise Refused(f"'{name}' is a deleted member's name and is never reissued (otherwise a new person would get "
                          "its address and room rights). Choose another name or free it on the server: users.sh user release")
        if existing:
            raise Refused(f"'{name}' already exists (new password: reset {name})")
        u = await self.ak.req("POST", "/core/users/", {
            "username": name, "name": name, "is_active": True, "path": "users/matrix", "type": "internal"})
        pw = await self._set_password(u["pk"])
        return Reply(
            f"Created '{name}' (@{name}:{self.domain} appears on the first login).\n"
            f"Temporary password (hand it over in person; this message is deleted in 10 minutes):\n{pw}\n"
            f"First login: https://matrix.{self.domain} -> Sign in -> name and password -> set up a passkey.",
            secret=True,
        )

    async def reset(self, name: str) -> Reply:
        self._guard(name)
        u = await self._need_user(name)
        n = 0
        for d in await self._devices(u["pk"]):
            model = d["meta_model_name"].removeprefix("authentik_stages_authenticator_").split(".")[0]
            await self.ak.req("DELETE", f"/authenticators/admin/{model}/{d['pk']}/")
            n += 1
        pw = await self._set_password(u["pk"])
        s = await self._finish_matrix(name)
        return Reply(
            f"'{name}': keys and codes deleted: {n}, Matrix sessions ended: {s}.\n"
            f"New temporary password (hand it over in person; the message is deleted in 10 minutes):\n{pw}\n"
            "On login the person sets up a passkey again. Old encrypted chats — with the Element recovery key.",
            secret=True,
        )

    async def lock(self, name: str) -> Reply:
        self._guard(name)
        u = await self._need_user(name)
        await self.ak.req("PATCH", f"/core/users/{u['pk']}/", {"is_active": False})
        mu = await self.mas.user(name)
        s = 0
        if mu:
            if not (mu.get("attributes") or {}).get("locked_at"):
                await self.mas.req("POST", f"/api/admin/v1/users/{mu['id']}/lock")
            s = await self.mas.finish_all_sessions(mu["id"])
        return Reply(f"'{name}' locked (Authentik and Matrix), sessions ended: {s}. Restore: unlock {name}",
                     menu=self._back(name))

    async def unlock(self, name: str) -> Reply:
        self._guard(name)
        u = await self._need_user(name)
        await self.ak.req("PATCH", f"/core/users/{u['pk']}/", {"is_active": True})
        mu = await self.mas.user(name)
        if mu and (mu.get("attributes") or {}).get("locked_at"):
            await self.mas.req("POST", f"/api/admin/v1/users/{mu['id']}/unlock")
        return Reply(f"'{name}' unlocked.", menu=self._back(name))

    async def logout(self, name: str) -> Reply:
        self._guard(name)
        mu = await self.mas.user(name)
        if not mu:
            raise Refused(f"'{name}' has no Matrix account")
        s = await self.mas.finish_all_sessions(mu["id"])
        return Reply(f"'{name}': sessions ended: {s}. Login is not closed (to close: lock {name}).", menu=self._back(name))

    async def delete(self, name: str) -> Reply:
        self._guard(name)
        u = await self._need_user(name)
        mu = await self.mas.user(name)
        if not mu:  # never logged in: there was no @name address — the name can be freed completely
            await self.ak.req("DELETE", f"/core/users/{u['pk']}/")
            return Reply(f"'{name}' deleted from Authentik; there was no Matrix account — the name '{name}' is free.")
        # Matrix first: if deactivation fails, Authentik is left alone (login stays until the command is repeated)
        if not (mu.get("attributes") or {}).get("deactivated_at"):
            await self.mas.finish_all_sessions(mu["id"])
            r = await self.mas.req("POST", f"/api/admin/v1/users/{mu['id']}/deactivate", {})
            if not ((r or {}).get("data", {}).get("attributes") or {}).get("deactivated_at"):
                raise Refused("MAS did not deactivate the Matrix account, Authentik untouched")
        note = f"@{name}:{self.domain} removed from all rooms, sessions and devices deleted"
        await self._reserve(u)
        return Reply(f"'{name}' deleted: login closed, keys and codes deleted; Matrix: {note}. The name '{name}' "
                     "is never reissued (to give it to someone else — users.sh user release on the server: it checks room rights).")

    # --- Brute-force protection ---
    async def _scores(self) -> list[dict]:
        r = await self.ak.req("GET", "/policies/reputation/scores/?page_size=500")
        return (r or {}).get("results") or []

    async def blocks(self) -> Reply:
        rows = [["NAME", "IP", "SCORE", "BLOCKED"]]
        for s in await self._scores():
            rows.append([s["identifier"], s["ip"], str(s["score"]), "YES" if s["score"] <= -5 else "no"])
        if len(rows) == 1:
            return Reply("No failed logins.", menu=[(menus.HOME, Command("menu"))])
        return Reply("Failed login score (login closed at -5 and below). Lift: unblock <name|IP|all>; 🧹 — lift all.",
                     table(rows), menu=[("🧹", Command("unblock", ("",), True)), (menus.HOME, Command("menu"))])

    async def unblock(self, who: str) -> Reply:
        n = 0
        for s in await self._scores():
            if who in ("", s["identifier"], s["ip"]):
                await self.ak.req("DELETE", f"/policies/reputation/scores/{s['pk']}/")
                n += 1
        return Reply(f"Records reset: {n}. Logging in works again.")

    # --- For notifications (notify.py) ---
    async def users_joined(self) -> list[tuple[str, str | None]]:
        r = await self.ak.req("GET", "/core/users/?type=internal&page_size=500&ordering=username")
        return [(u["username"], u.get("date_joined")) for u in (r or {}).get("results") or [] if visible(u)]

    async def login_events(self) -> list[dict]:
        r = await self.ak.req("GET", "/events/events/?action=login&ordering=-created&page_size=50")
        return (r or {}).get("results") or []

    async def scores(self) -> list[dict]:
        return await self._scores()

    # --- Status ---
    async def status(self) -> Reply:
        lines = [f"{'✅' if ok else '❌'} {name}: {info}" for name, ok, info in await health(self.session)]
        return Reply("Service status:\n" + "\n".join(lines) + "\nFull check: check.sh on the server.",
                     menu=[("🔄", Command("status")), (menus.HOME, Command("menu"))])
