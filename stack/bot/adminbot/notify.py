"""Notifications to bot administrators: new member, a service is down / back up, backup failed or
has not run for a long time, Authentik administrator login, login closed after wrong passwords.

Only network-free logic here (tested in tests/): what changed since the last check and which text to send.
Polling and sending are done by bot.py (once a minute). State lives in /data/notify.json: after a restart the bot
neither repeats old items nor misses new ones (login events — by the time of the last one seen)."""

from __future__ import annotations

import time
from dataclasses import dataclass, field

from .commands import NAME_RE

DOWN_AFTER = 2  # a service is "down" after 2 failed checks in a row (≈2 minutes): no alarms from restarts
BACKUP_GRACE_SEC = 30 * 60  # backup "has not run for a long time": interval × 2 + 30 minutes
LOCK_SCORE = -5  # as in the blueprint: reputation -5 and below — login closed
# {S} — the scripts folder on the server ($DATA_ROOT/stack/scripts), the bot inserts the real path
CONTAINERS = {"Synapse": "matrix-synapse-1", "MAS": "matrix-mas-1", "Authentik": "matrix-authentik-server-1"}


@dataclass(frozen=True)
class Alert:
    """A notification; fix — commands on the server, the bot sends them as a reply to the notification (m.notice)."""

    text: str
    fix: tuple[str, ...] = ()


def service_fix(name: str) -> tuple[str, ...]:
    c = CONTAINERS.get(name, "matrix-" + name.lower() + "-1")
    return ("# what is wrong: all checks", "bash {S}/check.sh",
            "# why it does not respond", f"docker logs --tail 50 {c}",
            "# restart it", f"docker restart {c}")


def backup_fix(stale: bool) -> tuple[str, ...]:
    out = ("# result and latest snapshots", "bash {S}/backup.sh status",
           "# backup container log", "docker logs --tail 50 matrix-backup-1")
    if stale:
        out += ("# is the matrix-backup partition mounted? (Windows: .\\stop.ps1, .\\start.ps1 mounts it)",
                "mount | grep matrix-backup")
    return out + ("# take a backup now", "bash {S}/backup.sh now")


def admin_fix(name: str) -> tuple[str, ...]:
    return ("# latest logins: time, name, IP", "bash {S}/users.sh logins",
            f"# not you: new password, delete keys and codes of '{name}', end sessions", f"bash {{S}}/users.sh user reset {name}",
            "# who is guessing passwords", "bash {S}/users.sh blocks")


def safe_name(identifier: object) -> bool:
    """The name from a failed login could be typed by anyone: only a plain member name goes into a ready command (it gets
    pasted into a root terminal) and into the notification text. fullmatch: "$" in NAME_RE would let a trailing newline through."""
    return isinstance(identifier, str) and NAME_RE.fullmatch(identifier) is not None


def lockout_fix(identifier: str | None) -> tuple[str, ...]:
    out = ("# who is blocked", "bash {S}/users.sh blocks")
    if safe_name(identifier):
        out += ("# a member made a typo — lift it", f"bash {{S}}/users.sh blocks clear {identifier}")
    return out


def code_fix(admin: str) -> tuple[str, ...]:
    return ("# it was not you: close login and issue a new bot code",
            f"bash {{S}}/users.sh user lock {admin}", f"bash {{S}}/users.sh bot totp {admin}")


def hhmm(epoch: float) -> str:
    return time.strftime("%d.%m %H:%M UTC", time.gmtime(epoch))


