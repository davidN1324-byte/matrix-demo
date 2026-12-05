"""Names of deleted members are never reissued.

A deleted member stays in Authentik as an inactive record with path DELETED_PATH: the name is taken, enrollment with it
is impossible (policy matrix-enrollment-username), and the Matrix account (deactivated in MAS) never goes to a new person —
neither the previous owner's room rights nor their @name address. To free a name: users.sh user release (it first checks
that the address has no rights left in rooms — purge does not erase them, they are stored per address).
"""

from __future__ import annotations

DELETED_PATH = "users/deleted"


def placeholder(name: str) -> dict:
    """Body of POST /core/users/ for a "name taken" record: nobody can log in to it (inactive, no password)."""
    return {"username": name, "name": f"{name} (deleted)", "is_active": False, "path": DELETED_PATH,
            "type": "internal"}


def to_reserve(mas_users: list[dict], ak_names: set[str], skip: set[str]) -> list[str]:
    """Accounts deactivated in MAS without an Authentik record: they need a "name taken" record.
    mas_users — data from /api/admin/v1/users, ak_names — all Authentik names, skip — service accounts and administrators."""
    out = []
    for d in mas_users:
        a = d.get("attributes") or {}
        name = a.get("username")
        if name and a.get("deactivated_at") and name not in ak_names and name not in skip:
            out.append(name)
    return out
