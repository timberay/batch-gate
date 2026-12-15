#!/bin/bash
# tests/test_dispatch_speed.sh
# How soon the main loop starts the next job when CHECK_INTERVAL is long (60s).
#
# Two schedulers run side by side, each with its own database:
#   fill  - cap 3: one slot held by a recovered job, four services waiting.
#           (a) a free slot is filled long before CHECK_INTERVAL
#           (b) a slot freed while the cap holds dispatch back is refilled soon
#           (d) the number of running jobs never exceeds the cap
#   retry - one service that always fails, and a recovered job that ends
#           after the run has closed.
#           (c) the failed service is not retried before CHECK_INTERVAL
#
# The recovered jobs belong to a parent that never reaps them, so they stay
# behind as zombies, for which `kill -0` still succeeds.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/test_helper.sh"
pin_resource_readings

pass() { echo "[Pass] $1"; PASS=$((PASS+1)); }
fail() { echo "[Fail] $1"; FAIL=$((FAIL+1)); }

# A job ends when the test releases it. A service named fail-* fails at once.
export TEST_JOB="$TMPDIR/job.sh"
cat > "$TEST_JOB" <<'JOB'
case "$1" in fail-*) exit 1 ;; esac
until [ -e "$TMPDIR/release-$1" ]; do sleep 0.5; done
JOB
sed -i 's|bash -c "sleep 2" < /dev/null|bash "$TEST_JOB" "$CONTAINER_NAME" < /dev/null|' "$SCHEDULER"
grep -qF 'bash "$TEST_JOB"' "$SCHEDULER" || { echo "[Fail] placeholder substitution had no effect"; exit 1; }

export START_TIME="00:00" END_TIME="23:59" CHECK_INTERVAL=60 MAX_CONCURRENT_JOBS=3
export RESOURCE_THRESHOLD=100 IOWAIT_THRESHOLD=100 SWAP_THRESHOLD=100 INODE_THRESHOLD=100
export KILL_GRACE_SEC=0 JOB_IDLE_TIMEOUT=0

SOON=30  # Well below CHECK_INTERVAL, with room for a slow host.
FILL_DB="$PROJECT_ROOT/data/fill.db"
RETRY_DB="$PROJECT_ROOT/data/retry.db"
MAX_RUNNING=0

sql() { DB_PATH="$1" "$DB_QUERY" "$2"; }
log_has() { grep -qF "$2" "$TMPDIR/$1.log"; }
jobs_of() { sql "$1" "SELECT COUNT(*) FROM jobs j JOIN services s ON s.id=j.service_id WHERE s.container_name='$2';"; }
started() { [ "$(jobs_of "$1" "$2")" -gt 0 ]; }

# wait_until SECONDS COMMAND...: poll until COMMAND succeeds, watching the cap.
wait_until() {
    local deadline=$((SECONDS + $1)) running
    shift
    until "$@"; do
        running=$(sql "$FILL_DB" "SELECT COUNT(*) FROM jobs WHERE status='RUNNING';")
        [ "${running:-0}" -gt "$MAX_RUNNING" ] && MAX_RUNNING=$running
        [ "$SECONDS" -ge "$deadline" ] && return 1
        sleep 0.2
    done
}

# expect_start_soon DESCRIPTION SERVICE: SERVICE starts within SOON seconds.
# The wait goes past CHECK_INTERVAL, so that a failure shows the real delay.
expect_start_soon() {
    local since=$SECONDS delay
    wait_until 80 started "$FILL_DB" "$2"
    delay=$((SECONDS - since))
    if [ "$delay" -le "$SOON" ] && started "$FILL_DB" "$2"; then
        pass "$1 (${delay}s)"
    else
        fail "$1 (${delay}s, limit ${SOON}s)"
    fi
}

# start_scheduler NAME DB SERVICE...: the first SERVICE is a recovered job.
start_scheduler() {
    local name="$1" db="$2" held="$3" priority=9 pid service
    shift 3
    sqlite3 -bail "$db" < "$PROJECT_ROOT/sql/init_db.sql" >/dev/null || exit 1
    bash -c 'bash "$TEST_JOB" "$1" & echo $! > "$TMPDIR/$1.pid"; exec sleep 600' _ "$held" &
    until [ -s "$TMPDIR/$held.pid" ]; do sleep 0.1; done
    pid=$(cat "$TMPDIR/$held.pid")
    sql "$db" "INSERT INTO services (container_name, is_active) VALUES ('$held', 0);
               INSERT INTO jobs (service_id, status, pid, pid_starttime, start_time)
               VALUES (last_insert_rowid(), 'RUNNING', $pid, $(awk '{print $22}' "/proc/$pid/stat"), datetime('now','localtime'));"
    for service in "$@"; do
        sql "$db" "INSERT INTO services (container_name, priority) VALUES ('$service', $priority);"
        priority=$((priority - 1))
    done
    DB_PATH="$db" "$SCHEDULER" > "$TMPDIR/$name.log" 2>&1 &
}

start_scheduler fill "$FILL_DB" fill-held svc-1 svc-2 svc-3 svc-4
FILL_PID=$!
start_scheduler retry "$RETRY_DB" retry-held fail-1
RETRY_PID=$!

wait_until 30 started "$FILL_DB" svc-1 || fail "the first job never started"
expect_start_soon "(a) the second free slot is filled soon" svc-2

# This recovered job ends while the scheduler waits after closing the run.
wait_until 30 log_has retry "Run #1 closed COMPLETED" || fail "the run with the failed service never closed"
touch "$TMPDIR/release-retry-held"
RETRY_RELEASED=$SECONDS

wait_until 80 log_has fill "Concurrency cap reached: 3/3" || fail "the cap was never reached"
touch "$TMPDIR/release-fill-held"
expect_start_soon "(b) a slot freed by a zombie is refilled soon" svc-3
touch "$TMPDIR/release-svc-1"
expect_start_soon "(b) a slot freed by the scheduler's own child is refilled soon" svc-4
assert_eq "(d) the running jobs reach the cap and never exceed it" 3 "$MAX_RUNNING"

while [ $((SECONDS - RETRY_RELEASED)) -lt "$CHECK_INTERVAL" ]; do sleep 1; done
assert_eq "(c) the failed service is not retried before CHECK_INTERVAL" "1|0" "$(sql "$RETRY_DB" "
    SELECT COUNT(DISTINCT r.id),
           COUNT(CASE WHEN j.run_id > r.id AND julianday(j.start_time) < julianday(r.ended_at, '+$CHECK_INTERVAL seconds') THEN 1 END)
    FROM runs r, jobs j WHERE r.id=1 AND r.status='COMPLETED';")"

kill -TERM "$FILL_PID" "$RETRY_PID"
wait "$FILL_PID" "$RETRY_PID"
[ "$FAIL" -eq 0 ] || tail -n 40 "$TMPDIR/fill.log" "$TMPDIR/retry.log"
print_test_summary
