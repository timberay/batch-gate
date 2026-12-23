#!/bin/bash
# tests/test_job_id_tracking.sh
# Tests for task 04: job termination, state, and log tracking by job_id (BG_JOB_IDS).
#
# Scenarios:
#   1. reap_bg_processes updates by job_id (job_id=1, EXITED 0/1/124, ZOMBIE 0/1/124,
#      STOPPED, idle timeout, process_state change, same-PID/manual/completed guards,
#      tracked_job_log_note integration for STOPPED and idle timeout, BG_LAST_CPU cleared)
#   2. drain_bg_jobs updates by job_id and handles invalid job_id values
#      (happy path, log note integration, manual/completed guards, missing/abc/0/MAX_ID+1
#      with a healthy service ordered second, and glob regression on BG_JOB_IDSs)
#   3. reap_bg_processes handles invalid job_id values
#      (missing/abc across state change, EXITED, STOPPED, idle timeout, and glob regression)
#   4. tracked_job_log_note queries by job_id (job_id=1, pid=NULL, empty outputs with exit 0)
#   5. Fork PID write failure logs a specific warning and completes despite pid=NULL
#   6. Restart recovery populates BG_JOB_IDS and drains by job_id even when DB pid is NULL
#   7. Stale auto-expire unsets tracking only when BG_JOB_IDS[$JCNAME] matches $JID
#      (a) old ORPHANED row expiring does not drop live JID_NEW
#      (b) --sequence mode unblocks svc-next after svc-stale JID_1 expires while alive

source "$(dirname "$0")/test_helper.sh"
pin_resource_readings

echo "=== Test: job termination/state/log tracking by job_id (BG_JOB_IDS) ==="

export KILL_GRACE_SEC=1
ORIG_PWD="$PWD"

TEST_DB=""
SCHED_PID=""
STALE_PID=""
SENTINEL_PID=""
LOG_FILE=""
GLOB_DIR=""
S7A_MARKER=""
S7A_EXEC=""
S7B_EXEC=""
OUT_FILE="$TMPDIR/test_job_id_tracking.out"

kill_pid_and_children() {
    local pid="$1"
    [ -n "$pid" ] || return 0
    if kill -0 "$pid" 2>/dev/null; then
        pkill -KILL -P "$pid" 2>/dev/null || true
        kill -KILL "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
}

stop_scheduler() {
    if [ -n "$SCHED_PID" ] && kill -0 "$SCHED_PID" 2>/dev/null; then
        kill -TERM "$SCHED_PID" 2>/dev/null || true
        local i
        for ((i = 0; i < 15; i++)); do
            kill -0 "$SCHED_PID" 2>/dev/null || break
            sleep 0.5
        done
        kill_pid_and_children "$SCHED_PID"
    fi
    SCHED_PID=""
}

cleanup() {
    stop_scheduler
    kill_pid_and_children "$STALE_PID"
    kill_pid_and_children "$SENTINEL_PID"
    cd "$ORIG_PWD" 2>/dev/null || true
    [ -n "$OUT_FILE" ] && rm -f -- "$OUT_FILE"
    [ -n "$LOG_FILE" ] && rm -f -- "$LOG_FILE"
    [ -n "$S7A_MARKER" ] && rm -f -- "$S7A_MARKER"
    [ -n "$S7A_EXEC" ] && rm -f -- "$S7A_EXEC"
    [ -n "$S7B_EXEC" ] && rm -f -- "$S7B_EXEC"
    [ -n "$GLOB_DIR" ] && rm -rf -- "$GLOB_DIR"
    [ -n "$TEST_DB" ] && cleanup_test_db "$TEST_DB"
}
trap cleanup EXIT

reset_db() {
    if [ -n "$TEST_DB" ]; then
        cleanup_test_db "$TEST_DB"
    fi
    TEST_DB=$(setup_test_db) || exit 1
    export DB_PATH="$TEST_DB"
}

reset_tracking_arrays() {
    unset BG_PIDS BG_JOB_IDS BG_PREV_STATE BG_LAST_CPU BG_IDLE_SINCE
    declare -gA BG_PIDS BG_JOB_IDS BG_PREV_STATE BG_LAST_CPU BG_IDLE_SINCE
}

assert_arrays_empty() {
    local label="$1"
    assert_eq "$label: BG_PIDS empty" "0" "${#BG_PIDS[@]}"
    assert_eq "$label: BG_JOB_IDS empty" "0" "${#BG_JOB_IDS[@]}"
    assert_eq "$label: BG_PREV_STATE empty" "0" "${#BG_PREV_STATE[@]}"
    assert_eq "$label: BG_LAST_CPU empty" "0" "${#BG_LAST_CPU[@]}"
    assert_eq "$label: BG_IDLE_SINCE empty" "0" "${#BG_IDLE_SINCE[@]}"
}

make_trusted_job_log() {
    local svc="$1" jid="$2" path
    path=$(job_log_path "$svc" "$jid") || return 1
    mkdir -p -- "$LOG_DIR/jobs" "$JOB_LOG_ROOT" "${path%/*}" || return 1
    chmod 700 -- "$LOG_DIR/jobs" "$JOB_LOG_ROOT" "${path%/*}" || return 1
    printf 'trusted output for %s job #%s\n' "$svc" "$jid" > "$path" || return 1
    chmod 600 -- "$path" || return 1
    printf '%s' "$path"
}

poll_db() {
    local query="$1" expected="$2" timeout_sec="$3" desc="$4"
    local deadline=$(( $(date +%s) + timeout_sec )) actual=""
    while [ "$(date +%s)" -lt "$deadline" ]; do
        actual=$("$DB_QUERY" "$query" 2>/dev/null || true)
        if [ "$actual" = "$expected" ]; then
            return 0
        fi
        sleep 0.5
    done
    echo "[poll_db timeout] $desc: expected '$expected', last actual '$actual'"
    return 1
}

wait_for_stopped() {
    local pid="$1" i state
    for ((i = 0; i < 50; i++)); do
        state=$(awk '/^State:/ {print $2}' "/proc/$pid/status" 2>/dev/null || true)
        [ "$state" = "T" ] && return 0
        sleep 0.1
    done
    return 1
}

insert_job() {
    local sql="$1"
    "$DB_QUERY" "$sql SELECT last_insert_rowid();"
}

# Prepare glob-regression working directory once for scenarios 2 and 3.
GLOB_DIR=$(mktemp -d "$TMPDIR/glob_cwd.XXXXXX") || exit 1
touch "$GLOB_DIR/"{BG_PIDS,BG_JOB_IDS,BG_PREV_STATE,BG_LAST_CPU,BG_IDLE_SINCE}s || exit 1

