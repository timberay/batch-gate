#!/bin/bash
# Exercise real workload output and daily log cleanup in the private test copy.
# shellcheck source=tests/test_helper.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.sh"

DB_PATH=$(setup_test_db) || exit 1
export DB_PATH JOB_EXECUTABLE="$TMPDIR/workload" JOB_TIMEOUT_SEC=1 CHECK_INTERVAL=1 LOG_RETENTION_DAYS=2

job_log_root_for() {
    local normalized_path digest
    normalized_path=$(realpath -m -- "$1") || return 1
    digest=$(printf '%s' "$normalized_path" | sha256sum) || return 1
    printf '%s/jobs/%s\n' "$LOG_DIR" "${digest%% *}"
}

job_log_root=$(job_log_root_for "$DB_PATH") || exit 1
cat > "$JOB_EXECUTABLE" <<'JOB'
#!/bin/bash
if [ -n "${TEST_WORKLOAD_MARKER:-}" ]; then
    : > "$TEST_WORKLOAD_MARKER"
fi
printf 'stdout %s\n' "$1"
printf 'stderr %s\n' "$1" >&2
case "$1" in
    *-fail) exit 7 ;;
    *-timeout) exec sleep 10 ;;
esac
JOB
chmod u+x "$JOB_EXECUTABLE" || exit 1
"$DB_QUERY" "INSERT INTO services (container_name, is_active) VALUES
    ('manual-ok',1), ('manual-fail',1), ('auto-fail',0), ('auto-timeout',0);" || exit 1

assert_output_file() {
    local service="$1" status="$2" result_pattern="${3:-}" job_id path
    job_id=$("$DB_QUERY" "SELECT j.id FROM jobs j JOIN services s ON s.id=j.service_id
        WHERE s.container_name='$service' AND j.status='$status' ORDER BY j.id LIMIT 1;") || exit 1
    path="$job_log_root/$service/job_$job_id.log"
    assert_eq "$service: stdout in its job file" 0 "$(grep -Fxq "stdout $service" "$path" 2>/dev/null; echo $?)"
    assert_eq "$service: stderr in the same job file" 0 "$(grep -Fxq "stderr $service" "$path" 2>/dev/null; echo $?)"
    if [ -n "$result_pattern" ]; then
        assert_eq "$service: scheduler result identifies the job file and exit status" 0 \
            "$(grep -Fh -- "$path" "$LOG_DIR"/scheduler/scheduler_*.log | grep -Eiq "$result_pattern"; echo $?)"
    fi
}

assert_ok() {
    local description="$1" status
    shift
    "$@"
    status=$?
    assert_eq "$description" 0 "$status"
}

"$SCHEDULER" --service manual-ok > "$TMPDIR/manual-ok.out" 2>&1
assert_eq 'manual success exits 0' 0 "$?"
assert_output_file manual-ok COMPLETED
"$SCHEDULER" --service manual-fail > "$TMPDIR/manual-fail.out" 2>&1
assert_eq 'manual failure returns the workload exit code' 7 "$?"
assert_output_file manual-fail FAILED 'exit( code|=| ) ?7([^0-9]|$)'

# Two databases can share LOG_DIR and run the same service with the same job ID.
other_db="$PROJECT_ROOT/data/second database.db"
sqlite3 -bail "$other_db" < "$PROJECT_ROOT/sql/init_db.sql" || exit 1
DB_PATH="$other_db" "$DB_QUERY" "INSERT INTO services(container_name) VALUES ('manual-ok');" || exit 1
DB_PATH='data/../data/second database.db' "$SCHEDULER" --service manual-ok > "$TMPDIR/other-db.out" 2>&1
assert_eq 'same service and job ID succeed even with a shared log directory' 0 "$?"
other_log_root=$(job_log_root_for "$other_db") || exit 1
other_job_log="$other_log_root/manual-ok/job_1.log"
assert_ok 'the other database writes under its canonical path hash' grep -Fxq 'stdout manual-ok' "$other_job_log"
touch -d '4 days ago' -- "$other_job_log" || exit 1

# A collision must preserve the existing file and prevent workload execution.
next_id=$("$DB_QUERY" "SELECT seq+1 FROM sqlite_sequence WHERE name='jobs';") || exit 1
collision="$job_log_root/manual-ok/job_$next_id.log"
mkdir -p -- "${collision%/*}" || exit 1
printf 'original job log\n' > "$collision" || exit 1
TEST_WORKLOAD_MARKER="$TMPDIR/collision-marker" \
    "$SCHEDULER" --service manual-ok > "$TMPDIR/collision.out" 2>&1
assert_eq 'log collision exits 1' 1 "$?"
assert_eq 'log collision preserves the existing file' 'original job log' "$(cat "$collision")"
assert_eq 'log collision is recorded as a failed job' FAILED "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=$next_id;")"
assert_eq 'log collision error includes the attempted path' 0 \
    "$(grep -Fh -- "$collision" "$LOG_DIR"/scheduler/scheduler_*.log | grep -Eiq 'cannot|failed|refus|exist'; echo $?)"
