# Clean installation — step by step

[← Contents](../README.md) · Keys and passwords: [ops/keys.md](ops/keys.md) · If something fails: [ops/troubleshooting.md](ops/troubleshooting.md)

Follow the steps **strictly in order**. Each step says **where** to run it, **what** to enter and **what you should see**.
If a step fails, do not continue — read "If not" in the same step.

This guide is for **Windows 11 + WSL + Docker Desktop** at home. On native Debian the stack part is the same;
the host part differs: [linux/install.md](linux/install.md).

Placeholders used below — replace them with your own values:

| Placeholder | Meaning | Example |
| --- | --- | --- |
| `example.com` | your domain (Matrix IDs become `@name:example.com`) | `example.com` |
| `203.0.113.10` | public IPv4 of your VPS | `203.0.113.10` |
| `<USER>` | your SSH user on the VPS | `admin` |
| `<PROJECT>` | this repository on a Windows drive | `D:\matrix\matrix-demo` |

## Where commands run

| Label | What to open |
| --- | --- |
| **[Windows]** | PowerShell **as administrator** (Start -> PowerShell -> right click -> "Run as administrator") |
| **[WSL matrix]** | in PowerShell: `wsl -d matrix -u root` — Linux commands as root from here |
| **[VPS]** | `ssh <USER>@203.0.113.10` — commands with `sudo` |
| **[Cloudflare]** | dash.cloudflare.com -> your domain |

## Installation map

| Step | What | Where |
| --- | --- | --- |
| 1 | DNS records and Cloudflare token | Cloudflare |
| 2 | Project folder on a Windows drive | Windows |
| 3 | WSL distro `matrix` and Docker Desktop | Windows |
| 4 | `config.ps1`: which disk | Windows |
| 5 | Attach the `matrix` and `matrix-backup` partitions | Windows |
| 6 | Only after an earlier attempt: clean up | WSL matrix |
| 7 | Copy the stack to the partition and create `.env` | WSL matrix |
| 8 | Home keys: Cloudflare, certificates, WireGuard | WSL matrix |
| 9 | Install the VPS part and exchange keys | Windows -> VPS |
| 10 | VPS key — home | WSL matrix |
| 11 | First start | Windows |
| 12 | Check | WSL matrix + VPS |
| 13 | Production certificates | WSL matrix + Windows |
| 14 | Administrator login (passkey), first invitation | browser / phone |
| 15 | Backup (recommended) | WSL matrix + Windows |

Before you start you need: a domain on Cloudflare, a VPS with a public IPv4 (Debian/Ubuntu, amd64), and a disk at home
with two empty **ext4 partitions labelled `matrix` and `matrix-backup`** — see [windows/install.md](windows/install.md).

---

## Step 1. DNS and Cloudflare token — [Cloudflare]

**1.1. Records.** DNS -> Records -> Add record. For **each** row: type **A**, value `203.0.113.10`,
**Proxy status: off (grey cloud, "DNS only")**:

| Name | Purpose |
| --- | --- |
| `@` | the server address `example.com` (user IDs `@name:example.com`) |
| `matrix` | web client and Synapse |
| `auth` | login and account pages (MAS) |
| `chat` | short alias for the web client |
| `rtc` | calls |
| `turn` | calls through TURN (UDP) |
| `id` | passkey login and invitations (Authentik) |

If the `@` record already exists and points to another site, stop and read [public/dns.md](public/dns.md), "Root is taken".

**1.2. Token.** Profile (top right) -> My Profile -> API Tokens -> Create Token -> template **Edit zone DNS** ->
Zone Resources: Include -> Specific zone -> your domain -> Create. **Copy the token** (needed in step 8).

**You should see** (check after 1–2 minutes, in any terminal):
```bash
nslookup matrix.example.com 1.1.1.1     # Address: 203.0.113.10 (the same for all seven names)
```

## Step 2. Project folder on a Windows drive — [Windows]

`start.ps1` runs from a folder on a normal Windows drive. Clone or download this repository to, e.g.,
`D:\matrix\matrix-demo`. From now on this folder is **`<PROJECT>`**.

