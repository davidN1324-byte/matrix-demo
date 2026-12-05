# Image updates

[← Contents](../../README.md) · Updating the project itself: [project-update.md](project-update.md)

## New image versions (automatic)

After a start (**[Windows]** the end of `start.ps1`; **[Linux]** the `matrix-stack` service, in the background)
`image-update.sh` looks at the tags in the Docker registries (Docker Hub, ghcr.io) for Synapse, MAS, Element Web,
Authentik, lk-jwt-service, synapse-admin, restic:
- **fixes** (`1.12.35 -> 1.12.36`) install themselves;
- **big ones** (`1.29 -> 1.30`): Windows — `start.ps1` asks; Linux — to the log (`journalctl -u matrix-image-update`),
  to install with a question: `sudo bash $DATA_ROOT/stack/scripts/image-update.sh`;
- LiveKit (VPS) and Caddy — report only: they are updated together with the project.

Before installing — a dump of all databases (`dumps/before-image-update-*.sql.gz`, last 3) and the list of `check.sh`
errors; after — `check.sh` again. **New `[FAIL]` lines — the previous versions come back** (the images are still on
disk), and for Synapse, MAS and Authentik **their database comes back from that dump too**: a new version migrates the
schema on start, and the previous version does not start on the migrated schema (Authentik: `Unsupported downgrade` /
`Major version skips are not allowed`). Whatever was written to those databases during the check (minutes) is lost.
New `[FAIL]` lines are checked two more times 90 s apart (after an update Authentik spends a while applying its
configuration) and written to the log `$DATA_ROOT/status/image-update.log`.
Warnings `[ !! ]` do not trigger a rollback — look at `check.sh`.
The result — updated, not done, rolled back — goes to the system journal (`journalctl -t matrix-stack`), on Linux and
Windows alike (`image-update.sh report <result>`; `notify()` in `scripts/lib.sh` is the place to plug in a push service).

Restore one database from the dump by hand (the services of that database are stopped; then **[Windows]**
`.\stop.ps1`, `.\start.ps1 -NoImageUpdate`; **[Linux]** `systemctl restart matrix-stack`):
```bash
bash $DATA_ROOT/stack/scripts/image-update.sh restore-db authentik        # from the latest dump (synapse | mas | authentik)
bash $DATA_ROOT/stack/scripts/image-update.sh restore-db authentik $DATA_ROOT/dumps/before-image-update-<date>.sql.gz
```
The version in `.env` (`AUTHENTIK_IMAGE=` …) must match the one the dump was taken with (before the update: empty or the previous one).

Installed versions are written to `.env` (`SYNAPSE_IMAGE=…` etc.; project files do not change). After a project update
with the same or a newer version, the `.env` value is removed automatically. Turn off: **[Windows]**
`.\start.ps1 -NoImageUpdate`; **[Linux]** `IMAGE_UPDATE=off` in `/etc/matrix-stack.conf`. Just look:
`bash $DATA_ROOT/stack/scripts/versions.sh`.
Release notes: Synapse — github.com/element-hq/synapse/releases, MAS — …/matrix-authentication-service/releases,
Element — …/element-web/releases, Authentik — github.com/goauthentik/authentik/releases.

## Manual update

Image versions are pinned in `docker-compose.yml` (and LiveKit in `vps/matrix-vps-install.sh`). New pinned versions
arrive with a project update ([project-update.md](project-update.md)); do not edit the numbers by hand.

**[Home]**
```bash
bash $DATA_ROOT/stack/scripts/update.sh
```
The script: dump of all databases (`dumps/before-update-*.sql.gz`, 3 kept) -> pull images -> build own images
(`caddy`, `wireguard`, `render`, `backup`, `admin-bot`) -> restart (Windows: `stop.ps1` + `start.ps1`). Then `check.sh`.

LiveKit on the VPS: after a project update **[PC -> VPS]** `scp -r vps …` and **[VPS]**
`sudo bash ~/matrix-vps/matrix-vps-install.sh <DOMAIN>` — downloads the new version (sha256 check), leaves the rest
alone; `sudo systemctl restart livekit`.

## If it does not work after an update

1. `check.sh`, logs: `docker logs matrix-<service>-1`.
2. Roll back an image: bring back the previous project version (`sync.sh` from the old copy) and `update.sh`.
3. Databases: `gunzip -c $DATA_ROOT/dumps/before-update-<date>.sql.gz | docker exec -i matrix-db-1 psql -U postgres`
   (into an empty cluster; when in doubt — `backup.sh restore-all`).
Synapse and MAS migrate their database schema on start; downgrading after such a migration works only with a database from a backup.
