#!/bin/bash
# Save Pi-hole's lists to a private GitHub repo, or load them on a new device.
#
#   pihole-lists.sh export           save to LISTS_REPO (weekly cron job)
#   pihole-lists.sh restore FOLDER   add the lists in FOLDER to this Pi-hole
#
# Only enabled entries are saved. Restore only adds entries, it never deletes.
# Needs Pi-hole v6.
#
# Part of: https://github.com/Alghofaily/pihole-watchdog

# Cron's PATH lacks the folders pihole and pihole-FTL may live in.
PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

LOGFILE="${LOGFILE:-/var/log/network-watchdog.log}"
GRAVITY_DB="${GRAVITY_DB:-/etc/pihole/gravity.db}"
LISTS_REPO="${LISTS_REPO:-}"
NOTIFY_CMD="${NOTIFY_CMD:-}"

CONFIG_FILE="${CONFIG_FILE:-/etc/network-watchdog.conf}"
# shellcheck source=/dev/null
[ -f "$CONFIG_FILE" ] && . "$CONFIG_FILE"

# file, table, column, type
LISTS="blocklists.txt adlist address 0
allowlists.txt adlist address 1
allow.txt domainlist domain 0
deny.txt domainlist domain 1
allow-regex.txt domainlist domain 2
deny-regex.txt domainlist domain 3"

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >> "$LOGFILE" 2>/dev/null
}

fail() {
    local msg="Pi-hole list backup FAILED: $1"
    log "$msg"
    echo "$msg" >&2
    if [ -n "$NOTIFY_CMD" ]; then
        MSG="$msg" bash -c "$NOTIFY_CMD" >/dev/null 2>&1 || log "notify: NOTIFY_CMD failed"
    fi
    exit 1
}

sql() {
    pihole-FTL sqlite3 "$GRAVITY_DB" "$@"
}

export_lists() {
    [ -n "$LISTS_REPO" ] || exit 0
    # sqlite would silently create a missing database
    [ -f "$GRAVITY_DB" ] || fail "could not read $GRAVITY_DB"

    TMP=$(mktemp -d) || fail "could not create a temporary folder"
    trap 'rm -rf "$TMP"' EXIT
    mkdir "$TMP/lists"

    local file table column type
    while read -r file table column type; do
        sql "SELECT $column FROM $table WHERE type=$type AND enabled=1 ORDER BY $column;" \
            < /dev/null > "$TMP/lists/$file" || fail "could not read $file from Pi-hole's database"
    done <<< "$LISTS"
    [ -s "$TMP/lists/blocklists.txt" ] || fail "Pi-hole has no blocklists, so the saved copy was left alone"

    # Never wait for a password or host-key prompt under cron.
    export GIT_TERMINAL_PROMPT=0
    export GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=20"
    git clone -q --depth 1 "$LISTS_REPO" "$TMP/repo" 2>> "$LOGFILE" || fail "could not reach the list backup repo - check LISTS_REPO and its SSH key"
    # Replace the files, so a symlink in the repo cannot redirect this root write.
    cp --remove-destination "$TMP/lists/"*.txt "$TMP/repo/" || fail "could not prepare the commit"
    git -C "$TMP/repo" add -- '*.txt' || fail "could not prepare the commit"

    if git -C "$TMP/repo" diff --cached --quiet; then
        log "Pi-hole lists unchanged."
        exit 0
    fi
    git -C "$TMP/repo" -c user.name=pihole-watchdog -c user.email=pihole-watchdog@localhost \
        commit -q -m "Update Pi-hole lists" 2>> "$LOGFILE" || fail "could not commit"
    git -C "$TMP/repo" push -q origin HEAD 2>> "$LOGFILE" || fail "could not push to the list backup repo - check that its key has write access"
    log "Pi-hole lists saved."
}

# Print one transaction that adds every entry in folder $1.
restore_sql() {
    local file table column type line
    echo ".bail on"
    echo "BEGIN IMMEDIATE;"
    while read -r file table column type; do
        while IFS= read -r line || [ -n "$line" ]; do
            line="${line%$'\r'}"
            [ -n "$line" ] || continue
            echo "INSERT OR IGNORE INTO $table ($column, type) VALUES ('${line//\'/\'\'}', $type);"
        done < "$1/$file"
    done <<< "$LISTS"
    echo "COMMIT;"
}

restore_lists() {
    local file
    while read -r file _; do
        [ -r "$1/$file" ] || { echo "Missing $1/$file - nothing was changed." >&2; exit 1; }
    done <<< "$LISTS"
    [ -f "$GRAVITY_DB" ] || { echo "$GRAVITY_DB not found - is Pi-hole installed?" >&2; exit 1; }

    restore_sql "$1" | sql || { echo "Could not write to Pi-hole's database - nothing was changed." >&2; exit 1; }
    echo "Lists added. Rebuilding Pi-hole's blocking list..."
    pihole -g
}

case "$1" in
    export) export_lists ;;
    restore) [ -n "$2" ] || { echo "Usage: $0 restore FOLDER" >&2; exit 2; }; restore_lists "$2" ;;
    *) echo "Usage: $0 export | restore FOLDER" >&2; exit 2 ;;
esac