assert_ok 'colliding job does not run the workload' test ! -e "$TMPDIR/collision-marker"

# Keep fixture IDs beyond the jobs started by this test.
job_dir="$job_log_root/manual-ok"
mkdir -p -- "$job_dir/nested" || exit 1
touch -d '4 days ago' -- "$job_dir/job_9001.log" "$job_dir/job_9002.log" \
    "$job_dir/app.log" "$job_dir/nested/job_9001.log" "$TMPDIR/link-target" || exit 1
touch -d '1 day ago' -- "$job_dir/job_9003.log" || exit 1
ln -s -- "$TMPDIR/link-target" "$job_dir/job_9004.log" || exit 1
touch -h -d '4 days ago' -- "$job_dir/job_9004.log" || exit 1
exec {held_fd}< "$job_dir/job_9002.log" || exit 1
flock -x "$held_fd" || exit 1

"$DB_QUERY" "UPDATE services SET is_active=(container_name LIKE 'auto-%');" || exit 1
# Pick a time zone with a current local hour well inside the scheduling window.
printf -v TZ 'UTC%+d' "$((10#$(date -u +%H) - 12))"
export TZ START_TIME=08:00 END_TIME=17:00
pin_resource_readings
(
    exec {held_fd}<&-
    exec "$SCHEDULER"
) > "$TMPDIR/automatic.out" 2>&1 &
scheduler_pid=$!

deadline=$((SECONDS + 30))
until [ "$("$DB_QUERY" "SELECT COUNT(DISTINCT s.id) FROM jobs j JOIN services s ON s.id=j.service_id
    JOIN runs r ON r.id=j.run_id AND r.status='COMPLETED'
    WHERE (s.container_name='auto-fail' AND j.status='FAILED') OR (s.container_name='auto-timeout' AND j.status='TIMEOUT');")" = 2 ]; do
    if [ "$SECONDS" -ge "$deadline" ] || ! kill -0 "$scheduler_pid" 2>/dev/null; then
        echo '[Fail] Scheduler did not finish both automatic jobs.' >&2
        cat "$TMPDIR/automatic.out" >&2
        exit 1
    fi
    sleep 0.1
done
kill -TERM "$scheduler_pid" || exit 1
wait "$scheduler_pid" || exit 1
exec {held_fd}<&-

assert_output_file auto-fail FAILED 'exit( code|=| ) ?7([^0-9]|$)'
assert_output_file auto-timeout TIMEOUT 'exit( code|=| ) ?124([^0-9]|$)|timed out|time limit'
assert_ok 'old job log is removed' test ! -e "$job_dir/job_9001.log"
assert_ok 'cleanup preserves the old log from a different database' test -f "$other_job_log"
for kept in job_9002.log job_9003.log app.log nested/job_9001.log; do
    assert_ok "$kept is kept" test -f "$job_dir/$kept"
done
assert_ok 'job log link is kept' test -L "$job_dir/job_9004.log"
assert_ok 'job log link target is kept' test -f "$TMPDIR/link-target"

# Fail removal of one eligible file while all other cleanup operations work.
real_rm=$(type -P rm) || exit 1
failed_removal="$job_dir/job_9005.log"
touch -d '4 days ago' -- "$failed_removal" || exit 1
mkdir -p -- "$TMPDIR/failing-bin" || exit 1
cat > "$TMPDIR/failing-bin/rm" <<'REMOVE'
#!/bin/bash
for arg in "$@"; do
    if [ "$arg" = "$TEST_REMOVE_PATH" ]; then
        printf 'test job log cleanup: simulated deletion failure\n' >&2
        exit 1
    fi
done
exec "$TEST_REAL_RM" "$@"
REMOVE
chmod u+x "$TMPDIR/failing-bin/rm" || exit 1
START_TIME=00:00 END_TIME=00:00 TEST_REMOVE_PATH="$failed_removal" TEST_REAL_RM="$real_rm" \
    PATH="$TMPDIR/failing-bin:$PATH" "$SCHEDULER" > "$TMPDIR/deletion-failure.out" 2>&1 &
scheduler_pid=$!
deadline=$((SECONDS + 15))
until grep -Fq 'Outside working hours' "$TMPDIR/deletion-failure.out"; do
    if [ "$SECONDS" -ge "$deadline" ] || ! kill -0 "$scheduler_pid" 2>/dev/null; then
        echo '[Fail] Scheduler did not finish the cleanup pass.' >&2
        cat "$TMPDIR/deletion-failure.out" >&2
        exit 1
    fi
    sleep 0.1
done
kill -TERM "$scheduler_pid" || exit 1
wait "$scheduler_pid" || exit 1
assert_ok 'scheduler log explains the unsuccessful job log cleanup' \
    grep -Fq 'test job log cleanup: simulated deletion failure' "$LOG_DIR"/scheduler/scheduler_*.log
assert_ok 'cleanup failure preserves the original log' test -f "$failed_removal"

print_test_summary
