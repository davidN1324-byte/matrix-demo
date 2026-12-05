"""Command access: an authenticator-app code opens the bot for 15 minutes, 3 wrong codes — locked for 15 minutes,
dangerous actions wait 60 seconds for confirmation. State lives only in memory: a bot restart = closed again."""

from __future__ import annotations

import time
from dataclasses import dataclass, field
from typing import Any, Callable

from . import totp

UNLOCK_SEC = 15 * 60
FAIL_LIMIT = 3
LOCKOUT_SEC = 15 * 60
CONFIRM_SEC = 60


@dataclass
class _State:
    open_until: float = 0.0
    fails: int = 0
    lockout_until: float = 0.0
    last_counter: int = -1
    pending: Any = None
    pending_until: float = 0.0


@dataclass
class CodeResult:
    ok: bool
    lockout_started: bool = False  # this very attempt closed access (notify the others)
    locked_for: int = 0  # seconds left until access reopens
    attempts_left: int = 0


@dataclass
class Gate:
    clock: Callable[[], float] = time.time
    _s: dict[str, _State] = field(default_factory=dict)

    def _st(self, admin: str) -> _State:
        return self._s.setdefault(admin, _State())

    def is_open(self, admin: str) -> bool:
        return self._st(admin).open_until > self.clock()

    def open_for(self, admin: str) -> int:
        return max(0, int(self._st(admin).open_until - self.clock()))

    def lockout_for(self, admin: str) -> int:
        return max(0, int(self._st(admin).lockout_until - self.clock()))

    def try_code(self, admin: str, secret: str, code: str) -> CodeResult:
        st, now = self._st(admin), self.clock()
        if st.lockout_until > now:
            return CodeResult(False, locked_for=int(st.lockout_until - now))
        counter = totp.verify(secret, code, now=now, last_counter=st.last_counter)
        if counter is not None:
            st.last_counter, st.fails, st.open_until = counter, 0, now + UNLOCK_SEC
            return CodeResult(True)
        st.fails += 1
        if st.fails >= FAIL_LIMIT:
            st.fails, st.lockout_until = 0, now + LOCKOUT_SEC
            return CodeResult(False, lockout_started=True, locked_for=LOCKOUT_SEC)
        return CodeResult(False, attempts_left=FAIL_LIMIT - st.fails)

    def close(self, admin: str) -> None:
        st = self._st(admin)
        st.open_until, st.pending = 0.0, None

    def set_pending(self, admin: str, action: Any) -> None:
        st = self._st(admin)
        st.pending, st.pending_until = action, self.clock() + CONFIRM_SEC

    def take_pending(self, admin: str) -> Any:
        """The action awaiting confirmation (and reset). Expired — None."""
        st = self._st(admin)
        action, until = st.pending, st.pending_until
        st.pending = None
        return action if action is not None and until > self.clock() else None

    def has_pending(self, admin: str) -> bool:
        st = self._st(admin)
        return st.pending is not None and st.pending_until > self.clock()
