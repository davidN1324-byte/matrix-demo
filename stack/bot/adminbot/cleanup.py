"""Auto-deletion of messages in the bot's rooms: a cleaner history, codes and replies do not linger in the chat.

- ordinary messages (commands, codes, replies, menus, reactions — both the bot's and the administrator's) — after BOT_AUTODELETE_MIN minutes;
- notifications (❌ ⚠️ 🔑 🛡️ 👤 ✅ and the reply with commands) — after ALERT_KEEP_SEC (a day), so they are not missed;
- `close` / 🔒 — all ordinary messages at once (notifications stay);
- `clear` — everything at once, notifications too, but nothing newer than the `clear` message itself (unread items are not lost).
The bot deletes others' messages as the room creator (level 100). Room state (members, name,
encryption) is left alone.

Pass: the first one after the bot starts reads the WHOLE history, later ones — up to a boundary (a day + an hour ago, see next_floor).
The boundary never moves past what could not be deleted, so nothing old is lost. Deletion goes from old to new; a failure
on one message does not stop the others. Synapse requests live in bot.py; here is network-free logic (tested in tests/)."""

from __future__ import annotations

from typing import Awaitable, Callable

ALERT_KEEP_SEC = 24 * 3600
SCAN_MARGIN_SEC = 3600  # boundary margin: event times in the history are not strictly ordered
MAX_PAGES = 1000  # safety stop; a page is up to 500 events
LIMIT_TRIES = 5
FREE_DELETES = 10  # this many in a row at once, then with pauses: the Synapse limit (rc_message, 0.5/s) is shared with bot replies
PACE_SEC = 3
# Result of one deletion: OK; LIMIT — rate limit, wait; DOWN — Synapse not responding, end the pass; ERROR — only this event
OK, LIMIT, DOWN, ERROR = "ok", "limit", "down", "error"
TYPES = ("m.room.message", "m.room.encrypted", "m.reaction", "m.sticker")


def is_redacted(ev: dict) -> bool:
    return "redacted_because" in (ev.get("unsigned") or {}) or not ev.get("content")


def _ts(ev: dict) -> int:
    return int(ev.get("origin_server_ts") or 0)


def to_redact(events: list[dict], now_ms: int, after_sec: float, alerts: dict, all_now: bool,
              keep: set[str] = frozenset(), before_ms: int | None = None,
              alerts_too: bool = False) -> list[str]:
    """Event IDs to delete. alerts: {event_id: send time} — notifications, kept for a day.
    all_now — `close`: all ordinary ones at once, but not newer than before_ms (what was written after `close` stays).
    alerts_too — `clear`: together with all_now delete notifications too (also not newer than before_ms).
    keep — do not touch (e.g. the "bot closed" message)."""
    out = []
    for ev in events:
        eid = ev.get("event_id")
        if not eid or eid in keep or "state_key" in ev or ev.get("type") not in TYPES or is_redacted(ev):
            continue
        age = (now_ms - int(ev.get("origin_server_ts") or now_ms)) / 1000
        now_too = all_now and (before_ms is None or _ts(ev) <= before_ms)
        if eid in alerts:
            if age >= ALERT_KEEP_SEC or (now_too and alerts_too):
                out.append(eid)
        elif age >= after_sec or now_too:
            out.append(eid)
    return out


async def collect(fetch: Callable[[str | None], Awaitable[dict]], pick: Callable[[list[dict]], list[str]],
                  floor_ms: int) -> tuple[dict[str, int], bool]:
    """History from new to old down to the boundary floor_ms (0 — all). -> ({event_id: time}, read to the end/boundary or not).
    An empty page is not the end of history: it ends only when there is no "end"."""
    found: dict[str, int] = {}
    token = None
    for _ in range(MAX_PAGES):
        page = await fetch(token)
        events = page.get("chunk") or []
        picked = set(pick(events))
        found.update({ev["event_id"]: _ts(ev) for ev in events if ev.get("event_id") in picked})
        end = page.get("end")
        if not end or end == token or (events and max(map(_ts, events)) < floor_ms):
            return found, True
        token = end
    return found, False


async def remove(found: dict[str, int], redact: Callable[[str], Awaitable[str]],
                 sleep: Callable[[float], Awaitable[None]], paced: bool = True,
                 stop: Callable[[], bool] = lambda: False) -> set[str]:
    """Delete from old to new. -> what was deleted. paced — with pauses (background pass); stop() — finish early."""
    done: set[str] = set()
    for i, eid in enumerate(sorted(found, key=lambda e: found[e])):
        if stop():
            break
        if paced and i >= FREE_DELETES:
            await sleep(PACE_SEC)
            if stop():
                break
        res = await redact(eid)
        for n in range(1, LIMIT_TRIES):
            if res != LIMIT:
                break
            await sleep(3 * n)
            res = await redact(eid)
        if res == OK:
            done.add(eid)
        elif res in (LIMIT, DOWN):
            break
    return done


def next_floor(now_ms: int, complete: bool, left: list[int], floor_ms: int) -> int:
    """Boundary for the next pass. left — times of what was not deleted. Not everything read — the boundary stays."""
    if not complete:
        return floor_ms
    return min([now_ms - (ALERT_KEEP_SEC + SCAN_MARGIN_SEC) * 1000, *left])


def parse_minutes(value: str | None, default: int = 30) -> int:
    """BOT_AUTODELETE_MIN: 0 — off, otherwise 5–1440 minutes; garbage — the default."""
    try:
        m = int((value or "").strip() or default)
    except ValueError:
        return default
    return 0 if m <= 0 else min(max(m, 5), 1440)
