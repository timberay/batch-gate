#!/bin/bash

# Check the per-service cap against a real scheduler and executable in the
# test sandbox. Two POSIX time zones 24 hours apart exercise the next daily
# window immediately, including the scheduler's and SQLite's local clocks.
set -u
# shellcheck source=tests/test_helper.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/test_helper.sh"
pin_resource_readings

TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"
export TZ=UTC12
export START_TIME END_TIME
START_TIME=$(date -d '1 hour ago' +%H:%M)
END_TIME=$(date -d '1 hour' +%H:%M)
export CHECK_INTERVAL=1 RESOURCE_THRESHOLD=100 RUN_RETENTION_DAYS=0 RUN_RETENTION_MIN=0
export MANUAL_JOB_RETENTION_DAYS=0
export KILL_GRACE_SEC=1

SCHED_PID=""
SCHED_LOG="$TMPDIR/attempt-limit.log"

stop_scheduler() {
    if [ -n "$SCHED_PID" ]; then
        kill -TERM "$SCHED_PID" 2>/dev/null
        wait "$SCHED_PID" 2>/dev/null
        SCHED_PID=""
    fi
}
trap stop_scheduler EXIT

start_scheduler() {
    timeout 60s "$SCHEDULER" >"$SCHED_LOG" 2>&1 &
    SCHED_PID=$!
}

wait_for_db() {
    local query="$1" expected="$2" actual="" deadline=$((SECONDS + 45))
    while [ "$SECONDS" -lt "$deadline" ] && kill -0 "$SCHED_PID" 2>/dev/null; do
        actual=$("$DB_QUERY" "$query")
        [ "$actual" = "$expected" ] && return 0
        sleep 0.2
    done
    printf '[Fail] Expected %s, got %s for %s\n' "$expected" "$actual" "$query"
    tail -35 "$SCHED_LOG"
    return 1
}

"$DB_QUERY" "INSERT INTO services(container_name) VALUES ('manual-good');" || exit 1
assert_eq 'New services default to unlimited attempts' 0 \
    "$("$DB_QUERY" 'SELECT max_attempts_per_window FROM services;')"

# Reproduce the service table immediately before the feature's migration.
"$DB_QUERY" "DROP TABLE services;
CREATE TABLE services(id INTEGER PRIMARY KEY AUTOINCREMENT, container_name TEXT UNIQUE NOT NULL,
                      priority INTEGER DEFAULT 0, is_active INTEGER DEFAULT 1);
INSERT INTO services(container_name, priority) VALUES ('manual-good', 15);" || exit 1
"$SCHEDULER" --status >"$TMPDIR/legacy-status.log" 2>&1
assert_eq 'Status works on the pre-migration database' 0 "$?"
assert_eq 'Status leaves the old schema untouched' 0 \
    "$("$DB_QUERY" "SELECT COUNT(*) FROM pragma_table_info('services') WHERE name='max_attempts_per_window';")"
"$SCHEDULER" --service manual-good >"$TMPDIR/legacy-manual.log" 2>&1
assert_eq 'Manual run works on the pre-migration database' 0 "$?"
"$PROJECT_ROOT/bin/migrate_db.sh" >"$TMPDIR/migration.log" || exit 1
assert_eq 'Migration preserves the service and defaults its limit to zero' 'manual-good|15|0' \
    "$("$DB_QUERY" 'SELECT container_name, priority, max_attempts_per_window FROM services;')"
"$DB_QUERY" 'UPDATE services SET max_attempts_per_window=-1;' >/dev/null 2>&1
assert_eq 'Negative attempt limits are rejected' 1 "$?"

"$DB_QUERY" "UPDATE services SET max_attempts_per_window=1 WHERE container_name='manual-good';
INSERT INTO services(container_name, priority, max_attempts_per_window) VALUES
    ('fails-three', 20, 3), ('fails-once', 10, 1);" || exit 1