# Source scheduler helpers and extract reap_bg_processes() from the main block.
reset_db
# shellcheck source=bin/scheduler.sh
source "$SCHEDULER" --no-run
resolve_job_log_root || exit 1
ORIG_GET_PROCESS_STATE=$(declare -f get_process_state)

REAP_FN=$(awk '/^    reap_bg_processes\(\) \{$/{flag=1} flag{print} /^    \}$/ && flag{exit}' "$SCHEDULER")
eval "$REAP_FN"
if type reap_bg_processes >/dev/null 2>&1; then
    echo "[Pass] setup: extracted reap_bg_processes from scheduler.sh"
    PASS=$((PASS + 1))
else
    echo "[Fail] setup: failed to extract reap_bg_processes from scheduler.sh"
    FAIL=$((FAIL + 1))
    print_test_summary
    exit 1
fi

# ---------------------------------------------------------------------------
# Scenario 1: reap_bg_processes updates strictly by job_id
# ---------------------------------------------------------------------------
echo "--- Scenario 1: reap_bg_processes job_id-based updates ---"
reset_db
resolve_job_log_root || exit 1
export JOB_IDLE_TIMEOUT=0

"$DB_QUERY" "INSERT INTO services (container_name, is_active) VALUES
    ('svc-target', 1),
    ('svc-decoy', 0),
    ('svc-manual', 0),
    ('svc-done', 0);" || exit 1
S_TARGET=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='svc-target';")
S_DECOY=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='svc-decoy';")
S_MANUAL=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='svc-manual';")
S_DONE=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='svc-done';")
RID=$(run_open_if_none auto)

# Helper to run one EXITED or ZOMBIE case with same-PID decoy/manual/completed rows.
run_reap_exit_case() {
    local label="$1" mode="$2" exit_code="$3" expect_status="$4" expect_msg="$5"
    local expect_jid1="${6:-0}"
    local pid jid decoy_jid manual_jid done_jid status_msg decoy_st manual_st done_st

    ( exit "$exit_code" ) &
    pid=$!
    sleep 0.1

    jid=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
        VALUES ($S_TARGET, $RID, 'RUNNING', datetime('now','localtime'), $pid, 'RUNNING');")
    if [ "$expect_jid1" -eq 1 ]; then
        assert_eq "$label: target job_id is 1" "1" "$jid"
    fi
    decoy_jid=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
        VALUES ($S_DECOY, $RID, 'RUNNING', datetime('now','localtime'), $pid, 'RUNNING');")
    manual_jid=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
        VALUES ($S_MANUAL, NULL, 'RUNNING', datetime('now','localtime'), $pid, 'MANUAL_RUNNING');")
    done_jid=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state, message)
        VALUES ($S_DONE, $RID, 'COMPLETED', datetime('now','localtime'), $pid, 'EXITED', 'already-done');")

    reset_tracking_arrays
    BG_PIDS["svc-target"]=$pid
    BG_JOB_IDS["svc-target"]=$jid
    BG_PREV_STATE["svc-target"]="RUNNING"
    BG_LAST_CPU["svc-target"]="0"
    BG_IDLE_SINCE["svc-target"]=0

    if [ "$mode" = "ZOMBIE" ]; then
        get_process_state() { echo "ZOMBIE"; }
    fi
    reap_bg_processes > "$OUT_FILE" 2>&1
    if [ "$mode" = "ZOMBIE" ]; then
        eval "$ORIG_GET_PROCESS_STATE"
    fi

    status_msg=$("$DB_QUERY" "SELECT status || '|' || ifnull(message, '') FROM jobs WHERE id=$jid;")
    assert_eq "$label: target row updated" "$expect_status|$expect_msg" "$status_msg"

    decoy_st=$("$DB_QUERY" "SELECT status || '|' || process_state FROM jobs WHERE id=$decoy_jid;")
    assert_eq "$label: same-PID decoy RUNNING row untouched" "RUNNING|RUNNING" "$decoy_st"

    manual_st=$("$DB_QUERY" "SELECT status || '|' || process_state FROM jobs WHERE id=$manual_jid;")
    assert_eq "$label: same-PID MANUAL_RUNNING row untouched" "RUNNING|MANUAL_RUNNING" "$manual_st"

    done_st=$("$DB_QUERY" "SELECT status || '|' || ifnull(message, '') FROM jobs WHERE id=$done_jid;")
    assert_eq "$label: same-PID COMPLETED row untouched" "COMPLETED|already-done" "$done_st"

    assert_arrays_empty "$label"
}

run_reap_exit_case "1 EXITED(0, job_id=1)"   EXITED 0   COMPLETED "" 1
run_reap_exit_case "1 EXITED(1)"              EXITED 1   FAILED    "Exit code 1"
run_reap_exit_case "1 EXITED(124)"            EXITED 124 TIMEOUT   "Max duration limit exceeded"
run_reap_exit_case "1 ZOMBIE(0)"              ZOMBIE 0   COMPLETED ""
run_reap_exit_case "1 ZOMBIE(1)"              ZOMBIE 1   FAILED    "Zombie reaped - exit 1"
run_reap_exit_case "1 ZOMBIE(124)"            ZOMBIE 124 TIMEOUT   "Zombie reaped - timeout"

# 1: STOPPED branch with DB pid=NULL and trusted log note
sleep 60 &
PID=$!
kill -STOP "$PID" 2>/dev/null || true
wait_for_stopped "$PID" || echo "[Warn] 1 STOPPED: child did not reach state T"
JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
    VALUES ($S_TARGET, $RID, 'RUNNING', datetime('now','localtime'), NULL, 'RUNNING');")
DECOY_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
    VALUES ($S_DECOY, $RID, 'RUNNING', datetime('now','localtime'), $PID, 'RUNNING');")
LOG_PATH=$(make_trusted_job_log "svc-target" "$JID") || exit 1

reset_tracking_arrays
BG_PIDS["svc-target"]=$PID
BG_JOB_IDS["svc-target"]=$JID
BG_PREV_STATE["svc-target"]="RUNNING"
BG_LAST_CPU["svc-target"]="0"
BG_IDLE_SINCE["svc-target"]=0
reap_bg_processes > "$OUT_FILE" 2>&1

assert_eq "1 STOPPED: target updated despite pid=NULL" \
    "FAILED|Process was stopped (SIGSTOP), terminated" \
    "$("$DB_QUERY" "SELECT status || '|' || ifnull(message, '') FROM jobs WHERE id=$JID;")"
assert_eq "1 STOPPED: same-PID decoy untouched" "RUNNING" \
    "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=$DECOY_JID;")"
assert_eq "1 STOPPED: log includes Job log path" "1" \
    "$(grep -cF "Job log: $LOG_PATH" "$OUT_FILE")"
assert_arrays_empty "1 STOPPED"

