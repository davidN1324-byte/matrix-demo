"""python -m adminbot run | health | trust-reset <@name:domain>"""

import sys
import time
from pathlib import Path


def _health() -> int:
    # For Docker: the last sync with Synapse was less than 3 minutes ago
    try:
        return 0 if time.time() - Path("/tmp/heartbeat").stat().st_mtime < 180 else 1
    except OSError:
        return 1


def _trust_reset(mxid: str) -> int:
    # A member reset their encryption keys (a new "identity" in Element): the bot stops trusting them
    # until an administrator confirms it on the server (users.sh bot trust-reset <name>)
    import sqlite3

    db = sqlite3.connect("/data/crypto.db", timeout=30)
    with db:
        n = db.execute(
            "UPDATE crypto_cross_signing_keys SET first_seen_key=key WHERE user_id=?", (mxid,)
        ).rowcount
    print(f"{mxid}: new signing keys accepted: {n}")
    return 0


def main() -> int:
    cmd = sys.argv[1] if len(sys.argv) > 1 else "run"
    if cmd == "health":
        return _health()
    if cmd == "trust-reset" and len(sys.argv) == 3:
        return _trust_reset(sys.argv[2])
    if cmd == "run":
        import asyncio

        from .bot import main as run

        asyncio.run(run())
        return 0
    print(__doc__)
    return 2


sys.exit(main())
