#!/bin/bash

# tests/test_harness_isolation.sh
# Checks the test harness itself: tests run in a private copy, a failed DB init
# stops the test, an aborted test leaves nothing behind, and run_all.sh fails
# on a missing, failing or unlisted test.

source "$(dirname "${BASH_SOURCE[0]}")/test_helper.sh"

# Stands in for a real checkout that has operational .env, data/ and logs/.
CHECKOUT="$TMPDIR/checkout"
mkdir -p "$CHECKOUT/data" "$CHECKOUT/logs"
cp -r "$PROJECT_ROOT/bin" "$PROJECT_ROOT/sql" "$PROJECT_ROOT/tests" "$CHECKOUT/"
echo "touch '$TMPDIR/env_was_sourced'" > "$CHECKOUT/.env"
echo "operational" > "$CHECKOUT/data/scheduler.db"
touch -d '400 days ago' "$CHECKOUT/logs/scheduler_20200101.log"
checkout_state() { (cd "$CHECKOUT" && find . -type f -exec sha256sum {} + | sort); }

# Sandboxes of the inner tests are created here, so leftovers are countable.
SANDBOXES="$TMPDIR/sandboxes"
mkdir "$SANDBOXES"
leftover_sandboxes() { find "$SANDBOXES" -mindepth 1 | wc -l; }
leftover_processes() { grep -lszF "RAO_TEST_SANDBOX=$SANDBOXES/" /proc/[0-9]*/environ | wc -l; }

write_probe() { # $1 = name, stdin = body placed after the helper is sourced
    { echo 'source "$(dirname "$0")/test_helper.sh"'; cat; } > "$CHECKOUT/tests/test_$1.sh"
}

wait_for_file() { # $1 = file, up to 10s
    local i
    for ((i = 0; i < 100; i++)); do
        [ -s "$1" ] && return 0
        sleep 0.1
    done
    return 1
}

echo "=== 1. A test runs in a private copy ==="
write_probe probe_paths <<'PROBE'
TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"
"$SCHEDULER" --status >/dev/null 2>&1 || exit 2
printf '%s\n' "$PROJECT_ROOT" "$DB_PATH" "$LOG_DIR" "$HOME" "$TMPDIR"
exit 7
PROBE
BEFORE=$(checkout_state)
# Inherited variables must not defeat the isolation, not even a marker that
# names the checkout itself.
OUT=$(RAO_TEST_SANDBOX="$CHECKOUT" TMPDIR="$SANDBOXES/" DB_PATH="$CHECKOUT/data/scheduler.db" LOG_DIR="$CHECKOUT/logs" \
    bash "$CHECKOUT/tests/test_probe_paths.sh")
assert_eq "exit status of the test is passed through" "7" "$?"
assert_eq "project, DB, logs, HOME and TMPDIR are all in the sandbox" "5" "$(grep -c "^$SANDBOXES/rao-test\." <<< "$OUT")"
assert_eq "checkout .env, data/ and logs/ are unchanged" "$BEFORE" "$(checkout_state)"
assert_eq "checkout .env is not sourced" "no" "$([ -e "$TMPDIR/env_was_sourced" ] && echo yes || echo no)"
assert_eq "sandbox is removed" "0" "$(leftover_sandboxes)"

echo "=== 2. DB init failure stops the test ==="
write_probe probe_init <<'PROBE'
OUT=$(setup_test_db); echo "rc=$? path='$OUT'"
TEST_DB=$(setup_test_db) || exit 1
echo "REACHED $TEST_DB"
PROBE
echo "THIS IS NOT SQL;" > "$CHECKOUT/sql/init_db.sql"
OUT=$(TMPDIR="$SANDBOXES" bash "$CHECKOUT/tests/test_probe_init.sh" 2>/dev/null)
assert_eq "test exits non-zero" "1" "$?"
assert_eq "no path is printed and nothing runs afterwards" "rc=1 path=''" "$OUT"
cp "$PROJECT_ROOT/sql/init_db.sql" "$CHECKOUT/sql/init_db.sql"

echo "=== 3. Every caller stops when DB init fails ==="
UNGUARDED=$(grep -nE '=\$\(setup_test_db\)' "$PROJECT_ROOT"/tests/test_*.sh | grep -v 'test_harness_isolation.sh' | grep -vF '$(setup_test_db) || exit 1')
assert_eq "no unguarded setup_test_db call" "" "$UNGUARDED"

echo "=== 4. An aborted test leaves nothing behind and spares other runs ==="
write_probe probe_hang <<'PROBE'
setsid bash -c "trap '' TERM; sleep 300; :" &
echo "$!" > "$READY_FILE"
wait
PROBE
start_probe_hang() { # $1 = ready file; sets PROBE_PID
    READY_FILE="$1" TMPDIR="$SANDBOXES" bash "$CHECKOUT/tests/test_probe_hang.sh" &
    PROBE_PID=$!
    wait_for_file "$1" || echo "[Error] probe did not start" >&2
}
start_probe_hang "$TMPDIR/ready_other"; OTHER_PID=$PROBE_PID
start_probe_hang "$TMPDIR/ready_aborted"
kill -TERM "$PROBE_PID"
wait "$PROBE_PID"
assert_eq "aborted test exits 143" "143" "$?"
assert_eq "its detached child is gone" "no" "$(kill -0 "$(cat "$TMPDIR/ready_aborted")" 2>/dev/null && echo yes || echo no)"
assert_eq "the same test running elsewhere is untouched" "yes" "$(kill -0 "$(cat "$TMPDIR/ready_other")" 2>/dev/null && echo yes || echo no)"
kill -TERM "$OTHER_PID"
wait "$OTHER_PID"
assert_eq "no process is left" "0" "$(leftover_processes)"
assert_eq "no sandbox is left" "0" "$(leftover_sandboxes)"

