#!/bin/bash
# tests/test_db_failure_recovery.sh
# Tests for task 05: DB write failure memory deferral, recovery, stop-flag
# shutdown, and fast exit during long waits.
#
# Scenarios (see docs/prompts/2026-12-23-05-db-failure-recovery.md):
#   1. Fast SIGTERM exit during default 300s interval wait
#   2. wait_for_pid signal-interruption resume (42/143), already-exited child (42),
#      non-child PID (127), and require_bash_wait_p_version (5 0 -> 1, 5 1 / host -> 0)
#   3. Job completion DB write failure deferral & recovery (BG_PENDING_UPDATES,
#      tracking cleared, no re-wait/re-kill/PID-reuse kill, event end_time/duration)
#   4. flush_pending_job_updates 0-row outcomes & DB error
#      (a) already target status -> silent unset
#      (b) conflict status / MANUAL_RUNNING / MANUAL_UNKNOWN / deleted row -> [Warning] + unset
#      (c) DB non-zero error keeps pending; expected_status RUNNING vs ORPHANED
#   5. Stale auto-expire pending exclusion & TIMEOUT write failure recovery
#      (a) BG_PENDING_UPDATES excluded from stale auto-expire
#      (b) killed process -> TIMEOUT write failure deferred
#      (c) identity mismatch / missing pid_starttime (incl. ORPHANED) -> deferred
#      (d) valid JID + valid_job failure -> deferred, error log printed exactly once
#      (b)-(d) verify initial end_time preserved and no repeated Expiring/kill
#   6. Cycle close deferral & PENDING_CLOSE_RUN_ID / PENDING_CLOSE_STATUS preservation
#      (a1) COMPLETED run_close failure blocks new run/job, then closes COMPLETED
#      (a2) other cycle's pending job defers COMPLETED close + blocks new run/job
#           (1) DB recovers, SIGTERM during RETRY_WAIT -> flush + COMPLETED, exit 0
#           (2) DB stays failing, SIGTERM -> no run_close (stays RUNNING), [Error], exit 1
#           (3) window closes while deferred, DB recovers -> COMPLETED (not PARTIAL)
#      (b) PARTIAL deferral -> DB recovers -> SIGTERM during RETRY_WAIT -> PARTIAL, exit 0
#   7. Startup recovery failure propagation & retry
#      (run_recover_stale list failure, failure accumulation across 2 RUNNING runs,
#       main loop defers new run/job until DB recovers, closes all ABORTED & resumes)
#   8. Shutdown signal DB failures & SIGKILL restart regression guard
#      (a) final pending flush fails -> no kill_process_tree on pending, no run_close, [Error], exit 1
#      (b) pending flushed, then run_current_id or run_close fails -> [Error], exit 1
#      (c) SIGKILL + restart loses memory pending -> ORPHANED (existing rule regression guard)

set -u
source "$(dirname "$0")/test_helper.sh"
pin_resource_readings

echo "=== Test: DB failure memory deferral and recovery (Task 05) ==="

export KILL_GRACE_SEC=1
ORIG_PWD="$PWD"

TEST_DB=""
SCHED_PID=""
SENTINEL_PID=""
LIVE_PIDS=()
TMP_FILES=()
FAULT_DIR=""
REAL_DB_QUERY="$PROJECT_ROOT/bin/db_query.real.sh"

# Install a trusted fault-injection wrapper at bin/db_query.sh in this sandbox.
cp -p "$PROJECT_ROOT/bin/db_query.sh" "$REAL_DB_QUERY" || exit 1
cat > "$PROJECT_ROOT/bin/db_query.sh" <<'EOF'
#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REAL_DB_QUERY="$SCRIPT_DIR/db_query.real.sh"
FAULT_DIR="${DB_FAULT_DIR:-}"

if [ -n "$FAULT_DIR" ] && [ -d "$FAULT_DIR" ]; then
    SQL="${1:-}"
    ONE_LINE="${SQL//$'\n'/ }"
    ONE_LINE="${ONE_LINE//$'\r'/ }"
    TS="$(date '+%F %H:%M:%S')"

    log_line() {
        if [ -f "$FAULT_DIR/log_enabled" ]; then
            printf '%s | %s\n' "$TS" "$1" >> "$FAULT_DIR/queries.log"
        fi
    }

    if [ -f "$FAULT_DIR/fail_all" ]; then
        log_line "FAULT(all) | $ONE_LINE"
        echo "Simulated DB failure (fail_all)" >&2
        exit 1
    fi

    if [ -f "$FAULT_DIR/fail_regex" ]; then
        while IFS= read -r pat || [ -n "$pat" ]; do
            [ -z "$pat" ] && continue
            if [[ "$ONE_LINE" =~ $pat ]]; then
                log_line "FAULT(regex) | $ONE_LINE"
                echo "Simulated DB failure (regex: $pat)" >&2
                exit 1
            fi
        done < "$FAULT_DIR/fail_regex"
    fi

    if [ -f "$FAULT_DIR/fail_once_regex" ]; then
        matched=0
        exec {fd}>"$FAULT_DIR/.lock"
        flock "$fd"
        if [ -f "$FAULT_DIR/fail_once_regex" ]; then
            tmp="$(mktemp "$FAULT_DIR/once.XXXXXX")"
            while IFS= read -r pat || [ -n "$pat" ]; do
                [ -z "$pat" ] && continue
                if [ "$matched" -eq 0 ] && [[ "$ONE_LINE" =~ $pat ]]; then
                    matched=1
                    continue
                fi
                printf '%s\n' "$pat" >> "$tmp"
            done < "$FAULT_DIR/fail_once_regex"
            mv -f "$tmp" "$FAULT_DIR/fail_once_regex"
        fi
        exec {fd}>&-
        if [ "$matched" -eq 1 ]; then
            log_line "FAULT(once) | $ONE_LINE"
            echo "Simulated DB failure (once)" >&2
            exit 1
        fi
    fi

    log_line "QUERY | $ONE_LINE"
fi

exec "$REAL_DB_QUERY" "$@"
EOF
chmod 755 "$PROJECT_ROOT/bin/db_query.sh" || exit 1

FAULT_DIR=$(mktemp -d "$TMPDIR/db_fault.XXXXXX") || exit 1
export DB_FAULT_DIR="$FAULT_DIR"

pass() { echo "[Pass] $1"; PASS=$((PASS + 1)); }
fail() { echo "[Fail] $1"; FAIL=$((FAIL + 1)); }

collect_tree_pids() {
    local pid="$1" child
    while IFS= read -r child; do
        [ -n "$child" ] || continue
        collect_tree_pids "$child"
        printf '%s\n' "$child"
    done < <(pgrep -P "$pid" 2>/dev/null || true)
}

kill_pid_tree() {
    local pid="$1" p
    [ -n "$pid" ] || return 0
    local -a descendants=()
    while IFS= read -r p; do
        [ -n "$p" ] && descendants+=("$p")
    done < <(collect_tree_pids "$pid")
    for p in "${descendants[@]}" "$pid"; do
        kill -KILL "$p" 2>/dev/null || true
    done
    wait "$pid" 2>/dev/null || true
}

stop_scheduler() {
    if [ -n "$SCHED_PID" ] && kill -0 "$SCHED_PID" 2>/dev/null; then
        kill -TERM "$SCHED_PID" 2>/dev/null || true
        local i
        for ((i = 0; i < 10; i++)); do
            kill -0 "$SCHED_PID" 2>/dev/null || break
            sleep 0.3
        done
        kill_pid_tree "$SCHED_PID"
    fi
    SCHED_PID=""
}

track_live_pid() {
    local pid="$1" st="${2:-}"
    [ -n "$pid" ] || return 0
    if [ -z "$st" ] && declare -F get_pid_starttime >/dev/null 2>&1; then
        st=$(get_pid_starttime "$pid")
    fi
    if [[ "$pid" =~ ^[0-9]+$ ]] && [[ "$st" =~ ^[0-9]+$ ]]; then
        LIVE_PIDS+=("${pid}:${st}")
    fi
}

untrack_live_pid() {
    local target="$1" entry
    [ -n "$target" ] || return 0
    local -a kept=()
    for entry in "${LIVE_PIDS[@]:-}"; do
        [ -n "$entry" ] || continue
        if [ "${entry%%:*}" != "$target" ]; then
            kept+=("$entry")
        fi
    done
    LIVE_PIDS=()
    if [ "${#kept[@]}" -gt 0 ]; then
        LIVE_PIDS=("${kept[@]}")
    fi
}

cleanup() {
    stop_scheduler
    kill_pid_tree "$SENTINEL_PID"
    SENTINEL_PID=""
    local entry pid st
    for entry in "${LIVE_PIDS[@]:-}"; do
        [ -n "$entry" ] || continue
        IFS=':' read -r pid st <<< "$entry"
        if [ -n "$pid" ] && [ -n "$st" ] &&
           declare -F verify_pid_identity >/dev/null 2>&1 &&
           verify_pid_identity "$pid" "$st" 2>/dev/null; then
            kill_pid_tree "$pid"
        fi
    done
    LIVE_PIDS=()
    cd "$ORIG_PWD" 2>/dev/null || true
    local f
    for f in "${TMP_FILES[@]:-}"; do
        [ -n "$f" ] && rm -f -- "$f"
    done
    [ -n "$FAULT_DIR" ] && rm -rf -- "$FAULT_DIR"
    [ -n "$TEST_DB" ] && cleanup_test_db "$TEST_DB"
}
trap cleanup EXIT INT TERM HUP

clear_faults() {
    rm -f "$FAULT_DIR/fail_all" "$FAULT_DIR/fail_regex" "$FAULT_DIR/fail_once_regex" \
          "$FAULT_DIR/queries.log" "$FAULT_DIR/log_enabled" "$FAULT_DIR/.lock"
}

enable_query_log() {
    : > "$FAULT_DIR/queries.log"
    : > "$FAULT_DIR/log_enabled"
}

set_fail_regex() {
    printf '%s\n' "$@" > "$FAULT_DIR/fail_regex"
}

set_fail_once_regex() {
    printf '%s\n' "$@" > "$FAULT_DIR/fail_once_regex"
}

reset_db() {
    clear_faults
    if [ -n "$TEST_DB" ]; then
        cleanup_test_db "$TEST_DB"
    fi
    TEST_DB=$(setup_test_db) || exit 1
    export DB_PATH="$TEST_DB"
}

real_db() {
    "$REAL_DB_QUERY" "$1"
}

insert_row_id() {
    "$REAL_DB_QUERY" "$1 SELECT last_insert_rowid();"
}

make_tmp_log() {
    local f
    f=$(mktemp "$TMPDIR/db_fail_rec.XXXXXX.log") || exit 1
    TMP_FILES+=("$f")
    printf '%s' "$f"
}