# 1: Idle timeout branch with DB pid=NULL, trusted log note, and BG_LAST_CPU cleared
export JOB_IDLE_TIMEOUT=1
sleep 60 &
PID=$!
sleep 0.1
CUR_STATE=$(get_process_state "$PID")
CUR_CPU=$(get_tree_cpu_time "$PID")
JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
    VALUES ($S_TARGET, $RID, 'RUNNING', datetime('now','localtime'), NULL, '$CUR_STATE');")
DECOY_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
    VALUES ($S_DECOY, $RID, 'RUNNING', datetime('now','localtime'), $PID, '$CUR_STATE');")
LOG_PATH=$(make_trusted_job_log "svc-target" "$JID") || exit 1

reset_tracking_arrays
BG_PIDS["svc-target"]=$PID
BG_JOB_IDS["svc-target"]=$JID
BG_PREV_STATE["svc-target"]="$CUR_STATE"
BG_LAST_CPU["svc-target"]="$CUR_CPU"
BG_IDLE_SINCE["svc-target"]=$(( $(date +%s) - 5 ))
reap_bg_processes > "$OUT_FILE" 2>&1
export JOB_IDLE_TIMEOUT=0

IDLE_RES=$("$DB_QUERY" "SELECT status || '|' || ifnull(message LIKE 'Idle timeout after %s', 0) FROM jobs WHERE id=$JID;")
assert_eq "1 idle timeout: target marked TIMEOUT despite pid=NULL" "TIMEOUT|1" "$IDLE_RES"
assert_eq "1 idle timeout: same-PID decoy untouched" "RUNNING" \
    "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=$DECOY_JID;")"
assert_eq "1 idle timeout: log includes Job log path" "1" \
    "$(grep -cF "Job log: $LOG_PATH" "$OUT_FILE")"
assert_arrays_empty "1 idle timeout"

# 1: Non-terminal process_state transition updates only target job_id
sleep 60 &
PID=$!
sleep 0.1
JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
    VALUES ($S_TARGET, $RID, 'RUNNING', datetime('now','localtime'), $PID, 'RUNNING');")
DECOY_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
    VALUES ($S_DECOY, $RID, 'RUNNING', datetime('now','localtime'), $PID, 'RUNNING');")

reset_tracking_arrays
BG_PIDS["svc-target"]=$PID
BG_JOB_IDS["svc-target"]=$JID
BG_PREV_STATE["svc-target"]="RUNNING"
BG_LAST_CPU["svc-target"]=""
BG_IDLE_SINCE["svc-target"]=0
reap_bg_processes > "$OUT_FILE" 2>&1

assert_eq "1 state change: target process_state updated" "SLEEPING" \
    "$("$DB_QUERY" "SELECT process_state FROM jobs WHERE id=$JID;")"
assert_eq "1 state change: same-PID decoy process_state untouched" "RUNNING" \
    "$("$DB_QUERY" "SELECT process_state FROM jobs WHERE id=$DECOY_JID;")"
assert_eq "1 state change: BG_PREV_STATE updated" "SLEEPING" "${BG_PREV_STATE[svc-target]:-}"
kill_pid_and_children "$PID"

# 1: Direct MANUAL_RUNNING id and COMPLETED id protection in BG_JOB_IDS
( exit 1 ) &
PID=$!
sleep 0.1
MANUAL_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
    VALUES ($S_MANUAL, NULL, 'RUNNING', datetime('now','localtime'), 91001, 'MANUAL_RUNNING');")
reset_tracking_arrays
BG_PIDS["svc-manual"]=$PID
BG_JOB_IDS["svc-manual"]=$MANUAL_JID
BG_PREV_STATE["svc-manual"]="RUNNING"
reap_bg_processes > "$OUT_FILE" 2>&1
assert_eq "1 direct guard: MANUAL_RUNNING id untouched" "RUNNING|MANUAL_RUNNING" \
    "$("$DB_QUERY" "SELECT status || '|' || process_state FROM jobs WHERE id=$MANUAL_JID;")"
assert_arrays_empty "1 direct manual guard"

( exit 1 ) &
PID=$!
sleep 0.1
DONE_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state, message)
    VALUES ($S_DONE, $RID, 'COMPLETED', datetime('now','localtime'), 91002, 'EXITED', 'keep-done');")
reset_tracking_arrays
BG_PIDS["svc-done"]=$PID
BG_JOB_IDS["svc-done"]=$DONE_JID
BG_PREV_STATE["svc-done"]="RUNNING"
reap_bg_processes > "$OUT_FILE" 2>&1
assert_eq "1 direct guard: COMPLETED id untouched" "COMPLETED|keep-done" \
    "$("$DB_QUERY" "SELECT status || '|' || ifnull(message, '') FROM jobs WHERE id=$DONE_JID;")"
assert_arrays_empty "1 direct completed guard"

# ---------------------------------------------------------------------------
# Scenario 2: drain_bg_jobs job_id-based updates and invalid job_id handling
# ---------------------------------------------------------------------------
echo "--- Scenario 2: drain_bg_jobs job_id-based updates & invalid job_id ---"
reset_db
resolve_job_log_root || exit 1
"$DB_QUERY" "INSERT INTO services (container_name, is_active) VALUES
    ('svc-a', 1),
    ('svc-b', 1),
    ('svc-ok', 1),
    ('svc-decoy', 0),
    ('svc-manual', 0),
    ('svc-done', 0);" || exit 1
S_OK=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='svc-ok';")
S_DECOY=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='svc-decoy';")
S_MANUAL=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='svc-manual';")
S_DONE=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='svc-done';")
RID=$(run_open_if_none auto)

# 2: Normal drain with db pid=NULL, same-PID decoy/manual/completed rows, and log note
( trap '' SIGTERM SIGINT; sleep 60 ) &
PID=$!
JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
    VALUES ($S_OK, $RID, 'RUNNING', datetime('now','localtime'), NULL, 'RUNNING');")
DECOY_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
    VALUES ($S_DECOY, $RID, 'RUNNING', datetime('now','localtime'), $PID, 'RUNNING');")
MANUAL_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
    VALUES ($S_MANUAL, NULL, 'RUNNING', datetime('now','localtime'), $PID, 'MANUAL_RUNNING');")
DONE_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state, message)
    VALUES ($S_DONE, $RID, 'COMPLETED', datetime('now','localtime'), $PID, 'EXITED', 'keep-done');")
LOG_PATH=$(make_trusted_job_log "svc-ok" "$JID") || exit 1

reset_tracking_arrays
BG_PIDS["svc-ok"]=$PID
BG_JOB_IDS["svc-ok"]=$JID
BG_PREV_STATE["svc-ok"]="RUNNING"
BG_LAST_CPU["svc-ok"]="10"
BG_IDLE_SINCE["svc-ok"]=0

