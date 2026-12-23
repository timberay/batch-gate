#!/bin/bash

# tests/run_all.sh
# Run every test one at a time and report a verdict per file.
# Exits 0 only if every listed test exists and passes and no test is unlisted.

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Add new tests here. An explicit list is what makes a deleted or renamed test
# show up as MISSING instead of silently shrinking the run.
TESTS=(
    async_concurrency
    attempt_limit
    cap_slot_release
    cli_options
    concurrency_cap
    db_busy_timeout_contention
    db_error_handling
    db_failure_recovery
    db_init
    db_query_fixes
    db_stress
    dedup_by_run
    default_idle_timeout
    disk_threshold
    dispatch_speed
    error_skip
    exec_redirect
    failed_then_retry_next_cycle
    full_daily_cycle
    harness_isolation
    idle_timeout
    init_option
    init_run_counts
    init_semantics
    init_with_in_flight
    input_validation
    instance_lock
    job_executable
    job_id_tracking
    job_logs
    kill_grace
    kill_validation
    local_keyword_fix
    log_retention
    manual_run_recovery
    manual_run_id
    migrate_constraint
    monitor
    no_rerun_same_session
    orphan_recovery_fix
    orphan_status
    path_trust
    pid_identity
    pid_reuse_cross_restart
    pid_reuse_defense
    premature_run_close
    purge_with_in_flight
    resource_throttle_release
    retention
    run_aborted_on_shutdown
    run_lifecycle
    run_recovery
    running_service_candidates
    runs_schema
    scheduler_logic
    sequence_mode
    service_added_mid_cycle
    service_bad_input
    service_deactivated_mid_cycle
    service_main_loop_collision
    service_option
    sigkill_restart_recovery
    signal_isolation
    sigterm_cleanup
    sigterm_mid_window
    skip_env_isolation
    smoke_e2e
    status_job_logs
    status_last_check
    status_midnight_snapshot
    status_output
    status_outside_window
    status_partial_aborted
    status_runs
    status_window_progress
    svc_lock_orphan_defense
    threshold_boundary
    window_close_during_run
    window_deadline
    window_end_drain
)

RESULTS=()
FAILED=0
CHILD_PID=""

record() {
    RESULTS+=("$1")
    echo "$1"
}

# Pass the signal on and wait, so the running test can clean up its sandbox.
stop_run() {
    trap '' INT TERM HUP
    if [ -n "$CHILD_PID" ]; then
        kill -TERM "$CHILD_PID" 2>/dev/null
        wait "$CHILD_PID" 2>/dev/null
    fi
    echo "[Aborted] test run interrupted" >&2
    exit "$1"
}
trap 'stop_run 130' INT
trap 'stop_run 143' TERM
trap 'stop_run 129' HUP

for name in "${TESTS[@]}"; do
    file="$TESTS_DIR/test_$name.sh"
    if [ ! -f "$file" ]; then
        record "[MISSING] test_$name.sh"
        FAILED=$((FAILED + 1))
        continue
    fi
    echo "===== test_$name.sh ====="
    started=$SECONDS
    bash "$file" &
    CHILD_PID=$!
    wait "$CHILD_PID"
    rc=$?
    CHILD_PID=""
    if [ "$rc" -eq 0 ]; then
        record "[PASS] test_$name.sh exit=0 $((SECONDS - started))s"
    else
        record "[FAIL] test_$name.sh exit=$rc $((SECONDS - started))s"
        FAILED=$((FAILED + 1))
    fi
done

for file in "$TESTS_DIR"/test_*.sh; do
    name="$(basename "$file" .sh)"
    name="${name#test_}"
    [ "$name" = "helper" ] && continue
    if [[ " ${TESTS[*]} " != *" $name "* ]]; then
        record "[UNLISTED] test_$name.sh is not in run_all.sh"
        FAILED=$((FAILED + 1))
    fi
done

echo ""
echo "===== Summary ====="
printf '%s\n' "${RESULTS[@]}"
echo "Total: ${#TESTS[@]} listed, $FAILED not passed, ${SECONDS}s"
[ "$FAILED" -eq 0 ]
