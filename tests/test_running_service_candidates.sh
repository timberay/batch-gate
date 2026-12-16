#!/bin/bash
# Verify that real manual work only blocks its own automatic dispatch.

# shellcheck source=tests/test_helper.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.sh"
pin_resource_readings

export CHECK_INTERVAL=1 RESOURCE_THRESHOLD=100 MAX_CONCURRENT_JOBS=3
export JOB_IDLE_TIMEOUT=0 JOB_TIMEOUT_SEC=120 KILL_GRACE_SEC=1
START_TIME=$(date -d '1 hour ago' +%H:%M) || exit 1
END_TIME=$(date -d '1 hour' +%H:%M) || exit 1
export START_TIME END_TIME

DB_PATH=$(setup_test_db) || exit 1
export DB_PATH
export CASE_DIR="$PROJECT_ROOT/data/running-service-candidates"
mkdir -p "$CASE_DIR" || exit 1
export JOB_EXECUTABLE="$CASE_DIR/work.sh"
cat > "$JOB_EXECUTABLE" <<'WORK'
#!/bin/bash
printf '%s\n' "$1" >> "$CASE_DIR/calls"
until [ -f "$CASE_DIR/$1.release" ]; do sleep 0.1; done
exit "${TEST_MANUAL_RESULT:-0}"
WORK
chmod +x "$JOB_EXECUTABLE" || exit 1

await() {
    local description="$1" deadline=$((SECONDS + 25))
    shift
    until "$@"; do
        if [ "$SECONDS" -ge "$deadline" ]; then
            echo "[Fail] $description timed out" >&2
            for output in "$CASE_DIR"/*.log; do
                [ -f "$output" ] && tail -12 "$output" >&2
            done
            exit 1
        fi
        sleep 0.1
    done
}

query_eq() {
    local actual
    actual=$("$DB_QUERY" "$2") || return 1
    [ "$actual" = "$1" ]
}

blocked_at_least() {
    local count
    count=$(grep -Fc -- "$BLOCKED_LOG" "$CASE_DIR/scheduler.log")
    [ "$count" -ge "$1" ]
}

"$DB_QUERY" "INSERT INTO services (id, container_name, priority) VALUES
    (1, 'svc-first', 30), (2, 'svc-second', 20), (3, 'svc-third', 10);" || exit 1

TEST_MANUAL_RESULT=7 "$SCHEDULER" --service svc-first > "$CASE_DIR/manual.log" 2>&1 &
manual_pid=$!
await 'highest-priority manual job called its executable' test -s "$CASE_DIR/calls"
assert_eq 'highest-priority job is a real, running manual job' '1' \
    "$("$DB_QUERY" "SELECT COUNT(*) FROM jobs WHERE service_id=1 AND status='RUNNING' AND run_id IS NULL AND pid=$manual_pid;")"

"$SCHEDULER" > "$CASE_DIR/scheduler.log" 2>&1 &
scheduler_pid=$!
await 'the two lower-priority automatic jobs are running' query_eq 2 \
    "SELECT COUNT(DISTINCT service_id) FROM jobs WHERE service_id IN (2,3) AND status='RUNNING' AND run_id IS NOT NULL;"
await 'the second service called its executable' grep -Fxq svc-second "$CASE_DIR/calls"
await 'the third service called its executable' grep -Fxq svc-third "$CASE_DIR/calls"
assert_eq 'the manual job and both automatic jobs fill all three slots' '3|3' \
    "$("$DB_QUERY" "SELECT COUNT(*), SUM(status='RUNNING') FROM jobs;")"
assert_eq 'automatic jobs still start in priority order' '2,3' \
    "$("$DB_QUERY" "SELECT group_concat(service_id) FROM (SELECT service_id FROM jobs WHERE run_id IS NOT NULL ORDER BY id);")"
assert_eq 'each executable was called once' $'svc-first\nsvc-second\nsvc-third' \
    "$(sort "$CASE_DIR/calls")"

run_id=$("$DB_QUERY" "SELECT id FROM runs WHERE status='RUNNING';") || exit 1
if ! [[ "$run_id" =~ ^[0-9]+$ ]]; then
    echo "[Fail] Expected one active run, got '$run_id'" >&2
    exit 1
fi
BLOCKED_LOG="Run #$run_id waiting: all pending services have running jobs."

: > "$CASE_DIR/svc-second.release"
: > "$CASE_DIR/svc-third.release"
await 'both lower-priority jobs finished in the current run' query_eq 2 \
    "SELECT COUNT(*) FROM jobs WHERE service_id IN (2,3) AND status='COMPLETED' AND run_id=$run_id;"
blocked_checks=$(grep -Fc -- "$BLOCKED_LOG" "$CASE_DIR/scheduler.log")
await 'the run waited repeatedly with every pending service blocked' blocked_at_least "$((blocked_checks + 2))"
assert_eq 'only the manual job remains running' '1|1' \
    "$("$DB_QUERY" "SELECT COUNT(*), MIN(service_id) FROM jobs WHERE status='RUNNING';")"
assert_eq 'the blocked work keeps the same run open' "$run_id|RUNNING|1" \
    "$("$DB_QUERY" "SELECT id,status,ended_at IS NULL FROM runs;")"

: > "$CASE_DIR/svc-first.release"
await 'the manual owner finished' test ! -d "/proc/$manual_pid"
wait "$manual_pid"
assert_eq 'the manual command reports its failure' 7 "$?"
await 'the scheduler retried the unblocked service in the original run' query_eq 1 \
    "SELECT COUNT(*) FROM jobs WHERE service_id=1 AND run_id=$run_id AND status='COMPLETED';"
assert_eq 'the failed manual attempt remains separate from the run' '1' \
    "$("$DB_QUERY" "SELECT COUNT(*) FROM jobs WHERE service_id=1 AND run_id IS NULL AND status='FAILED';")"
assert_eq 'only the previously blocked service was retried' $'svc-first\nsvc-first\nsvc-second\nsvc-third' \
    "$(sort "$CASE_DIR/calls")"
await 'the original run completed after the last service finished' query_eq "$run_id|COMPLETED|3" \
    'SELECT id,status,completed_count FROM runs;'

kill -TERM "$scheduler_pid" || exit 1
await 'scheduler shut down' test ! -d "/proc/$scheduler_pid"
wait "$scheduler_pid"
assert_eq 'scheduler shutdown exits successfully' 0 "$?"
print_test_summary