drain_bg_jobs ORPHANED "Window closed" > "$OUT_FILE" 2>&1
RC=$?
assert_eq "2 normal: exit 0" "0" "$RC"
assert_eq "2 normal: target updated despite pid=NULL" "ORPHANED|Window closed" \
    "$("$DB_QUERY" "SELECT status || '|' || ifnull(message, '') FROM jobs WHERE id=$JID;")"
assert_eq "2 normal: same-PID decoy untouched" "RUNNING" \
    "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=$DECOY_JID;")"
assert_eq "2 normal: same-PID MANUAL_RUNNING untouched" "RUNNING|MANUAL_RUNNING" \
    "$("$DB_QUERY" "SELECT status || '|' || process_state FROM jobs WHERE id=$MANUAL_JID;")"
assert_eq "2 normal: same-PID COMPLETED untouched" "COMPLETED|keep-done" \
    "$("$DB_QUERY" "SELECT status || '|' || ifnull(message, '') FROM jobs WHERE id=$DONE_JID;")"
assert_eq "2 normal: log includes Job log path" "1" \
    "$(grep -cF "Job log: $LOG_PATH" "$OUT_FILE")"
assert_arrays_empty "2 normal"

# 2: Direct MANUAL_RUNNING id and COMPLETED id protection
( trap '' SIGTERM SIGINT; sleep 60 ) &
PID=$!
MANUAL_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
    VALUES ($S_MANUAL, NULL, 'RUNNING', datetime('now','localtime'), 92001, 'MANUAL_RUNNING');")
reset_tracking_arrays
BG_PIDS["svc-manual"]=$PID
BG_JOB_IDS["svc-manual"]=$MANUAL_JID
BG_PREV_STATE["svc-manual"]="RUNNING"
drain_bg_jobs FAILED "Direct manual" > "$OUT_FILE" 2>&1
assert_eq "2 direct guard: MANUAL_RUNNING id untouched" "RUNNING|MANUAL_RUNNING" \
    "$("$DB_QUERY" "SELECT status || '|' || process_state FROM jobs WHERE id=$MANUAL_JID;")"
assert_arrays_empty "2 direct manual guard"

( trap '' SIGTERM SIGINT; sleep 60 ) &
PID=$!
DONE_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state, message)
    VALUES ($S_DONE, $RID, 'COMPLETED', datetime('now','localtime'), 92002, 'EXITED', 'keep-done');")
reset_tracking_arrays
BG_PIDS["svc-done"]=$PID
BG_JOB_IDS["svc-done"]=$DONE_JID
BG_PREV_STATE["svc-done"]="RUNNING"
drain_bg_jobs FAILED "Direct completed" > "$OUT_FILE" 2>&1
assert_eq "2 direct guard: COMPLETED id untouched" "COMPLETED|keep-done" \
    "$("$DB_QUERY" "SELECT status || '|' || ifnull(message, '') FROM jobs WHERE id=$DONE_JID;")"
assert_arrays_empty "2 direct completed guard"

# 2: Invalid job_id cases (bad key forced to be FIRST in ${!BG_PIDS[@]} iteration order)
for bad_case in missing abc 0 "$((MAX_ID + 1))"; do
    reset_tracking_arrays
    BG_PIDS["svc-a"]=1
    BG_PIDS["svc-b"]=1
    KEYS=("${!BG_PIDS[@]}")
    BAD_SVC="${KEYS[0]}"
    OK_SVC="${KEYS[1]}"
    BAD_SID=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='$BAD_SVC';")
    OK_SID=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='$OK_SVC';")

    ( trap '' SIGTERM SIGINT; sleep 60 ) &
    BAD_PID=$!
    ( trap '' SIGTERM SIGINT; sleep 60 ) &
    OK_PID=$!

    BAD_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
        VALUES ($BAD_SID, $RID, 'RUNNING', datetime('now','localtime'), $BAD_PID, 'RUNNING');")
    DECOY_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
        VALUES ($S_DECOY, $RID, 'RUNNING', datetime('now','localtime'), $BAD_PID, 'RUNNING');")
    OK_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
        VALUES ($OK_SID, $RID, 'RUNNING', datetime('now','localtime'), $OK_PID, 'RUNNING');")

    BG_PIDS["$BAD_SVC"]=$BAD_PID
    BG_PIDS["$OK_SVC"]=$OK_PID
    BG_PREV_STATE["$BAD_SVC"]="RUNNING"
    BG_PREV_STATE["$OK_SVC"]="RUNNING"
    BG_LAST_CPU["$BAD_SVC"]="5"
    BG_LAST_CPU["$OK_SVC"]="5"
    BG_IDLE_SINCE["$BAD_SVC"]=0
    BG_IDLE_SINCE["$OK_SVC"]=0
    if [ "$bad_case" != "missing" ]; then
        BG_JOB_IDS["$BAD_SVC"]="$bad_case"
    fi
    BG_JOB_IDS["$OK_SVC"]="$OK_JID"

    drain_bg_jobs ORPHANED "Bad id test" > "$OUT_FILE" 2>&1
    RC=$?

    assert_eq "2 invalid($bad_case): exit 0" "0" "$RC"
    assert_eq "2 invalid($bad_case): [Error] logged" "1" "$(grep -q '\[Error\]' "$OUT_FILE" && echo 1 || echo 0)"
    assert_eq "2 invalid($bad_case): bad row not updated" "RUNNING" \
        "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=$BAD_JID;")"
    assert_eq "2 invalid($bad_case): same-PID decoy untouched" "RUNNING" \
        "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=$DECOY_JID;")"
    assert_eq "2 invalid($bad_case): following valid service ($OK_SVC) updated" "ORPHANED|Bad id test" \
        "$("$DB_QUERY" "SELECT status || '|' || ifnull(message, '') FROM jobs WHERE id=$OK_JID;")"
    if kill -0 "$BAD_PID" 2>/dev/null; then
        FAIL=$((FAIL + 1)); echo "[Fail] 2 invalid($bad_case): bad child PID=$BAD_PID still alive"
        kill_pid_and_children "$BAD_PID"
    else
        PASS=$((PASS + 1)); echo "[Pass] 2 invalid($bad_case): bad child terminated"
    fi
    if kill -0 "$OK_PID" 2>/dev/null; then
        FAIL=$((FAIL + 1)); echo "[Fail] 2 invalid($bad_case): ok child PID=$OK_PID still alive"
        kill_pid_and_children "$OK_PID"
    else
        PASS=$((PASS + 1)); echo "[Pass] 2 invalid($bad_case): ok child terminated"
    fi
    assert_arrays_empty "2 invalid($bad_case)"
done

