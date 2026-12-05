"""Invitation QR code: a PNG to send to the chat (command qr, the 📷 button under an invitation).

segno is pure Python without dependencies (requirements.txt). Imported inside the function: the module imports without segno
(tests without it simply skip the image check)."""

from __future__ import annotations

import io

SCALE = 10  # pixels per module: the image is ~400–600 px, easy to point a camera at
BORDER = 4  # "quiet zone" per the QR standard


def png(data: str) -> tuple[bytes, int, int]:
    """-> (PNG, width, height). Error correction M (15 %): readable from a screen and from a photo of a screen."""
    import segno

    code = segno.make(data, error="m", micro=False)
    buf = io.BytesIO()
    code.save(buf, kind="png", scale=SCALE, border=BORDER, dark="#000000", light="#ffffff")
    w, h = code.symbol_size(scale=SCALE, border=BORDER)
    return buf.getvalue(), w, h
