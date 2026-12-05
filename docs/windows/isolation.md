# Windows: isolating the `matrix` distro (optional, after installation)

[← Contents](../../README.md) · Back: [Windows: every day](daily.md)

Goal: the `matrix` distro does not see Windows drives (`/mnt/c`, `/mnt/d`) and cannot start Windows programs.
Containers run in the Docker Desktop service VM and are not affected.

**[Home]** (`wsl -d matrix -u root`):
```bash
cp /etc/wsl.conf /etc/wsl.conf.bak 2>/dev/null || true
cat >> /etc/wsl.conf <<'EOC'
[automount]
enabled = false
[interop]
enabled = false
appendWindowsPath = false
EOC
```
**[PC, PowerShell]** `wsl --terminate matrix`. Check: in the distro `ls /mnt/c` — empty or no folder
(`/Docker/host` is a Docker Desktop folder, that is normal).

After isolation `<PROJECT>` on `D:` is not available as `/mnt/d/…`: project updates are carried over by `start.ps1`
(a temporary read-only mount, [project-update.md](../stack/project-update.md)).
Isolation protects against accidents and non-root processes; root can still mount a drive by hand.
