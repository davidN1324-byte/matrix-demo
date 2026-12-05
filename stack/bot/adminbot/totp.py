"""TOTP (RFC 6238): 6 digits, 30 seconds, SHA-1 — as in Aegis and Google Authenticator. No third-party libraries."""

from __future__ import annotations

import base64
import hashlib
import hmac
import struct
import time

STEP = 30
DIGITS = 6


def _key(secret: str) -> bytes:
    s = secret.strip().replace(" ", "").upper()
    s += "=" * (-len(s) % 8)
    return base64.b32decode(s)


def valid_secret(secret: str) -> bool:
    try:
        return len(_key(secret)) >= 16
    except (ValueError, TypeError):
        return False


def code_at(secret: str, counter: int, digits: int = DIGITS) -> str:
    h = hmac.new(_key(secret), struct.pack(">Q", counter), hashlib.sha1).digest()
    o = h[-1] & 0x0F
    n = (struct.unpack(">I", h[o : o + 4])[0] & 0x7FFFFFFF) % (10**digits)
    return f"{n:0{digits}d}"


def verify(
    secret: str, code: str, *, now: float | None = None, window: int = 1, last_counter: int = -1
) -> int | None:
    """Step number if the code is valid (±window steps from now), otherwise None.
    Steps <= last_counter are rejected: the same code never works twice."""
    if not (len(code) == DIGITS and code.isdigit()):
        return None
    t = int((time.time() if now is None else now) // STEP)
    for c in range(t - window, t + window + 1):
        if c > last_counter and hmac.compare_digest(code_at(secret, c), code):
            return c
    return None
