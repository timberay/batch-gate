#!/bin/bash
# Run real manual jobs and schedulers in the common isolated test project.

# shellcheck source=tests/test_helper.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.sh"
pin_resource_readings
source "$PROJECT_ROOT/bin/monitor.sh" || exit 1

export CHECK_INTERVAL=1 RESOURCE_THRESHOLD=100 MAX_CONCURRENT_JOBS=3
export JOB_IDLE_TIMEOUT=0 JOB_TIMEOUT_SEC=60 KILL_GRACE_SEC=1
export MANUAL_JOB_RETENTION_DAYS=1
OPEN_START=$(date -d '1 hour ago' +%H:%M)
OPEN_END=$(date -d '1 hour' +%H:%M)
CASE_ROOT="$PROJECT_ROOT/data/manual-recovery"
mkdir -p "$CASE_ROOT/bin" || exit 1

# Record real command invocations. A manual failure can be followed by a
# successful automatic retry because only the owner gets TEST_JOB_RESULT.
export JOB_EXECUTABLE="$CASE_ROOT/work.sh"
cat > "$JOB_EXECUTABLE" <<'WORK'
#!/bin/bash
printf '%s\n' "$1" >> "$CASE_DIR/calls"
until [ -f "$CASE_DIR/work.release" ]; do sleep 0.05; done
exit "${TEST_JOB_RESULT:-0}"
WORK
chmod +x "$JOB_EXECUTABLE" || exit 1

# Pause at real query boundaries in this sandbox. The captured result is
# returned verbatim after release. Every pause has a deadline of its own.
mv "$DB_QUERY" "$PROJECT_ROOT/bin/db_query_real.sh" || exit 1
cat > "$DB_QUERY" <<'QUERY'
#!/bin/bash
real_query="${BASH_SOURCE[0]%/*}/db_query_real.sh"

pause_at() {
    local stage="$1" end=$((SECONDS + 20))
    : > "$CASE_DIR/$stage.ready"
    until [ -f "$CASE_DIR/$stage.release" ]; do
        if [ "$SECONDS" -ge "$end" ]; then
            echo "Test barrier '$stage' timed out" >&2
            exit 1
        fi
        sleep 0.05
    done
}

case "${TEST_QUERY_BARRIER:-}" in
    candidate)
        if [[ "$1" == *"ORDER BY s.priority DESC"* && ! -f "$CASE_DIR/candidate.ready" ]]; then
            selected=$("$real_query" "$@") || exit $?
            if [[ "$selected" == *'|svc-test' ]]; then
                pause_at candidate
            fi
            printf '%s\n' "$selected"
            exit 0
        elif [[ -f "$CASE_DIR/candidate.release" && "$1" == *'INSERT INTO jobs (service_id, run_id, status, start_time)'* ]]; then
            inserted=$("$real_query" "$@") || exit $?
            printf '%s\n' "$inserted" > "$CASE_DIR/candidate.insert-result"
            printf '%s\n' "$inserted"
            exit 0
        fi
        ;;
    recovery)
        if [[ "$1" == *"FROM jobs j JOIN services s ON j.service_id=s.id"* && ! -f "$CASE_DIR/recovery.ready" ]]; then
            snapshot=$("$real_query" "$@") || exit $?
            pause_at recovery
            printf '%s\n' "$snapshot"
            exit 0
        fi
        ;;
    result)
        if [[ "$1" == *'UPDATE jobs'*'end_time'* ]]; then
            pause_at result
        fi
        ;;
esac
exec "$real_query" "$@"
QUERY
chmod +x "$DB_QUERY" || exit 1

# Isolate a transient /proc/stat read failure to one real, live process.
export TEST_REAL_CAT
TEST_REAL_CAT=$(command -v cat) || exit 1
cat > "$CASE_ROOT/bin/cat" <<'CAT'
#!/bin/bash
if [[ -n "$TEST_UNREADABLE_PID" && "$1" == "/proc/$TEST_UNREADABLE_PID/stat" && -e "$CASE_DIR/stat.unreadable" ]]; then
    exit 1
