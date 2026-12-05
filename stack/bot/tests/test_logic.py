"""Logic tests without network or Matrix: python3 -m unittest discover -s tests (from stack/bot)."""

import asyncio
import base64
import importlib.util
import unittest
from unittest import mock

from adminbot import cleanup, commands, menus, names, notify, totp, waiting
from adminbot.gate import CONFIRM_SEC, LOCKOUT_SEC, UNLOCK_SEC, Gate

# RFC 6238, appendix B: key "12345678901234567890", SHA-1
RFC_SECRET = base64.b32encode(b"12345678901234567890").decode()


class Clock:
    def __init__(self, t: float = 1_000_000.0) -> None:
        self.t = t

    def __call__(self) -> float:
        return self.t


class TotpTest(unittest.TestCase):
    def test_rfc_vectors(self):
        for t, code8 in ((59, "94287082"), (1111111109, "07081804"), (1234567890, "89005924")):
            self.assertEqual(totp.code_at(RFC_SECRET, t // 30, digits=8), code8)

    def test_verify_window_and_reuse(self):
        now = 1234567890
        code = totp.code_at(RFC_SECRET, now // 30)
        c = totp.verify(RFC_SECRET, code, now=now)
        self.assertEqual(c, now // 30)
        self.assertIsNone(totp.verify(RFC_SECRET, code, now=now, last_counter=c))  # replay
        self.assertEqual(totp.verify(RFC_SECRET, code, now=now + 30), now // 30)  # adjacent step
        self.assertIsNone(totp.verify(RFC_SECRET, code, now=now + 90))  # expired
        self.assertIsNone(totp.verify(RFC_SECRET, "12345", now=now))
        self.assertIsNone(totp.verify(RFC_SECRET, "abcdef", now=now))

    def test_secret_format_from_users_sh(self):
        # users.sh: head -c 20 /dev/urandom | base32 | tr -d '='
        s = base64.b32encode(bytes(range(20))).decode().rstrip("=")
        self.assertTrue(totp.valid_secret(s))
        self.assertFalse(totp.valid_secret("not base32!"))


class GateTest(unittest.TestCase):
    def setUp(self):
        self.clock = Clock(1234567890.0)
        self.g = Gate(clock=self.clock)

    def code(self):
        return totp.code_at(RFC_SECRET, int(self.clock.t // 30))

    def test_unlock_and_expire(self):
        self.assertFalse(self.g.is_open("a"))
        self.assertTrue(self.g.try_code("a", RFC_SECRET, self.code()).ok)
        self.assertTrue(self.g.is_open("a"))
        self.assertFalse(self.g.is_open("b"))  # each administrator has their own state
        self.clock.t += UNLOCK_SEC + 1
        self.assertFalse(self.g.is_open("a"))

    def test_code_not_reusable(self):
        c = self.code()
        self.assertTrue(self.g.try_code("a", RFC_SECRET, c).ok)
        self.g.close("a")
        self.assertFalse(self.g.try_code("a", RFC_SECRET, c).ok)

    def test_lockout_after_three(self):
        r1 = self.g.try_code("a", RFC_SECRET, "000000")
        self.assertEqual(r1.attempts_left, 2)
        self.g.try_code("a", RFC_SECRET, "000001")
        r3 = self.g.try_code("a", RFC_SECRET, "000002")
        self.assertTrue(r3.lockout_started)
        r = self.g.try_code("a", RFC_SECRET, self.code())  # even a valid code is not accepted
        self.assertFalse(r.ok)
        self.assertGreater(r.locked_for, 0)
        self.clock.t += LOCKOUT_SEC + 1
        self.assertTrue(self.g.try_code("a", RFC_SECRET, self.code()).ok)

    def test_pending_expires(self):
        self.g.set_pending("a", "x")
        self.assertTrue(self.g.has_pending("a"))
        self.assertEqual(self.g.take_pending("a"), "x")
        self.assertIsNone(self.g.take_pending("a"))
        self.g.set_pending("a", "y")
        self.clock.t += CONFIRM_SEC + 1
        self.assertFalse(self.g.has_pending("a"))
        self.assertIsNone(self.g.take_pending("a"))


class CommandsTest(unittest.TestCase):
    def test_parse_ok(self):
        P = commands.parse
        self.assertEqual(P("invite").args, (2, False))
        self.assertEqual(P("Invite 7 multi").args, (7, True))
        self.assertEqual(P("invite multi 1").args, (1, True))
        self.assertEqual(P("lock ivan").args, ("ivan",))
        self.assertEqual(P("Lock Ivan").args, ("ivan",))  # phones type a capital letter
        self.assertTrue(P("delete ivan").confirm)
        self.assertFalse(P("lock ivan").confirm)
        self.assertEqual(P("unblock all").args, ("",))
        self.assertEqual(P("unblock 10.0.0.1").args, ("10.0.0.1",))
        self.assertEqual(P("unblock alice").args, ("alice",))
        self.assertEqual(P("revoke 0b3c6a8e-1d2f-4a5b-8c9d-0e1f2a3b4c5d").name, "revoke")

    def test_parse_rejects(self):
        for bad in ("", "rm -rf", "lock", "lock ivan petr", "lock ../x", "invite 0",
                    "invite 91", "invite abc", "users all", "users 0", "users 1 2",
                    "revoke 123", "unblock ;id", "delete @ivan:x", "lock $(id)", "user", "menu 1"):
            with self.assertRaises(commands.ParseError, msg=bad):
                commands.parse(bad)

    def test_helpers(self):
        self.assertTrue(commands.is_code(" 123456 "))
        self.assertFalse(commands.is_code("1234567"))
        self.assertTrue(commands.is_yes("Yes"))
        self.assertFalse(commands.is_yes("yes delete"))
        for yes in ("✅", "✅\ufe0f", " ✅ ", "yes", "Y", "+"):  # ✅ as a message confirms
            self.assertTrue(commands.is_yes(yes), yes)
        for no in ("❌", "✅ delete", "", "\ufe0f", "👍"):
            self.assertFalse(commands.is_yes(no), no)
        self.assertIn("invite", commands.help_text())
        self.assertIn("menu", commands.help_text())

    def test_parse_stage2(self):
        P = commands.parse
        self.assertEqual(P("users").args, (1,))
        self.assertEqual(P("Users 3").args, (3,))
        self.assertEqual(P("user Alice").args, ("alice",))
        self.assertEqual(P("menu").name, "menu")
        self.assertEqual(P("help").name, "help")
        self.assertEqual(P("?").name, "help")
        self.assertEqual(P("Lock Ivan"), P("lock ivan"))
        self.assertEqual(P("unblock all").args, ("",))
        self.assertEqual(P("invite 7 multi").args, (7, True))

    def test_qr_command(self):
        uuid = "0123abcd-0123-4abc-8def-0123456789ab"
        self.assertEqual(commands.parse(f"QR {uuid}"), commands.Command("qr", (uuid,)))
        for bad in ("qr", "qr abc", f"qr {uuid} x"):
            with self.assertRaises(commands.ParseError, msg=bad):
                commands.parse(bad)
        self.assertFalse(commands.Command("qr", (uuid,)).confirm)  # display only

    @unittest.skipUnless(importlib.util.find_spec("segno"), "no segno (installed in the bot image)")
    def test_qr_png(self):
        from adminbot import qrimg
        data, w, h = qrimg.png("https://id.example.org/if/flow/matrix-enrollment/?itoken=0123abcd-0123-4abc-8def-0123456789ab")
        self.assertTrue(data.startswith(b"\x89PNG\r\n\x1a\n"))
        self.assertEqual(w, h)
        self.assertGreater(w, 200)

    def test_invite_body_and_once(self):
        one = commands.invite_body("2026-12-04T10:00:00Z", False, "20261204-abc123", "flow-pk")
        many = commands.invite_body("2026-12-04T10:00:00Z", True, "20261204-abc123", "flow-pk")
        # single_use is always false: Authentik would delete the invitation as soon as the link is opened
        self.assertEqual((one["single_use"], many["single_use"]), (False, False))
        self.assertTrue(one["name"].startswith(commands.ONCE_PREFIX))
        self.assertFalse(many["name"].startswith(commands.ONCE_PREFIX))
        self.assertTrue(commands.invite_is_once(one))
        self.assertFalse(commands.invite_is_once(many))
        self.assertTrue(commands.invite_is_once({"name": "invite-old", "single_use": True}))  # legacy single-use

    def test_title_and_confirmed(self):
        C = commands.Command
        self.assertEqual(C("lock", ("ivan",)).title(), "lock ivan")
        self.assertEqual(C("unblock", ("",)).title(), "unblock all")
        self.assertEqual(C("invite", (7, True)).title(), "invite 7 multi")
        self.assertEqual(C("invite", (2, False)).title(), "invite 2")
        self.assertTrue(C("logout", ("ivan",)).confirmed().confirm)


class MenuTest(unittest.TestCase):
    def setUp(self):
        self.clock = Clock()
        self.book = menus.MenuBook(clock=self.clock)
        self.lock = commands.Command("lock", ("ivan",), True)

    def test_lookup_and_variation_selector(self):
        self.book.add("$e1", "a", [("🛡️", self.lock)])
        self.assertEqual(self.book.get("$e1", "a", "🛡"), self.lock)  # without U+FE0F
        self.assertEqual(self.book.get("$e1", "a", "🛡️"), self.lock)
        self.assertIsNone(self.book.get("$e1", "a", "👍"))  # just a reaction

    def test_other_admin_and_expiry(self):
        self.book.add("$e1", "a", [("1️⃣", self.lock)])
        self.assertIs(self.book.get("$e1", "b", "1️⃣"), menus.STALE)  # someone else's menu
        self.assertIs(self.book.get("$nope", "a", "1️⃣"), menus.STALE)
        self.clock.t += menus.MENU_SEC + 1
        self.assertIs(self.book.get("$e1", "a", "1️⃣"), menus.STALE)

    def test_forget_and_limit(self):
        for i in range(menus.MAX_MENUS + 5):
            self.book.add(f"$e{i}", "a", [("1️⃣", self.lock)])
        self.book.add("$b", "b", [("1️⃣", self.lock)])
        self.assertIs(self.book.get("$e0", "a", "1️⃣"), menus.STALE)  # evicted
        self.assertEqual(self.book.get(f"$e{menus.MAX_MENUS + 4}", "a", "1️⃣"), self.lock)
        self.book.forget("a")
        self.assertIs(self.book.get(f"$e{menus.MAX_MENUS + 4}", "a", "1️⃣"), menus.STALE)
        self.assertEqual(self.book.get("$b", "b", "1️⃣"), self.lock)

    def test_paging(self):
        self.assertEqual(menus.page_bounds(0, 1), (1, 1, 0, 0))
        self.assertEqual(menus.page_bounds(17, 2), (2, 3, 8, 16))
        self.assertEqual(menus.page_bounds(17, 99), (3, 3, 16, 17))
        keys = [k for k, _ in menus.nav(2, 3, "users")]
        self.assertEqual(keys, [menus.PREV, menus.NEXT, menus.HOME])
        self.assertEqual([k for k, _ in menus.nav(1, 1, "users")], [menus.HOME])
        self.assertLessEqual(menus.PAGE_SIZE, len(menus.KEYCAPS))

    def test_main_menu_commands_exist(self):
        _, menu = menus.main_text()
        known = {s.name for s in commands.SPECS} | {"invite_menu"}
        self.assertTrue(all(c.name in known for _, c in menu))



class NotifyTest(unittest.TestCase):
    def test_service_threshold_and_recovery(self):
        w, t = notify.ServiceWatch(), 1_000_000.0
        self.assertIsNone(w.update("MAS", False, t))  # one failure is not an alarm (restart)
        a = w.update("MAS", False, t + 60)
        self.assertIn("not responding", a.text)
        self.assertIn("docker restart matrix-mas-1", a.fix)
        self.assertIsNone(w.update("MAS", False, t + 120))  # no repeat
        a = w.update("MAS", True, t + 600)
        self.assertIn("up again", a.text)
        self.assertEqual(a.fix, ())  # "up again" comes without commands
        self.assertIsNone(w.update("MAS", True, t + 660))
        self.assertIsNone(w.update("MAS", False, t + 700))
        self.assertIsNone(w.update("MAS", True, t + 760))  # a short outage — neither alarm nor "up again"

    def test_new_users(self):
        now = notify.iso_epoch("2026-11-25T10:00:00Z")
        cur = [("b", "2026-11-01T10:00:00.123456Z"), ("a", "2026-11-25T09:55:00+00:00"), ("x", None)]
        # first check: remember everyone, report only fresh ones (registered 5 minutes ago)
        self.assertEqual(notify.new_users(None, cur, now), (["a"], ["a", "b", "x"]))
        self.assertEqual(notify.new_users(["a"], [("a", None), ("c", None)], now), (["c"], ["a", "c"]))
        self.assertEqual(notify.new_users(["a", "c"], [("a", None)], now), ([], ["a"]))
        self.assertIsNone(notify.iso_epoch("yesterday"))

    def test_backup(self):
        now, iv = 1_000_000, 60
        ok = notify.parse_backup(f"{now - 100} ok 1 fp 10 -")
        msg, st = notify.backup_event({}, ok, now, iv)
        self.assertIsNone(msg)
        err = notify.parse_backup(f"{now} error:pg_dump_mas_failed")
        msg, st = notify.backup_event(st, err, now, iv)
        self.assertIn("mas failed", msg.text)
        self.assertIn("bash {S}/backup.sh status", msg.fix)
        msg, st = notify.backup_event(st, err, now + 60, iv)
        self.assertIsNone(msg)  # the same error — no repeat
        msg, st = notify.backup_event(st, notify.parse_backup(f"{now + 3600} ok"), now + 3600, iv)
        self.assertIn("again", msg.text)
        old = notify.parse_backup(f"{now} ok")
        msg, st = notify.backup_event(st, old, now + 3 * 3600, iv)
        self.assertIn("has not run", msg.text)
        self.assertTrue(any("matrix-backup" in c for c in msg.fix))
        msg, st = notify.backup_event(st, old, now + 4 * 3600, iv)
        self.assertIsNone(msg)
        self.assertIsNone(notify.parse_backup(""))
        self.assertEqual(notify.backup_event(st, None, now, iv)[0], None)

    def test_backup_waits_for_first_check_after_start_and_sleep(self):
        now, iv = 1_000_000.0, 60
        old = notify.parse_backup(f"{int(now) - 53 * 3600} ok")
        quiet = notify.backup_quiet(now, None, 0, iv)  # first check after start
        self.assertEqual(quiet, now + 30 * 60)
        self.assertEqual(notify.backup_quiet(now + 60, now, quiet, iv), quiet)  # does not move further
        msg, st = notify.backup_event({}, old, now, iv, quiet)
        self.assertEqual((msg, st["stale"]), (None, False))
        # backup ran — neither alarm nor "running again"
        msg, _ = notify.backup_event(st, notify.parse_backup(f"{int(now) + 300} ok"), now + 360, iv, quiet)
        self.assertIsNone(msg)
        # did not run in time — alarm; an error shows at once, without waiting
        self.assertIn("has not run", notify.backup_event(st, old, quiet, iv, quiet)[0].text)
        err = notify.parse_backup(f"{int(now)} error:no_space")
        self.assertIn("failed", notify.backup_event({}, err, now + 1, iv, quiet)[0].text)
        # the alarm was raised before a restart — not repeated and not "forgotten": "running again" will come
        msg, st = notify.backup_event({"stale": True}, old, now, iv, quiet)
        self.assertEqual((msg, st["stale"]), (None, True))
        msg, _ = notify.backup_event(st, notify.parse_backup(f"{int(now) + 300} ok"), now + 360, iv, quiet)
        self.assertIn("running again", msg.text)
        # the PC was asleep: wait a whole interval + 30 minutes
        self.assertEqual(notify.backup_quiet(now + 9000, now, quiet, iv), now + 9000 + 90 * 60)

    def test_admin_logins(self):
        ev = [{"created": "2026-11-25T10:00:00.1Z", "user": {"username": "akadmin"}, "client_ip": "1.2.3.4"},
              {"created": "2026-11-25T09:00:00.1Z", "user": {"username": "ivan"}}]
        now = 1_000_000.0
        self.assertEqual(notify.admin_logins(ev, None, {"akadmin"}, None, now)[:2], ([], "2026-11-25T10:00:00.1Z"))
        texts, cur, rec = notify.admin_logins(ev, "2026-11-25T08:00:00Z", {"akadmin"}, None, now)
        self.assertEqual(len(texts), 1)
        self.assertIn("1.2.3.4", texts[0].text)
        self.assertIn("bash {S}/users.sh user reset akadmin", texts[0].fix)
        self.assertEqual(notify.admin_logins(ev, cur, {"akadmin"}, rec, now)[0], [])
        self.assertEqual(notify.admin_logins([], cur, {"akadmin"}, rec, now)[:2], ([], cur))

    def test_admin_login_burst_is_one_message(self):
        # one Matrix login = several login events (Authentik max_age: 60): one notification
        mk = lambda t, ip="1.2.3.4": {"created": t, "user": {"username": "admin-x"}, "client_ip": ip}
        burst = [mk("2026-11-25T10:00:01Z"), mk("2026-11-25T10:00:02Z"), mk("2026-11-25T10:00:30Z")]
        now = 1_000_000.0
        texts, cur, rec = notify.admin_logins(burst, "2026-11-25T09:00:00Z", {"admin-x"}, None, now)
        self.assertEqual(len(texts), 1)
        self.assertIn("logins in a row: 3", texts[0].text)
        # the next minute, another event from the same IP — quiet; from another IP — report
        later = [mk("2026-11-25T10:01:10Z"), mk("2026-11-25T10:01:11Z", "5.6.7.8")]
        texts, cur, rec = notify.admin_logins(later, cur, {"admin-x"}, rec, now + 60)
        self.assertEqual([("5.6.7.8" in t.text) for t in texts], [True])
        # after 10 minutes the same IP — report again
        again = [mk("2026-11-25T10:15:00Z")]
        texts, _, _ = notify.admin_logins(again, cur, {"admin-x"}, rec, now + notify.LOGIN_QUIET_SEC + 61)
        self.assertEqual(len(texts), 1)

    def test_lockouts(self):
        sc = [{"identifier": "ivan", "ip": "1.1.1.1", "score": -5}, {"identifier": "x", "ip": "2.2.2.2", "score": -2}]
        self.assertEqual(notify.lockouts(sc, None)[0], [])
        texts, known = notify.lockouts(sc, [])
        self.assertEqual(len(texts), 1)
        self.assertEqual(notify.lockouts(sc, known)[0], [])
        many = [{"identifier": f"u{i}", "ip": "9.9.9.9", "score": -6} for i in range(10)]
        self.assertEqual(len(notify.lockouts(many, [])[0]), 1)  # brute force — one message
        self.assertIn("bash {S}/users.sh blocks clear ivan", texts[0].fix)
        self.assertTrue(all(c.startswith(("#", "bash ", "docker ")) for c in notify.code_fix("alice")))

    def test_lockout_hostile_name(self):
        # anyone types the name on the login page: it must not get into a root command or the text
        bad = ["x; echo BAD", "x\necho BAD", "ivan\n", "$(echo BAD)", "`echo BAD`", "x|echo", "x&echo", "x>f", "a b",
               "-rf", "--all", "x'y", 'x"y', "x\\y", "Ivan", "ívan", "a" * 33, "", None, 5]
        plain = notify.lockout_fix(None)
        normal = notify.lockouts([{"identifier": "ivan", "ip": "1.1.1.1", "score": -5}], [])[0][0]
        self.assertIn("unblock ivan", normal.text)
        for name in bad:
            with self.subTest(name=name):
                self.assertEqual(notify.lockout_fix(name), plain)
                alerts, _ = notify.lockouts([{"identifier": name, "ip": "1.1.1.1", "score": -5}], [])
                self.assertEqual(len(alerts), 1)
                self.assertEqual(alerts[0].fix, plain)
                self.assertNotIn("«", alerts[0].text)
                self.assertNotIn("unblock", alerts[0].text)
                self.assertNotIn("\n", alerts[0].text)



class CleanupTest(unittest.TestCase):
    def ev(self, eid, age_min, type_="m.room.encrypted", **extra):
        return {"event_id": eid, "type": type_, "origin_server_ts": self.now - int(age_min * 60_000),
                "content": {"x": 1}, **extra}

    def setUp(self):
        self.now = 2_000_000_000_000

    def test_timer_alerts_and_state(self):
        events = [
            self.ev("$old", 31), self.ev("$new", 5), self.ev("$react", 40, "m.reaction"),
            self.ev("$alert", 120), self.ev("$alert_old", 25 * 60),
            self.ev("$member", 90, "m.room.member", state_key="@a:x"),  # state — never
            self.ev("$gone", 90, content={}),  # already redacted
            self.ev("$red", 90, unsigned={"redacted_because": {}}),
        ]
        alerts = {"$alert": 1, "$alert_old": 1}
        got = cleanup.to_redact(events, self.now, 30 * 60, alerts, all_now=False)
        self.assertEqual(sorted(got), ["$alert_old", "$old", "$react"])

    def test_close_now_keeps_alerts_and_notice(self):
        events = [self.ev("$a", 1), self.ev("$b", 0), self.ev("$closed", 0), self.ev("$alert", 1)]
        got = cleanup.to_redact(events, self.now, 30 * 60, {"$alert": 1}, all_now=True, keep={"$closed"})
        self.assertEqual(sorted(got), ["$a", "$b"])

    def test_clear_deletes_alerts_but_not_newer_ones(self):
        events = [self.ev("$msg", 2), self.ev("$alert", 120), self.ev("$alert_unseen", 0), self.ev("$reply", 0),
                  self.ev("$member", 90, "m.room.member", state_key="@a:x")]
        alerts, before = {"$alert": 1, "$alert_unseen": 1}, self.now - 60_000
        args = (events, self.now, float("inf"), alerts)  # inf — auto-deletion off: clear still works
        got = cleanup.to_redact(*args, all_now=True, before_ms=before, alerts_too=True)
        self.assertEqual(got, ["$msg", "$alert"])
        # close (without alerts_too) and an ordinary pass leave notifications younger than a day alone
        self.assertEqual(cleanup.to_redact(*args, all_now=True, before_ms=before), ["$msg"])
        self.assertEqual(cleanup.to_redact(*args, all_now=False, alerts_too=True), [])

    def test_clear_is_text_only(self):
        self.assertEqual(commands.parse("CLEAR"), commands.Command("clear"))
        self.assertIn("clear", commands.help_text())
        for _text, menu in (menus.main_text(""), menus.invite_text()):
            self.assertNotIn("clear", [c.name for _k, c in menu])

    def test_close_does_not_delete_newer_messages(self):
        events = [self.ev("$old", 2), self.ev("$after", 0)]
        got = cleanup.to_redact(events, self.now, 30 * 60, {}, all_now=True, before_ms=self.now - 60_000)
        self.assertEqual(got, ["$old"])

    # --- reading history and deleting (no network) ---
    def history(self, pages):
        """pages: list of event pages from new to old -> fetch, like /messages; calls — how many pages were read."""
        calls = []

        async def fetch(token):
            i = int(token or 0)
            calls.append(i)
            return {"chunk": pages[i], **({"end": str(i + 1)} if i + 1 < len(pages) else {})}
        return fetch, calls

    def pick(self, alerts=()):
        return lambda evs: cleanup.to_redact(evs, self.now, 30 * 60, dict.fromkeys(alerts, 1), all_now=False)

    def redactor(self, results=None):
        """results: {event_id: [results in order]}, default ok. -> redact, call order."""
        order, results = [], {k: list(v) for k, v in (results or {}).items()}

        async def redact(eid):
            order.append(eid)
            left = results.get(eid)
            return (left.pop(0) if len(left) > 1 else left[0]) if left else cleanup.OK
        return redact, order

    async def no_sleep(self, sec):
        self.slept = getattr(self, "slept", []) + [sec]

    def test_old_alert_behind_thousands_of_events(self):
        # regression: only the last 1000 events used to be read, so yesterday's notification behind them was never deleted
        noise = [[self.ev(f"$r{p}_{i}", 10 + p, "m.room.redaction") for i in range(500)] for p in range(6)]
        fetch, calls = self.history(noise + [[self.ev("$yesterday", 26 * 60)]])
        found, complete = asyncio.run(cleanup.collect(fetch, self.pick(["$yesterday"]), 0))
        self.assertEqual((list(found), complete, len(calls)), (["$yesterday"], True, 7))

    def test_empty_page_is_not_the_end(self):
        fetch, _ = self.history([[self.ev("$new", 1)], [], [self.ev("$old", 60)]])
        found, complete = asyncio.run(cleanup.collect(fetch, self.pick(), 0))
        self.assertEqual((list(found), complete), (["$old"], True))

    def test_floor_stops_reading_and_page_limit_is_incomplete(self):
        pages = [[self.ev("$a", 40)], [self.ev("$b", 2000)], [self.ev("$c", 3000)]]
        fetch, calls = self.history(pages)
        found, complete = asyncio.run(cleanup.collect(fetch, self.pick(), self.now - 1500 * 60_000))
        self.assertEqual((complete, len(calls)), (True, 2))
        fetch, _ = self.history(pages)
        with mock.patch.object(cleanup, "MAX_PAGES", 2):
            self.assertFalse(asyncio.run(cleanup.collect(fetch, self.pick(), 0))[1])

    def test_remove_oldest_first_and_error_does_not_block(self):
        redact, order = self.redactor({"$bad": [cleanup.ERROR]})
        done = asyncio.run(cleanup.remove({"$new": 3, "$bad": 1, "$mid": 2}, redact, self.no_sleep))
        self.assertEqual((order, done), (["$bad", "$mid", "$new"], {"$mid", "$new"}))

    def test_remove_limit_retries_then_stops_and_down_stops(self):
        redact, order = self.redactor({"$a": [cleanup.LIMIT, cleanup.LIMIT, cleanup.OK]})
        self.assertEqual(asyncio.run(cleanup.remove({"$a": 1}, redact, self.no_sleep)), {"$a"})
        self.assertEqual(self.slept, [3, 6])
        for res, calls in ((cleanup.LIMIT, cleanup.LIMIT_TRIES), (cleanup.DOWN, 1)):
            redact, order = self.redactor({"$a": [res]})
            self.assertEqual(asyncio.run(cleanup.remove({"$a": 1, "$b": 2}, redact, self.no_sleep)), set())
            self.assertEqual(order, ["$a"] * calls)

    def test_remove_pace_and_stop(self):
        found = {f"${i}": i for i in range(cleanup.FREE_DELETES + 2)}
        for paced, pauses in ((True, 2), (False, 0)):
            self.slept = []
            redact, _ = self.redactor()
            self.assertEqual(len(asyncio.run(cleanup.remove(found, redact, self.no_sleep, paced=paced))), len(found))
            self.assertEqual(self.slept, [cleanup.PACE_SEC] * pauses)
        redact, order = self.redactor()
        asyncio.run(cleanup.remove(found, redact, self.no_sleep, stop=lambda: len(order) >= 3))
        self.assertEqual(len(order), 3)

    def test_next_floor(self):
        base = self.now - 25 * 3600 * 1000
        self.assertEqual(cleanup.next_floor(self.now, True, [], 0), base)
        self.assertEqual(cleanup.next_floor(self.now, True, [base - 5, self.now], 0), base - 5)  # what was not deleted is not lost
        self.assertEqual(cleanup.next_floor(self.now, False, [], 7), 7)

    def test_parse_minutes(self):
        self.assertEqual(cleanup.parse_minutes(None), 30)
        self.assertEqual(cleanup.parse_minutes("0"), 0)
        self.assertEqual(cleanup.parse_minutes("15"), 15)
        self.assertEqual(cleanup.parse_minutes("2"), 5)
        self.assertEqual(cleanup.parse_minutes("99999"), 1440)
        self.assertEqual(cleanup.parse_minutes("abc"), 30)


class NamesTest(unittest.TestCase):
    def _u(self, name, deactivated=None):
        return {"attributes": {"username": name, "deactivated_at": deactivated}}

    def test_reserve_only_deactivated_without_authentik_record(self):
        mas = [self._u("anna"), self._u("boris", "2026-11-01T00:00:00Z"), self._u("vera", "2026-11-02T00:00:00Z"),
               self._u("adminbot", "2026-11-03T00:00:00Z"), self._u("admin-1a2b3c", "2026-11-03T00:00:00Z"),
               {"attributes": {}}]
        got = names.to_reserve(mas, {"anna", "vera"}, {"adminbot", "admin-1a2b3c"})
        self.assertEqual(got, ["boris"])  # active, already reserved and service accounts are left alone

    def test_placeholder_cannot_log_in(self):
        b = names.placeholder("boris")
        self.assertEqual((b["username"], b["is_active"], b["path"]), ("boris", False, names.DELETED_PATH))
        self.assertNotIn("password", b)


class WaitingTest(unittest.TestCase):
    def test_retries_until_ok(self):
        calls, pauses = [], []

        async def call():
            calls.append(1)
            if len(calls) < 4:
                raise ConnectionError("refused")
            return "ok"

        async def sleep(s):
            pauses.append(s)

        log = mock.Mock()
        r = asyncio.run(waiting.until_ok(call, (ConnectionError,), log, "Synapse", sleep=sleep, clock=lambda: 0.0))
        self.assertEqual(r, "ok")
        self.assertEqual(pauses, [5.0, 10.0, 20.0])
        self.assertEqual(log.warning.call_count, 1)  # "waiting" once, not on every attempt
        log.info.assert_called_once()

    def test_other_errors_not_swallowed(self):
        async def call():
            raise ValueError("bad token")

        with self.assertRaises(ValueError):
            asyncio.run(waiting.until_ok(call, (ConnectionError,), mock.Mock(), "Synapse"))


if __name__ == "__main__":
    unittest.main()
