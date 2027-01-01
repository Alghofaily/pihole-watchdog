# Weekly updates and portable lists - design

Status: approved

## Why

1. Keep Pi-hole and the system packages on the Pi current without manual work.
2. Set up a new Pi-hole on another network with the same lists.

## Goals

- A weekly unattended update that is checked afterwards and reported.
- Lists saved as readable text in a separate private GitHub repo.
- One command on a new device to load them.

## Non-goals

- Exporting every blocked domain (the new device builds that from the blocklist URLs).
- Two-way sync. One Pi saves; other devices only load.
- Copying groups, clients, comments, disabled entries, local DNS or DHCP settings.
- Automatic rollback of a bad Pi-hole version.
- Docker installs, Pi-hole v5, OS release upgrades, updating this project itself (`--enable-auto-update` already does that).

## Must never happen

- The watchdog restarts or reboots the Pi in the middle of an update.
- A failed read of Pi-hole's database overwrites the saved lists with empty files.
- Lists or keys end up in this public repo.

## Approaches

Lists:
- **Text files plus restore command (picked).** Readable, shows changes, leaves network settings behind. Loses groups.
- Teleporter backup. Includes groups, but is an opaque zip that carries network settings.

Updates:
- **One weekly script (picked).** One schedule, one lock, one report. Security fixes can wait up to a week.
- `unattended-upgrades` plus a Pi-hole script. Daily security fixes, but two schedules, and system updates do not pause the watchdog.

## Settings

Added to `/etc/network-watchdog.conf`. Both features are off by default.

    PIHOLE_AUTO_UPDATE=false
    LISTS_REPO=''        # e.g. git@github.com:YOU/pihole-lists.git

Existing config files are preserved by the installer, so the README tells current users to add these lines.

## Weekly update: `scripts/pihole-update.sh`

Root cron, Monday 04:30. Exits at once unless `PIHOLE_AUTO_UPDATE=true`.

1. Take the watchdog's existing lock (`/run/network-watchdog.lock`), waiting up to 5 minutes for a running check. Child processes do not inherit the lock.
2. Back up `gravity.db` and `pihole.toml` to a root-only folder, keeping the latest copy. Stop if this fails.
3. Finish any interrupted package work, then run `apt-get update` and a non-interactive `apt-get upgrade` that keeps existing config files.
4. Run `/opt/pihole/update.sh` directly. Its exit code is unreliable (1 even on success, and `pihole -up` always gives 0), so check for its error message and then confirm with `--check-only`.
5. Check that local DNS returns an answer and the web UI responds.
6. Send one success or failure message through `NOTIFY_CMD`, and say if a reboot is needed. Never reboot.

Each update step has a 2-hour limit so a hang cannot pause the watchdog forever. If a package step fails, skip the Pi-hole update, but still check DNS and report.

## Lists: `scripts/pihole-lists.sh export|restore`

| File | Source in `gravity.db` (enabled rows only) |
|---|---|
| `blocklists.txt` | `adlist`, type 0 |
| `allowlists.txt` | `adlist`, type 1 |
| `allow.txt` | `domainlist`, type 0 |
| `deny.txt` | `domainlist`, type 1 |
| `allow-regex.txt` | `domainlist`, type 2 |
| `deny-regex.txt` | `domainlist`, type 3 |

**export**: root cron, Monday 03:30, before the update. Exits at once if `LISTS_REPO` is empty. Reads all lists first and stops with an alert if a read fails or there are no blocklists. Works in a fresh temporary clone, writes sorted files, and commits and pushes only when something changed. Commits use a generic name, not the user's.

**restore FOLDER**: run by hand on the new device with a clone of the private repo. Requires all six files. Adds entries in one transaction, skipping any already present, then runs `pihole -g`. Values are escaped before they reach SQL. It never deletes, so entries later removed on the first Pi stay on the second until removed there.

Both use Pi-hole's built-in `pihole-FTL sqlite3`.

## Access to GitHub

The saving Pi uses a root-owned SSH deploy key with write access to the private lists repo only. The README covers creating the repo and key. A new device needs only read access. The uninstaller leaves the key and private repo alone and says so.

## Other files to change

- `install.sh`: install both scripts, the `git` and SSH client dependencies, and the two cron lines, or systemd timers with `--use-timer`.
- `uninstall.sh`: remove the scripts and backup.
- `verify.sh`: check the scripts and cron lines; when lists are enabled, check GitHub access.
- `setup.sh`, CI, config template, README.

## Tests

Bats, using fake commands as the current tests do:

- Both features do nothing when off.
- The watchdog skips its run while an update holds the lock.
- A failed backup stops the update; a failed package or Pi-hole step is reported as a failure.
- Broken DNS after an update is reported.
- A failed database read or empty blocklists never commits or pushes.
- Export then restore into a second database gives the same lists, including a regex containing a quote. Restoring twice adds nothing.

Still needs a real Pi: one full update, one export, and one restore on a v6 install.

## Left to the builder

Message wording, log format and internal function layout.
