"""Reaction buttons: the bot puts reactions under its own message, the administrator taps one of them.

A tap is checked exactly like a text command (administrator, their room, verified device, bot opened with a code).
A menu lives 15 minutes and only in memory: after a bot restart old menus do not work. Anything that changes
a member goes from the menu through a confirmation message — an accidental touch does nothing."""

from __future__ import annotations

import time
from dataclasses import dataclass, field
from typing import Callable

from .commands import Command

MENU_SEC = 15 * 60
MAX_MENUS = 30  # per administrator; old ones are evicted
PAGE_SIZE = 8  # rows per "users" page: 8 numbers + ◀️ ▶️ 🏠 — within the Synapse message limits
KEYCAPS = ("1️⃣", "2️⃣", "3️⃣", "4️⃣", "5️⃣", "6️⃣", "7️⃣", "8️⃣", "9️⃣", "🔟")
YES, NO = "✅", "❌"
PREV, NEXT, HOME = "◀️", "▶️", "🏠"


def norm(key: str) -> str:
    """Clients sometimes add, sometimes drop the "emoji variation" (U+FE0F): compare without it."""
    return (key or "").replace("️", "").strip()


@dataclass
class Menu:
    admin: str
    options: dict[str, Command]
    until: float


STALE = object()  # unknown or expired menu


@dataclass
class MenuBook:
    clock: Callable[[], float] = time.time
    _m: dict[str, Menu] = field(default_factory=dict)

    def add(self, event_id: str, admin: str, options: list[tuple[str, Command]]) -> None:
        now = self.clock()
        self._m = {k: m for k, m in self._m.items() if m.until > now}
        mine = [k for k, m in self._m.items() if m.admin == admin]
        for k in mine[: max(0, len(mine) - MAX_MENUS + 1)]:
            del self._m[k]
        self._m[event_id] = Menu(admin, {norm(k): c for k, c in options}, now + MENU_SEC)

    def get(self, event_id: str, admin: str, key: str):
        """The command for a tap; None — no such button in the menu (silently); STALE — the menu expired or belongs to another administrator."""
        m = self._m.get(event_id)
        if m is None or m.admin != admin or m.until <= self.clock():
            return STALE
        return m.options.get(norm(key))

    def forget(self, admin: str) -> None:
        self._m = {k: m for k, m in self._m.items() if m.admin != admin}


def lines(items: list[tuple[str, str]]) -> str:
    return "\n".join(f"{k} {label}" for k, label in items)


def page_bounds(total: int, page: int, size: int = PAGE_SIZE) -> tuple[int, int, int, int]:
    """(page, total pages, start, end) — the page number is clamped to a valid one."""
    pages = max(1, -(-total // size))
    page = min(max(1, page), pages)
    start = (page - 1) * size
    return page, pages, start, min(total, start + size)


def nav(page: int, pages: int, target: str) -> list[tuple[str, Command]]:
    out = []
    if page > 1:
        out.append((PREV, Command(target, (page - 1,))))
    if page < pages:
        out.append((NEXT, Command(target, (page + 1,))))
    out.append((HOME, Command("menu")))
    return out


MAIN = (
    ("📨", "invite — invitation", Command("invite_menu")),
    ("👥", "users — members", Command("users", (1,))),
    ("📋", "invites — active invitations", Command("invites")),
    ("🛡️", "blocks — wrong passwords", Command("blocks")),
    ("🩺", "status — services", Command("status")),
    ("🔒", "close — close the bot", Command("close")),
)

INVITE = (
    ("1️⃣", "for 1 person, 2 days", Command("invite", (2, False))),
    ("2️⃣", "for 1 person, 7 days", Command("invite", (7, False))),
    ("3️⃣", "for several people, 7 days", Command("invite", (7, True))),
    (HOME, "menu", Command("menu")),
)


def main_text(prefix: str = "") -> tuple[str, list[tuple[str, Command]]]:
    text = (prefix + "\n" if prefix else "") + "Menu — tap a reaction under the message (or type a command, list: help):\n"
    return text + lines([(k, label) for k, label, _ in MAIN]), [(k, c) for k, _, c in MAIN]


def invite_text() -> tuple[str, list[tuple[str, Command]]]:
    return "Which invitation should I create?\n" + lines([(k, label) for k, label, _ in INVITE]), [(k, c) for k, _, c in INVITE]
