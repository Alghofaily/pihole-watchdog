#!/bin/bash
# Pi-hole Watchdog - verification script
# https://github.com/Alghofaily/pihole-watchdog
#
# Checks that everything installed by install.sh is actually configured
# and working correctly. Safe to re-run any time.
#
# Usage:
#   sudo ./verify.sh              Run all checks now
#   sudo ./verify.sh --reboot     Reboot, then auto-run verification once
#                                 the Pi is back up (result saved to
#                                 /var/log/pihole-watchdog-postboot-verify.log)

if [ "$EUID" -ne 0 ]; then
    echo "Please run as root: sudo ./verify.sh"
    exit 1
fi

POSTBOOT_LOG="/var/log/pihole-watchdog-postboot-verify.log"
POSTBOOT_UNIT="/etc/systemd/system/pihole-watchdog-postboot-verify.service"
SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

if [ "$1" = "--reboot" ]; then
    echo "Scheduling a one-time post-boot verification, then rebooting..."

    cat > "$POSTBOOT_UNIT" << EOF
[Unit]
Description=One-time post-boot verification for pihole-watchdog
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash -c '$SCRIPT_PATH > $POSTBOOT_LOG 2>&1'
ExecStartPost=/bin/systemctl disable pihole-watchdog-postboot-verify.service
ExecStartPost=/bin/rm -f $POSTBOOT_UNIT

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable pihole-watchdog-postboot-verify.service >/dev/null 2>&1

    echo "Rebooting now. After it comes back up, check the result with:"
    echo "  cat $POSTBOOT_LOG"
    sleep 2
    reboot
    exit 0
fi

PASS=0
FAIL=0
WARN=0

if [ -t 1 ]; then
    GREEN='\033[0;32m'
    RED='\033[0;31m'
    YELLOW='\033[0;33m'
    BOLD='\033[1m'
    RESET='\033[0m'
else
    GREEN=''
    RED=''
    YELLOW=''
    BOLD=''
    RESET=''
fi

ok()   { echo -e "  ${GREEN}[PASS]${RESET} $1"; PASS=$((PASS+1)); }
bad()  { echo -e "  ${RED}[FAIL]${RESET} $1"; FAIL=$((FAIL+1)); }
warn() { echo -e "  ${YELLOW}[WARN]${RESET} $1"; WARN=$((WARN+1)); }

echo "=== Pi-hole Watchdog Verification ==="
echo

# --- 1. Scheduling (cron or systemd timer) ---
echo "[1/7] Checking scheduling..."
CRON_LINE=$(crontab -l 2>/dev/null | grep "network-watchdog.sh" | grep "pihole-watchdog")
TIMER_ACTIVE=""
if systemctl is-enabled network-watchdog.timer >/dev/null 2>&1; then
    TIMER_ACTIVE=yes
fi
if [ -n "$CRON_LINE" ]; then
    ok "Watchdog cron job is present"
elif [ -n "$TIMER_ACTIVE" ]; then
    ok "Watchdog systemd timer (network-watchdog.timer) is enabled"
else
    bad "No watchdog schedule found (expected a pihole-watchdog cron line or an enabled network-watchdog.timer)"
fi

STALE_LINES=$(crontab -l 2>/dev/null | grep -v "^#" | grep -v "pihole-watchdog" | grep -E "pihole|network-watchdog" || true)
if [ -n "$STALE_LINES" ]; then
    warn "Found other pihole/network-related cron lines not tagged by this project - review with 'sudo crontab -l'"
fi

# Config file present so tuning survives reinstalls.
if [ -f /etc/network-watchdog.conf ]; then
    ok "Config file present at /etc/network-watchdog.conf"
else
    warn "No /etc/network-watchdog.conf - the watchdog runs on built-in defaults (re-run install.sh to add one)"
fi

# Auto-update (only reported if it's been enabled).
if [ -x /usr/local/bin/network-watchdog-update.sh ]; then
    UPDATE_CRON=$(crontab -l 2>/dev/null | grep "network-watchdog-update.sh" | grep "pihole-watchdog-update")
    if [ -n "$UPDATE_CRON" ] || systemctl is-enabled network-watchdog-update.timer >/dev/null 2>&1; then
        ok "Auto-update is enabled (daily check of the tracked branch)"
    else
        warn "Auto-update script is installed but no daily schedule is active - re-run install.sh --enable-auto-update"
    fi
fi
echo

# --- 2. Watchdog script ---
echo "[2/7] Checking watchdog script..."
if [ -x /usr/local/bin/network-watchdog.sh ]; then
    ok "Script installed and executable at /usr/local/bin/network-watchdog.sh"
else
    bad "Script missing or not executable at /usr/local/bin/network-watchdog.sh"
fi

if [ -x /usr/local/bin/network-watchdog.sh ]; then
    echo "  Running it now (this may restart pihole-FTL if something is actually broken)..."
    /usr/local/bin/network-watchdog.sh
    LAST_LOG=$(tail -1 /var/log/network-watchdog.log 2>/dev/null)
    if echo "$LAST_LOG" | grep -q "all OK"; then
        ok "Watchdog ran successfully: $LAST_LOG"
    else
        warn "Watchdog ran but reported an issue: $LAST_LOG"
    fi
fi
echo

