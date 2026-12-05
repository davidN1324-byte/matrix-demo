# Windows: every day

[← Contents](../../README.md) · Back: [Windows: installation](install.md) · Next: [Isolation](isolation.md)

- Start: **[PC, PowerShell]** `.\start.ps1`. Stop before shutting down or rebooting into Linux: `.\stop.ps1`.
- A disk cannot be attached to Windows (WSL) and a running Linux at the same time. Before unplugging it — `stop.ps1`.
- While the PC is off, messaging and calls do not work (messages are delivered when the server is back — the sender's
  app keeps them queued).
- `WSL_E_VM_MODE_MOUNT_NAME_ALREADY_EXISTS`: `wsl --unmount \\.\PHYSICALDRIVE<N>`, then `start.ps1`.
- Apply `.env` changes (`keys.sh set`): `stop.ps1` + `start.ps1`.
- A disk shared with another project: `stop.ps1` unmounts only `/mnt/wsl/matrix` and `/mnt/wsl/matrix-backup`, and
  detaches the disk from WSL only if nothing else on it is mounted. `start.ps1`, if the disk is already attached,
  mounts its partitions from inside WSL by their labels.