**You should see:** `<PROJECT>\host\windows\start.ps1` exists.

When you update the project later, replace the folder content, except your own `host\windows\config.ps1`.

## Step 3. WSL distro `matrix` and Docker Desktop — [Windows]

**3.1. Check whether it already exists:**
```powershell
wsl -l -v
```
A line `matrix` with `VERSION 2` — go to 3.3. Otherwise — 3.2.

**3.2. Create it:**
```powershell
wsl --update
wsl --install -d Debian --name matrix     # asks for a user name and password — anything you like
```

**3.3. Docker Desktop:** Settings -> Resources -> **WSL integration** -> enable `matrix` -> **Apply & restart**.

**3.4. Tools in the distro:**
```powershell
wsl -d matrix -u root -e bash -c "apt update && apt install -y curl openssl jq rsync ca-certificates"
```

**You should see:**
```powershell
wsl -d matrix -u root -e docker ps      # a table (maybe empty), no "command not found"
```
**If not:** enable `matrix` in WSL integration again (Docker Desktop updates sometimes clear the checkbox).

## Step 4. `config.ps1`: which disk — [Windows]

```powershell
Get-Disk | Format-Table Number, FriendlyName, SerialNumber, Size
```
Find the disk with the `matrix` partitions. Open `<PROJECT>\host\windows\config.ps1` in Notepad and enter:
```powershell
$DiskSerial = 'SERIAL_NUMBER_FROM_THE_TABLE'
$Partition = 1            # the matrix partition
$BackupPartition = 2      # the matrix-backup partition (0 = none)
```
Save as **UTF-8 with BOM** (File -> Save as -> Encoding).

Partitions are mounted by their **labels** `matrix`/`matrix-backup`, so other partitions on the same disk are never
touched, even if a number is wrong.

## Step 5. Attach the partitions — [Windows]

```powershell
cd <PROJECT>\host\windows
.\start.ps1 -MountOnly
```
If PowerShell refuses to run scripts: `Set-ExecutionPolicy -Scope Process Bypass`, then again.

**You should see:** `Disk attached: /mnt/wsl/matrix`. Check in **[WSL matrix]**:
```bash
lsblk -f | grep matrix                    # labels matrix and matrix-backup are there
mountpoint /mnt/wsl/matrix                # /mnt/wsl/matrix is a mountpoint
```

## Step 6. Only after an earlier attempt — [WSL matrix]

If the partition is not empty (`ls /mnt/wsl/matrix` shows more than `lost+found`), an earlier attempt left an old
`.env` and a database with other passwords, and Synapse will not start ("password authentication failed").
Start from a clean partition (**only** matrix data is removed):
```bash
mkdir -p /mnt/import && mount -t drvfs 'D:\matrix\matrix-demo' /mnt/import -o ro
bash /mnt/import/host/uninstall-home.sh          # shows what would be removed
bash /mnt/import/host/uninstall-home.sh --yes    # remove (type DELETE)
umount /mnt/import
```
**You should see:** `ls -A /mnt/wsl/matrix` -> only `lost+found`.

## Step 7. Stack to the partition and `.env` — [WSL matrix]

```bash
# once: data path for all future sessions
grep -q '^export DATA_ROOT=' /root/.bashrc || echo 'export DATA_ROOT=/mnt/wsl/matrix' >> /root/.bashrc
export DATA_ROOT=/mnt/wsl/matrix

# copy stack/ from <PROJECT> to the partition
mkdir -p /mnt/import && mount -t drvfs 'D:\matrix\matrix-demo' /mnt/import -o ro
mkdir -p $DATA_ROOT/stack
tar -C /mnt/import/stack --exclude=./.env --exclude=./.upstream --exclude=./.migrations -cf - . | tar -C $DATA_ROOT/stack -xf -
umount /mnt/import

# your domain; passwords, keys, disk marker, folders are generated
bash $DATA_ROOT/stack/scripts/init.sh example.com
```
**You should see:** at the end `Done. Administrator: admin-xxxxxx`. Write the administrator name down.

## Step 8. Home keys — [WSL matrix]

