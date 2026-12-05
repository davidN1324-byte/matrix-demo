# DNS and Cloudflare

[← Contents](../../README.md) · Next: [VPS](vps.md)

> **The installation order is in [clean-install.md](../clean-install.md).** This page has the details.

## Records

Cloudflare -> your domain -> DNS. Type **A**, proxy **off** (grey cloud), value — the **primary** IPv4 of the VPS
(not a floating/reserved IP: WireGuard and TURN replies leave from the primary address).

| Name | Purpose |
| --- | --- |
| `@` (`example.com`) | `.well-known/matrix/client`: apps learn the server, login and call addresses from the server name. Everything else -> `matrix.` |
| `matrix` | Element Web and Synapse (API for the apps) |
| `chat` | short alias -> `matrix.` |
| `auth` | MAS: Matrix login (redirects to `id.`), sessions |
| `id` | Authentik: passkey login, second factor, invitation-only enrollment |
| `rtc` | calls: tokens and LiveKit signalling |
| `turn` | LiveKit TURN (UDP 3478) directly on the VPS; not routed by nginx, no certificate needed |

The proxy must stay off: Cloudflare's proxy would terminate TLS itself, while this setup passes TLS through to home.

CAA: if `@` already has a CAA record, it must allow `letsencrypt.org` (with `validationmethods=dns-01`, if restricted).

Check (after a minute or two): `dig +short matrix.example.com @1.1.1.1` -> the VPS IP (for each name).

## Root is taken

User IDs `@name:example.com` require `https://example.com/.well-known/matrix/client` to serve the JSON from
`stack/caddy/Caddyfile` (the `{$DOMAIN}` block). If the root already points to another site, do not change the record —
serve that JSON for `/.well-known/matrix/client` from the other site, with the header
`Access-Control-Allow-Origin: *`, and remove `<DOMAIN>` from `/etc/nginx/stream-sni.d/matrix.conf` on the VPS.
**The server name (`DOMAIN`) cannot change after the first start** — only by deleting the database.

## Cloudflare token (DNS-01)

My Profile -> API Tokens -> Create Token -> template **Edit zone DNS** -> Zone Resources: your domain only.
At home: `bash $DATA_ROOT/stack/scripts/keys.sh set CF_API_TOKEN`. The VPS does not need the token.