# 2: Glob regression with BG_JOB_IDSs in cwd and service name containing 's'
( trap '' SIGTERM SIGINT; sleep 60 ) &
PID=$!
reset_tracking_arrays
BG_PIDS["svc-ok"]=$PID
BG_JOB_IDS["svc-ok"]="abc"
BG_PREV_STATE["svc-ok"]="RUNNING"
BG_LAST_CPU["svc-ok"]="1"
BG_IDLE_SINCE["svc-ok"]=0
assert_eq "2 glob: BG_JOB_IDS count is 1 before drain" "1" "${#BG_JOB_IDS[@]}"
cd "$GLOB_DIR" || exit 1
drain_bg_jobs ORPHANED "Glob test" > "$OUT_FILE" 2>&1
cd "$ORIG_PWD" || exit 1
assert_arrays_empty "2 glob"

# ---------------------------------------------------------------------------
# Scenario 3: reap_bg_processes invalid job_id handling
# ---------------------------------------------------------------------------
echo "--- Scenario 3: reap_bg_processes invalid job_id ---"
reset_db
resolve_job_log_root || exit 1
export JOB_IDLE_TIMEOUT=0
"$DB_QUERY" "INSERT INTO services (container_name, is_active) VALUES ('svc-ok', 1), ('svc-decoy', 0);" || exit 1
S_OK=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='svc-ok';")
S_DECOY=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='svc-decoy';")
RID=$(run_open_if_none auto)

for bad_case in missing abc; do
    # (a) Non-terminal state transition
    sleep 60 &
    PID=$!
    sleep 0.1
    TARGET_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
        VALUES ($S_OK, $RID, 'RUNNING', datetime('now','localtime'), $PID, 'RUNNING');")
    DECOY_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
        VALUES ($S_DECOY, $RID, 'RUNNING', datetime('now','localtime'), $PID, 'RUNNING');")
    reset_tracking_arrays
    BG_PIDS["svc-ok"]=$PID
    BG_PREV_STATE["svc-ok"]="RUNNING"
    BG_LAST_CPU["svc-ok"]=""
    BG_IDLE_SINCE["svc-ok"]=0
    [ "$bad_case" != "missing" ] && BG_JOB_IDS["svc-ok"]="$bad_case"

    reap_bg_processes > "$OUT_FILE" 2>&1
    assert_eq "3a state($bad_case): [Error] logged" "1" "$(grep -q '\[Error\]' "$OUT_FILE" && echo 1 || echo 0)"
    assert_eq "3a state($bad_case): target process_state untouched" "RUNNING" \
        "$("$DB_QUERY" "SELECT process_state FROM jobs WHERE id=$TARGET_JID;")"
    assert_eq "3a state($bad_case): same-PID decoy process_state untouched" "RUNNING" \
        "$("$DB_QUERY" "SELECT process_state FROM jobs WHERE id=$DECOY_JID;")"
    assert_eq "3a state($bad_case): BG_PREV_STATE updated" "SLEEPING" "${BG_PREV_STATE[svc-ok]:-}"
    assert_eq "3a state($bad_case): tracking preserved" "1" "${#BG_PIDS[@]}"
    if kill -0 "$PID" 2>/dev/null; then
        PASS=$((PASS + 1)); echo "[Pass] 3a state($bad_case): child still alive"
    else
        FAIL=$((FAIL + 1)); echo "[Fail] 3a state($bad_case): child was killed unexpectedly"
    fi
    kill_pid_and_children "$PID"

    # (b1) EXITED
    ( exit 0 ) &
    PID=$!
    sleep 0.1
    TARGET_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
        VALUES ($S_OK, $RID, 'RUNNING', datetime('now','localtime'), $PID, 'RUNNING');")
    DECOY_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
        VALUES ($S_DECOY, $RID, 'RUNNING', datetime('now','localtime'), $PID, 'RUNNING');")
    reset_tracking_arrays
    BG_PIDS["svc-ok"]=$PID
    BG_PREV_STATE["svc-ok"]="RUNNING"
    BG_LAST_CPU["svc-ok"]="0"
    BG_IDLE_SINCE["svc-ok"]=0
    [ "$bad_case" != "missing" ] && BG_JOB_IDS["svc-ok"]="$bad_case"

    reap_bg_processes > "$OUT_FILE" 2>&1
    assert_eq "3b EXITED($bad_case): [Error] logged" "1" "$(grep -q '\[Error\]' "$OUT_FILE" && echo 1 || echo 0)"
    assert_eq "3b EXITED($bad_case): target untouched" "RUNNING" \
        "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=$TARGET_JID;")"
    assert_eq "3b EXITED($bad_case): same-PID decoy untouched" "RUNNING" \
        "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=$DECOY_JID;")"
    assert_arrays_empty "3b EXITED($bad_case)"

    # (b2) STOPPED
    sleep 60 &
    PID=$!
    kill -STOP "$PID" 2>/dev/null || true
    wait_for_stopped "$PID" || echo "[Warn] 3b STOPPED: child did not reach state T"
    TARGET_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
        VALUES ($S_OK, $RID, 'RUNNING', datetime('now','localtime'), $PID, 'RUNNING');")
    DECOY_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
        VALUES ($S_DECOY, $RID, 'RUNNING', datetime('now','localtime'), $PID, 'RUNNING');")
    reset_tracking_arrays
    BG_PIDS["svc-ok"]=$PID
    BG_PREV_STATE["svc-ok"]="RUNNING"
    BG_LAST_CPU["svc-ok"]="0"
    BG_IDLE_SINCE["svc-ok"]=0
    [ "$bad_case" != "missing" ] && BG_JOB_IDS["svc-ok"]="$bad_case"

    reap_bg_processes > "$OUT_FILE" 2>&1
    if ! kill -0 "$PID" 2>/dev/null; then
        PASS=$((PASS + 1)); echo "[Pass] 3b STOPPED($bad_case): process terminated"
    else
        FAIL=$((FAIL + 1)); echo "[Fail] 3b STOPPED($bad_case): process still alive ($PID)"
        kill_pid_and_children "$PID"
    fi
    assert_eq "3b STOPPED($bad_case): [Error] logged" "1" "$(grep -q '\[Error\]' "$OUT_FILE" && echo 1 || echo 0)"
    assert_eq "3b STOPPED($bad_case): target untouched" "RUNNING" \
        "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=$TARGET_JID;")"
    assert_eq "3b STOPPED($bad_case): same-PID decoy untouched" "RUNNING" \
        "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=$DECOY_JID;")"
    assert_arrays_empty "3b STOPPED($bad_case)"

    # (b3) Idle timeout
    export JOB_IDLE_TIMEOUT=1
    sleep 60 &
    PID=$!
    sleep 0.1
    CUR_STATE=$(get_process_state "$PID")
    CUR_CPU=$(get_tree_cpu_time "$PID")
    TARGET_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
        VALUES ($S_OK, $RID, 'RUNNING', datetime('now','localtime'), $PID, '$CUR_STATE');")
    DECOY_JID=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
        VALUES ($S_DECOY, $RID, 'RUNNING', datetime('now','localtime'), $PID, '$CUR_STATE');")
    reset_tracking_arrays
    BG_PIDS["svc-ok"]=$PID
    BG_PREV_STATE["svc-ok"]="$CUR_STATE"
    BG_LAST_CPU["svc-ok"]="$CUR_CPU"
    BG_IDLE_SINCE["svc-ok"]=$(( $(date +%s) - 5 ))
    [ "$bad_case" != "missing" ] && BG_JOB_IDS["svc-ok"]="$bad_case"

    reap_bg_processes > "$OUT_FILE" 2>&1
    if ! kill -0 "$PID" 2>/dev/null; then
        PASS=$((PASS + 1)); echo "[Pass] 3b idle($bad_case): process terminated"
    else
        FAIL=$((FAIL + 1)); echo "[Fail] 3b idle($bad_case): process still alive ($PID)"
        kill_pid_and_children "$PID"
    fi
    export JOB_IDLE_TIMEOUT=0
    assert_eq "3b idle($bad_case): [Error] logged" "1" "$(grep -q '\[Error\]' "$OUT_FILE" && echo 1 || echo 0)"
    assert_eq "3b idle($bad_case): target untouched" "RUNNING" \
        "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=$TARGET_JID;")"
    assert_eq "3b idle($bad_case): same-PID decoy untouched" "RUNNING" \
        "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=$DECOY_JID;")"
    assert_arrays_empty "3b idle($bad_case)"