Each `keys.sh set` asks for a value (secrets are not echoed while typing — that is normal; paste: right mouse button).
```bash
K="bash $DATA_ROOT/stack/scripts/keys.sh"
$K set CF_API_TOKEN       # the token from step 1.2
$K set ACME_CA            # test certificates first: https://acme-staging-v02.api.letsencrypt.org/directory
$K wireguard              # creates the home tunnel key
$K vps                    # shows 3 values for the VPS — keep the window open
```
**You should see:** `keys.sh vps` prints `sudo matrix-keys home-peer <key>` and `sudo matrix-keys livekit <key> <secret>` —
ready-made commands for step 9.4.

## Step 9. VPS — [Windows] -> [VPS]

**9.1. Copy the files to the VPS** — [Windows]:
```powershell
scp -r <PROJECT>\vps <USER>@203.0.113.10:~/matrix-vps
```

**9.2. Install** — [VPS]. The script only adds files and can be re-run safely. If nothing on the VPS routes port 443 yet,
it installs nginx with the stream module and sets up SNI routing itself; if another project already does it through
`/etc/nginx/stream-sni.d`, it only adds its routes ([public/vps.md](public/vps.md)).
```bash
sudo bash ~/matrix-vps/matrix-vps-install.sh example.com --dry-run   # see what would be done
sudo bash ~/matrix-vps/matrix-vps-install.sh example.com
```

**9.3. VPS key for home** — [VPS]:
```bash
sudo matrix-keys show     # "VPS public key (wg1): …" — copy it for step 10
```

**9.4. Home keys on the VPS** — [VPS]: run **the two commands `keys.sh vps` printed** in step 8:
```bash
sudo matrix-keys home-peer <home public key>
sudo matrix-keys livekit <key> <secret>
```

**9.5. Firewall in the hosting panel** (if your VPS has one): allow inbound **443/tcp, 51821/udp, 7881/tcp, 7882/udp, 3478/udp**.
If `ufw` was inactive, the installer says so: allow SSH first (`sudo ufw allow OpenSSH`), then `sudo ufw enable`.

**You should see:** `sudo matrix-check` — LiveKit and ufw `[ OK ]`; wg1 and "Caddy at home" are still `[FAIL]` — home is not running yet.

## Step 10. VPS key — home — [WSL matrix]

```bash
bash $DATA_ROOT/stack/scripts/keys.sh set WG_VPS_PUBLIC_KEY    # the key from step 9.3
bash $DATA_ROOT/stack/scripts/keys.sh set WG_ENDPOINT          # 203.0.113.10:51821
bash $DATA_ROOT/stack/scripts/keys.sh                          # list: everything needed is "set"
```
**You should see:** set — `CF_API_TOKEN`, `WG_PRIVATE_KEY`, `WG_VPS_PUBLIC_KEY`, `WG_ENDPOINT`, `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET`.

## Step 11. First start — [Windows]

```powershell
cd <PROJECT>\host\windows
.\start.ps1
```
The first time, images are built — 5–10 minutes. Answer **`y`** to **"Run post-install.sh?"**.

**You should see:** `post-install.sh` waits for Authentik (first start 2–5 minutes, with progress), applies its
configuration and prints the **administrator's temporary password** — save it.
`[FAIL] MAS cannot reach Authentik … Staging certificate?` at this step is expected: login works after step 13.
If you answered "no": **[WSL matrix]** `bash $DATA_ROOT/stack/scripts/post-install.sh`.

## Step 12. Check — [WSL matrix] and [VPS]

```bash
bash $DATA_ROOT/stack/scripts/check.sh      # [WSL matrix]
sudo matrix-check                           # [VPS]
```
**You should see:** no `[FAIL]`. Certificates are marked `[ !! ] STAGING` — expected until step 13.

**If not** — by the first `[FAIL]` line:

