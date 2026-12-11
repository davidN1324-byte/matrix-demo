# Windows: the shared WSL distro `selfhosted`

[← Contents](../../README.md) · Next: [Windows: installation](install.md)

> **The installation order is in [clean-install.md](../clean-install.md).** This page has the details for step 3.

One WSL distro, `selfhosted`, serves every self-hosted project on this PC (Matrix, Nextcloud, Syncthing …). It is set up
like the Debian side: your user (uid 1000) in group `selfhosted` (GID 2001), and each project has its own shell
function in `~/.bashrc` — `mx` here. Updates, isolation and Docker integration are done once, not per distro.
It runs `init.sh`, `post-install.sh`, `keys.sh`, `users.sh`, `check.sh` (label **[Home]**).
Containers run in Docker Desktop. **Do not install** Docker inside the distro.

Projects inside it are not isolated from each other, and separate distros would not change that: every distro sees
`/mnt/wsl/*`, and root or Docker access reaches every disk. The boundary is the Windows account plus
[isolation from Windows](isolation.md).

If the distro already exists for another project, only do step 4.

## 1. Create (PowerShell)

```powershell
wsl --update
wsl --install -d Debian --name selfhosted     # asks for a user name and password
wsl -l -v                                      # selfhosted, VERSION 2
```
Older WSL without `--name`: `wsl --export Debian $env:TEMP\d.tar`, `wsl --import selfhosted C:\WSL\selfhosted $env:TEMP\d.tar`,
then inside it (as root) `printf '[user]\ndefault=%s\n' "$(id -nu 1000)" >> /etc/wsl.conf` and `wsl --terminate selfhosted`.

## 2. Tools and group

In `wsl -d selfhosted` (your user):
```bash
sudo apt update && sudo apt install -y curl openssl jq rsync ca-certificates acl
getent group selfhosted || sudo groupadd -g 2001 selfhosted
sudo usermod -aG selfhosted "$USER"      # active after wsl --terminate selfhosted
```

## 3. Connect to Docker Desktop

```powershell
wsl --set-default selfhosted
```
Settings -> Resources -> **WSL integration** -> "Enable integration with my default WSL distro" and `selfhosted` -> Apply & restart.
Check: `wsl -d selfhosted -u root -e docker ps --format '{{.Names}}'` — no errors.
Docker Desktop updates sometimes reset the per-distro checkbox; the default-distro one survives.

## 4. The `mx` function

As your user, append to `~/.bashrc` (`nano ~/.bashrc`; fix the `<PROJECT>` paths), then `. ~/.bashrc`.
The same function works on Debian: the path is chosen by OS.
```bash
# matrix: mx = root shell with DATA_ROOT/PROJECT; mx <script> [args] = stack/scripts/<script>.sh
mx() {
  local d=/mnt/matrix p=~/matrix-demo                                                  # Debian
  [ -n "${WSL_DISTRO_NAME:-}" ] && d=/mnt/wsl/matrix p=/mnt/d/matrix/matrix-demo       # WSL
  if [ $# -eq 0 ]; then sudo DATA_ROOT="$d" PROJECT="$p" PS1='[matrix] \w# ' bash --norc
  else local s=$1; shift; sudo DATA_ROOT="$d" PROJECT="$p" bash "$d/stack/scripts/$s.sh" "$@"; fi
}
```
```bash
mx                     # prompt [matrix] …#  — this is [Home]; leave with exit
mx check               # same as bash $DATA_ROOT/stack/scripts/check.sh inside mx
```
`DATA_ROOT` exists only inside `mx`, so commands of different projects (`nxc`, `st`) never mix up paths.
The shell starts without root's `.bashrc` (`--norc`), so old `export DATA_ROOT=…` lines there do not leak in.
