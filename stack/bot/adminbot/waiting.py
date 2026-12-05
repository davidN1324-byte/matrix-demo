"""Waiting for a service at startup: the bot does not crash while Synapse restarts (depends_on applies only on `up`)."""

from __future__ import annotations

import asyncio
import logging
import time
from typing import Awaitable, Callable, TypeVar

T = TypeVar("T")
FIRST_PAUSE = 5.0
MAX_PAUSE = 60.0
LOG_EVERY = 300.0  # "waiting" to the log: at once, then every 5 minutes


async def until_ok(call: Callable[[], Awaitable[T]], retry_on: tuple[type[BaseException], ...],
                   log: logging.Logger, what: str, *, sleep=asyncio.sleep, clock=time.monotonic) -> T:
    pause, started, logged = FIRST_PAUSE, clock(), None
    while True:
        try:
            result = await call()
        except retry_on as e:
            now = clock()
            if logged is None or now - logged >= LOG_EVERY:
                log.warning("%s is not responding (%s), waiting…", what, e)
                logged = now
            await sleep(pause)
            pause = min(pause * 2, MAX_PAUSE)
            continue
        if logged is not None:
            log.info("%s is responding (waited %d s)", what, clock() - started)
        return result
