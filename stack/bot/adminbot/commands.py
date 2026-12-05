"""Text command parsing. Only known words and validated arguments: name, number of days, ID, IP."""

from __future__ import annotations

import ipaddress
import re
from dataclasses import dataclass

NAME_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{1,31}$")
UUID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
CODE_RE = re.compile(r"^\d{6}$")


@dataclass(frozen=True)
class Spec:
    name: str
    words: tuple[str, ...]
    args: str  # "" | "name" | "invite" | "uuid" | "who" | "page"
    confirm: bool
    help: str


# The first word is the main one (the bot shows it), the others are synonyms
SPECS: tuple[Spec, ...] = (
    Spec("help", ("help", "?"), "", False, "this list"),
    Spec("menu", ("menu",), "", False, "menu — reaction buttons: invitation, members, brute force …"),
    Spec("invite", ("invite",), "invite", False,
         "invite [days] [multi] — invitation link (default: for 1 person, 2 days)"),
    Spec("invites", ("invites",), "", False, "invites — active links"),
    Spec("revoke", ("revoke",), "uuid", False, "revoke <ID> — revoke an invitation"),
    Spec("qr", ("qr",), "uuid", False, "qr <ID> — invitation QR code: point a phone camera at it"),
    Spec("users", ("users",), "page", False,
         "users [page] — list: active, second factor, login; a number opens a card"),
    Spec("card", ("user",), "name", False, "user <name> — member card with action buttons"),
    Spec("sessions", ("sessions",), "name", False, "sessions <name> — the member's Matrix devices"),
    Spec("add", ("add",), "name", True, "add <name> — member without an invitation, temporary password"),
    Spec("reset", ("reset",), "name", True,
         "reset <name> — lost phone: new password, keys and codes deleted, sessions ended"),
    Spec("lock", ("lock",), "name", False, "lock <name> — close login and end all sessions"),
    Spec("unlock", ("unlock",), "name", True, "unlock <name> — restore login"),
    Spec("logout", ("logout",), "name", False, "logout <name> — end all sessions (login stays)"),
    Spec("delete", ("delete",), "name", True,
         "delete <name> — for good: login closed, Matrix account deactivated"),
    Spec("blocks", ("blocks",), "", False, "blocks — who is blocked after wrong passwords"),
    Spec("unblock", ("unblock",), "who", False, "unblock <name|IP|all> — lift a brute-force block"),
    Spec("status", ("status",), "", False, "status — are Synapse, MAS, Authentik up"),
    # Message only, no button: reactions are not encrypted, a forged one could wipe a break-in notification
    Spec("clear", ("clear",), "", False, "clear — delete everything in the chat, notifications too (read them, then wipe)"),
    Spec("close", ("close",), "", False, "close — close the bot now (a code is needed again)"),
)
_BY_WORD = {w: s for s in SPECS for w in s.words}
_WORD = {s.name: s.words[0] for s in SPECS}
ONCE_PREFIX = "once-"  # single-person invitation: consumed when the account is created (blueprint)


def invite_body(days_from_now_exp: str, multi: bool, suffix: str, flow_pk: str) -> dict:
    """Body of POST /stages/invitation/invitations/. single_use is always false: otherwise Authentik deletes the
    invitation as soon as the link is opened, and someone who makes a mistake during enrollment is left without a link."""
    return {"name": ("invite-" if multi else ONCE_PREFIX) + suffix, "expires": days_from_now_exp,
            "single_use": False, "flow": flow_pk, "fixed_data": {}}


def invite_is_once(inv: dict) -> bool:
    return bool(inv.get("single_use")) or str(inv.get("name") or "").startswith(ONCE_PREFIX)


YES_WORDS = ("yes", "y", "+", "✅")  # ✅ as a separate message: it is encrypted, unlike a reaction


@dataclass(frozen=True)
class Command:
    name: str
    args: tuple = ()
    confirm: bool = False

    def describe(self) -> str:
        """For the log: command name and parameters."""
        return " ".join([self.name, *map(str, self.args)])

    def title(self) -> str:
        """For a human: the command as it would be typed."""
        parts = [_WORD.get(self.name, self.name)]
        for a in self.args:
            if isinstance(a, bool):
                if a:
                    parts.append("multi")
            else:
                parts.append(str(a) if a != "" else "all")
        return " ".join(parts)

    def confirmed(self) -> "Command":
        """The same command, but confirmed (for menu taps: an accidental touch changes nothing)."""
        return Command(self.name, self.args, True)


class ParseError(ValueError):
    pass


def parse(text: str) -> Command:
    parts = text.strip().split()
    if not parts:
        raise ParseError("empty message")
    spec = _BY_WORD.get(parts[0].lower())
    if spec is None:
        raise ParseError(f"unknown command '{parts[0][:30]}'. List: help")
    rest = [p.lower() for p in parts[1:]]
    usage = spec.help.split(" — ")[0]
    if spec.args == "":
        if rest:
            raise ParseError(f"the command takes no parameters: {usage}")
        return Command(spec.name, (), spec.confirm)
    if spec.args == "invite":
        days, multi = 2, False
        for p in rest:
            if p.isdigit():
                days = int(p)
            elif p == "multi":
                multi = True
            else:
                raise ParseError(f"unclear '{p[:30]}': {usage}")
        if not 1 <= days <= 90:
            raise ParseError("days: 1 to 90")
        return Command(spec.name, (days, multi), spec.confirm)
    if spec.args == "page":
        if not rest:
            return Command(spec.name, (1,), spec.confirm)
        if len(rest) != 1 or not rest[0].isdigit() or not 1 <= int(rest[0]) <= 999:
            raise ParseError(f"the page is a number: {usage}")
        return Command(spec.name, (int(rest[0]),), spec.confirm)
    if len(rest) != 1:
        raise ParseError(f"exactly one parameter needed: {usage}")
    arg = rest[0]
    if spec.args == "name":
        if not NAME_RE.match(arg):
            raise ParseError("name: 2–32 characters, lowercase Latin letters, digits, . _ -")
    elif spec.args == "uuid":
        if not UUID_RE.match(arg):
            raise ParseError("invitation ID — 36 characters from 'invites'")
    elif spec.args == "who":
        if arg == "all":
            arg = ""
        elif not NAME_RE.match(arg):
            try:
                arg = str(ipaddress.ip_address(arg))
            except ValueError:
                raise ParseError("unblock <name|IP|all>") from None
    return Command(spec.name, (arg,), spec.confirm)


def help_text() -> str:
    lines = ["Commands:"]
    lines += [f"• {s.help}" + (" ⚠️ needs confirmation" if s.confirm else "") for s in SPECS[1:]]
    lines.append("Dangerous actions run after a \"yes\" message (or ✅) within 60 seconds; a ✅ reaction does not count.")
    return "\n".join(lines)


def is_code(text: str) -> bool:
    return bool(CODE_RE.match(text.strip()))


def is_yes(text: str) -> bool:
    return text.replace("️", "").strip().lower() in YES_WORDS  # clients add U+FE0F after emoji, or not
