# Certificates: Let's Encrypt only

[← Contents](../../README.md) · Back: [Tunnel wg1](wireguard.md)

All public names (`example.com`, `matrix.`, `chat.`, `auth.`, `rtc.`, `id.`) get **Let's Encrypt** certificates
in Caddy at home through **DNS-01** (Cloudflare API). Port 80 is not needed, the VPS stores no certificates, and the
private keys never leave home (`$DATA_ROOT/caddy/data`). Renewal is automatic.
There are no self-signed certificates anywhere: browsers and apps show no warnings.

- `turn.<DOMAIN>` needs no certificate: TURN works over UDP 3478 (no TURN/TLS in this version).
- **Call media** is encrypted by WebRTC (DTLS-SRTP) and Element Call E2EE — it is not HTTPS, the apps verify it themselves.
- Inside Docker, containers reach the same names directly at Caddy (port 443) and see the real certificates too.

## Staging -> production

While setting things up, use Let's Encrypt **staging** (no rate limits are used up; the certificate is "untrusted" —
the browser warns, that is expected):
```bash
bash $DATA_ROOT/stack/scripts/keys.sh set ACME_CA    # https://acme-staging-v02.api.letsencrypt.org/directory
```
With staging, `lk-jwt-service` does not trust the certificate: calls do not work until you switch to production
(or temporarily uncomment `LIVEKIT_INSECURE_SKIP_VERIFY_TLS` in `docker-compose.yml`).

When `check.sh` shows all names (marked STAGING):
```bash
bash $DATA_ROOT/stack/scripts/keys.sh set ACME_CA    # https://acme-v02.api.letsencrypt.org/directory
```
Restart the stack. `check.sh`: `[ OK ] <name>: Let's Encrypt, N more days` for all six names. Login through Authentik
does not work with staging: MAS does not trust the test certificate.

## If a certificate is not issued

`docker logs matrix-caddy-1 2>&1 | grep -i -E 'acme|challenge|error'`:
a wrong or revoked `CF_API_TOKEN`; the token has no access to the zone; CAA forbids `dns-01`; a Let's Encrypt rate
limit (wait an hour, test on staging).