| `[FAIL]` | What to do |
| --- | --- |
| `synapse: restarting` | **[WSL matrix]** `docker logs --tail 20 matrix-synapse-1`. "password authentication failed" — leftovers of an earlier attempt: step 6, then 7–11 |
| `caddy: restarting` | `docker logs --tail 20 matrix-caddy-1`. A Cloudflare/token error — step 8 (`CF_API_TOKEN`), then `.\stop.ps1` and `.\start.ps1` |
| `wireguard: restarting` / `wg1: no connection` | `docker logs --tail 20 matrix-wireguard-1`. Keys: steps 8–10 (home key on the VPS = `keys.sh vps`, VPS key at home = `matrix-keys show`), panel firewall 51821/udp. After `keys.sh set` — `.\stop.ps1` and `.\start.ps1` |
| public addresses `HTTP 000` | fix wg1 and caddy first; then DNS (step 1) |
| `db-init: database authentik not created` | `docker logs matrix-db-init-1`; the postgres password in `.env` is not the database's — step 6 |
| `authentik-server: … health check fails` | the first start takes up to 5 minutes — repeat `check.sh`; then `docker logs --tail 30 matrix-authentik-server-1` |
| `https://id.…: HTTP 000` | DNS record `id` (step 1); on the VPS `matrix.conf` has `id.` (`sudo matrix-check`) |
| `Authentik: Matrix application not configured` | **[WSL matrix]** `bash $DATA_ROOT/stack/scripts/post-install.sh` (applies the configuration again) |

`.env` changes (`keys.sh set …`) take effect only after **`.\stop.ps1`, then `.\start.ps1`**.

## Step 13. Production certificates

**[WSL matrix]**
```bash
bash $DATA_ROOT/stack/scripts/keys.sh set ACME_CA    # https://acme-v02.api.letsencrypt.org/directory
```
**[Windows]** `.\stop.ps1`, then `.\start.ps1` (post-install question — `n`).

**You should see:** `check.sh` -> `[ OK ] <name>: Let's Encrypt` for all six names. Calls and login through Authentik
work only with production certificates. Login check: **[WSL matrix]** `bash $DATA_ROOT/stack/scripts/post-install.sh` ->
`[OK] MAS reaches Authentik`.

## Step 14. Login and the first invitation — [stack/first-setup.md](stack/first-setup.md)

1. Browser: `https://matrix.example.com` -> "Sign in" -> `id.example.com` opens -> administrator name (step 7) and
   temporary password (step 11).
2. Authentik asks for a second factor — choose a **passkey** (fingerprint / face / PIN). You return to Element.
3. `https://id.example.com/if/user/`: change the password, add a second passkey on another device, create recovery
   codes. Save the **recovery key** Element offers.
4. Invitation for a friend — **[WSL matrix]**:
   ```bash
   bash $DATA_ROOT/stack/scripts/users.sh invite create
   ```
   Send the link (one person, 2 days) and the guide [clients/](clients/README.md) to the person.
5. Test a call: from a phone (mobile data) to the computer — voice, video, screen sharing.

Details on login and passkeys: [stack/passkeys.md](stack/passkeys.md).

## Step 15. Backup (recommended) — [stack/backup.md](stack/backup.md)

**[WSL matrix]**
```bash
bash $DATA_ROOT/stack/scripts/keys.sh set RESTIC_PASSWORD     # make one up and WRITE IT DOWN outside the computer
bash $DATA_ROOT/stack/scripts/keys.sh set COMPOSE_PROFILES    # backup
```
**[Windows]** `.\stop.ps1`, `.\start.ps1`. Then **[WSL matrix]** `bash $DATA_ROOT/stack/scripts/backup.sh now` -> a snapshot is created.

---

## Every day

| What | Command |
| --- | --- |
| Start | **[Windows]** `<PROJECT>\host\windows\.\start.ps1` |
| Stop (before shutting down or booting into Linux) | **[Windows]** `.\stop.ps1` |
| Check | **[WSL matrix]** `bash $DATA_ROOT/stack/scripts/check.sh` |
| Invite someone | **[WSL matrix]** `bash $DATA_ROOT/stack/scripts/users.sh invite create` |
| A member lost their phone | **[WSL matrix]** `bash $DATA_ROOT/stack/scripts/users.sh user reset <name>` |

Remove everything and start over: [ops/uninstall.md](ops/uninstall.md).
