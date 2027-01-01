#!/bin/bash
# Weekly unattended update of system packages and Pi-hole (v6).
#
# Holds the watchdog's lock, so the watchdog cannot restart or reboot anything
# halfway through. Sends one success or failure message. Never reboots.
#
# Part of: https://github.com/Alghofaily/pihole-watchdog

# Cron's PATH lacks the sbin folders dpkg needs.
PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

PIHOLE_AUTO_UPDATE="${PIHOLE_AUTO_UPDATE:-false}"
LOGFILE="${LOGFILE:-/var/log/network-watchdog.log}"
STATEDIR="${STATEDIR:-/var/lib/network-watchdog}"
LOCKFILE="${LOCKFILE:-/run/network-watchdog.lock}"
TEST_DOMAIN="${TEST_DOMAIN:-google.com}"
NOTIFY_CMD="${NOTIFY_CMD:-}"
PIHOLE_DIR="${PIHOLE_DIR:-/etc/pihole}"
BOOT_DIR="${BOOT_DIR:-/boot}"
WEBUI_URL="${WEBUI_URL:-http://localhost/admin}"
PIHOLE_UPDATE_CMD="${PIHOLE_UPDATE_CMD:-/opt/pihole/update.sh}"
LOCK_WAIT="${LOCK_WAIT:-300}"           # seconds to wait for a running watchdog check
STEP_TIMEOUT="${STEP_TIMEOUT:-7200}"    # seconds before a hung step is stopped
CHECK_TRIES="${CHECK_TRIES:-6}"
CHECK_DELAY="${CHECK_DELAY:-10}"

CONFIG_FILE="${CONFIG_FILE:-/etc/network-watchdog.conf}"
# shellcheck source=/dev/null
[ -f "$CONFIG_FILE" ] && . "$CONFIG_FILE"

[ "$PIHOLE_AUTO_UPDATE" = true ] || exit 0

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >> "$LOGFILE" 2>/dev/null
}

notify() {
    log "$1"
    if [ -n "$NOTIFY_CMD" ]; then
        MSG="$1" bash -c "$NOTIFY_CMD" >/dev/null 2>&1 9>&- || log "notify: NOTIFY_CMD failed"
    fi
}

# Run one step with a time limit. 9>&- keeps the lock from leaking into
# services the step starts, which would block the watchdog for good.
step() {
    timeout -k 60 "$STEP_TIMEOUT" "$@" < /dev/null >> "$LOGFILE" 2>&1 9>&-
}

backup() {
    local dir="$STATEDIR/backup"
    install -d -m 700 "$dir" || return 1
    step pihole-FTL sqlite3 "$PIHOLE_DIR/gravity.db" ".backup '$dir/gravity.db.new'" \
        && [ -s "$dir/gravity.db.new" ] \
        && cp "$PIHOLE_DIR/pihole.toml" "$dir/pihole.toml.new" \
        && mv "$dir/gravity.db.new" "$dir/gravity.db" \
        && mv "$dir/pihole.toml.new" "$dir/pihole.toml"
}

update_packages() {
    export DEBIAN_FRONTEND=noninteractive
    step dpkg --force-confdef --force-confold --configure -a \
        && step apt-get -o DPkg::Lock::Timeout=300 update \
        && step apt-get -y -o DPkg::Lock::Timeout=300 \
            -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade
}

# Exit codes are no use here: in v6, `pihole -up` always exits 0 and update.sh
# exits 1 even after a successful core or FTL update. So look for the installer's
# error message, then ask Pi-hole whether everything is up to date.
update_pihole() {
    local out rc
    out=$(mktemp) || return 1
    LOGFILE="$out" step "$PIHOLE_UPDATE_CMD"
    rc=$?
    # 124/137: stopped by the time limit
    if [ "$rc" -ne 124 ] && [ "$rc" -ne 137 ] && ! grep -q "Unable to complete update" "$out"; then
        LOGFILE="$out" step "$PIHOLE_UPDATE_CMD" --check-only
        grep -q "Everything is up to date" "$out"
        rc=$?
    else
        rc=1
    fi
    cat "$out" >> "$LOGFILE"
    rm -f "$out"
    return "$rc"
}

# dig prints errors on stdout even with +short, so look for an IP address.
dns_ok() {
    dig +short +time=5 +tries=1 "$TEST_DOMAIN" @127.0.0.1 2>/dev/null | grep -qE '^[0-9]+(\.[0-9]+){3}$'
}

# Same rule as the watchdog: a redirect or login page still means "up".
webui_ok() {
    case "$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$WEBUI_URL" 2>/dev/null)" in
        2??|3??|401|403) return 0 ;;
        *) return 1 ;;
    esac
}

# Retry a check, because Pi-hole may still be starting.
wait_for() {
    local i
    for ((i = 0; i < CHECK_TRIES; i++)); do
        "$1" && return 0
        sleep "$CHECK_DELAY"
    done
    return 1
}

kernel_files() {
    find "$BOOT_DIR" -maxdepth 2 \( -name 'vmlinuz*' -o -name 'kernel*.img' \) -printf '%p %s %T@\n' 2>/dev/null | sort
}

exec 9>"$LOCKFILE"
if ! flock -w "$LOCK_WAIT" 9; then
    notify "Weekly update FAILED: another watchdog or update run is still active. Nothing was updated."
    exit 1
fi

log "Weekly update started."
if ! backup; then
    notify "Weekly update FAILED: could not back up Pi-hole's settings. Nothing was updated."
    exit 1
fi

PROBLEMS=""
KERNEL_BEFORE=$(kernel_files)
if ! update_packages; then
    PROBLEMS="package update failed, so Pi-hole was not updated; "
elif ! update_pihole; then
    PROBLEMS="Pi-hole update failed; "
fi
wait_for dns_ok || PROBLEMS="${PROBLEMS}DNS is not answering; "
wait_for webui_ok || PROBLEMS="${PROBLEMS}the web UI is not responding; "

REBOOT=""
if [ "$KERNEL_BEFORE" != "$(kernel_files)" ] || [ -f /run/reboot-required ]; then
    REBOOT=" A reboot is needed to finish."
fi

if [ -n "$PROBLEMS" ]; then
    notify "Weekly update FAILED: ${PROBLEMS%; }.$REBOOT See $LOGFILE."
    exit 1
fi
notify "Weekly update OK.$REBOOT"