def minutes(sec: float) -> str:
    m = int(sec // 60)
    return f"{m} min" if m < 120 else f"{m // 60} h {m % 60} min"


@dataclass
class ServiceWatch:
    """Transitions "up -> down -> up again" with the DOWN_AFTER threshold."""

    fails: dict[str, int] = field(default_factory=dict)
    down_since: dict[str, float] = field(default_factory=dict)

    def update(self, name: str, ok: bool, now: float) -> Alert | None:
        if ok:
            self.fails[name] = 0
            since = self.down_since.pop(name, None)
            if since is not None:
                return Alert(f"✅ {name} is up again (was down {minutes(now - since)}, since {hhmm(since)}).")
            return None
        self.fails[name] = self.fails.get(name, 0) + 1
        if self.fails[name] == DOWN_AFTER:
            self.down_since[name] = now - 60 * (DOWN_AFTER - 1)
            return Alert(f"❌ {name} is not responding (since {hhmm(self.down_since[name])}).", service_fix(name))
        return None


FIRST_RUN_SEC = 15 * 60  # first check: report those who registered in the last 15 minutes


def iso_epoch(value: str | None) -> float | None:
    """Authentik time ("2026-11-25T10:00:00.123456Z" or with +00:00) -> seconds; unparseable — None."""
    if not value:
        return None
    try:
        from datetime import datetime
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def new_users(known: list[str] | None, current: list[tuple[str, str | None]], now: float) -> tuple[list[str], list[str]]:
    """current: (name, date_joined). -> (whom to report, whom to remember).
    First check (known is None): remember everyone, report only those registered within FIRST_RUN_SEC —
    otherwise a member added right after an update would be "lost"."""
    names = sorted(n for n, _ in current)
    if known is None:
        recent = sorted(n for n, j in current if (iso_epoch(j) or 0) > now - FIRST_RUN_SEC)
        return recent, names
    seen = set(known)
    return sorted(n for n in names if n not in seen), names


@dataclass(frozen=True)
class BackupState:
    run_epoch: int
    status: str


def parse_backup(line: str) -> BackupState | None:
    """backupd.sh state line: "run_time result snapshot_time fingerprint used_% prune_day"."""
    parts = line.split()
    if len(parts) < 2 or not parts[0].isdigit():
        return None
    return BackupState(int(parts[0]), parts[1])


BACKUP_START_SEC = 30 * 60  # after start: the first backup comes in 5 minutes, plus margin for its duration
WATCH_GAP_SEC = 10 * 60  # no checks for longer than this — the PC was asleep


def backup_quiet(now: float, last_check: float | None, quiet_until: float, interval_min: int) -> float:
    """Until when not to write "backup has not run": the PC was off (last_check None — the first check after the bot
    started) or asleep (the backup container does not count time in sleep: a whole interval may pass before its check)."""
    if last_check is None:
        return now + BACKUP_START_SEC
    if now - last_check > WATCH_GAP_SEC:
        return max(quiet_until, now + interval_min * 60 + BACKUP_START_SEC)
    return quiet_until


def backup_event(prev: dict, st: BackupState | None, now: float, interval_min: int,
                 quiet_until: float = 0) -> tuple[Alert | None, dict]:
    """(text or None, new state). prev: {"error": str|None, "stale": bool}.
    quiet_until — do not start the "has not run" alarm before this time (see backup_quiet); errors — at once."""
    state = {"error": prev.get("error"), "stale": prev.get("stale", False)}
    if st is None:
        return None, state
    msg = None
    stale = now - st.run_epoch > interval_min * 60 * 2 + BACKUP_GRACE_SEC
    waiting = stale and not state["stale"] and now < quiet_until  # waiting for the first backup check after start
    if stale and not state["stale"] and not waiting:
        msg = Alert(f"⚠️ Backup has not run since {hhmm(st.run_epoch)} ({minutes(now - st.run_epoch)}). "
                    "Is the matrix-backup partition mounted?", backup_fix(True))
    elif not stale and state["stale"] and not st.status.startswith("error"):
        msg = Alert("✅ Backup is running again.")
    state["stale"] = stale and not waiting
    if st.status.startswith("error"):
        reason = st.status.removeprefix("error:").replace("_", " ") or "unknown"
        if state["error"] != st.status:
            msg = Alert(f"❌ Backup failed ({hhmm(st.run_epoch)}): {reason}.", backup_fix(False))
        state["error"] = st.status
    elif state["error"] and not stale:
        msg = Alert("✅ Backup succeeds again.")
        state["error"] = None
    return msg, state


LOGIN_QUIET_SEC = 10 * 60  # one Matrix login = several login events in Authentik (max_age: 60) — do not repeat


def admin_logins(events: list[dict], cursor: str | None, watch: set[str], recent: dict | None,
                 now: float) -> tuple[list[Alert], str | None, dict]:
    """Authentik events action=login newer than cursor for names in watch -> (notifications, new cursor, recent).
    One notification per "name + IP"; the same "name + IP" within LOGIN_QUIET_SEC — no repeat.
    recent: {"name|IP": time of the last notification}. First run (cursor is None) — only remember the time."""
    newest = max((e.get("created") or "" for e in events), default="") or cursor
    recent = {k: t for k, t in (recent or {}).items() if now - t < LOGIN_QUIET_SEC}
    if cursor is None:
        return [], newest or "", recent
    groups: dict[str, list[dict]] = {}
    for e in sorted(events, key=lambda e: e.get("created") or ""):
        name = (e.get("user") or {}).get("username") or ""
        if (e.get("created") or "") > cursor and name in watch:
            groups.setdefault(f"{name}|{e.get('client_ip') or '?'}", []).append(e)
    out = []
    for key, evs in groups.items():
        if key in recent:
            continue
        recent[key] = now
        name, ip = key.split("|", 1)
        when = (evs[-1].get("created") or "")[:16].replace("T", " ")
        more = f", logins in a row: {len(evs)}" if len(evs) > 1 else ""
        out.append(Alert(f"🔑 Authentik administrator login '{name}' from IP {ip} ({when} UTC{more}). "
                         "If it was not you — commands below.", admin_fix(name)))
    return out, newest, recent


def lockouts(scores: list[dict], known: list[str] | None) -> tuple[list[Alert], list[str]]:
    """Reputation records that reached LOCK_SCORE for the first time -> (texts, keys closed now)."""
    closed = {f"{s.get('identifier')}|{s.get('ip')}": s for s in scores if (s.get("score") or 0) <= LOCK_SCORE}
    if known is None:
        return [], sorted(closed)
    fresh = [s for k, s in sorted(closed.items()) if k not in set(known)]
    if len(fresh) > 3:  # guessing across many names — one message, not dozens
        ips = sorted({str(s.get("ip")) for s in fresh})
        return [Alert(f"🛡️ Login closed after wrong passwords for {len(fresh)} names (IP: {', '.join(ips[:5])}"
                      f"{' …' if len(ips) > 5 else ''}). Looks like brute force. List: blocks", lockout_fix(None))], sorted(closed)
    out = []
    for s in fresh:
        name = s.get("identifier")
        if safe_name(name):
            text = (f"🛡️ Login closed after wrong passwords: '{name}' from IP {s.get('ip')}. "
                    f"If it is a member — lift it: unblock {name}")
        else:
            text = (f"🛡️ Login closed after wrong passwords from IP {s.get('ip')}. The typed name does not look like a member name "
                    "and is not shown here. List: blocks (do not copy the name from there into a terminal)")
        out.append(Alert(text, lockout_fix(name)))
    return out, sorted(closed)
