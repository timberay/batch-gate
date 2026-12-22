#!/bin/bash
# tests/test_init_run_counts.sh
#
# --init closes the open run as ABORTED. The same transaction must also store
# the run's four job counts, because --status reads the stored columns for a
# closed run. A failure must undo the whole change.
source "$(dirname "$0")/test_helper.sh"

# Use the same local clock for fixture timestamps and the scheduler commands.
printf -v TZ 'UTC%+d' "$((10#$(date -u +%H) - 12))"
export TZ START_TIME=18:00 END_TIME=06:00

echo "=== Test: --init stores the aborted run's job counts ==="

assert_contains() {
    local desc="$1" expected="$2" actual="$3"
    if grep -qF -- "$expected" <<< "$actual"; then
        echo "[Pass] $desc"
        PASS=$((PASS + 1))
    else
        echo "[Fail] $desc (Expected to contain: '$expected')"
        sed 's/^/       | /' <<< "$actual"
        FAIL=$((FAIL + 1))
    fi
}

# Every column of the selected rows, for "unchanged" comparisons.
run_rows() { "$DB_QUERY" "SELECT * FROM runs WHERE $1 ORDER BY id;"; }
job_rows() { "$DB_QUERY" "SELECT * FROM jobs WHERE $1 ORDER BY id;"; }

# status, completed, failed, timeout, orphaned
run_counts() {
    "$DB_QUERY" "SELECT status, completed_count, failed_count, timeout_count, orphaned_count
                 FROM runs WHERE id=$1;"
}

status_header() { grep -E "^Run #" <<< "$1"; }

# ---------------------------------------------------------------------------
echo ""
echo "--- 1: mixed job states in the open run ---"
TEST_DB=""
trap '[ -n "${TEST_DB:-}" ] && cleanup_test_db "$TEST_DB"' EXIT
TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"

"$DB_QUERY" "INSERT INTO services(id, container_name) VALUES
    (1,'svc-a'), (2,'svc-b'), (3,'svc-c'), (4,'svc-d'), (5,'svc-e');
INSERT INTO runs(id, started_at, ended_at, status, triggered_by, total_services, completed_count)
VALUES (1, datetime('now','localtime','-1 day'), datetime('now','localtime','-23 hours'),
        'COMPLETED', 'auto', 1, 1);
INSERT INTO runs(id, started_at, status, triggered_by, total_services)
VALUES (2, datetime('now','localtime','-1 hour'), 'RUNNING', 'auto', 5);
INSERT INTO jobs(service_id, run_id, status, start_time, end_time, message) VALUES
    (1, 2, 'COMPLETED', datetime('now','localtime','-50 minutes'), datetime('now','localtime','-40 minutes'), 'ok'),
    (2, 2, 'FAILED',    datetime('now','localtime','-50 minutes'), datetime('now','localtime','-40 minutes'), 'bad'),
    (3, 2, 'TIMEOUT',   datetime('now','localtime','-50 minutes'), datetime('now','localtime','-40 minutes'), 'slow'),
    (4, 2, 'ORPHANED',  datetime('now','localtime','-50 minutes'), datetime('now','localtime','-40 minutes'), 'lost'),
    (5, 2, 'RUNNING',   datetime('now','localtime','-30 minutes'), NULL, NULL),
    (1, 1, 'COMPLETED', datetime('now','localtime','-1 day'), datetime('now','localtime','-23 hours'), 'previous'),
    (2, NULL, 'COMPLETED', datetime('now','localtime','-20 minutes'), datetime('now','localtime','-10 minutes'), 'manual done'),
    (3, NULL, 'RUNNING',   datetime('now','localtime','-5 minutes'), NULL, 'manual running');" || exit 1

OUTSIDE_JOBS="run_id IS NULL OR run_id<>2"
PRIOR_RUN_BEFORE=$(run_rows "id=1")
OUTSIDE_BEFORE=$(job_rows "$OUTSIDE_JOBS")
ENDED_JOBS_BEFORE=$(job_rows "run_id=2 AND service_id<>5")

OUTPUT=$("$SCHEDULER" --init 2>&1)
assert_eq "1: --init exits 0" "0" "$?"
assert_contains "1: warns about the RUNNING job" \
    "1 jobs in run #2 were still RUNNING in the DB. Marked them ORPHANED." "$OUTPUT"
assert_contains "1: reports the run as ABORTED" "Run #2 marked ABORTED." "$OUTPUT"
assert_eq "1: stored status and counts (C=1 F=1 T=1 O=2)" "ABORTED|1|1|1|2" "$(run_counts 2)"
assert_eq "1: RUNNING job is closed as ORPHANED by --init" "ORPHANED|UNKNOWN|Aborted by --init|1" \
    "$("$DB_QUERY" "SELECT status, process_state, message, end_time IS NOT NULL
                    FROM jobs WHERE run_id=2 AND service_id=5;")"
assert_eq "1: ended jobs of the run are unchanged" "$ENDED_JOBS_BEFORE" \
    "$(job_rows "run_id=2 AND service_id<>5")"
assert_eq "1: prior run row is unchanged" "$PRIOR_RUN_BEFORE" "$(run_rows "id=1")"
assert_eq "1: other-run and manual job rows are unchanged" "$OUTSIDE_BEFORE" "$(job_rows "$OUTSIDE_JOBS")"