export JOB_EXECUTABLE="$PROJECT_ROOT/workload.sh"
cat >"$JOB_EXECUTABLE" <<'JOB'
#!/bin/bash
if [ "$1" = manual-good ]; then
    exit 0
fi
exit 7
JOB
chmod +x "$JOB_EXECUTABLE"

"$SCHEDULER" --service fails-three >"$TMPDIR/manual-fail.log" 2>&1
assert_eq 'Explicit manual failure returns the workload exit code' 7 "$?"

start_scheduler
attempts_by_service="SELECT group_concat(container_name || '=' || attempts, ',') FROM (
    SELECT s.container_name, COUNT(j.id) AS attempts FROM services s
    LEFT JOIN jobs j ON j.service_id=s.id AND j.run_id IS NOT NULL AND j.status='FAILED'
    GROUP BY s.id ORDER BY s.container_name);"
first_window='fails-once=1,fails-three=2,manual-good=0'
wait_for_db "$attempts_by_service" "$first_window" || exit 1
wait_for_db "SELECT COUNT(*) FROM runs WHERE status='RUNNING';" 0 || exit 1
sleep 2
assert_eq 'The automatic cap includes the manual failure' "$first_window" "$("$DB_QUERY" "$attempts_by_service")"
assert_eq 'Exhausted services do not open empty cycles' 2 "$("$DB_QUERY" 'SELECT COUNT(*) FROM runs;')"

status=$("$SCHEDULER" --status) || exit 1
status_limited=$(awk '/fails-(three|once)/ && /Attempt limit reached/ { ++count } END { print count+0 }' <<<"$status")
assert_eq 'Status explains why both failed services are waiting' 2 "$status_limited"
status_progress=$(awk '/^Window progress:/ { print $3 }' <<<"$status")
assert_eq 'Only the manual success contributes to window progress' '1/3' "$status_progress"
stop_scheduler

manual_refusal="$TMPDIR/manual-limited.log"
"$SCHEDULER" --service fails-three >"$manual_refusal" 2>&1
assert_eq 'Manual run also refuses to exceed the combined cap' 1 "$?"
grep -q 'Attempt limit reached' "$manual_refusal"
assert_eq 'Manual refusal reports the attempt limit' 0 "$?"
assert_eq 'Refusal creates no extra manual job' 1 "$("$DB_QUERY" "SELECT COUNT(*) FROM jobs j
    JOIN services s ON j.service_id=s.id WHERE s.container_name='fails-three' AND j.run_id IS NULL;")"

"$DB_QUERY" 'DELETE FROM heartbeat;' || exit 1
start_scheduler
wait_for_db 'SELECT COUNT(*) FROM heartbeat;' 1 || exit 1
sleep 2
assert_eq 'Restart with zero days and zero retained cycles preserves the cap' "$first_window" \
    "$("$DB_QUERY" "$attempts_by_service")"
assert_eq 'Restart preserves both manual attempts' 2 \
    "$("$DB_QUERY" 'SELECT COUNT(*) FROM jobs WHERE run_id IS NULL;')"
assert_eq 'Restart preserves the parent cycles' 2 "$("$DB_QUERY" 'SELECT COUNT(*) FROM runs;')"
stop_scheduler

# Keep the previous window's rows visible so eligibility is proved independently
# of history cleanup. The clock advances one local day with the same HH:MM.
export TZ=UTC-12 RUN_RETENTION_DAYS=90 MANUAL_JOB_RETENTION_DAYS=90
start_scheduler
second_window='fails-once=2,fails-three=5,manual-good=0'
wait_for_db "$attempts_by_service" "$second_window" || exit 1
assert_eq 'The next window replenishes both independent limits' "$second_window" \
    "$("$DB_QUERY" "$attempts_by_service")"
stop_scheduler

# Invert the window to put the same wall-clock time outside the window.
env START_TIME="$END_TIME" END_TIME="$START_TIME" "$SCHEDULER" --service fails-three >"$TMPDIR/manual-outside.log" 2>&1
assert_eq 'Explicit manual work remains allowed outside the window' 7 "$?"

print_test_summary
