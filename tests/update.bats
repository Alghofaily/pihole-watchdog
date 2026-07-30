#!/usr/bin/env bats
#
# Tests for scripts/network-watchdog-update.sh
#
# Strategy: run the real updater with a fake `git` on PATH (its fetch result and
# the local/remote SHAs are driven by files in the temp dir) and a fake REPO_DIR
# whose setup.sh just records that it ran. State/config/log are redirected to the
# temp dir, so nothing touches the real system, network, or git tree.

setup() {
    SCRIPT="${BATS_TEST_DIRNAME}/../scripts/network-watchdog-update.sh"
    TMP="$(mktemp -d)"
    export TMP
    BIN="$TMP/bin"
    mkdir -p "$BIN"

    export LOGFILE="$TMP/watchdog.log"
    export STATEDIR="$TMP/state"
    export UPDATE_ENV="$TMP/state/update.env"
    export CONFIG_FILE="$TMP/none.conf"
    export NOTIFY_CMD='printf "%s\n" "$MSG" >> '"$TMP"'/notify.log'
    mkdir -p "$STATEDIR"

    # Fake clone with a setup.sh that just records its invocation.
    REPO="$TMP/repo"
    mkdir -p "$REPO"
    cat > "$REPO/setup.sh" <<'EOF'
#!/bin/bash
echo "setup ran: $*" >> "$TMP/setup_ran"
exit 0
EOF
    chmod +x "$REPO/setup.sh"

    # Installer-written state the updater reads.
    cat > "$UPDATE_ENV" <<EOF
REPO_DIR="$REPO"
UPDATE_BRANCH="main"
INSTALL_FLAGS=""
AUTO_UPDATE_HARD_RESET=true
EOF

    # git behaviour, driven by files. Default: healthy + already up to date.
    echo 0 > "$TMP/git_fetch_rc"
    echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" > "$TMP/git_local"
    echo "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" > "$TMP/git_remote"

    make_fake git '
if [ "$1" = "-C" ]; then shift 2; fi
cmd="$1"; shift
case "$cmd" in
  rev-parse)
    case "$1" in
      --git-dir) if [ -f "$TMP/git_notrepo" ]; then exit 128; else echo ".git"; exit 0; fi ;;
      HEAD) cat "$TMP/git_local" ;;
      *) cat "$TMP/git_remote" ;;
    esac ;;
  fetch) exit "$(cat "$TMP/git_fetch_rc" 2>/dev/null || echo 0)" ;;
  reset) echo "reset $*" >> "$TMP/git_actions"; exit 0 ;;
  pull)  echo "pull $*"  >> "$TMP/git_actions"; exit "$(cat "$TMP/git_pull_rc" 2>/dev/null || echo 0)" ;;
  *) exit 0 ;;
esac'

    PATH="$BIN:$PATH"
}

teardown() {
    rm -rf "$TMP"
}

make_fake() {
    local name="$1" body="$2"
    cat > "$BIN/$name" <<EOF
#!/bin/bash
$body
EOF
    chmod +x "$BIN/$name"
}

@test "already up to date: no reset, no redeploy" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q "already up to date" "$LOGFILE"
    [ ! -f "$TMP/git_actions" ]
    [ ! -f "$TMP/setup_ran" ]
    [ ! -f "$TMP/notify.log" ]
}

@test "update available: hard-resets, re-runs setup, notifies" {
    echo "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" > "$TMP/git_remote"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q "update available" "$LOGFILE"
    grep -q "reset --hard origin/main" "$TMP/git_actions"
    [ -f "$TMP/setup_ran" ]
    grep -q "redeployed" "$TMP/notify.log"
}

@test "update passes saved install flags through to setup.sh" {
    cat > "$UPDATE_ENV" <<EOF
REPO_DIR="$REPO"
UPDATE_BRANCH="main"
INSTALL_FLAGS="--use-timer --enable-auto-update"
AUTO_UPDATE_HARD_RESET=true
EOF
    echo "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" > "$TMP/git_remote"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q "setup ran: --use-timer --enable-auto-update" "$TMP/setup_ran"
}

@test "fetch failure: logs, exits clean, does not redeploy" {
    echo 1 > "$TMP/git_fetch_rc"
    echo "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" > "$TMP/git_remote"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q "fetch of origin/main failed" "$LOGFILE"
    [ ! -f "$TMP/setup_ran" ]
    [ ! -f "$TMP/git_actions" ]
}

@test "not a git repo: notifies and does not redeploy" {
    touch "$TMP/git_notrepo"
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    grep -q "not a git clone" "$TMP/notify.log"
    [ ! -f "$TMP/setup_ran" ]
}

@test "missing update state: exits cleanly without doing anything" {
    rm -f "$UPDATE_ENV"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q "auto-update not configured" "$LOGFILE"
    [ ! -f "$TMP/setup_ran" ]
}

@test "AUTO_UPDATE_HARD_RESET=false uses fast-forward pull" {
    cat > "$UPDATE_ENV" <<EOF
REPO_DIR="$REPO"
UPDATE_BRANCH="main"
INSTALL_FLAGS=""
AUTO_UPDATE_HARD_RESET=false
EOF
    echo "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" > "$TMP/git_remote"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q "pull --ff-only" "$TMP/git_actions"
    [ ! -f "$TMP/git_actions" ] || ! grep -q "reset --hard" "$TMP/git_actions"
    [ -f "$TMP/setup_ran" ]
}

@test "fast-forward pull failure: notifies, does not redeploy" {
    cat > "$UPDATE_ENV" <<EOF
REPO_DIR="$REPO"
UPDATE_BRANCH="main"
INSTALL_FLAGS=""
AUTO_UPDATE_HARD_RESET=false
EOF
    echo "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" > "$TMP/git_remote"
    echo 1 > "$TMP/git_pull_rc"
    run bash "$SCRIPT"
    [ "$status" -ne 0 ]
    grep -q "fast-forward pull failed" "$TMP/notify.log"
    [ ! -f "$TMP/setup_ran" ]
}