done

# 3: Glob regression with BG_JOB_IDSs in cwd and service name containing 's'
( exit 0 ) &
PID=$!
sleep 0.1
reset_tracking_arrays
BG_PIDS["svc-ok"]=$PID
BG_JOB_IDS["svc-ok"]="abc"
BG_PREV_STATE["svc-ok"]="RUNNING"
BG_LAST_CPU["svc-ok"]="0"
BG_IDLE_SINCE["svc-ok"]=0
assert_eq "3 glob: BG_JOB_IDS count is 1 before reap" "1" "${#BG_JOB_IDS[@]}"
cd "$GLOB_DIR" || exit 1
reap_bg_processes > "$OUT_FILE" 2>&1
cd "$ORIG_PWD" || exit 1
assert_arrays_empty "3 glob"

# ---------------------------------------------------------------------------
# Scenario 4: tracked_job_log_note queries by job_id
# ---------------------------------------------------------------------------
echo "--- Scenario 4: tracked_job_log_note job_id-based lookup ---"
reset_db
resolve_job_log_root || exit 1
"$DB_QUERY" "INSERT INTO services (container_name, is_active) VALUES ('svc-log', 1), ('svc-other', 1);" || exit 1
S_LOG=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='svc-log';")
RID=$(run_open_if_none auto)

# Deliberately use PIDs >= 50000 so PID values never collide with job_ids.
J1=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid)
    VALUES ($S_LOG, $RID, 'RUNNING', datetime('now','localtime'), 50001);")
J2=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid)
    VALUES ($S_LOG, $RID, 'RUNNING', datetime('now','localtime'), NULL);")
J3=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
    VALUES ($S_LOG, NULL, 'RUNNING', datetime('now','localtime'), 50003, 'MANUAL_RUNNING');")
