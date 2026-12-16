#!/bin/bash
# tests/test_helper.sh
# Common test helpers and assertion framework for Resource-Aware Orchestrator

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DB_QUERY="$PROJECT_ROOT/bin/db_query.sh"
SCHEDULER="$PROJECT_ROOT/bin/scheduler.sh"

# Process Helpers
# SIGKILL every process whose initial environment contains "$1" (a NAME=VALUE
# marker this test put there), including ones reparented to init. Matching the
# marker instead of the command line never hits another run of the same script.
kill_marked_processes() {
    local marker="$1" file pid try
    local -a pids
    for ((try = 0; try < 50; try++)); do
        pids=()
        while IFS= read -r file; do
            pid="${file//[!0-9]/}"
            [ "$pid" = "$$" ] || pids+=("$pid")
        done < <(grep -lszF -e "$marker" /proc/[0-9]*/environ)
        [ "${#pids[@]}" -eq 0 ] && return 0
        kill -KILL "${pids[@]}" 2>/dev/null
        sleep 0.1
    done
    echo "[Error] Processes still alive for marker '$marker': ${pids[*]}" >&2
    return 1
}

# Sandbox
# Sourcing this file re-runs the calling test inside a private copy of
# bin/, sql/ and tests/ (no .env, data/ or logs/), then exits with its status.
# A test counts as isolated only if its project has the .rao-test-sandbox file
# created next to it here. RAO_TEST_SANDBOX alone proves nothing: it can be
# inherited, even naming the real checkout.
run_in_sandbox() {
    local test_file="$1"
    shift

    umask 077
    sandbox="$(mktemp -d "${TMPDIR:-/tmp}/rao-test.XXXXXX")" || exit 1
    trap 'trap "" INT TERM HUP; kill_marked_processes "RAO_TEST_SANDBOX=$sandbox/"; rm -rf -- "$sandbox"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    mkdir -p "$sandbox/home" "$sandbox/tmp" "$sandbox/project/data" "$sandbox/project/logs" &&
        cp -r "$PROJECT_ROOT/bin" "$PROJECT_ROOT/sql" "$PROJECT_ROOT/tests" "$sandbox/project/" &&
        touch "$sandbox/.rao-test-sandbox" || exit 1

    # Run in the background so signals are handled at once; --default-signal
    # undoes the SIGINT/SIGQUIT ignore that bash gives background children.
    env -u JOB_EXECUTABLE -u TEST_JOB_SLEEP --default-signal -C "$sandbox/project" \
        RAO_TEST_SANDBOX="$sandbox/project" \
        HOME="$sandbox/home" TMPDIR="$sandbox/tmp" \
        DB_PATH="$sandbox/project/data/scheduler.db" LOG_DIR="$sandbox/project/logs" \
        bash "$sandbox/project/tests/$(basename "$test_file")" "$@" &
    wait "$!"
    exit "$?"
}

if [ ! -f "$PROJECT_ROOT/../.rao-test-sandbox" ] || [ ! "${RAO_TEST_SANDBOX:-}" -ef "$PROJECT_ROOT" ]; then
    run_in_sandbox "${BASH_SOURCE[1]}" "$@"
fi

export JOB_EXECUTABLE="$PROJECT_ROOT/tests/fixtures/sleep-job.sh"
export TEST_JOB_SLEEP=2

# Global test flags
PASS=0
FAIL=0

# Assertion Helpers
assert_eq() {
    local desc="$1"
    local expected="$2"
    local actual="$3"
    if [ "$expected" == "$actual" ]; then
        echo "[Pass] $desc"
        PASS=$((PASS + 1))
    else
        echo "[Fail] $desc (Expected: '$expected', Actual: '$actual')"
        FAIL=$((FAIL + 1))
    fi
}

assert_exit_code() {
    local cmd="$1"
    local desc="$2"
    local expected_code="${3:-0}"
    eval "$cmd" >/dev/null 2>&1
    local actual_code=$?
    if [ "$actual_code" -eq "$expected_code" ]; then
        echo "[Pass] $desc (Exit: $actual_code)"
        PASS=$((PASS + 1))
    else
        echo "[Fail] $desc (Expected Exit: $expected_code, Actual: $actual_code)"
        FAIL=$((FAIL + 1))
    fi
}

# Pin every resource reading to idle in this test's private copy of monitor.sh,
# so real host load cannot hold dispatch back. For tests that need dispatch but
# are not about the resource gate. Affects schedulers started afterwards.
# The sampling readings still take 1s each: some tests rely on the main
# loop's normal pace of one dispatch every few seconds.
# Each call leaves a "[Reading] <function>" line on stderr, so that a test can
# tell from the scheduler's output when something was measured.
pin_resource_readings() {
    local monitor="$PROJECT_ROOT/bin/monitor.sh" fn delay value
    for fn in get_cpu_and_iowait get_cpu_usage get_iowait get_diskio_usage get_bandwidth_usage \
        get_mem_usage get_disk_usage get_proc_usage get_cpu_load_average get_swap_usage get_inode_usage; do
        if ! grep -q "^$fn() {" "$monitor"; then
            echo "[Error] pin_resource_readings: $fn not found in monitor.sh" >&2
            exit 1
        fi
        case "$fn" in
            get_cpu_and_iowait | get_cpu_usage | get_iowait | get_diskio_usage | get_bandwidth_usage) delay="sleep 1; " ;;
            *) delay="" ;;
        esac
        value=0
        [ "$fn" = get_cpu_and_iowait ] && value="0 0"
        echo "$fn() { echo '[Reading] $fn' >&2; ${delay}echo $value; }" >> "$monitor"
    done
}

# DB Setup Helpers
# Prints the DB path only after a successful init. Callers must stop on failure
# (TEST_DB=$(setup_test_db) || exit 1): an empty path would fall back to the
# default DB.
setup_test_db() {
    local test_db
    mkdir -p "$PROJECT_ROOT/data" || return 1
    test_db=$(mktemp --suffix=.db "$PROJECT_ROOT/data/$(basename "$0" .sh)_XXXXXX") || return 1
    if ! sqlite3 -bail "$test_db" < "$PROJECT_ROOT/sql/init_db.sql" >&2; then
        echo "[Error] Test DB initialization failed: $test_db" >&2
        cleanup_test_db "$test_db"
        return 1
    fi
    echo "$test_db"
}

cleanup_test_db() {
    local test_db="$1"
    rm -f "$test_db" "${test_db}-shm" "${test_db}-wal"
}

# Summary and Exit
print_test_summary() {
    echo ""
    echo "=========================================="
    echo "Test Results: $PASS passed, $FAIL failed"
    echo "=========================================="
    if [ "$FAIL" -gt 0 ]; then
        return 1
    else
        return 0
    fi
}
