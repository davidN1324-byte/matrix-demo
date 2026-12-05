"""HTTP to Authentik and MAS directly in the backend network (like users.sh: ak_api, mas_api)."""

from __future__ import annotations

import time
from typing import Any

import aiohttp

AK_URL = "http://authentik-server:9000/api/v3"
MAS_URL = "http://mas:8080"
TIMEOUT = aiohttp.ClientTimeout(total=20)


class ApiError(RuntimeError):
    def __init__(self, service: str, method: str, path: str, status: int, body: str) -> None:
        super().__init__(f"{service} {method} {path}: HTTP {status} {body[:300]}")
        self.status = status


async def _json(resp: aiohttp.ClientResponse) -> Any:
    if resp.status == 204:
        return None
    text = await resp.text()
    if not text:
        return None
    try:
        return await resp.json(content_type=None)
    except ValueError:
        return text


class Authentik:
    def __init__(self, session: aiohttp.ClientSession, token: str) -> None:
        self.s, self.token = session, token

    async def req(self, method: str, path: str, body: Any = None) -> Any:
        headers = {"Authorization": f"Bearer {self.token}", "Accept": "application/json"}
        async with self.s.request(method, AK_URL + path, json=body, headers=headers, timeout=TIMEOUT) as r:
            if r.status >= 300:
                raise ApiError("Authentik", method, path, r.status, await r.text())
            return await _json(r)


class MAS:
    """MAS admin API: client_credentials token of the MAS_ADMIN_CLIENT_ID client (scope urn:mas:admin)."""

    def __init__(self, session: aiohttp.ClientSession, client_id: str, secret: str) -> None:
        self.s, self.cid, self.secret = session, client_id, secret
        self._token, self._exp = "", 0.0

    async def _get_token(self) -> str:
        if self._token and self._exp > time.monotonic():
            return self._token
        data = {"grant_type": "client_credentials", "scope": "urn:mas:admin"}
        auth = aiohttp.BasicAuth(self.cid, self.secret)
        async with self.s.post(f"{MAS_URL}/oauth2/token", data=data, auth=auth, timeout=TIMEOUT) as r:
            if r.status != 200:
                raise ApiError("MAS", "POST", "/oauth2/token", r.status, await r.text())
            j = await r.json(content_type=None)
        self._token = j["access_token"]
        self._exp = time.monotonic() + max(30, int(j.get("expires_in", 300)) - 30)
        return self._token

    async def req(self, method: str, path: str, body: Any = None, params: dict | None = None) -> Any:
        headers = {"Authorization": f"Bearer {await self._get_token()}", "Accept": "application/json"}
        async with self.s.request(
            method, MAS_URL + path, json=body, params=params, headers=headers, timeout=TIMEOUT
        ) as r:
            if r.status >= 300:
                raise ApiError("MAS", method, path, r.status, await r.text())
            return await _json(r)

    async def user(self, username: str) -> dict | None:
        try:
            return (await self.req("GET", f"/api/admin/v1/users/by-username/{username}"))["data"]
        except ApiError as e:
            if e.status == 404:
                return None
            raise

    async def active_sessions(self, user_id: str) -> list[tuple[str, dict]]:
        """[(kind, session)] of active sessions: compat (Element X, legacy clients), oauth2 (Element), user (MAS browser)."""
        out: list[tuple[str, dict]] = []
        for kind in ("compat-sessions", "oauth2-sessions", "user-sessions"):
            after = None
            while True:
                params = {"filter[user]": user_id, "filter[status]": "active", "page[first]": "100"}
                if after:
                    params["page[after]"] = after
                page = await self.req("GET", f"/api/admin/v1/{kind}", params=params)
                data = page.get("data") or []
                out += [(kind, d) for d in data]
                if len(data) < 100:
                    break
                after = data[-1]["id"]
        return out

    async def finish_all_sessions(self, user_id: str) -> int:
        n = 0
        for kind, sess in await self.active_sessions(user_id):
            await self.req("POST", f"/api/admin/v1/{kind}/{sess['id']}/finish")
            n += 1
        return n


async def health(session: aiohttp.ClientSession) -> list[tuple[str, bool, str]]:
    checks = (
        ("Synapse", "http://synapse:8008/health"),
        ("MAS", "http://mas:8081/health"),
        ("Authentik", "http://authentik-server:9000/-/health/live/"),
    )
    out = []
    for name, url in checks:
        try:
            async with session.get(url, timeout=aiohttp.ClientTimeout(total=8)) as r:
                out.append((name, r.status < 300, f"HTTP {r.status}"))
        except Exception as e:  # noqa: BLE001 — any error = not responding
            out.append((name, False, type(e).__name__))
    return out