OUTPUT=$("$SCHEDULER" --status 2>&1)
assert_eq "1: --status exits 0" "0" "$?"
HEADER=$(status_header "$OUTPUT")
assert_contains "1: header is for the aborted run" "Run #2 [ABORTED, trigger=auto]" "$HEADER"
assert_contains "1: header shows the job counts" "5/5 done (C=1 F=1 T=1 O=2)" "$HEADER"
cleanup_test_db "$TEST_DB"

# ---------------------------------------------------------------------------
echo ""
echo "--- 2: no RUNNING job in the open run ---"
TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"

"$DB_QUERY" "INSERT INTO services(id, container_name) VALUES (1,'svc-a'), (2,'svc-b'), (3,'svc-c');
INSERT INTO runs(id, started_at, status, triggered_by, total_services)
VALUES (1, datetime('now','localtime','-1 hour'), 'RUNNING', 'auto', 3);
INSERT INTO jobs(service_id, run_id, status, start_time, end_time) VALUES
    (1, 1, 'COMPLETED', datetime('now','localtime','-50 minutes'), datetime('now','localtime','-40 minutes')),
    (2, 1, 'COMPLETED', datetime('now','localtime','-50 minutes'), datetime('now','localtime','-40 minutes')),
    (3, 1, 'FAILED',    datetime('now','localtime','-50 minutes'), datetime('now','localtime','-40 minutes'));" || exit 1

JOBS_BEFORE_2=$(job_rows "run_id=1")
OUTPUT=$("$SCHEDULER" --init 2>&1)
assert_eq "2: --init exits 0" "0" "$?"
assert_eq "2: no still-RUNNING warning" "0" "$(grep -cF "were still RUNNING" <<< "$OUTPUT")"
assert_contains "2: reports the run as ABORTED" "Run #1 marked ABORTED." "$OUTPUT"
assert_eq "2: stored status and counts (C=2 F=1 T=0 O=0)" "ABORTED|2|1|0|0" "$(run_counts 1)"
assert_eq "2: ended jobs are unchanged" "$JOBS_BEFORE_2" "$(job_rows "run_id=1")"

OUTPUT=$("$SCHEDULER" --status 2>&1)
assert_eq "2: --status exits 0" "0" "$?"
HEADER=$(status_header "$OUTPUT")
assert_contains "2: header is for the aborted run" "Run #1 [ABORTED, trigger=auto]" "$HEADER"
assert_contains "2: header shows the job counts" "3/3 done (C=2 F=1 T=0 O=0)" "$HEADER"
cleanup_test_db "$TEST_DB"

# ---------------------------------------------------------------------------
echo ""
echo "--- 3: no open run ---"
TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"

# The stored counts deliberately differ from the job rows (none), so that any
# recalculation of an ended run shows up.
"$DB_QUERY" "INSERT INTO runs(id, started_at, ended_at, status, triggered_by, total_services,
                              completed_count, failed_count, timeout_count, orphaned_count)
VALUES (1, datetime('now','localtime','-1 day'), datetime('now','localtime','-23 hours'),
        'PARTIAL', 'auto', 10, 4, 3, 2, 1);" || exit 1
RUNS_BEFORE=$(run_rows "1")

OUTPUT=$("$SCHEDULER" --init 2>&1)
assert_eq "3: --init exits 0" "0" "$?"
assert_contains "3: reports nothing to abort" "No in-flight run to abort." "$OUTPUT"
assert_eq "3: ended run's status and counts are unchanged" "$RUNS_BEFORE" "$(run_rows "1")"
cleanup_test_db "$TEST_DB"

# ---------------------------------------------------------------------------
echo ""
echo "--- 4: UPDATE runs fails, everything is rolled back ---"
TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"

"$DB_QUERY" "INSERT INTO services(id, container_name) VALUES (1,'svc-a'), (2,'svc-b');
INSERT INTO runs(id, started_at, status, triggered_by, total_services)
VALUES (1, datetime('now','localtime','-1 hour'), 'RUNNING', 'auto', 2);
INSERT INTO jobs(service_id, run_id, status, start_time, end_time) VALUES
    (1, 1, 'COMPLETED', datetime('now','localtime','-50 minutes'), datetime('now','localtime','-40 minutes')),
    (2, 1, 'RUNNING',   datetime('now','localtime','-30 minutes'), NULL);
CREATE TRIGGER inject_fail BEFORE UPDATE ON runs BEGIN SELECT RAISE(ABORT, 'inject_fail'); END;" || exit 1
RUNS_BEFORE=$(run_rows "1")
JOBS_BEFORE=$(job_rows "1")

OUTPUT=$("$SCHEDULER" --init 2>&1)
assert_eq "4: --init exits 1" "1" "$?"
assert_contains "4: failure comes from the injected trigger" "inject_fail" "$OUTPUT"
assert_eq "4: does not report success" "0" "$(grep -cF "marked ABORTED" <<< "$OUTPUT")"
assert_eq "4: RUNNING job stays RUNNING" "RUNNING" \
    "$("$DB_QUERY" "SELECT status FROM jobs WHERE service_id=2;")"
assert_eq "4: run stays RUNNING with zero counts" "RUNNING|0|0|0|0" "$(run_counts 1)"
assert_eq "4: job rows are unchanged" "$JOBS_BEFORE" "$(job_rows "1")"
assert_eq "4: run row is unchanged" "$RUNS_BEFORE" "$(run_rows "1")"
cleanup_test_db "$TEST_DB"

print_test_summary
