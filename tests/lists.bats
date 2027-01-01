#!/usr/bin/env bats
#
# Tests for scripts/pihole-lists.sh, using real SQLite databases and a real
# local git repo. Only pihole-FTL (-> sqlite3) and pihole are faked.

setup() {
    SCRIPT="${BATS_TEST_DIRNAME}/../scripts/pihole-lists.sh"
    TMP="$(mktemp -d)"
    BIN="$TMP/bin"
    mkdir -p "$BIN"

    export LOGFILE="$TMP/watchdog.log"
    export CONFIG_FILE="$TMP/none.conf"
    export GRAVITY_DB="$TMP/gravity.db"
    export LISTS_REPO="$TMP/remote.git"
    export NOTIFY_CMD='printf "%s\n" "$MSG" >> '"$TMP"'/notify.log'
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

    printf '#!/bin/bash\nshift\nexec sqlite3 "$@"\n' > "$BIN/pihole-FTL"
    printf '#!/bin/bash\necho "pihole $*" >> "%s/pihole.log"\n' "$TMP" > "$BIN/pihole"
    chmod +x "$BIN"/*
    PATH="$BIN:$PATH"

    git init -q --bare "$LISTS_REPO"
    make_db "$GRAVITY_DB"
    sqlite3 "$GRAVITY_DB" <<'SQL'
INSERT INTO adlist(address,type,enabled) VALUES
  ('https://b.example/hosts',0,1),('https://a.example/hosts',0,1),
  ('https://off.example/hosts',0,0),('https://allow.example/list',1,1);
INSERT INTO domainlist(domain,type,enabled) VALUES
  ('good.example',0,1),('bad.example',1,1),('off.example',1,0),
  ('^ok[0-9]+\.example$',2,1),('(^|\.)it''s|x\.example$',3,1);
SQL
}

teardown() {
    rm -rf "$TMP"
}

make_db() {
    sqlite3 "$1" <<'SQL'
CREATE TABLE adlist(id INTEGER PRIMARY KEY AUTOINCREMENT, address TEXT NOT NULL,
  enabled BOOLEAN NOT NULL DEFAULT 1, type INTEGER NOT NULL DEFAULT 0, UNIQUE(address,type));
CREATE TABLE domainlist(id INTEGER PRIMARY KEY AUTOINCREMENT, type INTEGER NOT NULL DEFAULT 0,
  domain TEXT NOT NULL, enabled BOOLEAN NOT NULL DEFAULT 1, UNIQUE(domain,type));
SQL
}

commits() { git -C "$LISTS_REPO" rev-list --all --count; }

enabled_rows() {
    sqlite3 "$1" "SELECT address,type FROM adlist WHERE enabled=1 ORDER BY 1,2;
                  SELECT domain,type FROM domainlist WHERE enabled=1 ORDER BY 1,2;"
}

@test "export: does nothing when LISTS_REPO is empty" {
    export LISTS_REPO=""
    run bash "$SCRIPT" export
    [ "$status" -eq 0 ]
    [ ! -f "$LOGFILE" ]
}

@test "export: pushes enabled entries, sorted, under a generic name" {
    run bash "$SCRIPT" export
    [ "$status" -eq 0 ]
    git clone -q "$LISTS_REPO" "$TMP/out"
    [ "$(cat "$TMP/out/blocklists.txt")" = $'https://a.example/hosts\nhttps://b.example/hosts' ]
    [ "$(cat "$TMP/out/allowlists.txt")" = "https://allow.example/list" ]
    [ "$(cat "$TMP/out/allow.txt")" = "good.example" ]
    [ "$(cat "$TMP/out/deny.txt")" = "bad.example" ]
    [ "$(cat "$TMP/out/allow-regex.txt")" = '^ok[0-9]+\.example$' ]
    [ "$(cat "$TMP/out/deny-regex.txt")" = "(^|\\.)it's|x\\.example\$" ]
    [ "$(git -C "$TMP/out" log -1 --format='%an')" = "pihole-watchdog" ]
}

@test "export: no new commit when nothing changed" {
    bash "$SCRIPT" export
    run bash "$SCRIPT" export
    [ "$status" -eq 0 ]
    [ "$(commits)" -eq 1 ]
}

@test "export: a removed entry is removed from the saved list" {
    bash "$SCRIPT" export
    sqlite3 "$GRAVITY_DB" "DELETE FROM domainlist WHERE domain='bad.example';"
    bash "$SCRIPT" export
    [ "$(commits)" -eq 2 ]
    [ -z "$(git -C "$LISTS_REPO" show HEAD:deny.txt)" ]
}

@test "export: a failed read alerts and pushes nothing" {
    sqlite3 "$GRAVITY_DB" "DROP TABLE domainlist;"
    run bash "$SCRIPT" export
    [ "$status" -ne 0 ]
    [ "$(commits)" -eq 0 ]
    grep -q "could not read" "$TMP/notify.log"
}

@test "export: no blocklists alerts and pushes nothing" {
    sqlite3 "$GRAVITY_DB" "DELETE FROM adlist;"
    run bash "$SCRIPT" export
    [ "$status" -ne 0 ]
    [ "$(commits)" -eq 0 ]
    grep -q "no blocklists" "$TMP/notify.log"
}

@test "export: an unreachable repo alerts" {
    export LISTS_REPO="$TMP/missing.git"
    run bash "$SCRIPT" export
    [ "$status" -ne 0 ]
    grep -q "could not reach" "$TMP/notify.log"
    # the address may hold an access token
    ! grep -qF "$LISTS_REPO" "$TMP/notify.log"
}

@test "export: a rejected push alerts" {
    printf '#!/bin/sh\nexit 1\n' > "$LISTS_REPO/hooks/pre-receive"
    chmod +x "$LISTS_REPO/hooks/pre-receive"
    run bash "$SCRIPT" export
    [ "$status" -ne 0 ]
    grep -q "could not push" "$TMP/notify.log"
    # the address may hold an access token
    ! grep -qF "$LISTS_REPO" "$TMP/notify.log"
}

@test "export: a symlink planted in the repo is replaced, not written through" {
    echo precious > "$TMP/victim"
    git clone -q "$LISTS_REPO" "$TMP/evil"
    ln -s "$TMP/victim" "$TMP/evil/deny.txt"
    git -C "$TMP/evil" add deny.txt
    git -C "$TMP/evil" -c user.name=x -c user.email=x@x commit -q -m x
    git -C "$TMP/evil" push -q origin HEAD
    run bash "$SCRIPT" export
    [ "$status" -eq 0 ]
    [ "$(cat "$TMP/victim")" = precious ]
    [ "$(git -C "$LISTS_REPO" show HEAD:deny.txt)" = "bad.example" ]
}

@test "restore: a new database ends up with the same entries, twice is harmless" {
    bash "$SCRIPT" export
    git clone -q "$LISTS_REPO" "$TMP/out"
    expected="$(enabled_rows "$GRAVITY_DB")"
    export GRAVITY_DB="$TMP/new.db"
    make_db "$GRAVITY_DB"
    bash "$SCRIPT" restore "$TMP/out"
    run bash "$SCRIPT" restore "$TMP/out"
    [ "$status" -eq 0 ]
    [ "$(enabled_rows "$GRAVITY_DB")" = "$expected" ]
    grep -q "pihole -g" "$TMP/pihole.log"
}

@test "restore: keeps existing entries, accepts CRLF, blank lines and no final newline" {
    mkdir "$TMP/in"
    touch "$TMP/in/"{allowlists,allow,allow-regex,deny-regex}.txt
    printf 'https://new.example/hosts\r\n\r\n' > "$TMP/in/blocklists.txt"
    printf 'one.example\r\n\ntwo.example' > "$TMP/in/deny.txt"
    run bash "$SCRIPT" restore "$TMP/in"
    [ "$status" -eq 0 ]
    [ "$(sqlite3 "$GRAVITY_DB" "SELECT group_concat(domain) FROM (SELECT domain FROM domainlist WHERE type=1 ORDER BY 1);")" = "bad.example,off.example,one.example,two.example" ]
    [ "$(sqlite3 "$GRAVITY_DB" "SELECT count(*) FROM adlist WHERE address='https://new.example/hosts';")" -eq 1 ]
}

@test "restore: a missing file changes nothing" {
    mkdir "$TMP/in"
    echo "one.example" > "$TMP/in/deny.txt"
    before="$(enabled_rows "$GRAVITY_DB")"
    run bash "$SCRIPT" restore "$TMP/in"
    [ "$status" -ne 0 ]
    [[ "$output" == *"blocklists.txt"* ]]
    [ "$(enabled_rows "$GRAVITY_DB")" = "$before" ]
    [ ! -f "$TMP/pihole.log" ]
}

@test "restore: a database error changes nothing and skips gravity" {
    bash "$SCRIPT" export
    git clone -q "$LISTS_REPO" "$TMP/out"
    export GRAVITY_DB="$TMP/new.db"
    make_db "$GRAVITY_DB"
    sqlite3 "$GRAVITY_DB" "DROP TABLE domainlist;"
    run bash "$SCRIPT" restore "$TMP/out"
    [ "$status" -ne 0 ]
    [ "$(sqlite3 "$GRAVITY_DB" "SELECT count(*) FROM adlist;")" -eq 0 ]
    [ ! -f "$TMP/pihole.log" ]
}

@test "unknown command prints usage" {
    run bash "$SCRIPT"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Usage"* ]]
}
