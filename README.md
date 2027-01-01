# Pi-hole Watchdog

Keeps a Raspberry Pi running Pi-hole reachable, by automatically detecting and recovering from the two most common causes of a Pi-hole "going dark": WiFi power-management drops and DNS/FTL hangs.

Built after chasing down exactly this problem on a Pi Zero 2 W: Pi-hole would freeze, and eventually the whole device would drop off the network until it was power-cycled. Root cause was WiFi power saving on the `brcmfmac` chip; this repo fixes that and adds a safety net for anything else that goes wrong.

## What it sets up

| Component | What it does |
|---|---|
| **WiFi power-save fix** | Disables WiFi power management on boot via systemd — the most common cause of a Pi silently dropping off the network (skipped automatically if you're on Ethernet) |
| **Tiered watchdog** | Runs every 10 minutes. Checks gateway reachability, DNS resolution, and the Pi-hole web UI. Tries a soft fix first (restart networking / restart `pihole-FTL`), and only reboots if that doesn't recover it |
| **Reboot cooldown** | Won't reboot more than once per 30 minutes, so a persistent problem doesn't cause a reboot loop — it logs and waits instead |
| **Log rotation** | Keeps `/var/log/network-watchdog.log` from growing unbounded |
| **Health alerts** | Alert-only checks a reboot can't fix: read-only SD card, low disk, **storage I/O errors**, **low memory / high swap / OOM kills**, under-voltage/thermal throttling **and high CPU temperature**, **Pi-hole blocking disabled or stale blocklists**, **clock not NTP-synced**, **weak WiFi signal**, **DHCP not listening**, **IPv6 gateway unreachable**, and "FTL up but upstream DNS dead" |
| **De-duplicated alerts** | A persistent condition notifies once (not every 10 minutes), then sends a one-shot "resolved" when it clears — no alert fatigue |
| **Recovery-storm escalation** | If soft fixes keep firing, sends a distinct "recurring instability" alert pointing at a likely deeper cause (SD card, PSU, RF) |
| **Notifications** | Optional push (ntfy/Slack/webhook/email) whenever it takes action, plus an optional heartbeat so you're told if the watchdog itself stops running |
| **Scheduling** | cron by default, or a systemd timer (`--use-timer`) |
| **Hardware watchdog** | Optional (`--enable-hw-watchdog`): the SoC resets the Pi on a total kernel hang that cron can no longer detect |
| **Auto-update** | Optional (`--enable-auto-update`): checks this repo's tracked branch daily and, if it moved, pulls it and re-runs setup — so pushing to the repo rolls out to the Pi |
| **Weekly Pi-hole and system updates** | Optional (`PIHOLE_AUTO_UPDATE=true`): updates system packages and Pi-hole every Monday, checks DNS afterwards and tells you the result |
| **List backup** | Optional (`LISTS_REPO`): saves your blocklists and allow/deny rules to a private GitHub repo, so a new Pi-hole can load the same lists |
| **Works with v6 / Docker / IPv6** | Web-UI check tolerates auth-gated and redirecting admin pages (Pi-hole v6); the FTL restart command is configurable for containerized Pi-hole; IPv6 is monitored alongside IPv4 |

## Requirements

- Raspberry Pi (or any Debian-based system) running Pi-hole
- Run as root / with `sudo`

## Install

```bash
git clone https://github.com/Alghofaily/pihole-watchdog.git
cd pihole-watchdog
sudo ./setup.sh
```

`setup.sh` handles everything in one command: sets executable permissions, runs the installer, and runs verification at the end so you immediately see a pass/fail report.

The installer (`install.sh`) will:
1. Install any missing dependencies (`dnsutils`, `iputils-ping`, `wireless-tools`, `iw`, `curl`, `logrotate`, `iproute2`, `git`, `openssh-client`)
2. Install the watchdog, weekly update and list backup scripts to `/usr/local/bin`
3. Detect your WiFi interface and disable power management on it (skipped on Ethernet-only setups)
4. Add the cron jobs (the weekly ones do nothing until you enable them)
5. Set up log rotation

Pass `--enable-hw-watchdog` to also turn on the SoC hardware watchdog (systemd `RuntimeWatchdogSec` + `dtparam=watchdog=on`), which recovers the Pi from a full kernel lock-up that the cron-based watchdog can't catch. It takes effect after one reboot:
```bash
sudo ./setup.sh --enable-hw-watchdog
```

Prefer a systemd timer over cron? Install with `--use-timer` (it installs
`network-watchdog.timer`/`.service` and removes the cron line):
```bash
sudo ./setup.sh --use-timer
```

It's idempotent — safe to re-run `setup.sh` any time you want to reinstall, update, or re-verify.

Prefer to run the steps individually? You still can:
```bash
chmod +x install.sh uninstall.sh verify.sh scripts/*.sh
sudo ./install.sh
sudo ./verify.sh
```

## Uninstall

```bash
sudo ./uninstall.sh
```

Removes the cron jobs, the scripts, the pre-update Pi-hole backup, the WiFi power-save service, and log rotation config. Optionally deletes the log file too.

## Checking it's working

Quick spot-check:
```bash
# View scheduled jobs
sudo crontab -l

# Watch the watchdog in real time
tail -f /var/log/network-watchdog.log

# Confirm WiFi power management is off
iwconfig wlan0 | grep "Power Management"

# Confirm the systemd service is enabled
systemctl status wifi-powersave-off.service
```

For a full automated verification (pass/fail report across every component), run:
```bash
sudo ./verify.sh
```

## How the watchdog escalates

```
Every 10 minutes:
  1. Can we reach the gateway?
     No  -> restart networking, recheck
           still no -> reboot (if not in cooldown)
  2. Is FTL answering DNS (127.0.0.1) AND is the web UI up?
     No to either -> restart pihole-FTL, recheck
                    still no -> reboot (if not in cooldown)
  Otherwise -> log OK, exit

Alongside every run (alert-only, never reboots — each de-duplicated):
  - read-only rootfs / low disk / storage I/O errors -> notify (SD card failing)
  - low memory / high swap / OOM kill                -> notify (add swap / reduce load)
  - under-voltage / throttling / high temperature    -> notify (bad PSU / cooling)
  - blocking disabled / stale gravity                -> notify (Pi-hole not blocking)
  - clock not NTP-synced                             -> notify (DNSSEC/TLS at risk)
  - weak WiFi signal / DHCP down / IPv6 gw down      -> notify
  - upstream DNS dead but FTL up                      -> notify (internet/forwarders down)
```

The DNS step deliberately checks that **FTL is answering at all** (any DNS
response), not that a specific external name resolves — so a plain ISP/upstream
outage is reported as an alert instead of needlessly restarting FTL or rebooting.

Reboots are capped to once per 30 minutes. If the watchdog is still failing after a reboot and hits the cooldown again, it logs the failure instead of rebooting again — check `/var/log/network-watchdog.log` if you notice repeated failures, since that points to a deeper issue (bad SD card, failing power supply, etc.) rather than something this script can fix on its own.

## Configuration

Settings live in `/etc/network-watchdog.conf` — edit that file (not the script), and your changes survive reinstalls:

```bash
# Core
REBOOT_COOLDOWN=1800          # minimum seconds between reboots (default 1800 = 30 min)
TEST_DOMAIN="google.com"      # domain used for the DNS check
WEBUI_URL="http://localhost/admin"          # web-UI health check (2xx/3xx/401/403 = up)
FTL_RESTART_CMD="systemctl restart pihole-FTL"   # for Docker: "docker restart pihole"

# Alert de-duplication
ALERT_COOLDOWN=3600           # don't repeat the same alert within this many seconds

# Alert-only health checks (never reboot)
DISK_WARN_PCT=90              # warn when / usage reaches this percent
MEM_WARN_PCT=10               # warn when available RAM drops below this percent
SWAP_WARN_PCT=50              # warn when swap used exceeds this percent
TEMP_WARN_C=80               # warn above this CPU temperature (C)
RSSI_WARN_DBM=-75             # warn when WiFi signal is weaker than this
GRAVITY_MAX_AGE_DAYS=14       # warn when blocklists are older than this
ENABLE_MEM_CHECK=true
ENABLE_BLOCKING_CHECK=true
ENABLE_TIME_CHECK=true
ENABLE_IO_CHECK=true
ENABLE_DHCP_CHECK=true
ENABLE_IPV6_CHECK=true
ENABLE_UPSTREAM_CHECK=true    # detect "FTL up but upstream DNS dead"
ENABLE_UPSTREAM_RESTART=false # optionally restart a local resolver first...
UPSTREAM_RESTART_CMD="systemctl restart unbound"   # ...with this command

# Notifications (optional) - $MSG holds the message
NOTIFY_CMD='curl -s -d "$MSG" https://ntfy.sh/YOUR-TOPIC'

# Dead-man's switch (optional) - pinged after every healthy run
HEARTBEAT_URL='https://hc-ping.com/YOUR-UUID'
```

`NOTIFY_CMD` fires whenever the watchdog restarts something, reboots, or detects a problem it can't fix (read-only SD card, low disk/memory, throttling, blocking disabled, dead upstream, and the rest). Recurring alert-only conditions are de-duplicated: you're notified once, then again only after `ALERT_COOLDOWN`, plus a one-shot "resolved" message when the condition clears. `HEARTBEAT_URL` is pinged only on a completed healthy run — a reboot exits before the ping, so a monitor like healthchecks.io alerts you when the Pi (or the watchdog) goes quiet. See the config file for ntfy/Slack/email examples and every available option.

Edit your crontab (`sudo crontab -e`) to change the watchdog's schedule (default: every 10 minutes).

## Automatic updates of this project

Opt in and the Pi keeps itself in sync with this repo — push a change, and it rolls out on its own:

```bash
sudo ./setup.sh --enable-auto-update
```

Once a day it checks the branch this clone is on. If that branch has moved, it **hard-resets the clone to match the remote and re-runs `setup.sh`** (with the same flags you originally installed with, so `--use-timer` / `--enable-hw-watchdog` are preserved). If you set a `NOTIFY_CMD`, you get a message each time an update is applied. The schedule mirrors your install: a daily cron job, or a `network-watchdog-update.timer` if you also passed `--use-timer`.

The clone path, tracked branch, and saved flags are recorded automatically in `/var/lib/network-watchdog/update.env`. You can override the branch or switch to a non-destructive fast-forward-only update in `/etc/network-watchdog.conf`:

```bash
UPDATE_BRANCH="main"          # which branch to track
AUTO_UPDATE_HARD_RESET=false  # fast-forward only; skip (don't clobber) if the branch diverged
```

> **Heads up:** auto-update pulls and runs whatever is on the tracked branch as root. Only enable it on a repository you control. It's off unless you pass `--enable-auto-update`.

## Weekly Pi-hole and system updates

Needs Pi-hole v6, not Docker. Add this to `/etc/network-watchdog.conf` (older installs won't have the line yet). This is separate from `--enable-auto-update`, which updates this project itself:

```bash
PIHOLE_AUTO_UPDATE=true
```

Every Monday at 04:30 it pauses the watchdog, backs up Pi-hole's database and settings to `/var/lib/network-watchdog/backup`, updates system packages and then Pi-hole, and checks DNS and the web UI. You get one message through `NOTIFY_CMD`, which also says if a reboot is needed. It never reboots by itself.

**Know the risk:** there is no automatic rollback. A bad release can leave your network without DNS until you fix it, so set `NOTIFY_CMD`. To run an update now: `sudo /usr/local/bin/pihole-update.sh`.

## List backup and restore

Needs Pi-hole v6. Saves your blocklist URLs and your own allow/deny domains and regexes as text files. Disabled entries, comments and groups are not saved.

### Save (on one Pi only)

1. Create a **private** GitHub repo, for example `pihole-lists`.
2. Create a key on the Pi that is used only for that repo:
   ```bash
   sudo install -d -m 700 /root/.ssh
   sudo ssh-keygen -t ed25519 -N '' -C pihole-lists -f /root/.ssh/pihole-lists
   printf 'Host github-pihole-lists\n  HostName github.com\n  User git\n  IdentityFile /root/.ssh/pihole-lists\n  IdentitiesOnly yes\n' | sudo tee -a /root/.ssh/config
   sudo cat /root/.ssh/pihole-lists.pub
   ```
3. In the private repo, open **Settings > Deploy keys > Add deploy key**, paste the last line printed, and tick **Allow write access**.
4. Connect once and accept GitHub's host key after comparing it with [GitHub's published fingerprints](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints):
   ```bash
   sudo ssh -T github-pihole-lists
   ```
5. Add this to `/etc/network-watchdog.conf`:
   ```bash
   LISTS_REPO='github-pihole-lists:YOU/pihole-lists.git'
   ```
6. Save now, instead of waiting for Monday 03:30:
   ```bash
   sudo /usr/local/bin/pihole-lists.sh export
   ```

The Pi overwrites these files on every save, so change your lists in Pi-hole, not on GitHub.

### Load on a new device

Install Pi-hole and this project, get a copy of the private repo onto the device (clone it, or download the ZIP from GitHub and unpack it), then:

```bash
sudo /usr/local/bin/pihole-lists.sh restore ./pihole-lists
```

This adds the entries and rebuilds Pi-hole's blocking list. It never deletes anything, so entries you later remove on the first Pi stay here until you remove them too. Leave `LISTS_REPO` unset on this device.

## Development

Every script is linted with [ShellCheck](https://www.shellcheck.net/) and the escalation logic is covered by a [bats](https://github.com/bats-core/bats-core) test suite (`tests/`), both run on every push via GitHub Actions. To run them locally:

```bash
shellcheck -s bash *.sh scripts/*.sh
bats tests/    # also needs sqlite3
```

## Why this exists

Pi-hole running on a Pi Zero 2 W (or similar low-power boards) over WiFi is prone to a specific failure mode: the onboard WiFi chip's power-saving mode can cause the device to silently vanish from the network, requiring a physical power cycle to recover. This is often mistaken for SD card corruption or Pi-hole itself being unstable — in most cases it's neither. This repo addresses the actual root cause first, and layers monitoring on top in case something else goes wrong.

## License

MIT