J4=$(insert_job "INSERT INTO jobs (service_id, run_id, status, start_time, pid)
    VALUES ($S_LOG, $RID, 'COMPLETED', datetime('now','localtime'), 50004);")

L1=$(make_trusted_job_log "svc-log" "$J1") || exit 1
L2=$(make_trusted_job_log "svc-log" "$J2") || exit 1
make_trusted_job_log "svc-log" "$J3" >/dev/null || exit 1
make_trusted_job_log "svc-log" "$J4" >/dev/null || exit 1
make_trusted_job_log "svc-other" "$J1" >/dev/null || exit 1

assert_eq "4: J1 is job_id=1" "1" "$J1"

NOTE=$(tracked_job_log_note "svc-log" "$J1"); RC=$?
assert_eq "4 normal(job_id=1): exit 0" "0" "$RC"
assert_eq "4 normal(job_id=1): returns trusted log note" " Job log: $L1" "$NOTE"

NOTE=$(tracked_job_log_note "svc-log" "$J2"); RC=$?
assert_eq "4 normal(pid=NULL): exit 0" "0" "$RC"
assert_eq "4 normal(pid=NULL): returns trusted log note" " Job log: $L2" "$NOTE"

for case_spec in \
    "service mismatch|svc-other|$J1" \
    "MANUAL_RUNNING|svc-log|$J3" \
    "COMPLETED|svc-log|$J4" \
    "empty job_id|svc-log|" \
    "zero job_id|svc-log|0" \
    "non-numeric job_id|svc-log|abc"; do
    IFS='|' read -r cname csvc cjid <<< "$case_spec"
    NOTE=$(tracked_job_log_note "$csvc" "$cjid"); RC=$?
    assert_eq "4 empty($cname): exit 0" "0" "$RC"
    assert_eq "4 empty($cname): empty output" "" "$NOTE"
done

# ---------------------------------------------------------------------------
# Scenario 5: Fork PID write failure logs warning and job still completes
# ---------------------------------------------------------------------------
echo "--- Scenario 5: fork PID write failure does not wedge job ---"
reset_db
"$DB_QUERY" "INSERT INTO services (container_name, is_active) VALUES ('svc-pid-fail', 1);
    CREATE TRIGGER fail_pid_update
    BEFORE UPDATE OF pid ON jobs
    WHEN NEW.pid IS NOT NULL
    BEGIN
        SELECT RAISE(ABORT, 'simulated pid write failure');
    END;" || exit 1

LOG_FILE=$(mktemp "$TMPDIR/s5.XXXXXX.log") || exit 1
START_TIME=00:00 END_TIME=23:59 CHECK_INTERVAL=1 MAX_CONCURRENT_JOBS=1 \
    JOB_IDLE_TIMEOUT=0 KILL_GRACE_SEC=1 RESOURCE_THRESHOLD=100 JOB_TIMEOUT_SEC=300 \
    timeout 60s "$SCHEDULER" > "$LOG_FILE" 2>&1 &
SCHED_PID=$!

poll_db "SELECT status FROM jobs LIMIT 1;" "COMPLETED" 35 "5: svc-pid-fail reaches COMPLETED"
S5_STATUS=$("$DB_QUERY" "SELECT status FROM jobs LIMIT 1;")
S5_JID=$("$DB_QUERY" "SELECT id FROM jobs LIMIT 1;")
S5_PID_IS_NULL=$("$DB_QUERY" "SELECT pid IS NULL FROM jobs LIMIT 1;")
stop_scheduler

S5_PID=$(sed -nE 's/.*Background PID=([0-9]+) started for svc-pid-fail \(Job ID: '"${S5_JID:-0}"'\).*/\1/p' "$LOG_FILE" | head -n 1)
S5_WARN=$(grep -E '\[Warning\].*PID.*Job ID|\[Warning\].*record PID' "$LOG_FILE" | head -n 1)
if [ -n "$S5_WARN" ] && [ -n "$S5_JID" ] && [ -n "$S5_PID" ] \
   && echo "$S5_WARN" | grep -qE "(^|[^0-9])(Job ID:? ${S5_JID}|job[_ ]id=?${S5_JID}|id=${S5_JID})([^0-9]|$)" \
   && echo "$S5_WARN" | grep -qE "(^|[^0-9])${S5_PID}([^0-9]|$)" \
   && echo "$S5_WARN" | grep -qiE "(fail|error|unable|cannot)" \
   && echo "$S5_WARN" | grep -qiE "(record|update|write|save|persist).*PID|PID.*(record|update|write|save|persist|fail)"; then
    PASS=$((PASS + 1)); echo "[Pass] 5: PID write failure warning mentions PID/job_id/record failure ($S5_WARN)"
else
    FAIL=$((FAIL + 1)); echo "[Fail] 5: missing PID write failure warning (jid='${S5_JID:-}', pid='${S5_PID:-}', matched='${S5_WARN:-}')"
fi
assert_eq "5: DB pid remained NULL" "1" "$S5_PID_IS_NULL"
assert_eq "5: job completed despite pid=NULL" "COMPLETED" "$S5_STATUS"

# ---------------------------------------------------------------------------
# Scenario 6: Restart recovery populates BG_JOB_IDS and drains by job_id
# ---------------------------------------------------------------------------
echo "--- Scenario 6: restart recovery BG_JOB_IDS and SIGTERM drain ---"
reset_db
"$PROJECT_ROOT/bin/migrate_db.sh" >/dev/null 2>&1 || exit 1
"$DB_QUERY" "INSERT INTO services (container_name, is_active) VALUES
    ('svc-recover', 1),
    ('svc-decoy', 0);" || exit 1
S_REC=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='svc-recover';")
S_DECOY=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='svc-decoy';")

sleep 60 &
SENTINEL_PID=$!
sleep 0.1
SENTINEL_START=$(get_pid_starttime "$SENTINEL_PID")

S6_RID=$(insert_job "INSERT INTO runs (started_at, status, triggered_by, total_services)
    VALUES (datetime('now','localtime'), 'RUNNING', 'auto', 1);")
JID_REC=$(insert_job "INSERT INTO jobs (service_id, run_id, status, pid, pid_starttime, start_time, process_state)
    VALUES ($S_REC, $S6_RID, 'RUNNING', $SENTINEL_PID, $SENTINEL_START, datetime('now','localtime'), 'RUNNING');")
"$DB_QUERY" "DELETE FROM heartbeat;" || exit 1

LOG_FILE=$(mktemp "$TMPDIR/s6.XXXXXX.log") || exit 1
START_TIME=00:00 END_TIME=23:59 CHECK_INTERVAL=1 MAX_CONCURRENT_JOBS=1 \
    JOB_IDLE_TIMEOUT=0 KILL_GRACE_SEC=1 RESOURCE_THRESHOLD=100 JOB_TIMEOUT_SEC=300 \
    timeout 60s "$SCHEDULER" > "$LOG_FILE" 2>&1 &
SCHED_PID=$!

# Wait until the first heartbeat after recovery (and bulk ORPHANED sweep) is written.
if poll_db "SELECT last_pulse IS NOT NULL FROM heartbeat WHERE id=1;" "1" 30 "6: first heartbeat written"; then
    PASS=$((PASS + 1)); echo "[Pass] 6: first heartbeat recorded after restart recovery"
else
    FAIL=$((FAIL + 1)); echo "[Fail] 6: heartbeat never recorded after restart recovery"
fi

assert_eq "6: recovered row is RUNNING at first heartbeat" "RUNNING" \
    "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=$JID_REC;")"

# Change recovered row's DB pid to NULL and add another RUNNING row with the same PID.
"$DB_QUERY" "UPDATE jobs SET pid=NULL WHERE id=$JID_REC;" || exit 1
JID_DECOY=$(insert_job "INSERT INTO jobs (service_id, run_id, status, pid, start_time, process_state)
    VALUES ($S_DECOY, $S6_RID, 'RUNNING', $SENTINEL_PID, datetime('now','localtime'), 'RUNNING');")

stop_scheduler
kill_pid_and_children "$SENTINEL_PID"
SENTINEL_PID=""

assert_eq "6: recovered row drained to ORPHANED with Scheduler shutdown" \
    "ORPHANED|Scheduler shutdown" \
    "$("$DB_QUERY" "SELECT status || '|' || ifnull(message, '') FROM jobs WHERE id=$JID_REC;")"
assert_eq "6: same-PID decoy RUNNING row untouched" "RUNNING" \
    "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=$JID_DECOY;")"

# ---------------------------------------------------------------------------
# Scenario 7(a): Stale auto-expire of old ORPHANED row keeps live JID_NEW
# ---------------------------------------------------------------------------
echo "--- Scenario 7(a): stale ORPHANED expiry preserves live JID_NEW tracking ---"
reset_db
"$DB_QUERY" "INSERT INTO services (container_name, is_active) VALUES ('svc-stale-a', 1);" || exit 1
S7A_SVC=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='svc-stale-a';")

S7A_MARKER="$TMPDIR/s7a_release.marker"
rm -f -- "$S7A_MARKER"
S7A_EXEC="$TMPDIR/s7a_job.sh"
cat > "$S7A_EXEC" <<'EOF'
#!/bin/bash
i=0
while [ ! -e "$TEST_S7A_MARKER" ] && [ "$i" -lt 600 ]; do
    sleep 0.1
    i=$((i + 1))
done
exit 0
EOF
chmod 755 "$S7A_EXEC" || exit 1

LOG_FILE=$(mktemp "$TMPDIR/s7a.XXXXXX.log") || exit 1
TEST_S7A_MARKER="$S7A_MARKER" JOB_EXECUTABLE="$S7A_EXEC" \
    START_TIME=00:00 END_TIME=23:59 CHECK_INTERVAL=1 MAX_CONCURRENT_JOBS=1 \
    JOB_IDLE_TIMEOUT=0 KILL_GRACE_SEC=1 RESOURCE_THRESHOLD=100 JOB_TIMEOUT_SEC=300 \
    timeout 60s "$SCHEDULER" > "$LOG_FILE" 2>&1 &
SCHED_PID=$!

if poll_db "SELECT COUNT(*) FROM jobs WHERE service_id=$S7A_SVC AND status='RUNNING' AND pid IS NOT NULL;" "1" 30 "7(a): JID_NEW RUNNING"; then
    PASS=$((PASS + 1)); echo "[Pass] 7(a): JID_NEW started and is RUNNING"
else
    FAIL=$((FAIL + 1)); echo "[Fail] 7(a): JID_NEW never reached RUNNING"
fi

JID_NEW=$("$DB_QUERY" "SELECT id FROM jobs WHERE service_id=$S7A_SVC AND status='RUNNING' LIMIT 1;")
S7A_RID=$("$DB_QUERY" "SELECT run_id FROM jobs WHERE id=$JID_NEW;")

# Insert old ORPHANED row AFTER JID_NEW is already RUNNING.
JID_OLD=$(insert_job "INSERT INTO jobs (service_id, run_id, status, pid, start_time)
    VALUES ($S7A_SVC, $S7A_RID, 'ORPHANED', NULL, datetime('now','localtime','-700 seconds'));")

if poll_db "SELECT status FROM jobs WHERE id=$JID_OLD;" "TIMEOUT" 20 "7(a): JID_OLD auto-expired"; then
    PASS=$((PASS + 1)); echo "[Pass] 7(a): JID_OLD expired to TIMEOUT"
else
    FAIL=$((FAIL + 1)); echo "[Fail] 7(a): JID_OLD did not expire to TIMEOUT"
fi
assert_eq "7(a): JID_NEW still RUNNING after JID_OLD expired" "RUNNING" \
    "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=$JID_NEW;")"

# Now let JID_NEW exit cleanly and confirm it is reaped as COMPLETED.
: > "$S7A_MARKER"
poll_db "SELECT status FROM jobs WHERE id=$JID_NEW;" "COMPLETED" 25 "7(a): JID_NEW COMPLETED"
assert_eq "7(a): JID_NEW reached COMPLETED (tracking preserved)" "COMPLETED" \
    "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=$JID_NEW;")"
stop_scheduler

# ---------------------------------------------------------------------------
# Scenario 7(b): --sequence mode unblocks svc-next when matching JID_1 expires
# ---------------------------------------------------------------------------
echo "--- Scenario 7(b): --sequence mode unblocks svc-next after matching JID_1 expires ---"
reset_db
"$DB_QUERY" "INSERT INTO services (container_name, priority, is_active) VALUES
    ('svc-stale', 10, 1),
    ('svc-next', 1, 1);" || exit 1
S_STALE=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='svc-stale';")
S_NEXT=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='svc-next';")

S7B_EXEC="$TMPDIR/s7b_job.sh"
cat > "$S7B_EXEC" <<'EOF'
#!/bin/bash
if [ "$1" = "svc-stale" ]; then
    exec sleep 60
fi
exit 0
EOF
chmod 755 "$S7B_EXEC" || exit 1

LOG_FILE=$(mktemp "$TMPDIR/s7b.XXXXXX.log") || exit 1
JOB_EXECUTABLE="$S7B_EXEC" \
    START_TIME=00:00 END_TIME=23:59 CHECK_INTERVAL=1 MAX_CONCURRENT_JOBS=2 \
    JOB_IDLE_TIMEOUT=0 KILL_GRACE_SEC=1 RESOURCE_THRESHOLD=100 JOB_TIMEOUT_SEC=300 \
    timeout 60s "$SCHEDULER" --sequence > "$LOG_FILE" 2>&1 &
SCHED_PID=$!

if poll_db "SELECT COUNT(*) FROM jobs WHERE service_id=$S_STALE AND status='RUNNING' AND pid IS NOT NULL;" "1" 30 "7(b): svc-stale JID_1 RUNNING with pid"; then
    PASS=$((PASS + 1)); echo "[Pass] 7(b): svc-stale JID_1 started with PID"
else
    FAIL=$((FAIL + 1)); echo "[Fail] 7(b): svc-stale JID_1 never reached RUNNING with PID"
fi

JID_1=$("$DB_QUERY" "SELECT id FROM jobs WHERE service_id=$S_STALE ORDER BY id DESC LIMIT 1;")
STALE_PID=$("$DB_QUERY" "SELECT pid FROM jobs WHERE id=$JID_1;")

# Single atomic UPDATE to age JID_1 and clear pid_starttime simultaneously.
"$DB_QUERY" "UPDATE jobs
    SET start_time = datetime('now','localtime','-700 seconds'),
        pid_starttime = NULL
    WHERE id = $JID_1;" || exit 1

poll_db "SELECT status FROM jobs WHERE id=$JID_1;" "TIMEOUT" 20 "7(b): JID_1 expired to TIMEOUT"
assert_eq "7(b): JID_1 marked TIMEOUT|Stale auto-expired" "TIMEOUT|Stale auto-expired" \
    "$("$DB_QUERY" "SELECT status || '|' || ifnull(message, '') FROM jobs WHERE id=$JID_1;")"

poll_db "SELECT status FROM jobs WHERE service_id=$S_NEXT ORDER BY id DESC LIMIT 1;" "COMPLETED" 30 "7(b): svc-next COMPLETED"
NEXT_JID=$("$DB_QUERY" "SELECT id FROM jobs WHERE service_id=$S_NEXT ORDER BY id DESC LIMIT 1;")
assert_eq "7(b): svc-next reached COMPLETED" "COMPLETED" \
    "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=${NEXT_JID:-0};")"