fi
exec "$TEST_REAL_CAT" "$@"
CAT
chmod +x "$CASE_ROOT/bin/cat" || exit 1

await() {
    local description="$1" deadline=$((SECONDS + 15))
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

sql() {
    "$DB_QUERY" "$1"
}

query_eq() {
    local result
    result=$(sql "$2") || return 1
    [ "$result" = "$1" ]
}

log_count_at_least() {
    local count
    count=$(grep -Fc -- "$2" "$3")
    [ "$count" -ge "$1" ]
}

call_count() {
    local count=0
    if [ -f "$CASE_DIR/calls" ]; then
        count=$(wc -l < "$CASE_DIR/calls")
    fi
    echo "$count"
}

lock_free() {
    flock -n -x "$DB_PATH.svc.svc-test.lock" -c true
}

start_case() {
    export CASE_DIR="$CASE_ROOT/$1"
    mkdir -p "$CASE_DIR" || exit 1
    DB_PATH=$(setup_test_db) || exit 1
    export DB_PATH
    sql "
        INSERT INTO services (id, container_name, is_active) VALUES (1,'svc-test',1), (2,'svc-idle',0);
        CREATE TABLE observed (job_id INTEGER, status TEXT, process_state TEXT);
        CREATE TRIGGER observe_job_update AFTER UPDATE OF status, process_state, end_time, duration, message ON jobs
        BEGIN
            INSERT INTO observed VALUES (new.id, new.status, new.process_state);
        END;
    " || exit 1
}

start_scheduler() {
    local start="$1" end="$2" output="$3"
    shift 3
    env START_TIME="$start" END_TIME="$end" "$@" "$SCHEDULER" > "$output" 2>&1 &
    SCHED_PID=$!
}

stop_scheduler() {
    kill -TERM "$SCHED_PID" || exit 1
    await 'scheduler exited' test ! -d "/proc/$SCHED_PID"
    wait "$SCHED_PID"
    assert_eq 'scheduler shutdown exits successfully' 0 "$?"
}

start_manual() {
    local result="$1"
    shift
    env TEST_JOB_RESULT="$result" "$@" "$SCHEDULER" --service svc-test > "$CASE_DIR/manual.log" 2>&1 &
    OWNER_PID=$!
    await 'manual command invoked' test -s "$CASE_DIR/calls"
    JOB_ID=$(sql 'SELECT id FROM jobs WHERE service_id=1;') || exit 1
    if ! [[ "$JOB_ID" =~ ^[0-9]+$ ]]; then
        echo "[Fail] expected exactly one manual job, got '$JOB_ID'" >&2
        exit 1
    fi
}

finish_manual() {
    await 'manual owner exited' test ! -d "/proc/$OWNER_PID"
    wait "$OWNER_PID"
    assert_eq 'manual command returns the actual exit code' "$1" "$?"
}

assert_result() {
    assert_eq "$1 preserves status, end time, duration and reason" "$2|EXITED|1|1|$3" \
        "$(sql "SELECT status,process_state,end_time>=start_time,typeof(duration)='integer' AND duration>=0,coalesce(message,'') FROM jobs WHERE id=$JOB_ID;")"
    assert_eq "$1 writes the original row exactly once" "$2|EXITED" \
        "$(sql "SELECT status,process_state FROM observed WHERE job_id=$JOB_ID ORDER BY rowid;")"
}

assert_rejected() {
    local service="$1" reason="$2"
    shift 2
    timeout 5s env "$@" "$SCHEDULER" --service "$service" > "$CASE_DIR/refusal.log" 2>&1
    assert_eq "manual $service refusal exit code" 1 "$?"
    assert_eq "manual $service refusal reason is $reason" 0 \
        "$(grep -Fq -- "$reason" "$CASE_DIR/refusal.log"; echo "$?")"
}

for code in 0 7; do
    start_case "restart-$code"
    start_scheduler 00:00 00:00 "$CASE_DIR/first.log"
    await 'initial scheduler is outside its window' grep -Fq 'Outside working hours' "$CASE_DIR/first.log"

    start_manual "$code" TEST_QUERY_BARRIER=result
    starttime=$(get_pid_starttime "$OWNER_PID")
    assert_eq 'manual row records the owner identity outside any cycle' "RUNNING|MANUAL_RUNNING|$OWNER_PID|$starttime|1" \
        "$(sql "SELECT status,process_state,pid,pid_starttime,run_id IS NULL FROM jobs WHERE id=$JOB_ID;")"
    assert_eq 'manual owner holds the service lock' 1 "$(lock_free; echo "$?")"
    stop_scheduler

    start_scheduler "$OPEN_START" "$OPEN_END" "$CASE_DIR/restart.log"
    await 'restarted scheduler excluded the running manual service and waited' \
        grep -Fq 'waiting: all pending services have running jobs.' "$CASE_DIR/restart.log"
    assert_rejected svc-test 'Service already running'
    assert_rejected svc-idle 'Concurrency cap reached' MAX_CONCURRENT_JOBS=1
    assert_eq 'exactly one row and one real invocation before release' '1|1' \
        "$(sql 'SELECT COUNT(*) FROM jobs;')|$(call_count)"
    assert_eq 'restart never updates the live manual row' 0 \
        "$(sql "SELECT COUNT(*) FROM observed WHERE job_id=$JOB_ID;")"

    : > "$CASE_DIR/work.release"
    await 'owner reached its result update' test -f "$CASE_DIR/result.ready"
    blocked_checks=$(grep -Fc 'waiting: all pending services have running jobs.' "$CASE_DIR/restart.log")
    await 'scheduler waited twice more while the manual result was pending' \
        log_count_at_least "$((blocked_checks + 2))" 'waiting: all pending services have running jobs.' "$CASE_DIR/restart.log"
    assert_eq 'owner retains the service lock while recording the result' 1 "$(lock_free; echo "$?")"
    assert_eq 'recording delay leaves the history untouched' 0 \
        "$(sql "SELECT COUNT(*) FROM observed WHERE job_id=$JOB_ID;")"
    : > "$CASE_DIR/result.release"
    finish_manual "$code"

    if [ "$code" -eq 0 ]; then
        await 'scheduler observed the completed window' \
            grep -Fq 'All active services completed for this window' "$CASE_DIR/restart.log"
        assert_eq 'successful manual run suppresses automatic dispatch' '1|1' \
            "$(sql 'SELECT COUNT(*) FROM jobs;')|$(call_count)"
        assert_result 'manual success' COMPLETED ''
    else
        await 'failure became eligible for a new automatic run' query_eq 1 \
            "SELECT COUNT(*) FROM jobs WHERE id!=$JOB_ID AND run_id IS NOT NULL AND status='COMPLETED';"
        assert_eq 'failure is followed by one legitimate retry' 2 "$(call_count)"
        assert_result 'manual failure' FAILED 'Exit code 7'
    fi
    stop_scheduler
    await 'service lock released after completion' lock_free
done

# Capture an automatic candidate before the manual success exists. Resume
# the same iteration once the result is committed and the lock is free.
start_case 'candidate-race'
start_scheduler "$OPEN_START" "$OPEN_END" "$CASE_DIR/candidate.log" TEST_QUERY_BARRIER=candidate
await 'automatic candidate selected' test -f "$CASE_DIR/candidate.ready"
start_manual 0
: > "$CASE_DIR/work.release"
finish_manual 0
await 'manual lock released before automatic admission' lock_free
: > "$CASE_DIR/candidate.release"
await 'automatic conditional insert executed' test -s "$CASE_DIR/candidate.insert-result"
assert_eq 'automatic conditional insert rejected the stale candidate' 0 \
    "$(<"$CASE_DIR/candidate.insert-result")"
await 'automatic attempt resolved the completed window' \
    grep -Fq 'All active services completed for this window' "$CASE_DIR/candidate.log"
assert_eq 'stale automatic candidate created neither a job nor an invocation' '1|1' \
    "$(sql 'SELECT COUNT(*) FROM jobs;')|$(call_count)"
assert_result 'competing manual success' COMPLETED ''
stop_scheduler

# Insert a real job after recovery's snapshot. Age it beyond both retention
# and stale limits, then stop the owner to verify that liveness is enough.
start_case 'late-row'
start_scheduler 00:00 00:00 "$CASE_DIR/recovery.log" TEST_QUERY_BARRIER=recovery
await 'startup captured its recovery snapshot' test -f "$CASE_DIR/recovery.ready"
start_manual 0
kill -STOP "$OWNER_PID" || exit 1
sql "UPDATE jobs SET start_time=datetime('now','localtime','-2 days') WHERE id=$JOB_ID;" || exit 1
: > "$CASE_DIR/recovery.release"
await 'recovery, retention and repeated stale checks finished' \
    log_count_at_least 2 'Outside working hours' "$CASE_DIR/recovery.log"
assert_eq 'late stopped owner still owns the old job' 'RUNNING|MANUAL_RUNNING' \
    "$(sql "SELECT status,process_state FROM jobs WHERE id=$JOB_ID;")"
assert_eq 'late row never became terminal or entered automatic tracking' 0 \
    "$(sql "SELECT COUNT(*) FROM observed WHERE job_id=$JOB_ID;")"
stop_scheduler
kill -CONT "$OWNER_PID" || exit 1
: > "$CASE_DIR/work.release"
finish_manual 0
assert_result 'late manual success' COMPLETED ''

# A killed owner leaves a working descendant with its own copy of the lock.
# Recovery must leave the result unknown across repeated stale checks.
start_case 'lost-owner'
start_manual 0
kill -KILL "$OWNER_PID" || exit 1
await 'manual owner was killed' test ! -d "/proc/$OWNER_PID"
wait "$OWNER_PID" 2>/dev/null
sql "UPDATE jobs SET start_time=datetime('now','localtime','-5 minutes') WHERE id=$JOB_ID;" || exit 1
start_scheduler "$OPEN_START" "$OPEN_END" "$CASE_DIR/lost-owner.log"
await 'automatic dispatch blocked by the surviving descendant twice' \
    log_count_at_least 2 'external svc-lock held for svc-test' "$CASE_DIR/lost-owner.log"
assert_rejected svc-test 'Service already running'
assert_eq 'inherited lock protects against both start paths after owner death' '1|1' \
    "$(sql 'SELECT COUNT(*) FROM jobs;')|$(call_count)"
assert_eq 'owner loss does not become a timeout or acquire an invented result' 'ORPHANED|MANUAL_UNKNOWN|1|1|1' \
    "$(sql "SELECT status,process_state,end_time IS NULL,duration IS NULL,message IS NULL FROM jobs WHERE id=$JOB_ID;")"
assert_eq 'owner loss was the only state change through repeated stale sweeps' 'ORPHANED|MANUAL_UNKNOWN' \
    "$(sql "SELECT status,process_state FROM observed WHERE job_id=$JOB_ID ORDER BY rowid;")"
stop_scheduler
: > "$CASE_DIR/work.release"
await 'service lock released after orphaned worker exited' lock_free
assert_eq 'late worker exit does not write a result' 'ORPHANED|MANUAL_UNKNOWN' \
    "$(sql "SELECT status,process_state FROM jobs WHERE id=$JOB_ID;")"

start_case 'identity'
sleep 45 &
sentinel=$!
starttime=$(get_pid_starttime "$sentinel")
[[ "$starttime" =~ ^[0-9]+$ ]] || exit 1
bash -c 'sleep 45 & echo "$!" > "$CASE_DIR/zombie.pid"; kill -STOP "$BASHPID"; wait' &
zombie_parent=$!
await 'zombie fixture started' test -s "$CASE_DIR/zombie.pid"
zombie=$(<"$CASE_DIR/zombie.pid")
zombie_start=$(get_pid_starttime "$zombie")
[[ "$zombie_start" =~ ^[0-9]+$ ]] || exit 1
await 'zombie parent stopped before reaping' grep -Eq '^State:[[:space:]]+T' "/proc/$zombie_parent/status"
kill -KILL "$zombie" || exit 1
await 'child is a real zombie' grep -Eq '^State:[[:space:]]+Z' "/proc/$zombie/status"
: > "$CASE_DIR/stat.unreadable"
sql "
    INSERT INTO services (id,container_name,is_active) VALUES (3,'svc-zombie',0);
    INSERT INTO jobs (id,service_id,status,process_state,pid,pid_starttime,start_time)
    VALUES (1,1,'RUNNING','MANUAL_RUNNING',$sentinel,$starttime,datetime('now','localtime','-5 minutes')),
           (2,2,'RUNNING','MANUAL_RUNNING',$sentinel,$((starttime + 1)),datetime('now','localtime','-5 minutes')),
           (3,3,'RUNNING','MANUAL_RUNNING',$zombie,$zombie_start,datetime('now','localtime')),
           (4,3,'ORPHANED','MANUAL_UNKNOWN',NULL,NULL,datetime('now','localtime','-2 days'));
" || exit 1
start_scheduler 00:00 00:00 "$CASE_DIR/identity.log" \
    PATH="$CASE_ROOT/bin:$PATH" TEST_UNREADABLE_PID="$sentinel"
await 'unknown identity survived startup and expiry checks' \
    log_count_at_least 2 'Outside working hours' "$CASE_DIR/identity.log"
assert_eq 'temporary lookup failure leaves both owners unresolved and protected' 0 \
    "$(sql 'SELECT COUNT(*) FROM observed WHERE job_id IN (1,2);')"
assert_eq 'startup recognizes a zombie with the recorded identity' 'ORPHANED|MANUAL_UNKNOWN' \
    "$(sql 'SELECT status,process_state FROM jobs WHERE id=3;')"
assert_eq 'retention still prunes old manual results marked unknown' 0 \
    "$(sql 'SELECT COUNT(*) FROM jobs WHERE id=4;')"
kill -CONT "$zombie_parent" || exit 1
await 'zombie has been reaped' test ! -d "/proc/$zombie"
wait "$zombie_parent" 2>/dev/null
rm -- "$CASE_DIR/stat.unreadable" || exit 1
await 'expiry recognized an identity mismatch without restarting' query_eq 'ORPHANED|MANUAL_UNKNOWN' \
    'SELECT status,process_state FROM jobs WHERE id=2;'
assert_eq 'the matching owner stays running' 'RUNNING|MANUAL_RUNNING' \
    "$(sql 'SELECT status,process_state FROM jobs WHERE id=1;')"
assert_eq 'the reused process number was not signalled' 0 "$(kill -0 "$sentinel"; echo "$?")"
kill -TERM "$sentinel" || exit 1
wait "$sentinel" 2>/dev/null
await 'expiry recognized that the matching owner disappeared' query_eq 'ORPHANED|MANUAL_UNKNOWN' \
    'SELECT status,process_state FROM jobs WHERE id=1;'
stop_scheduler

start_case 'timeout'
start_manual 0 JOB_TIMEOUT_SEC=2
finish_manual 124
assert_result 'manual timeout' TIMEOUT 'Max duration limit exceeded'
await 'service lock released after actual timeout' lock_free

# Simulate a row that ceased to be the owner's while its result was pending.
for replacement in status identity; do
    start_case "result-conflict-$replacement"
    start_manual 7 TEST_QUERY_BARRIER=result
    : > "$CASE_DIR/work.release"
    await 'manual result waited before its conditional update' test -f "$CASE_DIR/result.ready"
    if [ "$replacement" = status ]; then
        sql "UPDATE jobs SET status='FAILED', process_state='EXITED', message='prior result' WHERE id=$JOB_ID;" || exit 1
    else
        sql "UPDATE jobs SET pid_starttime=pid_starttime+1 WHERE id=$JOB_ID;" || exit 1
    fi
    row="SELECT * FROM jobs WHERE id=$JOB_ID;"
    before=$(sql "$row") || exit 1
    : > "$CASE_DIR/result.release"
    finish_manual 7
    assert_eq "changed $replacement is not overwritten" "$before" "$(sql "$row")"
    assert_eq "result conflict on $replacement is reported" 0 \
        "$(grep -Fq 'Failed to record result for manual job id=' "$CASE_DIR/manual.log"; echo "$?")"
    await 'service lock released after a result conflict' lock_free
done

print_test_summary