# --- 3. WiFi power management ---
echo "[3/7] Checking WiFi power management..."
WIFI_IFACE=$(iw dev 2>/dev/null | awk '$1=="Interface"{print $2}' | head -n1)
if [ -z "$WIFI_IFACE" ]; then
    warn "No WiFi interface detected - skipping (expected if running on Ethernet)"
else
    PM_STATUS=$(iwconfig "$WIFI_IFACE" 2>/dev/null | grep -o "Power Management:[a-zA-Z]*")
    if echo "$PM_STATUS" | grep -qi "off"; then
        ok "WiFi power management is off ($WIFI_IFACE)"
    else
        bad "WiFi power management is NOT off ($WIFI_IFACE: $PM_STATUS)"
    fi

    if systemctl is-enabled wifi-powersave-off.service >/dev/null 2>&1; then
        ok "wifi-powersave-off.service is enabled (will reapply on boot)"
    else
        bad "wifi-powersave-off.service is not enabled"
    fi

    if systemctl is-active wifi-powersave-off.service >/dev/null 2>&1; then
        ok "wifi-powersave-off.service is active"
    else
        bad "wifi-powersave-off.service is not active"
    fi
fi
echo

# --- 4. Log rotation ---
echo "[4/7] Checking log rotation..."
if [ -f /etc/logrotate.d/network-watchdog ]; then
    ok "Logrotate config present at /etc/logrotate.d/network-watchdog"
    if logrotate -d /etc/logrotate.d/network-watchdog >/dev/null 2>&1; then
        ok "Logrotate config is valid"
    else
        bad "Logrotate config has an error - run 'sudo logrotate -d /etc/logrotate.d/network-watchdog' to see details"
    fi
else
    bad "Logrotate config missing at /etc/logrotate.d/network-watchdog"
fi
echo

# --- 5. Leftover manual scripts ---
echo "[5/7] Checking for leftover manual scripts..."
if [ -f /usr/local/bin/pihole_healthcheck.sh ]; then
    warn "Old /usr/local/bin/pihole_healthcheck.sh still present - safe to remove now that the watchdog covers this (sudo rm /usr/local/bin/pihole_healthcheck.sh)"
else
    ok "No leftover pihole_healthcheck.sh found"
fi
echo

# --- 6. Log file health ---
echo "[6/7] Checking watchdog log..."
if [ -f /var/log/network-watchdog.log ]; then
    ok "Log file exists at /var/log/network-watchdog.log"
    RECENT=$(find /var/log/network-watchdog.log -mmin -15 2>/dev/null)
    if [ -n "$RECENT" ]; then
        ok "Log file was updated within the last 15 minutes - cron is actively running it"
    else
        warn "Log file hasn't been updated in the last 15 minutes - cron may not be running yet (wait for the next 10-min interval, or check 'sudo crontab -l')"
    fi
else
    bad "Log file not found - watchdog may never have run"
fi
echo

# --- 7. Weekly update and list backup ---
echo "[7/7] Checking weekly update and list backup..."
for job in pihole-update pihole-lists; do
    if [ -x "/usr/local/bin/$job.sh" ]; then
        ok "$job.sh is installed"
    else
        bad "$job.sh missing or not executable in /usr/local/bin"
    fi
    if crontab -l 2>/dev/null | grep "$job.sh" | grep -q "pihole-watchdog" \
        || systemctl is-enabled "$job.timer" >/dev/null 2>&1; then
        ok "$job.sh is scheduled"
    else
        bad "$job.sh has no cron line or enabled timer"
    fi
done

PIHOLE_AUTO_UPDATE=false
LISTS_REPO=""
# shellcheck source=/dev/null
[ -f /etc/network-watchdog.conf ] && . /etc/network-watchdog.conf
if [ "$PIHOLE_AUTO_UPDATE" != true ]; then
    echo "  Weekly updates are off (PIHOLE_AUTO_UPDATE)"
elif [ -x /opt/pihole/update.sh ]; then
    ok "Weekly updates are on"
else
    bad "Weekly updates are on, but /opt/pihole/update.sh was not found"
fi
if [ -z "$LISTS_REPO" ]; then
    echo "  List backup is off (LISTS_REPO)"
elif GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=20" \
    git ls-remote "$LISTS_REPO" >/dev/null 2>&1; then
    ok "List backup repo is reachable"
else
    bad "Cannot reach the list backup repo - check LISTS_REPO and its SSH key"
fi
echo

# --- Summary ---
echo -e "${BOLD}=== Summary ===${RESET}"
echo -e "  ${GREEN}Passed:${RESET}   $PASS"
echo -e "  ${YELLOW}Warnings:${RESET} $WARN"
echo -e "  ${RED}Failed:${RESET}   $FAIL"
echo

if [ "$FAIL" -eq 0 ] && [ "$WARN" -eq 0 ]; then
    echo -e "${GREEN}Everything looks good.${RESET}"
elif [ "$FAIL" -eq 0 ]; then
    echo -e "${YELLOW}No failures, but some warnings above are worth a look.${RESET}"
else
    echo -e "${RED}One or more checks failed.${RESET} Review the [FAIL] lines above and re-run 'sudo ./install.sh' if needed."
fi

echo
echo "Tip: for the most reliable confirmation, run the automated reboot test:"
echo "  sudo ./verify.sh --reboot"
echo "  # after it comes back up, check the result with:"
echo "  cat /var/log/pihole-watchdog-postboot-verify.log"