echo "=== 5. Without iostat nothing is sourced or installed ==="
FAKE_BIN="$TMPDIR/fake_bin"
mkdir "$FAKE_BIN"
for tool in bash dirname basename; do ln -s "$(command -v "$tool")" "$FAKE_BIN/$tool"; done
for tool in apt-get dnf yum sudo; do
    printf '#!/bin/bash\necho "%s" >> "%s"\n' "$tool" "$TMPDIR/install_calls" > "$FAKE_BIN/$tool"
    chmod +x "$FAKE_BIN/$tool"
done
for name in monitor scheduler_logic input_validation; do
    OUT=$(PATH="$FAKE_BIN" TMPDIR="$SANDBOXES" bash "$CHECKOUT/tests/test_$name.sh" 2>&1)
    assert_eq "test_$name.sh refuses to run" "1" "$?"
    assert_eq "test_$name.sh says why" "1" "$(grep -c 'iostat not found; refusing to run' <<< "$OUT")"
done
assert_eq "no installer or sudo call" "no" "$([ -e "$TMPDIR/install_calls" ] && echo yes || echo no)"

echo "=== 6. pin_resource_readings makes dispatch independent of host load ==="
# Simulated overload: this checkout's CPU reading is always over any limit.
echo 'get_cpu_usage() { echo 999; }' >> "$CHECKOUT/bin/monitor.sh"
probe_dispatch() { # $1 = line to run before the scheduler starts; sets OUT
    write_probe probe_dispatch <<PROBE
$1
TEST_DB=\$(setup_test_db) || exit 1
export DB_PATH="\$TEST_DB" START_TIME=00:00 END_TIME=23:59 CHECK_INTERVAL=1 RESOURCE_THRESHOLD=100
\$DB_QUERY "INSERT INTO services (container_name) VALUES ('svc');"
timeout 60s "\$SCHEDULER" > "\$TMPDIR/sched.log" 2>&1 &
for ((i = 0; i < 150; i++)); do
    grep -q "Resource limit exceeded: CPU 999%" "\$TMPDIR/sched.log" && echo held && break
    [ "\$(\$DB_QUERY 'SELECT count(*) FROM jobs;')" = 1 ] && echo dispatched && break
    sleep 0.2
done
PROBE
    OUT=$(TMPDIR="$SANDBOXES" bash "$CHECKOUT/tests/test_probe_dispatch.sh" 2>/dev/null)
}
probe_dispatch ""
assert_eq "overloaded, not pinned: dispatch is held" "held" "$OUT"
probe_dispatch "pin_resource_readings"
assert_eq "overloaded, pinned: dispatch happens" "dispatched" "$OUT"
assert_eq "pinning changed only the private copy" "0" "$(grep -c 'echo 0; }$' "$CHECKOUT/bin/monitor.sh")"

echo "=== 7. run_all.sh verdicts ==="
rm -f "$CHECKOUT"/tests/test_probe_*.sh
for file in "$CHECKOUT"/tests/test_*.sh; do
    [ "$(basename "$file")" = "test_helper.sh" ] || echo 'exit 0' > "$file"
done
chmod -x "$CHECKOUT/tests/test_monitor.sh"
run_all() { OUT=$(bash "$CHECKOUT/tests/run_all.sh" 2>&1); RC=$?; }

run_all
assert_eq "all passing: exit 0" "0" "$RC"
assert_eq "a file without the exec bit still runs" "2" "$(grep -c '^\[PASS\] test_monitor.sh exit=0' <<< "$OUT")"

echo 'exit 3' > "$CHECKOUT/tests/test_monitor.sh"
run_all
assert_eq "failing test: exit 1" "1" "$RC"
assert_eq "failing test is named with its status" "2" "$(grep -c '^\[FAIL\] test_monitor.sh exit=3' <<< "$OUT")"

rm "$CHECKOUT/tests/test_monitor.sh"
run_all
assert_eq "missing test: exit 1" "1" "$RC"
assert_eq "missing test is named" "2" "$(grep -c '^\[MISSING\] test_monitor.sh' <<< "$OUT")"

echo 'exit 0' > "$CHECKOUT/tests/test_monitor.sh"
echo 'exit 0' > "$CHECKOUT/tests/test_brand_new.sh"
run_all
assert_eq "unlisted test: exit 1" "1" "$RC"
assert_eq "unlisted test is named" "2" "$(grep -c '^\[UNLISTED\] test_brand_new.sh' <<< "$OUT")"

print_test_summary
