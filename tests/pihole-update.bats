#!/usr/bin/env bats
#
# Tests for scripts/pihole-update.sh. Package tools, Pi-hole, dig and curl are
# faked via PATH; locking and timeouts are real.

setup() {
    SCRIPT="${BATS_TEST_DIRNAME}/../scripts/pihole-update.sh"
    WATCHDOG="${BATS_TEST_DIRNAME}/../scripts/network-watchdog.sh"
    TMP="$(mktemp -d)"
    BIN="$TMP/bin"
    mkdir -p "$BIN" "$TMP/boot"

    export PIHOLE_AUTO_UPDATE=true
    export LOGFILE="$TMP/watchdog.log"
    export STATEDIR="$TMP/state"
    export LOCKFILE="$TMP/watchdog.lock"
    export CONFIG_FILE="$TMP/none.conf"
    export PIHOLE_DIR="$TMP/pihole"
    export BOOT_DIR="$TMP/boot"
    export PIHOLE_UPDATE_CMD="$BIN/pihole-update-cmd"
    export LOCK_WAIT=1 STEP_TIMEOUT=20 CHECK_TRIES=2 CHECK_DELAY=0
    export NOTIFY_CMD='printf "%s\n" "$MSG" >> '"$TMP"'/notify.log'

    mkdir -p "$PIHOLE_DIR"
    echo db > "$PIHOLE_DIR/gravity.db"
    echo toml > "$PIHOLE_DIR/pihole.toml"

    # .backup 'FILE' -> write FILE, like the real sqlite3 shell
    make_fake pihole-FTL 'f=$(sed "s/^[^\x27]*\x27//; s/\x27.*//" <<< "$3"); echo db > "$f"'
    make_fake dpkg 'exit 0'
    make_fake apt-get "echo \"apt-get \$*\" >> \"$TMP/steps.log\""
    fake_pihole_update "echo pihole >> \"$TMP/steps.log\"" "Everything is up to date!"
    make_fake dig 'echo 192.0.2.1'
    make_fake curl 'printf 401'   # a login page still counts as up
    PATH="$BIN:$PATH"
}

teardown() {
    rm -rf "$TMP"
}

make_fake() {
    printf '#!/bin/bash\n%s\n' "$2" > "$BIN/$1"
    chmod +x "$BIN/$1"
}

# $1: what the update run does, $2: what --check-only prints afterwards.
# Like the real update.sh (v6), a successful update exits 1.
fake_pihole_update() {
    make_fake pihole-update-cmd "[ \"\$1\" = --check-only ] && { echo \"$2\"; exit 0; }
$1
exit 1"
}

@test "does nothing unless PIHOLE_AUTO_UPDATE=true" {
    export PIHOLE_AUTO_UPDATE=false
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$TMP/steps.log" ]
    [ ! -f "$TMP/notify.log" ]
}

@test "success: backs up, updates packages then Pi-hole, sends one message" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -s "$STATEDIR/backup/gravity.db" ]
    [ -s "$STATEDIR/backup/pihole.toml" ]
    [ "$(stat -c %a "$STATEDIR/backup")" = 700 ]
    grep -q "upgrade" "$TMP/steps.log"
    [ "$(tail -n 1 "$TMP/steps.log")" = pihole ]
    [ "$(wc -l < "$TMP/notify.log")" -eq 1 ]
    grep -q "Weekly update OK" "$TMP/notify.log"
    ! grep -qi "reboot" "$TMP/notify.log"
}

@test "busy lock: alerts and updates nothing" {
    exec 8>"$LOCKFILE"
    flock -n 8
    run bash "$SCRIPT"
    exec 8>&-
    [ "$status" -ne 0 ]
    [ ! -f "$TMP/steps.log" ]
    grep -q "FAILED" "$TMP/notify.log"
}

@test "watchdog skips its run during an update, and steps do not inherit the lock" {
    make_fake ip 'echo "default via 192.0.2.254 dev eth0"'
    fake_pihole_update "[ -e /proc/\$\$/fd/9 ] && touch \"$TMP/leaked\"; LOGFILE=\"$TMP/wd.log\" bash \"$WATCHDOG\"" "Everything is up to date!"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q "already running" "$TMP/wd.log"
    [ ! -e "$TMP/leaked" ]
}

@test "failed backup: updates nothing and alerts" {
    make_fake pihole-FTL 'exit 1'
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [ ! -f "$TMP/steps.log" ]
    grep -q "FAILED.*back up" "$TMP/notify.log"
}

@test "failed backup keeps the previous good copy" {
    bash "$SCRIPT"
    make_fake pihole-FTL 'f=$(sed "s/^[^\x27]*\x27//; s/\x27.*//" <<< "$3"); : > "$f"; exit 1'
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [ "$(cat "$STATEDIR/backup/gravity.db")" = db ]
}

@test "package failure: skips Pi-hole, still checks DNS, alerts" {
    make_fake apt-get 'exit 100'
    make_fake dig "touch \"$TMP/dns-checked\"; echo 192.0.2.1"
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [ ! -f "$TMP/steps.log" ]
    [ -f "$TMP/dns-checked" ]
    grep -q "FAILED.*package" "$TMP/notify.log"
}

@test "Pi-hole still out of date after the update alerts" {
    fake_pihole_update : "FTL: update available"
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    grep -q "FAILED.*Pi-hole update" "$TMP/notify.log"
}

@test "Pi-hole installer error alerts, even if the files look up to date" {
    fake_pihole_update 'echo "Unable to complete update, please contact Pi-hole Support"' "Everything is up to date!"
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    grep -q "FAILED.*Pi-hole update" "$TMP/notify.log"
}

@test "a hung step is stopped and reported" {
    export STEP_TIMEOUT=1
    make_fake pihole-update-cmd 'sleep 15'
    start=$SECONDS
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    [ $((SECONDS - start)) -lt 10 ]
    grep -q "FAILED.*Pi-hole update" "$TMP/notify.log"
}

@test "DNS giving no real answer after the update alerts" {
    make_fake dig 'echo ";; connection timed out; no servers could be reached"'
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    grep -q "FAILED.*DNS" "$TMP/notify.log"
}

@test "web UI down after the update alerts" {
    make_fake curl 'printf 000; exit 7'
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    grep -q "FAILED.*web UI" "$TMP/notify.log"
}

@test "a new kernel is reported as needing a reboot" {
    make_fake apt-get "echo new > \"$BOOT_DIR/vmlinuz-new\""
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q "OK.*reboot" "$TMP/notify.log"
}