make_exec() {
    local body="$1" f
    f=$(mktemp "$TMPDIR/db_fail_exec.XXXXXX.sh") || exit 1
    cat > "$f" <<EOF
#!/bin/bash
$body
EOF
    chmod 755 "$f" || exit 1
    TMP_FILES+=("$f")
    printf '%s' "$f"
}

poll_db() {
    local query="$1" expected="$2" timeout_sec="$3"
    local deadline=$(( $(date +%s) + timeout_sec )) actual=""
    while [ "$(date +%s)" -lt "$deadline" ]; do
        actual=$(real_db "$query" 2>/dev/null || true)
        [ "$actual" = "$expected" ] && return 0
        sleep 0.25
    done
    return 1
}

poll_grep() {
    local file="$1" pattern="$2" timeout_sec="$3"
    local deadline=$(( $(date +%s) + timeout_sec ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if [ -f "$file" ] && LC_ALL=C grep -Eq "$pattern" "$file" 2>/dev/null; then
            return 0
        fi
        sleep 0.2
    done
    return 1
}

poll_sleep_child() {
    local parent="$1" timeout_sec="$2"
    local deadline=$(( $(date +%s) + timeout_sec ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        kill -0 "$parent" 2>/dev/null || return 1
        if pgrep -P "$parent" -x sleep >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.1
    done
    return 1
}

# Wait up to $timeout_sec seconds for SCHED_PID to exit; if it exceeds the cap,
# SIGKILL it and return 124 (leaving exit code empty).
wait_scheduler_exit() {
    local timeout_sec="$1"
    local deadline=$(( $(date +%s) + timeout_sec ))
    SCHED_WAIT_RC=""
    SCHED_WAIT_ELAPSED=""
    local t0
    t0=$(date +%s)
    while kill -0 "$SCHED_PID" 2>/dev/null; do
        if [ "$(date +%s)" -ge "$deadline" ]; then
            kill_pid_tree "$SCHED_PID"
            SCHED_PID=""
            SCHED_WAIT_ELAPSED=$(( $(date +%s) - t0 ))
            return 124
        fi
        sleep 0.1
    done
    wait "$SCHED_PID"
    SCHED_WAIT_RC=$?
    SCHED_PID=""
    SCHED_WAIT_ELAPSED=$(( $(date +%s) - t0 ))
    return 0
}

extract_first_fault_end_ts() {
    local jid="$1"
    LC_ALL=C grep -E "FAULT\(.*UPDATE jobs.*id=${jid}([^0-9]|$)" "$FAULT_DIR/queries.log" 2>/dev/null |
        sed -nE "s/.*end_time='([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2})'.*/\1/p" |
        head -n 1
}

outside_window_times() {
    # Window [now+120m .. now+180m] is guaranteed outside the current time.
    OW_START=$(date -d '120 minutes' '+%H:%M')
    OW_END=$(date -d '180 minutes' '+%H:%M')
}

align_minute_for_window_close() {
    local cur_sec
    cur_sec=$((10#$(date +%S)))
    if [ "$cur_sec" -gt 35 ]; then
        sleep $((60 - cur_sec + 1))
    fi
}

reset_tracking_arrays() {
    unset BG_PIDS BG_JOB_IDS BG_PREV_STATE BG_LAST_CPU BG_IDLE_SINCE BG_PENDING_UPDATES
    declare -gA BG_PIDS BG_JOB_IDS BG_PREV_STATE BG_LAST_CPU BG_IDLE_SINCE BG_PENDING_UPDATES
}

# ===========================================================================
# Scenario 1: Fast exit on SIGTERM during default 300s interval sleep
# ===========================================================================
echo "--- Scenario 1: Fast exit during default 300s interval wait ---"
reset_db
real_db "INSERT INTO services (container_name, is_active, max_attempts_per_window) VALUES ('svc-s1', 1, 3);" || exit 1
S1_LOG=$(make_tmp_log)
S1_EXEC=$(make_exec 'sleep 1; exit 0')
# Dynamic window: -60m .. +120m guarantees >= 300s remaining before END_TIME.
S1_START=$(date -d '60 minutes ago' '+%H:%M')
S1_END=$(date -d '120 minutes' '+%H:%M')

START_TIME="$S1_START" END_TIME="$S1_END" CHECK_INTERVAL=300 \
    RESOURCE_THRESHOLD=100 MAX_CONCURRENT_JOBS=2 JOB_IDLE_TIMEOUT=0 \
    JOB_TIMEOUT_SEC=300 JOB_EXECUTABLE="$S1_EXEC" \
    DB_FAULT_DIR="" "$SCHEDULER" >"$S1_LOG" 2>&1 &
SCHED_PID=$!

if ! poll_grep "$S1_LOG" "Waiting for next window\.\.\.|closed COMPLETED" 30; then
    fail "1: scheduler did not enter interval wait (no 'Waiting for next window...' or 'closed COMPLETED')"
    stop_scheduler
elif ! poll_sleep_child "$SCHED_PID" 10; then
    fail "1: sleep child of scheduler did not appear after wait log"
    stop_scheduler
else
    kill -TERM "$SCHED_PID" 2>/dev/null || true
    if wait_scheduler_exit 10; then
        assert_eq "1: exit code 0 on SIGTERM during 300s wait" "0" "$SCHED_WAIT_RC"
        if [ "$SCHED_WAIT_ELAPSED" -le 10 ]; then
            pass "1: exited within 10s (${SCHED_WAIT_ELAPSED}s)"
        else
            fail "1: exited too slowly (${SCHED_WAIT_ELAPSED}s)"
        fi
    else
        fail "1: scheduler did not exit within 10s of SIGTERM during 300s sleep (killed after ${SCHED_WAIT_ELAPSED}s)"
    fi
fi

# ===========================================================================
# Scenario 2: require_bash_wait_p_version & wait_for_pid signal resume
# ===========================================================================
echo "--- Scenario 2: require_bash_wait_p_version & wait_for_pid ---"
reset_db
# shellcheck source=bin/scheduler.sh
source "$SCHEDULER" --no-run
source "$PROJECT_ROOT/bin/monitor.sh" 2>/dev/null || true

if ! declare -F require_bash_wait_p_version >/dev/null 2>&1; then
    fail "2: require_bash_wait_p_version is not defined"
else
    if require_bash_wait_p_version 5 0; then
        fail "2: require_bash_wait_p_version 5 0 unexpectedly succeeded"
    else
        assert_eq "2: require_bash_wait_p_version 5 0 returns 1" "1" "$?"
    fi
    if require_bash_wait_p_version 5 1; then
        pass "2: require_bash_wait_p_version 5 1 returns 0"
    else
        fail "2: require_bash_wait_p_version 5 1 failed"
    fi
    if require_bash_wait_p_version; then
        pass "2: require_bash_wait_p_version (host ${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}) returns 0"
    else
        fail "2: require_bash_wait_p_version (host ${BASH_VERSINFO[0]}.${BASH_VERSINFO[1]}) failed"
    fi
fi

if ! declare -F wait_for_pid >/dev/null 2>&1; then
    fail "2: wait_for_pid is not defined"
else
    # Interrupted by trapped SIGTERM while waiting; preserve exit codes 42 and 143.
    for expected_rc in 42 143; do
        RES=$(
            set -u
            # shellcheck source=bin/scheduler.sh
            source "$SCHEDULER" --no-run >/dev/null 2>&1
            ME=$BASHPID
            SIG_HIT=0
            trap 'SIG_HIT=1' TERM
            ( sleep 1.0; exit "$expected_rc" ) &
            CHILD=$!
            ( sleep 0.2; kill -TERM "$ME" 2>/dev/null ) &
            SENDER=$!
            wait_for_pid "$CHILD"
            RC=$?
            wait "$SENDER" 2>/dev/null || true
            echo "${SIG_HIT}|${RC}"
        )
        assert_eq "2: wait_for_pid resumes after SIGTERM trap and preserves rc=$expected_rc" \
            "1|${expected_rc}" "$RES"
    done

    # Already exited child preserves exit code 42.
    ( exit 42 ) &
    DEAD_CHILD=$!
    sleep 0.2
    wait_for_pid "$DEAD_CHILD"
    assert_eq "2: wait_for_pid on already-exited child preserves rc=42" "42" "$?"

    # Non-child PID returns 127.
    sleep 10 &
    NONCHILD=$!
    track_live_pid "$NONCHILD"
    NONCHILD_RC=$(
        set -u
        # shellcheck source=bin/scheduler.sh
        source "$SCHEDULER" --no-run >/dev/null 2>&1
        wait_for_pid "$NONCHILD"
        echo "$?"
    )
    kill_pid_tree "$NONCHILD"
    untrack_live_pid "$NONCHILD"
    assert_eq "2: wait_for_pid on non-child PID returns 127" "127" "$NONCHILD_RC"
fi

# ===========================================================================
# Scenario 3: Job completion DB write failure deferral & recovery
# ===========================================================================
echo "--- Scenario 3: Job completion DB write failure and recovery ---"
reset_db
real_db "INSERT INTO services (container_name, is_active) VALUES ('svc-s3', 1);" || exit 1
S3_SID=$(real_db "SELECT id FROM services WHERE container_name='svc-s3';")
S3_RID=$(insert_row_id "INSERT INTO runs (started_at, status, triggered_by, total_services)
    VALUES (datetime('now', 'localtime', '-10 seconds'), 'RUNNING', 'auto', 1);")
S3_START_TS=$(real_db "SELECT datetime('now', 'localtime', '-5 seconds');")
S3_JID=$(insert_row_id "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
    VALUES ($S3_SID, $S3_RID, 'RUNNING', '$S3_START_TS', NULL, 'RUNNING');")

# Re-source helpers and verify required symbols exist.
# shellcheck source=bin/scheduler.sh
source "$SCHEDULER" --no-run
REAP_FN=$(awk '/^    reap_bg_processes\(\) \{$/{flag=1} flag{print} /^    \}$/ && flag{exit}' "$SCHEDULER")
eval "$REAP_FN"

if ! declare -p BG_PENDING_UPDATES >/dev/null 2>&1 || ! declare -F flush_pending_job_updates >/dev/null 2>&1; then
    fail "3: BG_PENDING_UPDATES or flush_pending_job_updates is not defined"
else
    reset_tracking_arrays
    ( exit 0 ) &
    S3_PID=$!
    sleep 0.1
    real_db "UPDATE jobs SET pid=$S3_PID WHERE id=$S3_JID;" || exit 1
    BG_PIDS["svc-s3"]=$S3_PID
    BG_JOB_IDS["svc-s3"]=$S3_JID
    BG_PREV_STATE["svc-s3"]="RUNNING"
    BG_LAST_CPU["svc-s3"]="10"
    BG_IDLE_SINCE["svc-s3"]=0

    S3_OUT=$(make_tmp_log)
    set_fail_regex "UPDATE jobs.*id=${S3_JID}([^0-9]|$)"
    reap_bg_processes >"$S3_OUT" 2>&1

    if [[ -n "${BG_PENDING_UPDATES[$S3_JID]+x}" ]]; then
        pass "3: job #$S3_JID recorded in BG_PENDING_UPDATES on DB failure"
        S3_ENTRY="${BG_PENDING_UPDATES[$S3_JID]}"
        IFS='|' read -r S3_EXP_ST S3_NEW_ST S3_END_TS S3_PS_MODE _ <<< "$S3_ENTRY"
        assert_eq "3: pending expected_status=RUNNING" "RUNNING" "$S3_EXP_ST"
        assert_eq "3: pending status=COMPLETED" "COMPLETED" "$S3_NEW_ST"
        assert_eq "3: pending ps_mode=E" "E" "$S3_PS_MODE"
    else
        fail "3: job #$S3_JID missing from BG_PENDING_UPDATES after DB failure"
        S3_END_TS=""
    fi

    assert_eq "3: BG_PIDS cleared after deferral" "0" "${#BG_PIDS[@]}"
    assert_eq "3: BG_JOB_IDS cleared after deferral" "0" "${#BG_JOB_IDS[@]}"
    assert_eq "3: BG_PREV_STATE cleared after deferral" "0" "${#BG_PREV_STATE[@]}"
    assert_eq "3: BG_LAST_CPU cleared after deferral" "0" "${#BG_LAST_CPU[@]}"
    assert_eq "3: BG_IDLE_SINCE cleared after deferral" "0" "${#BG_IDLE_SINCE[@]}"
    assert_eq "3: DB job row stays RUNNING while deferred" "RUNNING" \
        "$(real_db "SELECT status FROM jobs WHERE id=$S3_JID;")"

    # Simulate a live process (PID reuse sentinel) and verify flush does not
    # call wait_for_pid or kill_process_tree.
    sleep 30 &
    SENTINEL_PID=$!
    ORIG_KILL_TREE=$(declare -f kill_process_tree)
    ORIG_WAIT_FOR_PID=$(declare -f wait_for_pid)
    KILL_CALLS=0
    WAIT_CALLS=0
    kill_process_tree() { KILL_CALLS=$((KILL_CALLS + 1)); return 0; }
    wait_for_pid() { WAIT_CALLS=$((WAIT_CALLS + 1)); return 0; }

    # Wait 2s so wall clock differs from the recorded event END_TS.
    sleep 2
    clear_faults
    flush_pending_job_updates >"$S3_OUT" 2>&1
    S3_FLUSH_RC=$?

    eval "$ORIG_KILL_TREE"
    eval "$ORIG_WAIT_FOR_PID"

    assert_eq "3: flush_pending_job_updates returns 0 after recovery" "0" "$S3_FLUSH_RC"
    assert_eq "3: BG_PENDING_UPDATES cleared after recovery" "0" "${#BG_PENDING_UPDATES[@]}"
    assert_eq "3: no kill_process_tree during flush" "0" "$KILL_CALLS"
    assert_eq "3: no wait_for_pid during flush" "0" "$WAIT_CALLS"
    if kill -0 "$SENTINEL_PID" 2>/dev/null; then
        pass "3: sentinel process untouched (no PID-reuse kill)"
    else
        fail "3: sentinel process was killed during flush"
    fi
    kill_pid_tree "$SENTINEL_PID"
    SENTINEL_PID=""

    S3_ROW=$(real_db "SELECT status || '|' || process_state || '|' || ifnull(end_time,'') || '|' || ifnull(duration,'') FROM jobs WHERE id=$S3_JID;")
    if [ -n "$S3_END_TS" ]; then
        S3_EXP_DUR=$(( $(date -d "$S3_END_TS" +%s) - $(date -d "$S3_START_TS" +%s) ))
        assert_eq "3: DB updated with event end_time and duration" \
            "COMPLETED|EXITED|${S3_END_TS}|${S3_EXP_DUR}" "$S3_ROW"
    else
        fail "3: skipped event end_time/duration assertion (missing S3_END_TS)"
    fi

    # 1-second job duration must be 1 (not truncated to 0 by julianday float math).
    S3B_START="2026-12-23 10:00:00"
    S3B_END="2026-12-23 10:00:01"
    S3B_JID=$(insert_row_id "INSERT INTO jobs (service_id, run_id, status, start_time, process_state)
        VALUES ($S3_SID, $S3_RID, 'RUNNING', '$S3B_START', 'RUNNING');")
    record_pending_job_update "$S3B_JID" RUNNING COMPLETED "$S3B_END" E ""
    flush_pending_job_updates >"$S3_OUT" 2>&1
    assert_eq "3: 1s job duration recorded as 1 (no float truncation)" "1" \
        "$(real_db "SELECT duration FROM jobs WHERE id=$S3B_JID;")"
fi

# ===========================================================================
# Scenario 4: flush_pending_job_updates 0-row outcomes & DB error
# ===========================================================================
echo "--- Scenario 4: flush_pending_job_updates 0-row & DB error ---"
reset_db
real_db "INSERT INTO services (container_name, is_active) VALUES ('svc-s4', 1);" || exit 1
S4_SID=$(real_db "SELECT id FROM services WHERE container_name='svc-s4';")
S4_RID=$(insert_row_id "INSERT INTO runs (started_at, status, triggered_by, total_services)
    VALUES (datetime('now', 'localtime'), 'RUNNING', 'auto', 1);")
S4_TS=$(date '+%F %H:%M:%S')
S4_OUT=$(make_tmp_log)

if ! declare -F flush_pending_job_updates >/dev/null 2>&1 || ! declare -F record_pending_job_update >/dev/null 2>&1; then
    fail "4: flush_pending_job_updates or record_pending_job_update is not defined"
else
    # (a) Already target status (non-manual) -> silent unset, rc 0.
    reset_tracking_arrays
    J4A=$(insert_row_id "INSERT INTO jobs (service_id, run_id, status, start_time, process_state)
        VALUES ($S4_SID, $S4_RID, 'COMPLETED', '$S4_TS', 'EXITED');")
    record_pending_job_update "$J4A" RUNNING COMPLETED "$S4_TS" E ""
    flush_pending_job_updates >"$S4_OUT" 2>&1
    assert_eq "4(a): already target status returns 0" "0" "$?"
    assert_eq "4(a): already target status cleared" "0" "${#BG_PENDING_UPDATES[@]}"
    assert_eq "4(a): no [Warning] logged" "0" "$(grep -c '\[Warning\]' "$S4_OUT")"

    # (b1) Conflict status (COMPLETED vs target FAILED) -> [Warning] + unset.
    reset_tracking_arrays
    J4B1=$(insert_row_id "INSERT INTO jobs (service_id, run_id, status, start_time, process_state)
        VALUES ($S4_SID, $S4_RID, 'COMPLETED', '$S4_TS', 'EXITED');")
    record_pending_job_update "$J4B1" RUNNING FAILED "$S4_TS" E "Late failure"
    flush_pending_job_updates >"$S4_OUT" 2>&1
    assert_eq "4(b1): conflict status returns 0" "0" "$?"
    assert_eq "4(b1): conflict status cleared" "0" "${#BG_PENDING_UPDATES[@]}"
    assert_eq "4(b1): conflict status untouched in DB" "COMPLETED" \
        "$(real_db "SELECT status FROM jobs WHERE id=$J4B1;")"
    [ "$(grep -c '\[Warning\]' "$S4_OUT")" -ge 1 ] \
        && pass "4(b1): conflict status logs [Warning]" \
        || fail "4(b1): conflict status missing [Warning]"

    # (b2) MANUAL_RUNNING -> [Warning] + unset, row untouched.
    reset_tracking_arrays
    J4B2=$(insert_row_id "INSERT INTO jobs (service_id, run_id, status, start_time, process_state)
        VALUES ($S4_SID, NULL, 'RUNNING', '$S4_TS', 'MANUAL_RUNNING');")
    record_pending_job_update "$J4B2" RUNNING FAILED "$S4_TS" E "Should skip manual"
    flush_pending_job_updates >"$S4_OUT" 2>&1
    assert_eq "4(b2): MANUAL_RUNNING returns 0" "0" "$?"
    assert_eq "4(b2): MANUAL_RUNNING cleared" "0" "${#BG_PENDING_UPDATES[@]}"
    assert_eq "4(b2): MANUAL_RUNNING row untouched" "RUNNING|MANUAL_RUNNING" \
        "$(real_db "SELECT status || '|' || process_state FROM jobs WHERE id=$J4B2;")"
    [ "$(grep -c '\[Warning\]' "$S4_OUT")" -ge 1 ] \
        && pass "4(b2): MANUAL_RUNNING logs [Warning]" \
        || fail "4(b2): MANUAL_RUNNING missing [Warning]"

    # (b3) MANUAL_UNKNOWN (even when status matches target) -> [Warning] + unset, row untouched.
    reset_tracking_arrays
    J4B3=$(insert_row_id "INSERT INTO jobs (service_id, run_id, status, start_time, process_state)
        VALUES ($S4_SID, NULL, 'ORPHANED', '$S4_TS', 'MANUAL_UNKNOWN');")
    record_pending_job_update "$J4B3" ORPHANED ORPHANED "$S4_TS" - "Should skip manual unknown"
    flush_pending_job_updates >"$S4_OUT" 2>&1
    assert_eq "4(b3): MANUAL_UNKNOWN returns 0" "0" "$?"
    assert_eq "4(b3): MANUAL_UNKNOWN cleared" "0" "${#BG_PENDING_UPDATES[@]}"
    assert_eq "4(b3): MANUAL_UNKNOWN row untouched" "ORPHANED|MANUAL_UNKNOWN" \
        "$(real_db "SELECT status || '|' || process_state FROM jobs WHERE id=$J4B3;")"
    [ "$(grep -c '\[Warning\]' "$S4_OUT")" -ge 1 ] \
        && pass "4(b3): MANUAL_UNKNOWN logs [Warning]" \
        || fail "4(b3): MANUAL_UNKNOWN missing [Warning]"

    # (b4) Deleted row -> [Warning] + unset.
    reset_tracking_arrays
    record_pending_job_update 999999 RUNNING FAILED "$S4_TS" E "Deleted"
    flush_pending_job_updates >"$S4_OUT" 2>&1
    assert_eq "4(b4): deleted row returns 0" "0" "$?"
    assert_eq "4(b4): deleted row cleared" "0" "${#BG_PENDING_UPDATES[@]}"
    [ "$(grep -c '\[Warning\]' "$S4_OUT")" -ge 1 ] \
        && pass "4(b4): deleted row logs [Warning]" \
        || fail "4(b4): deleted row missing [Warning]"

    # (c1) DB error (non-zero exit) keeps pending and returns 1.
    reset_tracking_arrays
    J4C1=$(insert_row_id "INSERT INTO jobs (service_id, run_id, status, start_time, process_state)
        VALUES ($S4_SID, $S4_RID, 'RUNNING', '$S4_TS', 'RUNNING');")
    record_pending_job_update "$J4C1" RUNNING COMPLETED "$S4_TS" E ""
    : > "$FAULT_DIR/fail_all"
    flush_pending_job_updates >"$S4_OUT" 2>&1
    RC4C1=$?
    clear_faults
    assert_eq "4(c1): DB error returns 1" "1" "$RC4C1"
    assert_eq "4(c1): DB error keeps pending item" "1" "${#BG_PENDING_UPDATES[@]}"

    # (c2) expected_status=RUNNING does NOT overwrite ORPHANED row (conflict).
    reset_tracking_arrays
    J4C2=$(insert_row_id "INSERT INTO jobs (service_id, run_id, status, start_time, process_state)
        VALUES ($S4_SID, $S4_RID, 'ORPHANED', '$S4_TS', 'UNKNOWN');")
    record_pending_job_update "$J4C2" RUNNING TIMEOUT "$S4_TS" - "Stale auto-expired"
    flush_pending_job_updates >"$S4_OUT" 2>&1
    assert_eq "4(c2): expected=RUNNING vs ORPHANED returns 0" "0" "$?"
    assert_eq "4(c2): expected=RUNNING vs ORPHANED cleared" "0" "${#BG_PENDING_UPDATES[@]}"
    assert_eq "4(c2): expected=RUNNING does not overwrite ORPHANED" "ORPHANED" \
        "$(real_db "SELECT status FROM jobs WHERE id=$J4C2;")"
    [ "$(grep -c '\[Warning\]' "$S4_OUT")" -ge 1 ] \
        && pass "4(c2): expected=RUNNING vs ORPHANED logs [Warning]" \
        || fail "4(c2): expected=RUNNING vs ORPHANED missing [Warning]"

    # (c3) expected_status=ORPHANED updates ORPHANED row and preserves process_state when ps_mode='-'.
    reset_tracking_arrays
    J4C3=$(insert_row_id "INSERT INTO jobs (service_id, run_id, status, start_time, process_state)
        VALUES ($S4_SID, $S4_RID, 'ORPHANED', '$S4_TS', 'UNKNOWN');")
    record_pending_job_update "$J4C3" ORPHANED TIMEOUT "$S4_TS" - "Stale auto-expired"
    flush_pending_job_updates >"$S4_OUT" 2>&1
    assert_eq "4(c3): expected=ORPHANED updates ORPHANED rc=0" "0" "$?"
    assert_eq "4(c3): expected=ORPHANED cleared" "0" "${#BG_PENDING_UPDATES[@]}"
    assert_eq "4(c3): expected=ORPHANED row updated preserving process_state" "TIMEOUT|UNKNOWN" \
        "$(real_db "SELECT status || '|' || process_state FROM jobs WHERE id=$J4C3;")"

    # (c4) expected_status=ORPHANED does NOT overwrite RUNNING row.
    reset_tracking_arrays
    J4C4=$(insert_row_id "INSERT INTO jobs (service_id, run_id, status, start_time, process_state)
        VALUES ($S4_SID, $S4_RID, 'RUNNING', '$S4_TS', 'RUNNING');")
    record_pending_job_update "$J4C4" ORPHANED TIMEOUT "$S4_TS" - "Stale auto-expired"
    flush_pending_job_updates >"$S4_OUT" 2>&1
    assert_eq "4(c4): expected=ORPHANED vs RUNNING cleared" "0" "${#BG_PENDING_UPDATES[@]}"
    assert_eq "4(c4): expected=ORPHANED does not overwrite RUNNING" "RUNNING" \
        "$(real_db "SELECT status FROM jobs WHERE id=$J4C4;")"
    [ "$(grep -c '\[Warning\]' "$S4_OUT")" -ge 1 ] \
        && pass "4(c4): expected=ORPHANED vs RUNNING logs [Warning]" \
        || fail "4(c4): expected=ORPHANED vs RUNNING missing [Warning]"
fi

# ===========================================================================
# Scenario 5: Stale auto-expire pending exclusion & TIMEOUT write failure
# ===========================================================================
echo "--- Scenario 5: Stale auto-expire pending exclusion & TIMEOUT failure ---"
outside_window_times

# Sub-case 5(a) & 5(b): live process killed, TIMEOUT write fails, pending item
# excluded from repeated auto-expire, initial end_time preserved after recovery.
reset_db
enable_query_log
real_db "INSERT INTO services (container_name, is_active) VALUES ('svc-s5b', 0);" || exit 1
S5B_SID=$(real_db "SELECT id FROM services WHERE container_name='svc-s5b';")
S5B_RID=$(insert_row_id "INSERT INTO runs (started_at, status, triggered_by, total_services)
    VALUES (datetime('now', 'localtime', '-10 minutes'), 'COMPLETED', 'auto', 1);")
sleep 60 &
S5B_PID=$!
S5B_ST=$(get_pid_starttime "$S5B_PID")
track_live_pid "$S5B_PID" "$S5B_ST"
S5B_JID=$(insert_row_id "INSERT INTO jobs (service_id, run_id, status, start_time, pid, pid_starttime, process_state)
    VALUES ($S5B_SID, $S5B_RID, 'RUNNING', datetime('now', 'localtime', '-30 seconds'), $S5B_PID, $S5B_ST, 'RUNNING');")
S5B_LOG=$(make_tmp_log)
set_fail_regex "UPDATE jobs.*status='TIMEOUT'.*id=${S5B_JID}([^0-9]|$)"

START_TIME="$OW_START" END_TIME="$OW_END" CHECK_INTERVAL=2 \
    JOB_TIMEOUT_SEC=1 JOB_IDLE_TIMEOUT=0 \
    "$SCHEDULER" >"$S5B_LOG" 2>&1 &
SCHED_PID=$!

if ! poll_grep "$FAULT_DIR/queries.log" "FAULT\(.*UPDATE jobs.*status='TIMEOUT'.*id=${S5B_JID}([^0-9]|$)" 20; then
    fail "5(b): did not observe failed TIMEOUT update for stale job id=$S5B_JID"
else
    # Let 2+ more check intervals run with fault still active to test 5(a) exclusion.
    sleep 5
    S5B_EXP_COUNT=$(grep -c "Expiring stale job id=${S5B_JID}" "$S5B_LOG" || true)
    assert_eq "5(a)/(b): Expiring stale job id=$S5B_JID logged exactly once while pending" "1" "$S5B_EXP_COUNT"
    if verify_pid_identity "$S5B_PID" "$S5B_ST" 2>/dev/null; then
        fail "5(b): stale job PID=$S5B_PID still alive after expire"
    else
        pass "5(b): stale job PID=$S5B_PID killed on first expire"
    fi
    assert_eq "5(b): DB row stays RUNNING while deferred" "RUNNING" \
        "$(real_db "SELECT status FROM jobs WHERE id=$S5B_JID;")"
    S5B_FIRST_END=$(extract_first_fault_end_ts "$S5B_JID")
    sleep 2
    rm -f "$FAULT_DIR/fail_regex"
    if poll_db "SELECT status FROM jobs WHERE id=$S5B_JID;" "TIMEOUT" 15; then
        pass "5(b): stale job recovered to TIMEOUT"
        S5B_EXP_COUNT_AFTER=$(grep -c "Expiring stale job id=${S5B_JID}" "$S5B_LOG" || true)
        assert_eq "5(a)/(b): Expiring stale job id=$S5B_JID still logged exactly once after recovery" \
            "1" "$S5B_EXP_COUNT_AFTER"
        if [ -n "$S5B_FIRST_END" ]; then
            assert_eq "5(b): initial end_time preserved after recovery" "$S5B_FIRST_END" \
                "$(real_db "SELECT end_time FROM jobs WHERE id=$S5B_JID;")"
        else
            fail "5(b): initial UPDATE jobs query did not stamp fixed end_time='YYYY-MM-DD HH:MM:SS'"
        fi
    else
        fail "5(b): stale job did not recover to TIMEOUT after fault cleared"
    fi
fi
stop_scheduler
if verify_pid_identity "$S5B_PID" "$S5B_ST" 2>/dev/null; then
    kill_pid_tree "$S5B_PID"
fi
untrack_live_pid "$S5B_PID"

# Sub-case 5(c): identity mismatch (ORPHANED) & missing pid_starttime (RUNNING)
# skip kill, defer TIMEOUT with original status, preserve initial end_time.
reset_db
enable_query_log
real_db "INSERT INTO services (container_name, is_active) VALUES ('svc-s5c1', 0), ('svc-s5c2', 0);" || exit 1
S5C1_SID=$(real_db "SELECT id FROM services WHERE container_name='svc-s5c1';")
S5C2_SID=$(real_db "SELECT id FROM services WHERE container_name='svc-s5c2';")
S5C_RID=$(insert_row_id "INSERT INTO runs (started_at, status, triggered_by, total_services)
    VALUES (datetime('now', 'localtime', '-10 minutes'), 'COMPLETED', 'auto', 2);")
sleep 60 &
SENTINEL_PID=$!
S5C_LOG=$(make_tmp_log)

START_TIME="$OW_START" END_TIME="$OW_END" CHECK_INTERVAL=2 \
    JOB_TIMEOUT_SEC=1 JOB_IDLE_TIMEOUT=0 \
    "$SCHEDULER" >"$S5C_LOG" 2>&1 &
SCHED_PID=$!

if ! poll_grep "$S5C_LOG" "Outside working hours" 15; then
    fail "5(c): scheduler did not reach main loop"
else
    # Insert after startup so startup recovery does not convert S5C2_JID to ORPHANED.
    S5C1_JID=$(insert_row_id "INSERT INTO jobs (service_id, run_id, status, start_time, pid, pid_starttime, process_state)
        VALUES ($S5C1_SID, $S5C_RID, 'ORPHANED', datetime('now', 'localtime', '-30 seconds'), $SENTINEL_PID, 123456789, 'UNKNOWN');")
    S5C2_JID=$(insert_row_id "INSERT INTO jobs (service_id, run_id, status, start_time, pid, pid_starttime, process_state)
        VALUES ($S5C2_SID, $S5C_RID, 'RUNNING', datetime('now', 'localtime', '-30 seconds'), $SENTINEL_PID, NULL, 'RUNNING');")
    set_fail_regex "UPDATE jobs.*status='TIMEOUT'.*id=(${S5C1_JID}|${S5C2_JID})([^0-9]|$)"

    if ! poll_grep "$FAULT_DIR/queries.log" "FAULT\(.*UPDATE jobs.*status='TIMEOUT'.*id=${S5C1_JID}([^0-9]|$)" 20 ||
       ! poll_grep "$FAULT_DIR/queries.log" "FAULT\(.*UPDATE jobs.*status='TIMEOUT'.*id=${S5C2_JID}([^0-9]|$)" 20; then
        fail "5(c): did not observe failed TIMEOUT updates for both jobs"
    else
        sleep 5
        assert_eq "5(c1): ORPHANED mismatch Expiring log exactly once" "1" \
            "$(grep -c "Expiring stale job id=${S5C1_JID}" "$S5C_LOG" || true)"
        assert_eq "5(c2): RUNNING missing-starttime Expiring log exactly once" "1" \
            "$(grep -c "Expiring stale job id=${S5C2_JID}" "$S5C_LOG" || true)"
        assert_eq "5(c1): ORPHANED row stays ORPHANED while deferred" "ORPHANED" \
            "$(real_db "SELECT status FROM jobs WHERE id=$S5C1_JID;")"
        assert_eq "5(c2): RUNNING row stays RUNNING while deferred" "RUNNING" \
            "$(real_db "SELECT status FROM jobs WHERE id=$S5C2_JID;")"
        if kill -0 "$SENTINEL_PID" 2>/dev/null; then
            pass "5(c): sentinel process untouched (kills skipped)"
        else
            fail "5(c): sentinel process was killed"
        fi
        S5C1_FIRST_END=$(extract_first_fault_end_ts "$S5C1_JID")
        S5C2_FIRST_END=$(extract_first_fault_end_ts "$S5C2_JID")
        sleep 2
        rm -f "$FAULT_DIR/fail_regex"
        if poll_db "SELECT status FROM jobs WHERE id=$S5C1_JID;" "TIMEOUT" 15 &&
           poll_db "SELECT status FROM jobs WHERE id=$S5C2_JID;" "TIMEOUT" 15; then
            pass "5(c): both skipped-kill stale jobs recovered to TIMEOUT"
            assert_eq "5(c1): ORPHANED mismatch Expiring log still once" "1" \
                "$(grep -c "Expiring stale job id=${S5C1_JID}" "$S5C_LOG" || true)"
            assert_eq "5(c2): RUNNING missing-starttime Expiring log still once" "1" \
                "$(grep -c "Expiring stale job id=${S5C2_JID}" "$S5C_LOG" || true)"
            if [ -n "$S5C1_FIRST_END" ] && [ -n "$S5C2_FIRST_END" ]; then
                assert_eq "5(c1): ORPHANED initial end_time preserved" "$S5C1_FIRST_END" \
                    "$(real_db "SELECT end_time FROM jobs WHERE id=$S5C1_JID;")"
                assert_eq "5(c2): RUNNING initial end_time preserved" "$S5C2_FIRST_END" \
                    "$(real_db "SELECT end_time FROM jobs WHERE id=$S5C2_JID;")"
            else
                fail "5(c): initial UPDATE jobs queries did not stamp fixed end_time='YYYY-MM-DD HH:MM:SS'"
            fi
        else
            fail "5(c): skipped-kill stale jobs did not recover to TIMEOUT"
        fi
    fi
fi
stop_scheduler
kill_pid_tree "$SENTINEL_PID"
SENTINEL_PID=""

# Sub-case 5(d): valid JID + valid_job failure branch (invalid service name)
# defers TIMEOUT with original status; exact error log printed once; end_time preserved.
reset_db
enable_query_log
real_db "INSERT INTO services (container_name, is_active) VALUES ('bad service!', 0);" || exit 1
S5D_SID=$(real_db "SELECT id FROM services WHERE container_name='bad service!';")
S5D_RID=$(insert_row_id "INSERT INTO runs (started_at, status, triggered_by, total_services)
    VALUES (datetime('now', 'localtime', '-10 minutes'), 'COMPLETED', 'auto', 1);")
S5D_LOG=$(make_tmp_log)

START_TIME="$OW_START" END_TIME="$OW_END" CHECK_INTERVAL=2 \
    JOB_TIMEOUT_SEC=1 JOB_IDLE_TIMEOUT=0 \
    "$SCHEDULER" >"$S5D_LOG" 2>&1 &
SCHED_PID=$!

if ! poll_grep "$S5D_LOG" "Outside working hours" 15; then
    fail "5(d): scheduler did not reach main loop"
else
    S5D_JID=$(insert_row_id "INSERT INTO jobs (service_id, run_id, status, start_time, pid, pid_starttime, process_state)
        VALUES ($S5D_SID, $S5D_RID, 'RUNNING', datetime('now', 'localtime', '-30 seconds'), NULL, NULL, 'RUNNING');")
    set_fail_regex "UPDATE jobs.*status='TIMEOUT'.*id=${S5D_JID}([^0-9]|$)"
    S5D_MSG="Job id=${S5D_JID} has an invalid service name, PID or starttime. Expiring it without kill."

    if ! poll_grep "$FAULT_DIR/queries.log" "FAULT\(.*UPDATE jobs.*status='TIMEOUT'.*id=${S5D_JID}([^0-9]|$)" 20; then
        fail "5(d): did not observe failed TIMEOUT update for invalid-job id=$S5D_JID"
    else
        sleep 5
        assert_eq "5(d): invalid-job error log printed exactly once while pending" "1" \
            "$(grep -cF "$S5D_MSG" "$S5D_LOG" || true)"
        assert_eq "5(d): invalid-job row stays RUNNING while deferred" "RUNNING" \
            "$(real_db "SELECT status FROM jobs WHERE id=$S5D_JID;")"
        S5D_FIRST_END=$(extract_first_fault_end_ts "$S5D_JID")
        sleep 2
        rm -f "$FAULT_DIR/fail_regex"
        if poll_db "SELECT status FROM jobs WHERE id=$S5D_JID;" "TIMEOUT" 15; then
            pass "5(d): invalid-job recovered to TIMEOUT"
            assert_eq "5(d): invalid-job error log still exactly once after recovery" "1" \
                "$(grep -cF "$S5D_MSG" "$S5D_LOG" || true)"
            if [ -n "$S5D_FIRST_END" ]; then
                assert_eq "5(d): invalid-job initial end_time preserved" "$S5D_FIRST_END" \
                    "$(real_db "SELECT end_time FROM jobs WHERE id=$S5D_JID;")"
            else
                fail "5(d): initial UPDATE jobs query did not stamp fixed end_time='YYYY-MM-DD HH:MM:SS'"
            fi
        else
            fail "5(d): invalid-job did not recover to TIMEOUT after fault cleared"
        fi
    fi
fi
stop_scheduler

# ===========================================================================
# Scenario 6: Cycle close deferral & PENDING_CLOSE_RUN_ID / PENDING_CLOSE_STATUS
# ===========================================================================
echo "--- Scenario 6: Cycle close deferral and PENDING_CLOSE preservation ---"

# 6(a1): run_can_close_naturally passes, run_close COMPLETED fails -> block new run/job, then close COMPLETED.
reset_db
enable_query_log
real_db "INSERT INTO services (container_name, is_active, max_attempts_per_window) VALUES ('svc-s6a1', 1, 3);" || exit 1
S6A1_EXEC=$(make_exec 'sleep 1; exit 1')
S6A1_LOG=$(make_tmp_log)
set_fail_regex "UPDATE runs SET.*status='COMPLETED'"

START_TIME=00:00 END_TIME=23:59 CHECK_INTERVAL=2 \
    RESOURCE_THRESHOLD=100 MAX_CONCURRENT_JOBS=2 JOB_IDLE_TIMEOUT=0 \
    JOB_TIMEOUT_SEC=60 JOB_EXECUTABLE="$S6A1_EXEC" \
    "$SCHEDULER" >"$S6A1_LOG" 2>&1 &
SCHED_PID=$!

if ! poll_grep "$FAULT_DIR/queries.log" "FAULT\(.*UPDATE runs SET.*status='COMPLETED'" 25; then
    fail "6(a1): did not observe failed run_close COMPLETED"
else
    sleep 5
    assert_eq "6(a1): run #1 stays RUNNING while deferred" "RUNNING" \
        "$(real_db "SELECT status FROM runs WHERE id=1;")"
    assert_eq "6(a1): no new run opened while deferred" "1" \
        "$(real_db "SELECT COUNT(*) FROM runs;")"
    assert_eq "6(a1): no retry job started while deferred" "1" \
        "$(real_db "SELECT COUNT(*) FROM jobs;")"
    rm -f "$FAULT_DIR/fail_regex"
    if poll_db "SELECT status FROM runs WHERE id=1;" "COMPLETED" 15; then
        pass "6(a1): run #1 closed COMPLETED after recovery"
    else
        fail "6(a1): run #1 did not close COMPLETED (got '$(real_db "SELECT status FROM runs WHERE id=1;")')"
    fi
fi
stop_scheduler

# Helper to set up 6(a2): open R_NEW (id=2) with active svc-a (exits 1 after 1s),
# and plant stale ORPHANED JID_OLD in R_OLD (id=1) whose TIMEOUT write fails.
# Sets global S6_OLD_JID, S6_NEW_RID, S6_LOG.
start_a2_deferred_completed() {
    local interval="$1" start_t="$2" end_t="$3"
    reset_db
    enable_query_log
    real_db "INSERT INTO services (container_name, is_active, max_attempts_per_window) VALUES ('svc-old', 0, 3), ('svc-a', 1, 3);" || exit 1
    local old_sid
    old_sid=$(real_db "SELECT id FROM services WHERE container_name='svc-old';")
    insert_row_id "INSERT INTO runs (started_at, status, triggered_by, total_services)
        VALUES (datetime('now', 'localtime', '-1 hour'), 'COMPLETED', 'auto', 1);" >/dev/null || exit 1
    S6_OLD_JID=""
    S6_NEW_RID=""
    local exec_fail
    exec_fail=$(make_exec 'sleep 2; exit 1')
    S6_LOG=$(make_tmp_log)

    START_TIME="$start_t" END_TIME="$end_t" CHECK_INTERVAL="$interval" \
        RESOURCE_THRESHOLD=100 MAX_CONCURRENT_JOBS=2 JOB_IDLE_TIMEOUT=0 \
        JOB_TIMEOUT_SEC=5 JOB_EXECUTABLE="$exec_fail" \
        "$SCHEDULER" >"$S6_LOG" 2>&1 &
    SCHED_PID=$!

    # Wait until R_NEW (id=2) is opened and svc-a has started.
    if ! poll_db "SELECT COUNT(*) FROM runs WHERE id > 1 AND status='RUNNING';" "1" 20; then
        return 1
    fi
    S6_NEW_RID=$(real_db "SELECT id FROM runs WHERE id > 1 ORDER BY id DESC LIMIT 1;")
    if ! poll_db "SELECT COUNT(*) FROM jobs WHERE run_id=$S6_NEW_RID AND status='RUNNING';" "1" 15; then
        return 1
    fi
    local svc_jid
    svc_jid=$(real_db "SELECT id FROM jobs WHERE run_id=$S6_NEW_RID LIMIT 1;")
    # Plant stale ORPHANED job in R_OLD and fault only its TIMEOUT update.
    S6_OLD_JID=$(insert_row_id "INSERT INTO jobs (service_id, run_id, status, start_time, pid, pid_starttime, process_state)
        VALUES ($old_sid, 1, 'ORPHANED', datetime('now', 'localtime', '-60 seconds'), NULL, NULL, 'UNKNOWN');")
    set_fail_regex "UPDATE jobs.*id=${S6_OLD_JID}([^0-9]|$)"

    # Wait until JID_OLD hits failed TIMEOUT update AND svc-a finished FAILED.
    poll_grep "$FAULT_DIR/queries.log" "FAULT\(.*UPDATE jobs.*id=${S6_OLD_JID}([^0-9]|$)" 25 || return 1
    poll_db "SELECT status FROM jobs WHERE id=$svc_jid;" "FAILED" 15 || return 1
    # Wait for run_can_close_naturally check that ran AFTER svc-a's FAILED update.
    local fail_line
    fail_line=$(LC_ALL=C grep -nE "QUERY \| UPDATE jobs.*status='FAILED'.*id=${svc_jid}([^0-9]|$)" "$FAULT_DIR/queries.log" 2>/dev/null | head -n 1 | cut -d: -f1)
    fail_line="${fail_line:-0}"
    local deadline=$(( $(date +%s) + 25 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if tail -n +"$((fail_line + 1))" "$FAULT_DIR/queries.log" 2>/dev/null |
            LC_ALL=C grep -Eq "SELECT COUNT\(\*\) FROM jobs WHERE run_id=${S6_NEW_RID} AND status='RUNNING'"; then
            return 0
        fi
        sleep 0.2
    done
    return 1
}

# 6(a2) base: other cycle's pending job defers COMPLETED close & blocks new run/job.
if start_a2_deferred_completed 2 00:00 23:59; then
    sleep 5
    assert_eq "6(a2): run #$S6_NEW_RID stays RUNNING while other cycle's job is pending" "RUNNING" \
        "$(real_db "SELECT status FROM runs WHERE id=$S6_NEW_RID;")"
    assert_eq "6(a2): no new run opened while deferred" "2" \
        "$(real_db "SELECT COUNT(*) FROM runs;")"
    assert_eq "6(a2): no retry job started for svc-a while deferred" "1" \
        "$(real_db "SELECT COUNT(*) FROM jobs WHERE run_id=$S6_NEW_RID;")"
    rm -f "$FAULT_DIR/fail_regex"
    if poll_db "SELECT status FROM runs WHERE id=$S6_NEW_RID;" "COMPLETED" 15 &&
       poll_db "SELECT status FROM jobs WHERE id=$S6_OLD_JID;" "TIMEOUT" 15; then
        pass "6(a2): pending job resolved and run #$S6_NEW_RID closed COMPLETED"
    else
        fail "6(a2): after recovery expected run=COMPLETED/old=TIMEOUT (got '$(real_db "SELECT status FROM runs WHERE id=$S6_NEW_RID;")'/'$(real_db "SELECT status FROM jobs WHERE id=$S6_OLD_JID;")')"
    fi
else
    fail "6(a2): setup failed to reach deferred COMPLETED state"
fi
stop_scheduler

# 6(a2)(1): DB recovers, then SIGTERM during RETRY_WAIT -> flush + close COMPLETED, exit 0.
if start_a2_deferred_completed 15 00:00 23:59; then
    # Confirm deferred state before signaling.
    assert_eq "6(a2)(1) pre: run #$S6_NEW_RID still RUNNING" "RUNNING" \
        "$(real_db "SELECT status FROM runs WHERE id=$S6_NEW_RID;")"
    assert_eq "6(a2)(1) pre: old job #$S6_OLD_JID still ORPHANED" "ORPHANED" \
        "$(real_db "SELECT status FROM jobs WHERE id=$S6_OLD_JID;")"
    poll_sleep_child "$SCHED_PID" 10 || true
    # Recover DB while scheduler sleeps in RETRY_WAIT, then immediately send SIGTERM.
    rm -f "$FAULT_DIR/fail_regex"
    sleep 0.2
    kill -TERM "$SCHED_PID" 2>/dev/null || true
    if wait_scheduler_exit 10; then
        assert_eq "6(a2)(1): exit code 0" "0" "$SCHED_WAIT_RC"
        assert_eq "6(a2)(1): old job flushed to TIMEOUT" "TIMEOUT" \
            "$(real_db "SELECT status FROM jobs WHERE id=$S6_OLD_JID;")"
        assert_eq "6(a2)(1): run #$S6_NEW_RID closed COMPLETED (not ABORTED/PARTIAL)" "COMPLETED" \
            "$(real_db "SELECT status FROM runs WHERE id=$S6_NEW_RID;")"
    else
        fail "6(a2)(1): scheduler did not exit within 10s of SIGTERM"
    fi
else
    fail "6(a2)(1): setup failed to reach deferred COMPLETED state"
fi
stop_scheduler

# 6(a2)(2): DB stays failing, SIGTERM -> no run_close (stays RUNNING), [Error], exit 1.
if start_a2_deferred_completed 15 00:00 23:59; then
    assert_eq "6(a2)(2) pre: run #$S6_NEW_RID still RUNNING" "RUNNING" \
        "$(real_db "SELECT status FROM runs WHERE id=$S6_NEW_RID;")"
    poll_sleep_child "$SCHED_PID" 10 || true
    Q_LINES_BEFORE=$(wc -l < "$FAULT_DIR/queries.log")
    kill -TERM "$SCHED_PID" 2>/dev/null || true
    if wait_scheduler_exit 10; then
        assert_eq "6(a2)(2): exit code 1 when pending flush fails on shutdown" "1" "$SCHED_WAIT_RC"
        [ "$(grep -c '\[Error\] Shutdown incomplete:' "$S6_LOG" || true)" -ge 1 ] \
            && pass "6(a2)(2): [Error] Shutdown incomplete: logged on shutdown flush failure" \
            || fail "6(a2)(2): missing [Error] Shutdown incomplete: log on shutdown flush failure"
        assert_eq "6(a2)(2): run #$S6_NEW_RID stays RUNNING (not overwritten)" "RUNNING" \
            "$(real_db "SELECT status FROM runs WHERE id=$S6_NEW_RID;")"
        assert_eq "6(a2)(2): old job stays ORPHANED" "ORPHANED" \
            "$(real_db "SELECT status FROM jobs WHERE id=$S6_OLD_JID;")"
        RUN_CLOSE_CALLS=$(tail -n +"$((Q_LINES_BEFORE + 1))" "$FAULT_DIR/queries.log" |
            grep -cE "UPDATE runs SET.*WHERE id=${S6_NEW_RID}([^0-9]|$)" || true)
        assert_eq "6(a2)(2): run_close not called on shutdown flush failure" "0" "$RUN_CLOSE_CALLS"
    else
        fail "6(a2)(2): scheduler did not exit within 10s of SIGTERM"
    fi
else
    fail "6(a2)(2): setup failed to reach deferred COMPLETED state"
fi
stop_scheduler

# 6(a2)(3): Window closes while PENDING_CLOSE_RUN_ID (COMPLETED) is deferred;
# after DB recovers, run closes COMPLETED (not PARTIAL).
align_minute_for_window_close
S6A23_START=$(date -d '5 minutes ago' '+%H:%M')
S6A23_END_TS=$(date -d '1 minute' '+%F %H:%M:00')
S6A23_END=$(date -d "$S6A23_END_TS" '+%H:%M')
S6A23_END_EPOCH=$(date -d "$S6A23_END_TS" +%s)
if start_a2_deferred_completed 2 "$S6A23_START" "$S6A23_END"; then
    assert_eq "6(a2)(3) pre: run #$S6_NEW_RID deferred as RUNNING before window close" "RUNNING" \
        "$(real_db "SELECT status FROM runs WHERE id=$S6_NEW_RID;")"
    # Wait for wall clock to cross S6A23_END_EPOCH (midnight-safe epoch comparison).
    S6A23_DEADLINE=$(( $(date +%s) + 75 ))
    S6A23_CROSSED=0
    while [ "$(date +%s)" -lt "$S6A23_DEADLINE" ]; do
        if [ "$(date +%s)" -ge "$S6A23_END_EPOCH" ]; then
            S6A23_CROSSED=1
            break
        fi
        sleep 1
    done
    if [ "$S6A23_CROSSED" -eq 1 ]; then
        pass "6(a2)(3): wall clock crossed window end $S6A23_END (epoch=$S6A23_END_EPOCH)"
        sleep 3
        assert_eq "6(a2)(3) mid: run #$S6_NEW_RID still RUNNING after window close while fault active" "RUNNING" \
            "$(real_db "SELECT status FROM runs WHERE id=$S6_NEW_RID;")"
        rm -f "$FAULT_DIR/fail_regex"
        if poll_db "SELECT status FROM runs WHERE id=$S6_NEW_RID;" "COMPLETED" 15 &&
           poll_db "SELECT status FROM jobs WHERE id=$S6_OLD_JID;" "TIMEOUT" 15; then
            pass "6(a2)(3): run #$S6_NEW_RID closed COMPLETED (not PARTIAL) after window close & recovery"
        else
            fail "6(a2)(3): expected COMPLETED after window close & recovery, got '$(real_db "SELECT status FROM runs WHERE id=$S6_NEW_RID;")'"
        fi
    else
        fail "6(a2)(3): timed out waiting for wall clock to reach window end $S6A23_END (epoch=$S6A23_END_EPOCH, now=$(date +%s))"
        rm -f "$FAULT_DIR/fail_regex"
    fi
else
    fail "6(a2)(3): setup failed to reach deferred COMPLETED state before window close"
fi
stop_scheduler

# 6(b): Window close decides PARTIAL, run_close fails (deferred), DB recovers,
# SIGTERM arrives during RETRY_WAIT -> closes PARTIAL (not ABORTED), exit 0.
reset_db
enable_query_log
real_db "INSERT INTO services (container_name, is_active) VALUES ('svc-s6b', 1);" || exit 1
S6B_EXEC=$(make_exec 'sleep 120; exit 0')
S6B_LOG=$(make_tmp_log)
align_minute_for_window_close
S6B_START=$(date -d '5 minutes ago' '+%H:%M')
S6B_END=$(date -d '1 minute' '+%H:%M')
set_fail_regex "UPDATE runs SET.*status='PARTIAL'"

START_TIME="$S6B_START" END_TIME="$S6B_END" CHECK_INTERVAL=12 \
    RESOURCE_THRESHOLD=100 MAX_CONCURRENT_JOBS=2 JOB_IDLE_TIMEOUT=0 \
    JOB_TIMEOUT_SEC=180 JOB_EXECUTABLE="$S6B_EXEC" \
    "$SCHEDULER" >"$S6B_LOG" 2>&1 &
SCHED_PID=$!

if ! poll_db "SELECT COUNT(*) FROM runs WHERE status='RUNNING';" "1" 20; then
    fail "6(b): run did not open before window close"
else
    S6B_RID=$(real_db "SELECT id FROM runs WHERE status='RUNNING' ORDER BY id DESC LIMIT 1;")
    if ! poll_grep "$FAULT_DIR/queries.log" "FAULT\(.*UPDATE runs SET.*status='PARTIAL'" 75; then
        fail "6(b): did not observe failed run_close PARTIAL after window close"
    else
        assert_eq "6(b) pre: run #$S6B_RID stays RUNNING while PARTIAL close deferred" "RUNNING" \
            "$(real_db "SELECT status FROM runs WHERE id=$S6B_RID;")"
        poll_sleep_child "$SCHED_PID" 10 || true
        rm -f "$FAULT_DIR/fail_regex"
        sleep 0.2
        kill -TERM "$SCHED_PID" 2>/dev/null || true
        if wait_scheduler_exit 10; then
            assert_eq "6(b): exit code 0 on SIGTERM after DB recovery" "0" "$SCHED_WAIT_RC"
            assert_eq "6(b): run #$S6B_RID closed PARTIAL (not ABORTED)" "PARTIAL" \
                "$(real_db "SELECT status FROM runs WHERE id=$S6B_RID;")"
        else
            fail "6(b): scheduler did not exit within 10s of SIGTERM"
        fi
    fi
fi
stop_scheduler

# ===========================================================================
# Scenario 7: Startup recovery failure propagation & retry
# ===========================================================================
echo "--- Scenario 7: Startup recovery failure propagation & retry ---"
reset_db
# shellcheck source=bin/scheduler.sh
source "$SCHEDULER" --no-run
real_db "INSERT INTO services (container_name, is_active, max_attempts_per_window) VALUES ('svc-s7', 1, 3);" || exit 1

# 7(a): list query failure returns non-zero (1).
set_fail_regex "SELECT id FROM runs WHERE status='RUNNING';"
if run_recover_stale >/dev/null 2>&1; then
    fail "7(a): run_recover_stale returned 0 on list query failure"
else
    assert_eq "7(a): run_recover_stale returns 1 on list query failure" "1" "$?"
fi
clear_faults

# 7(b): 2 RUNNING runs; 1st run_close ABORTED fails, 2nd succeeds -> returns 1 (accumulated).
insert_row_id "INSERT INTO runs (started_at, status, triggered_by, total_services)
    VALUES (datetime('now', 'localtime', '-2 hours'), 'RUNNING', 'auto', 1);" >/dev/null || exit 1
insert_row_id "INSERT INTO runs (started_at, status, triggered_by, total_services)
    VALUES (datetime('now', 'localtime', '-1 hour'), 'RUNNING', 'auto', 1);" >/dev/null || exit 1
set_fail_once_regex "UPDATE runs SET.*status='ABORTED'"
if run_recover_stale >/dev/null 2>&1; then
    fail "7(b): run_recover_stale returned 0 despite first run_close failure"
else
    assert_eq "7(b): run_recover_stale accumulates failure and returns 1" "1" "$?"
fi
assert_eq "7(b): 1 RUNNING run remains after partial failure" "1" \
    "$(real_db "SELECT COUNT(*) FROM runs WHERE status='RUNNING';")"
assert_eq "7(b): 1 ABORTED run closed on second attempt" "1" \
    "$(real_db "SELECT COUNT(*) FROM runs WHERE status='ABORTED';")"
clear_faults

# 7(c): Main loop defers new run & new job until all stale RUNNING runs are ABORTED, then resumes.
reset_db
enable_query_log
real_db "INSERT INTO services (container_name, is_active, max_attempts_per_window) VALUES ('svc-s7c', 1, 3);" || exit 1
S7_R1=$(insert_row_id "INSERT INTO runs (started_at, status, triggered_by, total_services)
    VALUES (datetime('now', 'localtime', '-2 hours'), 'RUNNING', 'auto', 1);")
S7_R2=$(insert_row_id "INSERT INTO runs (started_at, status, triggered_by, total_services)
    VALUES (datetime('now', 'localtime', '-1 hour'), 'RUNNING', 'auto', 1);")
S7_EXEC=$(make_exec 'sleep 1; exit 0')
S7_LOG=$(make_tmp_log)
set_fail_regex "UPDATE runs SET.*status='ABORTED'"

START_TIME=00:00 END_TIME=23:59 CHECK_INTERVAL=2 \
    RESOURCE_THRESHOLD=100 MAX_CONCURRENT_JOBS=2 JOB_IDLE_TIMEOUT=0 \
    JOB_TIMEOUT_SEC=60 JOB_EXECUTABLE="$S7_EXEC" \
    "$SCHEDULER" >"$S7_LOG" 2>&1 &
SCHED_PID=$!

if ! poll_grep "$FAULT_DIR/queries.log" "FAULT\(.*UPDATE runs SET.*status='ABORTED'" 20; then
    fail "7(c): did not observe failed run_recover_stale ABORTED update"
else
    sleep 5
    assert_eq "7(c): both stale runs stay RUNNING while failing" "2" \
        "$(real_db "SELECT COUNT(*) FROM runs WHERE status='RUNNING';")"
    assert_eq "7(c): no new run opened before recovery completes" "2" \
        "$(real_db "SELECT COUNT(*) FROM runs;")"
    assert_eq "7(c): no job started before recovery completes" "0" \
        "$(real_db "SELECT COUNT(*) FROM jobs;")"
    rm -f "$FAULT_DIR/fail_regex"
    if poll_db "SELECT COUNT(*) FROM runs WHERE id IN ($S7_R1,$S7_R2) AND status='ABORTED';" "2" 15 &&
       poll_db "SELECT COUNT(*) FROM jobs WHERE status='COMPLETED';" "1" 20; then
        pass "7(c): recovered both stale runs as ABORTED and resumed normal dispatch"
    else
        fail "7(c): did not finish recovery and resume (aborted=$(real_db "SELECT COUNT(*) FROM runs WHERE id IN ($S7_R1,$S7_R2) AND status='ABORTED';"), completed=$(real_db "SELECT COUNT(*) FROM jobs WHERE status='COMPLETED';"))"
    fi
fi
stop_scheduler

# ===========================================================================
# Scenario 8: Shutdown signal DB failures & SIGKILL restart regression guard
# ===========================================================================
echo "--- Scenario 8: Shutdown DB failures & SIGKILL restart regression ---"

# 8(a): final pending flush fails -> no kill_process_tree on pending item,
# no run_close, [Error] logged, exit code 1.
reset_db
enable_query_log
real_db "INSERT INTO services (container_name, is_active) VALUES ('svc-old8', 0), ('svc-s8a', 1);" || exit 1
S8A_OLD_SID=$(real_db "SELECT id FROM services WHERE container_name='svc-old8';")
insert_row_id "INSERT INTO runs (started_at, status, triggered_by, total_services)
    VALUES (datetime('now', 'localtime', '-1 hour'), 'COMPLETED', 'auto', 1);" >/dev/null || exit 1
S8A_EXEC=$(make_exec 'sleep 60; exit 0')
S8A_LOG=$(make_tmp_log)
sleep 60 &
SENTINEL_PID=$!

START_TIME=00:00 END_TIME=23:59 CHECK_INTERVAL=12 \
    RESOURCE_THRESHOLD=100 MAX_CONCURRENT_JOBS=2 JOB_IDLE_TIMEOUT=0 \
    JOB_TIMEOUT_SEC=5 JOB_EXECUTABLE="$S8A_EXEC" \
    "$SCHEDULER" >"$S8A_LOG" 2>&1 &
SCHED_PID=$!

if ! poll_db "SELECT COUNT(*) FROM runs WHERE id > 1 AND status='RUNNING';" "1" 20; then
    fail "8(a): new run did not open"
else
    S8A_RID=$(real_db "SELECT id FROM runs WHERE id > 1 ORDER BY id DESC LIMIT 1;")
    poll_db "SELECT COUNT(*) FROM jobs WHERE run_id=$S8A_RID AND status='RUNNING';" "1" 15 || true
    # Plant stale ORPHANED job with mismatched starttime referencing live sentinel.
    S8A_OLD_JID=$(insert_row_id "INSERT INTO jobs (service_id, run_id, status, start_time, pid, pid_starttime, process_state)
        VALUES ($S8A_OLD_SID, 1, 'ORPHANED', datetime('now', 'localtime', '-60 seconds'), $SENTINEL_PID, 123456789, 'UNKNOWN');")
    set_fail_regex "UPDATE jobs.*id=${S8A_OLD_JID}([^0-9]|$)"
    if ! poll_grep "$FAULT_DIR/queries.log" "FAULT\(.*UPDATE jobs.*id=${S8A_OLD_JID}([^0-9]|$)" 25; then
        fail "8(a): pending job #$S8A_OLD_JID did not hit failed TIMEOUT update"
    else
        Q_BEFORE=$(wc -l < "$FAULT_DIR/queries.log")
        kill -TERM "$SCHED_PID" 2>/dev/null || true
        if wait_scheduler_exit 15; then
            assert_eq "8(a): exit code 1 when final pending flush fails" "1" "$SCHED_WAIT_RC"
            [ "$(grep -c '\[Error\] Shutdown incomplete:' "$S8A_LOG" || true)" -ge 1 ] \
                && pass "8(a): [Error] Shutdown incomplete: logged" \
                || fail "8(a): missing [Error] Shutdown incomplete: log"
            assert_eq "8(a): open run #$S8A_RID stays RUNNING (run_close not called)" "RUNNING" \
                "$(real_db "SELECT status FROM runs WHERE id=$S8A_RID;")"
            assert_eq "8(a): pending item not drained via kill_process_tree" "0" \
                "$(grep -c "Draining svc-old8" "$S8A_LOG" || true)"
            if kill -0 "$SENTINEL_PID" 2>/dev/null; then
                pass "8(a): sentinel process for pending item untouched"
            else
                fail "8(a): sentinel process for pending item was killed"
            fi
            S8A_CLOSE_CALLS=$(tail -n +"$((Q_BEFORE + 1))" "$FAULT_DIR/queries.log" |
                grep -cE "UPDATE runs SET.*WHERE id=${S8A_RID}([^0-9]|$)" || true)
            assert_eq "8(a): no UPDATE runs query during failed shutdown" "0" "$S8A_CLOSE_CALLS"
        else
            fail "8(a): scheduler did not exit within 15s of SIGTERM"
        fi
    fi
fi
stop_scheduler
kill_pid_tree "$SENTINEL_PID"
SENTINEL_PID=""

# 8(a) unit check: drain_bg_jobs does not call kill_process_tree for BG_PENDING_UPDATES items.
if declare -p BG_PENDING_UPDATES >/dev/null 2>&1; then
    reset_db
    # shellcheck source=bin/scheduler.sh
    source "$SCHEDULER" --no-run
    real_db "INSERT INTO services (container_name, is_active) VALUES ('svc-pend', 1);" || exit 1
    S8AU_SID=$(real_db "SELECT id FROM services WHERE container_name='svc-pend';")
    S8AU_RID=$(insert_row_id "INSERT INTO runs (started_at, status, triggered_by, total_services)
        VALUES (datetime('now', 'localtime'), 'RUNNING', 'auto', 1);")
    S8AU_JID=$(insert_row_id "INSERT INTO jobs (service_id, run_id, status, start_time, pid, process_state)
        VALUES ($S8AU_SID, $S8AU_RID, 'RUNNING', datetime('now', 'localtime'), 54321, 'RUNNING');")
    reset_tracking_arrays
    record_pending_job_update "$S8AU_JID" RUNNING COMPLETED "$(date '+%F %H:%M:%S')" E ""
    ORIG_KILL_TREE=$(declare -f kill_process_tree)
    KILL_PIDS=""
    kill_process_tree() { KILL_PIDS="$KILL_PIDS $1"; return 0; }
    : > "$FAULT_DIR/fail_all"
    drain_bg_jobs ORPHANED "Scheduler shutdown" >/dev/null 2>&1
    clear_faults
    eval "$ORIG_KILL_TREE"
    assert_eq "8(a) unit: drain_bg_jobs skips kill_process_tree for pending items" "" "$KILL_PIDS"
    assert_eq "8(a) unit: pending item kept when flush fails" "1" "${#BG_PENDING_UPDATES[@]}"
fi

# 8(b1): pending empty, run_current_id query fails during shutdown -> [Error], exit 1.
reset_db
enable_query_log
real_db "INSERT INTO services (container_name, is_active) VALUES ('svc-s8b1', 1);" || exit 1
S8B1_EXEC=$(make_exec 'sleep 60; exit 0')
S8B1_LOG=$(make_tmp_log)

START_TIME=00:00 END_TIME=23:59 CHECK_INTERVAL=12 \
    RESOURCE_THRESHOLD=100 MAX_CONCURRENT_JOBS=2 JOB_IDLE_TIMEOUT=0 \
    JOB_TIMEOUT_SEC=120 JOB_EXECUTABLE="$S8B1_EXEC" \
    "$SCHEDULER" >"$S8B1_LOG" 2>&1 &
SCHED_PID=$!

if ! poll_db "SELECT COUNT(*) FROM runs WHERE status='RUNNING';" "1" 20; then
    fail "8(b1): run did not open"
else
    S8B1_RID=$(real_db "SELECT id FROM runs WHERE status='RUNNING' ORDER BY id DESC LIMIT 1;")
    poll_db "SELECT COUNT(*) FROM jobs WHERE run_id=$S8B1_RID AND status='RUNNING';" "1" 15 || true
    set_fail_regex "SELECT id FROM runs WHERE status='RUNNING' ORDER BY id DESC LIMIT 1"
    kill -TERM "$SCHED_PID" 2>/dev/null || true
    if wait_scheduler_exit 15; then
        assert_eq "8(b1): exit code 1 when run_current_id fails on shutdown" "1" "$SCHED_WAIT_RC"
        [ "$(grep -c '\[Error\] Shutdown incomplete:' "$S8B1_LOG" || true)" -ge 1 ] \
            && pass "8(b1): [Error] Shutdown incomplete: logged when run_current_id fails" \
            || fail "8(b1): missing [Error] Shutdown incomplete: log when run_current_id fails"
        assert_eq "8(b1): run #$S8B1_RID stays RUNNING" "RUNNING" \
            "$(real_db "SELECT status FROM runs WHERE id=$S8B1_RID;")"
    else
        fail "8(b1): scheduler did not exit within 15s of SIGTERM"
    fi
fi
stop_scheduler

# 8(b2): pending empty, run_close ABORTED fails during shutdown -> [Error], exit 1.
reset_db
enable_query_log
real_db "INSERT INTO services (container_name, is_active) VALUES ('svc-s8b2', 1);" || exit 1
S8B2_EXEC=$(make_exec 'sleep 60; exit 0')
S8B2_LOG=$(make_tmp_log)

START_TIME=00:00 END_TIME=23:59 CHECK_INTERVAL=12 \
    RESOURCE_THRESHOLD=100 MAX_CONCURRENT_JOBS=2 JOB_IDLE_TIMEOUT=0 \
    JOB_TIMEOUT_SEC=120 JOB_EXECUTABLE="$S8B2_EXEC" \
    "$SCHEDULER" >"$S8B2_LOG" 2>&1 &
SCHED_PID=$!

if ! poll_db "SELECT COUNT(*) FROM runs WHERE status='RUNNING';" "1" 20; then
    fail "8(b2): run did not open"
else
    S8B2_RID=$(real_db "SELECT id FROM runs WHERE status='RUNNING' ORDER BY id DESC LIMIT 1;")
    poll_db "SELECT COUNT(*) FROM jobs WHERE run_id=$S8B2_RID AND status='RUNNING';" "1" 15 || true
    set_fail_regex "UPDATE runs SET.*status='ABORTED'"
    kill -TERM "$SCHED_PID" 2>/dev/null || true
    if wait_scheduler_exit 15; then
        assert_eq "8(b2): exit code 1 when run_close fails on shutdown" "1" "$SCHED_WAIT_RC"
        [ "$(grep -c '\[Error\] Shutdown incomplete:' "$S8B2_LOG" || true)" -ge 1 ] \
            && pass "8(b2): [Error] Shutdown incomplete: logged when run_close fails" \
            || fail "8(b2): missing [Error] Shutdown incomplete: log when run_close fails"
        assert_eq "8(b2): run #$S8B2_RID stays RUNNING" "RUNNING" \
            "$(real_db "SELECT status FROM runs WHERE id=$S8B2_RID;")"
    else
        fail "8(b2): scheduler did not exit within 15s of SIGTERM"
    fi
fi
stop_scheduler

# 8(c): SIGKILL + restart regression guard — lost in-memory pending job becomes ORPHANED.
reset_db
enable_query_log
real_db "INSERT INTO services (container_name, is_active) VALUES ('svc-s8c', 1);" || exit 1
S8C_EXEC=$(make_exec 'sleep 2; exit 0')
S8C_LOG1=$(make_tmp_log)
S8C_LOG2=$(make_tmp_log)

START_TIME=00:00 END_TIME=23:59 CHECK_INTERVAL=2 \
    RESOURCE_THRESHOLD=100 MAX_CONCURRENT_JOBS=2 JOB_IDLE_TIMEOUT=0 \
    JOB_TIMEOUT_SEC=120 JOB_EXECUTABLE="$S8C_EXEC" \
    "$SCHEDULER" >"$S8C_LOG1" 2>&1 &
SCHED_PID=$!

if ! poll_db "SELECT COUNT(*) FROM jobs WHERE status='RUNNING' AND pid IS NOT NULL AND pid_starttime IS NOT NULL;" "1" 20; then
    fail "8(c): job did not start before fault injection and SIGKILL"
    stop_scheduler
else
    S8C_ROW=$(real_db "SELECT id || '|' || run_id || '|' || pid || '|' || pid_starttime FROM jobs WHERE status='RUNNING' LIMIT 1;")
    IFS='|' read -r S8C_JID S8C_RID S8C_JPID S8C_JST <<< "$S8C_ROW"
    set_fail_regex "UPDATE jobs.*id=${S8C_JID}([^0-9]|$)"
    if ! poll_grep "$FAULT_DIR/queries.log" "FAULT\(.*UPDATE jobs.*status='COMPLETED'.*id=${S8C_JID}([^0-9]|$)" 20; then
        fail "8(c): did not observe failed COMPLETED update (BG_PENDING_UPDATES entry) for job #$S8C_JID"
        stop_scheduler
    else
        S8C_EXITED=0
        S8C_EXIT_DEADLINE=$(( $(date +%s) + 5 ))
        while [ "$(date +%s)" -lt "$S8C_EXIT_DEADLINE" ]; do
            if ! verify_pid_identity "$S8C_JPID" "$S8C_JST" 2>/dev/null; then
                S8C_EXITED=1
                break
            fi
            sleep 0.2
        done
        if [ "$S8C_EXITED" -eq 1 ]; then
            pass "8(c) pre: job #$S8C_JID process exited before SIGKILL"
        else
            fail "8(c) pre: job #$S8C_JID process (PID=$S8C_JPID) still alive after reap fault"
        fi
        assert_eq "8(c) pre: DB job #$S8C_JID stays RUNNING while deferred in memory" "RUNNING" \
            "$(real_db "SELECT status FROM jobs WHERE id=$S8C_JID;")"
        # Collect the full process tree (including any wait_for_next_check sleep child
        # that inherited SCHEDULER_LOCK_FD) before SIGKILL so the lock releases cleanly.
        S8C_TREE=()
        while IFS= read -r S8C_P; do
            [ -n "$S8C_P" ] && S8C_TREE+=("$S8C_P")
        done < <(collect_tree_pids "$SCHED_PID")
        kill -KILL "$SCHED_PID" 2>/dev/null || true
        for S8C_P in "${S8C_TREE[@]:-}"; do
            [ -n "$S8C_P" ] && kill -KILL "$S8C_P" 2>/dev/null || true
        done
        wait "$SCHED_PID" 2>/dev/null || true
        SCHED_PID=""
        if verify_pid_identity "$S8C_JPID" "$S8C_JST" 2>/dev/null; then
            kill_pid_tree "$S8C_JPID"
        fi
        for _ in $(seq 1 30); do
            flock -n "${TEST_DB}.lock" true 2>/dev/null && break
            sleep 0.1
        done

        clear_faults
        START_TIME=00:00 END_TIME=23:59 CHECK_INTERVAL=2 \
            RESOURCE_THRESHOLD=100 MAX_CONCURRENT_JOBS=2 JOB_IDLE_TIMEOUT=0 \
            JOB_TIMEOUT_SEC=120 JOB_EXECUTABLE="$S8C_EXEC" \
            "$SCHEDULER" >"$S8C_LOG2" 2>&1 &
        SCHED_PID=$!

        if poll_db "SELECT status FROM jobs WHERE id=$S8C_JID;" "ORPHANED" 15 &&
           poll_db "SELECT status FROM runs WHERE id=$S8C_RID;" "ABORTED" 15; then
            pass "8(c): SIGKILL + restart marks lost pending job ORPHANED and run ABORTED"
        else
            fail "8(c): expected job=ORPHANED/run=ABORTED after restart (got '$(real_db "SELECT status FROM jobs WHERE id=$S8C_JID;")'/'$(real_db "SELECT status FROM runs WHERE id=$S8C_RID;")')"
            echo "--- 8(c) restart log ---"
            cat "$S8C_LOG2" 2>/dev/null || true
        fi
    fi
fi
stop_scheduler

print_test_summary
