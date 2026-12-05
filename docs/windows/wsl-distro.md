# Windows: a dedicated WSL distro `matrix`

[← Contents](../../README.md) · Next: [Windows: installation](install.md)

> **The installation order is in [clean-install.md](../clean-install.md).** This page has the details for steps 3–7.

The `matrix` distro runs `init.sh`, `post-install.sh`, `keys.sh`, `users.sh`, `check.sh` (label **[Home]**).
Containers run in Docker Desktop. **Do not install** Docker inside the distro.
A separate distro keeps this project independent of anything else in WSL.

## Create (PowerShell)

```powershell
wsl --update
wsl --install -d Debian --name matrix
wsl -l -v                                      # matrix, VERSION 2
```
Older WSL without `--name`: `wsl --export Debian $env:TEMP\d.tar`, `wsl --import matrix C:\WSL\matrix $env:TEMP\d.tar`.

## Connect to Docker Desktop

Settings -> Resources -> **WSL integration** -> enable `matrix` -> Apply & restart.
Check: `wsl -d matrix -u root -e docker ps --format '{{.Names}}'` — no errors.
Docker Desktop updates sometimes reset the integration — enable it again.

## Tools and paths

```bash
apt update && apt install -y curl openssl jq rsync
grep -q '^export DATA_ROOT=' /root/.bashrc || echo 'export DATA_ROOT=/mnt/wsl/matrix' >> /root/.bashrc
grep -q '^export PROJECT=' /root/.bashrc || echo 'export PROJECT=/mnt/d/matrix/matrix-demo' >> /root/.bashrc
```
Enter for **[Home]** commands: `wsl -d matrix -u root`. Do not use `sudo` in WSL — it loses `DATA_ROOT`.
