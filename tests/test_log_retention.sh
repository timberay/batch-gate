#!/bin/bash
# Exercise daily log cleanup through the scheduler in the shared test sandbox.

# shellcheck source=tests/test_helper.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.sh"

DB_PATH=$(setup_test_db) || exit 1
export DB_PATH
export START_TIME=00:00 END_TIME=00:00 CHECK_INTERVAL=1
export LOG_RETENTION_DAYS=2 RUN_RETENTION_MIN=0 RUN_RETENTION_DAYS=1

run_scheduler_pass() {
    local output="$1" deadline=$((SECONDS + 15)) scheduler_pid
    shift
    "$@" "$SCHEDULER" > "$output" 2>&1 &
    scheduler_pid=$!
    # This message is written after both retention steps and the heartbeat.
    until grep -Fq 'Outside working hours' "$output"; do
        if [ "$SECONDS" -ge "$deadline" ] || ! kill -0 "$scheduler_pid" 2>/dev/null; then
            echo '[Fail] Scheduler did not finish its first pass.' >&2
            cat "$output" >&2
            exit 1
        fi
        sleep 0.1
    done
    kill -TERM "$scheduler_pid" || exit 1
    wait "$scheduler_pid" || exit 1
}

old_log="$LOG_DIR/scheduler_20000101.log"
target="$TMPDIR/link-target"
link="$LOG_DIR/scheduler_20000103.log"
mkdir -p "$LOG_DIR/subdir" "$LOG_DIR/scheduler_20000104.log" || exit 1
touch -d '4 days ago' -- "$old_log" "$target" "$LOG_DIR/subdir/scheduler_20000101.log" \
    "$LOG_DIR/app.log" "$LOG_DIR/scheduler_2000010.log" "$LOG_DIR/scheduler_200001010.log" \
    "$LOG_DIR/scheduler_2000010x.log" "$LOG_DIR/scheduler_20000104.log" || exit 1
touch -d '1 day ago' -- "$LOG_DIR/scheduler_20000102.log" || exit 1
ln -s -- "$target" "$link" && touch -h -d '4 days ago' -- "$link" || exit 1

run_scheduler_pass "$TMPDIR/cleanup.out"
assert_exit_code 'test ! -e "$old_log"' 'old top-level scheduler log was deleted' 0
for relative in app.log scheduler_2000010.log scheduler_200001010.log scheduler_2000010x.log \
    scheduler_20000102.log subdir/scheduler_20000101.log; do
    assert_exit_code 'test -f "$LOG_DIR/$relative"' "$relative was kept" 0
done
assert_exit_code 'test -d "$LOG_DIR/scheduler_20000104.log"' 'directory named like a scheduler log was kept' 0
assert_exit_code 'test -L "$link" && test -f "$target"' 'old symbolic link and its target were kept' 0

# Fail the actual deletion call. The path-trust checks also use find and must pass through.
REAL_FIND=$(type -P find) || exit 1
export REAL_FIND
mkdir -p "$TMPDIR/failing-bin" || exit 1
cat > "$TMPDIR/failing-bin/find" <<'FIND'
#!/bin/bash
for arg in "$@"; do
    if [ "$arg" = -delete ]; then
        echo 'test log cleanup: simulated deletion failure' >&2
        exit 1
    fi
done
exec "$REAL_FIND" "$@"
FIND
chmod +x "$TMPDIR/failing-bin/find" || exit 1

touch -d '4 days ago' -- "$old_log" || exit 1
"$DB_QUERY" "DELETE FROM heartbeat;
    INSERT INTO runs (started_at, status) VALUES (datetime('now','localtime','-4 days'), 'COMPLETED');" || exit 1
run_scheduler_pass "$TMPDIR/failure.out" env PATH="$TMPDIR/failing-bin:$PATH"

error="[Error] Failed to clean up scheduler logs in '$LOG_DIR': test log cleanup: simulated deletion failure"
grep -Fq -- "$error" "$LOG_DIR"/scheduler_*.log
assert_eq 'the scheduler log recorded the cleanup failure and its cause' 0 "$?"
assert_exit_code 'test -f "$old_log"' 'the failed deletion left the old file in place' 0
assert_eq 'run retention continued after the failure' 0 "$("$DB_QUERY" 'SELECT COUNT(*) FROM runs;')"
assert_eq 'heartbeat was written after the failure' 1 "$("$DB_QUERY" 'SELECT COUNT(*) FROM heartbeat;')"

print_test_summary
