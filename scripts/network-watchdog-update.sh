#!/bin/bash
# Pi-hole Watchdog - daily self-updater
#
# Checks the tracked branch of the watchdog's git clone once a day. If it has
# moved, hard-resets the clone to match the remote and re-runs setup.sh with the
# same flags the user originally installed with, so a push to the repo rolls out
# to the Pi automatically.
#
# Opt-in: installed only when you run install.sh/setup.sh with --enable-auto-update.
# Note: this pulls and executes whatever is on the tracked branch. Only enable it
# on a repo you control.
#
# Part of: https://github.com/Alghofaily/pihole-watchdog

# --- Defaults (override via env for testing) ---
LOGFILE="${LOGFILE:-/var/log/network-watchdog.log}"
STATEDIR="${STATEDIR:-/var/lib/network-watchdog}"
UPDATE_ENV="${UPDATE_ENV:-$STATEDIR/update.env}"
CONFIG_FILE="${CONFIG_FILE:-/etc/network-watchdog.conf}"

NOTIFY_CMD="${NOTIFY_CMD:-}"

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') update: $1" >> "$LOGFILE" 2>/dev/null
}

notify() {
    local msg="$1"
    log "$msg"
    if [ -n "$NOTIFY_CMD" ]; then
        MSG="update: $msg" bash -c "$NOTIFY_CMD" >/dev/null 2>&1 || log "NOTIFY_CMD failed"
    fi
}

# State recorded by the installer: REPO_DIR, UPDATE_BRANCH, INSTALL_FLAGS,
# AUTO_UPDATE_HARD_RESET. Without it there's nothing to update against.
if [ ! -f "$UPDATE_ENV" ]; then
    log "no update state at $UPDATE_ENV - auto-update not configured. Exiting."
    exit 0
fi
# shellcheck source=/dev/null
. "$UPDATE_ENV"
# User config can override NOTIFY_CMD / UPDATE_BRANCH / AUTO_UPDATE_HARD_RESET.
# shellcheck source=/dev/null
[ -f "$CONFIG_FILE" ] && . "$CONFIG_FILE"

UPDATE_BRANCH="${UPDATE_BRANCH:-main}"
AUTO_UPDATE_HARD_RESET="${AUTO_UPDATE_HARD_RESET:-true}"

if ! command -v git >/dev/null 2>&1; then
    notify "git is not installed - cannot self-update."
    exit 1
fi

if [ -z "$REPO_DIR" ] || ! git -C "$REPO_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    notify "repo directory '$REPO_DIR' is missing or not a git clone - cannot self-update."
    exit 1
fi

# Fetch. A failure here is usually transient (no network) - log quietly and let
# tomorrow's run try again, rather than notifying every day.
if ! git -C "$REPO_DIR" fetch --quiet origin "$UPDATE_BRANCH" 2>/dev/null; then
    log "fetch of origin/$UPDATE_BRANCH failed (network?). Will retry next run."
    exit 0
fi

LOCAL=$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null)
REMOTE=$(git -C "$REPO_DIR" rev-parse "origin/$UPDATE_BRANCH" 2>/dev/null)

if [ -z "$REMOTE" ]; then
    notify "could not resolve origin/$UPDATE_BRANCH - check the branch name."
    exit 1
fi

if [ "$LOCAL" = "$REMOTE" ]; then
    log "already up to date ($UPDATE_BRANCH @ ${LOCAL:0:7})."
    exit 0
fi

log "update available on $UPDATE_BRANCH: ${LOCAL:0:7} -> ${REMOTE:0:7}. Applying."

if [ "$AUTO_UPDATE_HARD_RESET" = "true" ]; then
    if ! git -C "$REPO_DIR" reset --hard "origin/$UPDATE_BRANCH" >/dev/null 2>&1; then
        notify "git reset --hard to origin/$UPDATE_BRANCH failed. Not redeploying."
        exit 1
    fi
else
    if ! git -C "$REPO_DIR" pull --ff-only --quiet origin "$UPDATE_BRANCH" >/dev/null 2>&1; then
        notify "fast-forward pull failed (branch diverged?). Resolve manually or set AUTO_UPDATE_HARD_RESET=true."
        exit 1
    fi
fi

# Re-run the full setup with the original flags so options (timer / hw-watchdog /
# auto-update) are preserved. setup.sh is idempotent and re-records update state.
log "redeploying via setup.sh ${INSTALL_FLAGS:-(no flags)}"
# shellcheck disable=SC2086
if ( cd "$REPO_DIR" && ./setup.sh $INSTALL_FLAGS ) >> "$LOGFILE" 2>&1; then
    notify "updated ${LOCAL:0:7} -> ${REMOTE:0:7} on $UPDATE_BRANCH and redeployed."
else
    notify "pulled ${REMOTE:0:7} but the setup re-run reported an error - check $LOGFILE."
    exit 1
fi

exit 0
