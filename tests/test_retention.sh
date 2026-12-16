#!/bin/bash
# tests/test_retention.sh — old runs/jobs are cleaned per MAX(N runs, X days)
# policy; in-flight RUNNING run is never touched.
source "$(dirname "$0")/test_helper.sh"

echo "=== Test: retention deletes old runs but preserves recent + RUNNING ==="

TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"

source "$SCHEDULER" --no-run

# Tight retention for fast test: keep at least 2 runs OR 1 day; manual=1 day.
export RUN_RETENTION_MIN=2
export RUN_RETENTION_DAYS=1
export MANUAL_JOB_RETENTION_DAYS=1

# Plant 5 runs: 3 ancient (10 days old, ABORTED), 1 recent (12h old, COMPLETED), 1 RUNNING.
for i in 1 2 3; do
    $DB_QUERY "INSERT INTO runs(started_at, ended_at, status, triggered_by, total_services) \
               VALUES (datetime('now','localtime','-10 days'), datetime('now','localtime','-10 days'), 'ABORTED', 'auto', 0);"
done
$DB_QUERY "INSERT INTO runs(started_at, ended_at, status, triggered_by, total_services, completed_count) \
           VALUES (datetime('now','localtime','-12 hours'), datetime('now','localtime','-11 hours'), 'COMPLETED', 'auto', 0, 0);"
$DB_QUERY "INSERT INTO runs(started_at, status, triggered_by, total_services) \
           VALUES (datetime('now','localtime'), 'RUNNING', 'auto', 0);"

# Plant a 5-day-old manual job (should be deleted) and a 1-hour-old one (kept)
$DB_QUERY "INSERT INTO services(container_name) VALUES ('svc-a');"
$DB_QUERY "INSERT INTO jobs(service_id, run_id, status, start_time, end_time) VALUES
    (1, NULL, 'COMPLETED', datetime('now','localtime','-5 days'), datetime('now','localtime','-5 days')),
    (1, NULL, 'COMPLETED', datetime('now','localtime','-1 hour'), datetime('now','localtime','-30 minutes'));"

# Run cleanup
runs_retention_cleanup

# RUNNING must always be preserved
RUNNING_KEPT=$($DB_QUERY "SELECT COUNT(*) FROM runs WHERE status='RUNNING';")
assert_eq "RUNNING run untouched" "1" "$RUNNING_KEPT"

# At least 2 finished runs preserved by RUN_RETENTION_MIN
FINISHED_KEPT=$($DB_QUERY "SELECT COUNT(*) FROM runs WHERE status != 'RUNNING';")
[ "$FINISHED_KEPT" -ge 2 ] && PASS=$((PASS+1)) && echo "[Pass] at least 2 finished runs preserved (got $FINISHED_KEPT)" \
                            || { FAIL=$((FAIL+1)); echo "[Fail] expected >=2 finished, got $FINISHED_KEPT"; }

# Total >= 3 (2 finished + 1 RUNNING)
TOTAL_KEPT=$($DB_QUERY "SELECT COUNT(*) FROM runs;")
[ "$TOTAL_KEPT" -ge 3 ] && PASS=$((PASS+1)) && echo "[Pass] retention keeps RUNNING + recent finished (got $TOTAL_KEPT)" \
                        || { FAIL=$((FAIL+1)); echo "[Fail] expected >=3 runs kept, got $TOTAL_KEPT"; }

# 10-day-old runs that are NOT in the most-recent-2-finished window MUST be deleted.
# With N=2 and 4 finished runs (3 ancient + 1 recent), top-2 by id contains the
# recent COMPLETED + 1 ancient ABORTED. The other 2 ancient ABORTEDs must go.
ANCIENT_KEPT=$($DB_QUERY "SELECT COUNT(*) FROM runs WHERE started_at < datetime('now','localtime','-5 days');")
assert_eq "ancient runs outside top-N cleaned" "1" "$ANCIENT_KEPT"

# Manual: 5-day-old job should be deleted, 1-hour-old job preserved
MANUAL_OLD=$($DB_QUERY "SELECT COUNT(*) FROM jobs WHERE run_id IS NULL AND start_time < datetime('now','localtime','-3 days');")
MANUAL_NEW=$($DB_QUERY "SELECT COUNT(*) FROM jobs WHERE run_id IS NULL AND start_time > datetime('now','localtime','-2 hours');")
assert_eq "old manual job deleted" "0" "$MANUAL_OLD"
assert_eq "recent manual job kept" "1" "$MANUAL_NEW"

# Idempotency: a second sweep should not delete anything more
runs_retention_cleanup
TOTAL_KEPT_AFTER=$($DB_QUERY "SELECT COUNT(*) FROM runs;")
assert_eq "second sweep is idempotent" "$TOTAL_KEPT" "$TOTAL_KEPT_AFTER"

cleanup_test_db "$TEST_DB"

echo "=== Test: zero retention keeps successes until the working window closes ==="

# Use the morning half of an overnight window, with the same local clock
# for date and SQLite. The scheduler and its logs stay inside the sandbox.
printf -v TZ 'UTC%+d' "$((10#$(date -u +%H) - 2))"
export TZ START_TIME=18:00 END_TIME=06:00 CHECK_INTERVAL=1 MAX_CONCURRENT_JOBS=1
export RESOURCE_THRESHOLD=100 IOWAIT_THRESHOLD=100 SWAP_THRESHOLD=100 INODE_THRESHOLD=100
export JOB_TIMEOUT_SEC=30 JOB_IDLE_TIMEOUT=0 KILL_GRACE_SEC=1
export MANUAL_JOB_RETENTION_DAYS=0 RUN_RETENTION_DAYS=0 RUN_RETENTION_MIN=0
pin_resource_readings

TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"
SCHED_LOG="$TMPDIR/retention-window.log"
SCHED_PID=""
export JOB_EXECUTABLE="$TMPDIR/retention-workload.sh"
DISPATCH_LOG="$TMPDIR/retention-dispatch.log"
RELEASE_FILE="$TMPDIR/retention-release"
cat >"$JOB_EXECUTABLE" <<'WORKLOAD'
#!/bin/bash
printf '%s\n' "$1" >> "$TMPDIR/retention-dispatch.log" || exit 1
while [ ! -f "$TMPDIR/retention-release" ]; do
    sleep 0.1
done
WORKLOAD
chmod u+x "$JOB_EXECUTABLE" || exit 1

stop_scheduler() {
    if [ -n "$SCHED_PID" ]; then
        kill -TERM "$SCHED_PID" 2>/dev/null
        wait "$SCHED_PID"
        local result=$?
        SCHED_PID=""
        return "$result"
    fi
}

trap 'stop_scheduler; cleanup_test_db "$TEST_DB"' EXIT

start_scheduler() {
    timeout --preserve-status --kill-after=5s 45s "$SCHEDULER" >"$SCHED_LOG" 2>&1 &
    SCHED_PID=$!
}

wait_for_log() {
    local log_file="$1" pattern="$2" deadline=$((SECONDS + 25))
    while [ "$SECONDS" -lt "$deadline" ] && kill -0 "$SCHED_PID" 2>/dev/null; do
        [ -f "$log_file" ] && grep -qE "$pattern" "$log_file" && return 0
        sleep 0.1
    done
    tail -30 "$SCHED_LOG"
    return 1
}

# If cleanup loses either success, that service outranks the untried one.
"$DB_QUERY" "INSERT INTO services (container_name, priority, is_active, max_attempts_per_window)
VALUES ('manual-success', 20, 1, 0), ('auto-success', 10, 1, 0), ('untried', 0, 1, 0);
INSERT INTO runs (started_at, ended_at, status, triggered_by, total_services, completed_count)
VALUES (datetime('now','localtime','-1 minute'), datetime('now','localtime','-30 seconds'), 'COMPLETED', 'auto', 1, 1);
INSERT INTO jobs (service_id, run_id, status, start_time, end_time) VALUES
    (1, NULL, 'COMPLETED', datetime('now','localtime','-1 minute'), datetime('now','localtime','-30 seconds')),
    (2, 1,    'COMPLETED', datetime('now','localtime','-1 minute'), datetime('now','localtime','-30 seconds'));" || exit 1

start_scheduler
wait_for_log "$DISPATCH_LOG" '.' || exit 1
assert_eq "only the untried service starts after the first cleanup" untried "$(cat "$DISPATCH_LOG")"

STATUS_OUTPUT=$("$SCHEDULER" --status)
assert_eq "status succeeds after in-window cleanup" 0 "$?"
assert_eq "status shows 2/3 succeeded while the untried job is running" 1 \
    "$(grep -c '^Window progress: 2/3 succeeded ' <<< "$STATUS_OUTPUT")"
assert_eq "original manual success is kept" 1 \
    "$("$DB_QUERY" "SELECT COUNT(*) FROM jobs WHERE id=1 AND service_id=1 AND run_id IS NULL AND status='COMPLETED';")"
assert_eq "original automatic success is kept" 1 \
    "$("$DB_QUERY" "SELECT COUNT(*) FROM jobs WHERE id=2 AND service_id=2 AND run_id=1 AND status='COMPLETED';")"
assert_eq "original completed automatic cycle is kept" 1 \
    "$("$DB_QUERY" "SELECT COUNT(*) FROM runs WHERE id=1 AND triggered_by='auto' AND status='COMPLETED';")"

touch "$RELEASE_FILE" || exit 1
wait_for_log "$SCHED_LOG" 'All active services completed for this window session .*Waiting for next window'
assert_eq "scheduler waits for the next window after completion" 0 "$?"
assert_eq "the only new job is the successful automatic job for the untried service" 'untried|COMPLETED|auto' \
    "$("$DB_QUERY" "SELECT s.container_name, j.status, r.triggered_by FROM jobs j
        JOIN services s ON s.id=j.service_id LEFT JOIN runs r ON r.id=j.run_id
        WHERE j.id>2 ORDER BY j.id;")"
assert_eq "the executable ran only once, for the untried service" untried "$(cat "$DISPATCH_LOG")"
stop_scheduler
assert_eq "in-window scheduler stops cleanly" 0 "$?"

# Keep the same database and clock, but make the current time inactive.
export START_TIME=06:00 END_TIME=18:00
start_scheduler
wait_for_log "$SCHED_LOG" 'Outside working hours'
assert_eq "restarted scheduler checks outside the working window" 0 "$?"
assert_eq "zero retention now deletes both original completed jobs" 0 \
    "$("$DB_QUERY" 'SELECT COUNT(*) FROM jobs WHERE id IN (1, 2);')"
assert_eq "zero retention now deletes the completed automatic cycle" 0 \
    "$("$DB_QUERY" 'SELECT COUNT(*) FROM runs WHERE id=1;')"
stop_scheduler
assert_eq "out-of-window scheduler stops cleanly" 0 "$?"

print_test_summary
