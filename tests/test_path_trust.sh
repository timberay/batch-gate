#!/bin/bash

# tests/test_path_trust.sh
# Checks that every entry point refuses to run, and changes nothing, when
# another local user could modify the code, .env, database or directories.

source "$(dirname "${BASH_SOURCE[0]}")/test_helper.sh"

INSTALL="$TMPDIR/install"
SHARED="$TMPDIR/shared"
ERR="$TMPDIR/stderr"
INSTALL_CALLS="$TMPDIR/install_calls"

# All system tools except iostat, with a recording sudo and installer, to show
# that nothing is installed.
FAKE_BIN="$TMPDIR/fake_bin"
mkdir "$FAKE_BIN"
ln -s /usr/bin/* "$FAKE_BIN/" 2>/dev/null
rm -f "$FAKE_BIN"/{iostat,sudo,apt-get,dnf,yum,pacman,zypper,apk}
for tool in apt-get sudo; do
    printf '#!/bin/bash\necho "%s" >> "%s"\n' "$tool" "$INSTALL_CALLS" > "$FAKE_BIN/$tool"
    chmod +x "$FAKE_BIN/$tool"
done

fresh_install() {
    rm -rf "$INSTALL" "$SHARED" "$INSTALL_CALLS"
    mkdir -p "$INSTALL/data" "$INSTALL/logs"
    cp -r "$PROJECT_ROOT/bin" "$PROJECT_ROOT/sql" "$INSTALL/"
    echo "RESOURCE_THRESHOLD=55" > "$INSTALL/.env"
    sqlite3 "$INSTALL/data/scheduler.db" < "$PROJECT_ROOT/sql/init_db.sql" >/dev/null
    mkdir "$SHARED" && chmod 1777 "$SHARED"
}

# Paths, types, modes, sizes, mtimes and link targets of everything.
state() { find "$INSTALL" "$SHARED" -printf '%p %y %m %s %T@ %l\n' | sort; }

# run NAME [VAR=VALUE...]: run one entry point with the install's own paths.
run() {
    local name=$1
    shift
    local -a cmd=("$ROOT/bin/$name.sh")
    case "$name" in
        db_query) cmd+=("INSERT INTO services (container_name) VALUES ('svc');") ;;
        scheduler) cmd+=(--init) ;;
    esac
    env -u DB_PATH -u LOG_DIR PATH="$FAKE_BIN" "$@" timeout 20 bash "${cmd[@]}" >/dev/null 2>>"$ERR"
}

# refused DESC PATTERN [VAR=VALUE...]: all four entry points must exit 1, say
# PATTERN, install nothing and leave every file and mode as it was.
refused() {
    local desc=$1 pattern=$2 before name codes=""
    shift 2
    before=$(state)
    : > "$ERR"
    for name in scheduler monitor db_query migrate_db; do
        run "$name" "$@"
        codes+="$? "
    done
    assert_eq "$desc: all four entry points refuse" "1 1 1 1 " "$codes"
    assert_eq "$desc: each says why" "4" "$(grep -cE -- "$pattern" "$ERR")"
    assert_eq "$desc: nothing written, modes unchanged" "" "$(diff <(echo "$before") <(state))"
    assert_eq "$desc: nothing installed" "no" "$([ -e "$INSTALL_CALLS" ] && echo yes || echo no)"
}

accepted() { # DESC [VAR=VALUE...]
    local desc=$1
    shift
    : > "$ERR"
    run db_query "$@"
    assert_eq "$desc: accepted" "0" "$?"
}

ROOT="$INSTALL"

echo "=== 1. A private install runs ==="
fresh_install
for name in scheduler db_query migrate_db; do
    accepted_rc=0; run "$name" || accepted_rc=$?
    assert_eq "$name.sh runs" "0" "$accepted_rc"
done
assert_eq "nothing was installed without iostat" "no" "$([ -s "$INSTALL_CALLS" ] && echo yes || echo no)"

echo "=== 2. Group- or other-writable ==="
check_mode() { # MODE PATH
    fresh_install
    touch "$INSTALL/data/scheduler.db-wal"
    chmod "$1" "$INSTALL/$2"
    refused "mode $1 on ${2:-project root}" "writable by group or others"
}
check_mode 775 ""
check_mode 777 bin
check_mode 664 bin/monitor.sh
check_mode 775 bin/scheduler.sh
check_mode 664 .env
check_mode 602 .env
assert_eq ".env: the fix is chmod 600" "4" "$(grep -c "Run: chmod 600 $INSTALL/.env" "$ERR")"
check_mode 1666 .env
check_mode 775 data
check_mode 664 data/scheduler.db
check_mode 606 data/scheduler.db-wal
check_mode 770 logs

echo "=== 3. A writable common.sh is not executed ==="
fresh_install
echo "touch '$TMPDIR/common_was_run'" >> "$INSTALL/bin/common.sh"
chmod 664 "$INSTALL/bin/common.sh"
refused "mode 664 on bin/common.sh" "common.sh"
assert_eq "its content did not run" "no" "$([ -e "$TMPDIR/common_was_run" ] && echo yes || echo no)"

echo "=== 3b. A common.sh swapped in through a writable parent is not executed ==="
# The file itself looks fine (our owner, mode 600); only a directory above it
# lets another account put it there.
check_parent() { # DESC, commands that loosen a directory
    fresh_install
    cp -r "$INSTALL" "$SHARED/install"
    echo "touch '$TMPDIR/common_was_run'" > "$SHARED/install/bin/common.sh"
    ROOT="$SHARED/install"
    eval "$2"
    refused "$1" "Refusing to start: $3 "
    assert_eq "$1: the swapped common.sh did not run" "no" "$([ -e "$TMPDIR/common_was_run" ] && echo yes || echo no)"
    rm -f "$TMPDIR/common_was_run"
    ROOT="$INSTALL"
}
check_parent "bin/ writable by group" 'chmod 775 "$ROOT/bin"' "$SHARED/install/bin"
check_parent "project root writable by others" 'chmod 702 "$ROOT"' "$SHARED/install"
check_parent "directory above the project writable by group" 'chmod 775 "$SHARED"' "$SHARED"
check_parent "directory above the project writable by others" 'chmod 777 "$SHARED"' "$SHARED"
check_parent "open project directly in a sticky shared directory" 'chmod 755 "$ROOT"' "$SHARED"
fresh_install
cp -r "$INSTALL" "$SHARED/install"
echo "touch '$TMPDIR/common_was_run'" > "$SHARED/install/bin/common.sh"
ROOT="$SHARED/install"
run db_query
assert_eq "private project in a sticky shared directory: common.sh runs" "yes" "$([ -e "$TMPDIR/common_was_run" ] && echo yes || echo no)"
rm -f "$TMPDIR/common_was_run"
ROOT="$INSTALL"

# The same must hold if one path above common.sh cannot be looked up.
check_find() { # PATH (below $INSTALL)
    fresh_install
    echo "touch '$TMPDIR/common_was_run'" > "$INSTALL/bin/common.sh"
    rm "$FAKE_BIN/find"
    cat > "$FAKE_BIN/find" <<FIND
#!/bin/bash
for arg; do
    if [ "\$arg" = "$INSTALL$1" ]; then
        echo "find: '\$arg': Input/output error" >&2
    else
        args+=("\$arg")
    fi
done
/usr/bin/find "\${args[@]}"
exit 1
FIND
    chmod +x "$FAKE_BIN/find"
    refused "find cannot look up ${1:-project root}" "Refusing to start: $INSTALL/bin/common.sh or a directory above it cannot be looked up"
    assert_eq "find cannot look up ${1:-project root}: common.sh did not run" "no" "$([ -e "$TMPDIR/common_was_run" ] && echo yes || echo no)"
    rm -f "$TMPDIR/common_was_run" "$FAKE_BIN/find"
    ln -s /usr/bin/find "$FAKE_BIN/find"
}
check_find /bin/common.sh
check_find /bin
check_find ""
# Started through a link in another directory, where there is no common.sh.
fresh_install
mkdir -p "$TMPDIR/links/bin"
ln -s "$INSTALL"/bin/{scheduler,monitor,db_query,migrate_db}.sh "$TMPDIR/links/bin/"
ROOT="$TMPDIR/links"
refused "script started through a link elsewhere" "Refusing to start: $ROOT/bin/common.sh or a directory above it cannot be looked up"
assert_eq "script started through a link elsewhere: / is not blamed" "0" "$(grep -c "Refusing to start: / " "$ERR")"
ROOT="$INSTALL"

echo "=== 4. Symbolic links ==="
check_link() { # PATH: replace it with a link to the real thing
    fresh_install
    mv "$INSTALL/$1" "$TMPDIR/link_target"
    ln -s "$TMPDIR/link_target" "$INSTALL/$1"
    refused "link at $1" "$2"
    assert_eq "link at $1: chmod is not suggested" "0" "$(grep -c "chmod" "$ERR")"
    rm -rf "$TMPDIR/link_target"
}
check_link .env "symbolic link"
check_link data "symbolic link"
check_link data/scheduler.db "symbolic link"
check_link logs "symbolic link"
check_link bin/monitor.sh "symbolic link"
check_link bin/common.sh "common.sh"
fresh_install
ln -s "$INSTALL" "$TMPDIR/install_link"
ROOT="$TMPDIR/install_link"
refused "project reached through a link" "symbolic link"
ROOT="$INSTALL"

echo "=== 5. Wrong type ==="
fresh_install; rm "$INSTALL/.env"; mkdir "$INSTALL/.env"
refused ".env is a directory" "not a regular file"
fresh_install; chmod 000 "$INSTALL/.env"
refused ".env is not readable" "Refusing to start: $INSTALL/.env cannot be read.*README.md"
assert_eq ".env is not readable: no raw bash error" "0" "$(grep -c "line [0-9]" "$ERR")"
fresh_install; rmdir "$INSTALL/logs"; touch "$INSTALL/logs"
refused "LOG_DIR is a file" "not a directory"

echo "=== 6. Owned by another account ==="
# Only root can give files away, so report a different owner instead.
check_owner() { # PATH
    fresh_install
    rm -f "$FAKE_BIN/stat"
    cat > "$FAKE_BIN/stat" <<STAT
#!/bin/bash
/usr/bin/stat "\$@" | sed -z 's|^[0-9]* \([0-9a-f]* $INSTALL/$1\)\$|12345 \1|'
STAT
    chmod +x "$FAKE_BIN/stat"
    refused "foreign owner of $1" "another account"
    assert_eq "foreign owner of $1: chmod is not suggested" "0" "$(grep -c "chmod" "$ERR")"
}
check_owner .env
check_owner bin
check_owner data/scheduler.db
fresh_install
printf '#!/bin/bash\nexit 1\n' > "$FAKE_BIN/stat"
refused "owner and mode unavailable" "cannot be checked"
# A lookup that fails for one path only must not pass for "does not exist".
check_lookup() { # PATH (below $INSTALL), what stat says about it
    fresh_install
    cat > "$FAKE_BIN/stat" <<STAT
#!/bin/bash
for arg; do
    if [ "\$arg" = "$INSTALL$1" ]; then
        [ -z "$2" ] || echo "stat: cannot stat '\$arg': $2" >&2
        failed=1
    else
        args+=("\$arg")
    fi
done
/usr/bin/stat "\${args[@]}" && [ -z "\$failed" ]
STAT
    refused "lookup of ${1:-project root} fails (${2:-no message})" "cannot be checked"
}
check_lookup /.env "Input/output error"
check_lookup /.env ""
check_lookup /data/scheduler.db "Input/output error"
check_lookup /data/scheduler.db-wal "Permission denied"
check_lookup /data "Input/output error"
check_lookup "" "Input/output error"
rm "$FAKE_BIN/stat"; ln -s /usr/bin/stat "$FAKE_BIN/stat"
fresh_install
accepted "no -wal, -shm or -journal file"
fresh_install
rm "$INSTALL/.env"
accepted "no .env"
rm "$FAKE_BIN/stat"
# SQLite creates and removes -wal and -shm while other scripts run the check.
fresh_install
cat > "$FAKE_BIN/stat" <<STAT
#!/bin/bash
rm -f "$INSTALL/data/scheduler.db-wal"
/usr/bin/stat "\$@"
touch "$INSTALL/data/scheduler.db-wal"
STAT
chmod +x "$FAKE_BIN/stat"
accepted "a -wal file that appears during the check"
rm "$FAKE_BIN/stat"; ln -s /usr/bin/stat "$FAKE_BIN/stat"
fresh_install
rm "$FAKE_BIN/find"
printf '#!/bin/bash\nexec /usr/bin/find "${@/#%s/12345}"\n' "$EUID" > "$FAKE_BIN/find"
chmod +x "$FAKE_BIN/find"
refused "foreign owner of bin/common.sh" "common.sh"
rm "$FAKE_BIN/find"; ln -s /usr/bin/find "$FAKE_BIN/find"

echo "=== 7. Shared sticky directories ==="
fresh_install
cp "$INSTALL/data/scheduler.db" "$SHARED/direct.db"
refused "database directly in a shared directory" "shared directory" DB_PATH="$SHARED/direct.db"
refused "missing file in a shared directory" "shared directory" DB_PATH="$SHARED/none.db"
refused "missing LOG_DIR in a shared directory" "shared directory" LOG_DIR="$SHARED/logs"
refused "LOG_DIR is the shared directory" "shared directory" LOG_DIR="$SHARED"
mkdir -m 700 "$SHARED/private"
cp "$INSTALL/data/scheduler.db" "$SHARED/private/scheduler.db"
accepted "database in a private directory below it" DB_PATH="$SHARED//private/scheduler.db"
refused "private database, but LOG_DIR directly in the same shared directory" "shared directory" \
    DB_PATH="$SHARED/private/scheduler.db" LOG_DIR="$SHARED/logs"
refused "private LOG_DIR, but database directly in the same shared directory" "shared directory" \
    DB_PATH="$SHARED/direct.db" LOG_DIR="$SHARED/private"
chmod 755 "$SHARED/private"
refused "directory below it open to others" "shared directory" DB_PATH="$SHARED/private/scheduler.db"
chmod 700 "$SHARED/private"; chmod 777 "$SHARED"
refused "shared directory without the sticky bit" "chmod go-w" DB_PATH="$SHARED/private/scheduler.db"

echo "=== 8. New files are private ==="
# Keep a stable local date for the daily log fixtures below.
printf -v TZ 'UTC%+d' "$((10#$(date -u +%H) - 12))"
export TZ
fresh_install
rmdir "$INSTALL/logs"
(umask 002; run scheduler)
assert_eq "LOG_DIR is created with mode 700" "700" "$(stat -c %a "$INSTALL/logs")"
DAILY_DIR="$INSTALL/logs/scheduler"
DAILY_LOG="$DAILY_DIR/scheduler_$(date +%Y%m%d).log"
assert_eq "the daily log directory is created with mode 700" "700" "$(stat -c %a "$DAILY_DIR")"
assert_eq "the daily log is created with mode 600" "600" "$(stat -c %a "$DAILY_LOG")"
# A default ACL can override umask; imitate it with a mkdir that adds g+w.
fresh_install
rmdir "$INSTALL/logs"
rm "$FAKE_BIN/mkdir"
printf '#!/bin/bash\n/usr/bin/mkdir "$@" && chmod g+w "${@: -1}"\n' > "$FAKE_BIN/mkdir"
chmod +x "$FAKE_BIN/mkdir"
run scheduler
assert_eq "a new LOG_DIR that turns out group-writable is refused" "1" "$?"
assert_eq "nothing is logged there" "0" "$(find "$INSTALL/logs" -type f | wc -l)"
rm -- "$FAKE_BIN/mkdir"
ln -s /usr/bin/mkdir "$FAKE_BIN/mkdir"

echo "=== 9. Daily log paths must be trusted ==="
try_daily_log() {
    # shellcheck disable=SC2016  # These arguments expand inside the child shell.
    env -u DB_PATH -u LOG_DIR PATH="$FAKE_BIN" timeout 20 bash -c \
        'source "$1" --no-run && log "$2"' _ "$INSTALL/bin/scheduler.sh" "$1"
}

seed_daily_log() {
    fresh_install
    try_daily_log 'original scheduler record' >/dev/null || exit 1
    cp -- "$DAILY_LOG" "$TMPDIR/daily-log.expected" || exit 1
}

refused_daily_log() {
    local path="$1" reason="$2" before
    before=$(state)
    try_daily_log 'record blocked by path trust' >/dev/null 2>"$ERR"
    grep -F -- "$path" "$ERR" | grep -Fiq -- "$reason"
    assert_eq "unsafe daily log path is diagnosed ($reason)" 0 "$?"
    assert_eq "unsafe daily log path is left intact" "" "$(diff <(echo "$before") <(state))"
    cmp -s -- "$TMPDIR/daily-log.expected" "$DAILY_LOG"
    assert_eq "unsafe log or link target keeps its contents" 0 "$?"
}

seed_daily_log
chmod g+w -- "$DAILY_DIR" || exit 1
refused_daily_log "$DAILY_DIR" 'writable by group or others'

seed_daily_log
chmod g+w -- "$DAILY_LOG" || exit 1
refused_daily_log "$DAILY_LOG" 'writable by group or others'

seed_daily_log
mv -- "$DAILY_DIR" "$TMPDIR/linked-daily-directory" &&
    ln -s -- "$TMPDIR/linked-daily-directory" "$DAILY_DIR" || exit 1
refused_daily_log "$DAILY_DIR" 'symbolic link'

seed_daily_log
mv -- "$DAILY_LOG" "$TMPDIR/linked-daily-file" &&
    ln -s -- "$TMPDIR/linked-daily-file" "$DAILY_LOG" || exit 1
refused_daily_log "$DAILY_LOG" 'symbolic link'

print_test_summary