if [ -n "$STALE_PID" ] && kill -0 "$STALE_PID" 2>/dev/null; then
    PASS=$((PASS + 1)); echo "[Pass] 7(b): svc-stale PID=$STALE_PID still alive when svc-next completed"
else
    FAIL=$((FAIL + 1)); echo "[Fail] 7(b): svc-stale PID=${STALE_PID:-} was not alive"
fi

if [ -n "$NEXT_JID" ]; then
    STARTED_AFTER=$("$DB_QUERY" "SELECT CASE WHEN n.id > o.id AND n.start_time >= o.end_time THEN 1 ELSE 0 END
        FROM jobs o, jobs n WHERE o.id=$JID_1 AND n.id=$NEXT_JID;")
    assert_eq "7(b): svc-next started after JID_1 expired" "1" "$STARTED_AFTER"
else
    FAIL=$((FAIL + 1)); echo "[Fail] 7(b): no svc-next job row found"
fi

SEQ_BLOCK_AFTER=$(awk -v pat="Expiring stale job id=$JID_1 " 'index($0, pat) {after=1; next} after && /Sequence mode is enabled/ {c++} END {print c+0}' "$LOG_FILE")
assert_eq "7(b): no sequence-mode block after JID_1 expired" "0" "$SEQ_BLOCK_AFTER"

stop_scheduler
kill_pid_and_children "$STALE_PID"
STALE_PID=""

print_test_summary
