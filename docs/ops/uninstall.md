# Removing the matrix stack completely

[← Contents](../../README.md)

**Only** matrix is removed: other projects on the same PC or VPS are not touched. Both scripts run as a dry run by
default — they show what would be removed and change nothing. They remove only with `--yes` and after typing `DELETE`.

## 1. Home

Windows: attach the disk first **[PC, PowerShell]** `.\start.ps1 -MountOnly` (Docker Desktop must be running).

**[Home]** — the script from the project folder (`<PROJECT>`), not from the disk:
```bash
bash $PROJECT/host/uninstall-home.sh                      # what would be removed
bash $PROJECT/host/uninstall-home.sh --yes                # remove (the backup on matrix-backup stays)
bash $PROJECT/host/uninstall-home.sh --yes --with-backup  # remove the backup snapshots too
```
Removed: matrix containers, networks, volumes and images; all content of the `matrix` partition (except `lost+found`):
databases, chats, files, server keys, `.env`, `stack/`. The partitions themselves and their labels stay — you can install again.
The script refuses to wipe a partition whose label is not `matrix`/`matrix-backup`, or that looks like another stack's partition.
Linux: also `matrix-stack.service`, `/etc/matrix-stack.conf` and the `/mnt/matrix*` lines in `/etc/fstab` (with a copy).

Windows, then **[PC, PowerShell]**:
```powershell
.\stop.ps1                    # detach the disk, remove %ProgramData%\matrix-run
# keep the shared selfhosted distro (other projects use it); remove the mx function from ~/.bashrc
```

## 2. VPS

**[PC -> VPS]** `scp -r vps <USER>@<VPS_IP>:~/matrix-vps`, then **[VPS]**:
```bash
sudo bash ~/matrix-vps/matrix-vps-uninstall.sh          # what would be removed
sudo bash ~/matrix-vps/matrix-vps-uninstall.sh --yes
```
Removed: wg1 and its keys, `/etc/nginx/stream-sni.d/matrix.conf`; the nginx stream this project set up
(`/etc/nginx/matrix-stream.conf` and its `include` line in `nginx.conf`) — only if no other routes remain in
`stream-sni.d` (after `nginx -t`; on error the files come back); LiveKit (service, `/etc/livekit`, `/opt/livekit`,
user), ufw rules with the comment `matrix …`, `matrix-keys`, `matrix-check`, `/etc/matrix-vps.conf`,
`/etc/sysctl.d/60-matrix-livekit.conf` (the UDP buffer stays as is until a reboot).
Installed packages (nginx, wireguard-tools, ufw) stay.

## 3. By hand

- Cloudflare -> DNS: the records `@` (if it is only for matrix), `matrix`, `auth`, `chat`, `rtc`, `turn`, `id`; the API token.
  Members remove their passkeys for `id.<DOMAIN>` themselves: in the device's password manager.
- Hosting panel firewall: rules 443/tcp, 51821/udp, 7881/tcp, 7882/udp, 3478/udp.
- Element apps on phones and PCs — sign out and remove.
