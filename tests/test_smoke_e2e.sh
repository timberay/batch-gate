#!/bin/bash
# Smoke test: exercises the production scheduler.sh end-to-end on an isolated
# DB to catch regressions the unit suite does not cover.
#
# Cases:
#   1. --status on a fresh DB (no crashes, "(no runs yet)" fallback).
#   2. --service <stub> reaches the workload path and creates a job row.
#   3. Main loop opens a run, closes it COMPLETED on natural completion.
#   4. Main loop closes the open run as PARTIAL when window ends with
#      pending services. This is the integration path the unit tests skip
#      (test_run_lifecycle.sh only invokes run_close PARTIAL directly).

set -u
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &> /dev/null && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
source "$SCRIPT_DIR/test_helper.sh"
printf -v TZ 'UTC%+d' "$((10#$(date -u +%H) - 12))"
export TZ
pin_resource_readings

PASS=0
FAIL=0

pass() { echo "[Pass] $1"; PASS=$((PASS+1)); }
fail() { echo "[Fail] $1"; FAIL=$((FAIL+1)); }

cleanup() {
    [ -n "${SMOKE_DB:-}" ] && cleanup_test_db "$SMOKE_DB" 2>/dev/null
    [ -n "${SCHED_PID:-}" ] && kill -9 "$SCHED_PID" 2>/dev/null
    pkill -P $$ 2>/dev/null
}
trap cleanup EXIT

# -----------------------------------------------------------------------
# Case 1: --status on fresh DB
# -----------------------------------------------------------------------
echo "=== Case 1: --status on fresh DB ==="
SMOKE_DB=$(setup_test_db) || exit 1
export DB_PATH="$SMOKE_DB"
OUT=$("$PROJECT_ROOT/bin/scheduler.sh" --status 2>&1)
RC=$?
[ $RC -eq 0 ] && pass "--status returns 0 on fresh DB" || fail "--status rc=$RC ($OUT)"
echo "$OUT" | grep -q "no runs yet" && pass "fresh DB shows '(no runs yet)' fallback" || fail "missing fallback"
cleanup_test_db "$SMOKE_DB"

# -----------------------------------------------------------------------
# Case 2: --service stub_container creates a job row
# -----------------------------------------------------------------------
echo "=== Case 2: --service path creates a job row ==="
SMOKE_DB=$(setup_test_db) || exit 1
export DB_PATH="$SMOKE_DB"
"$PROJECT_ROOT/bin/db_query.sh" "INSERT INTO services (container_name, priority) VALUES ('stub-svc', 1);" >/dev/null

TEST_JOB_SLEEP=1 timeout 15s "$SCHEDULER" --service stub-svc >/dev/null 2>&1
sleep 2
JOB_ROW=$("$PROJECT_ROOT/bin/db_query.sh" "SELECT status, run_id FROM jobs WHERE service_id=1;")
echo "  job row: $JOB_ROW"
echo "$JOB_ROW" | grep -q "COMPLETED" && pass "--service produced COMPLETED job" || fail "--service did not complete (got: $JOB_ROW)"
echo "$JOB_ROW" | awk -F'|' '{print $2}' | grep -qE "^$" && pass "--service pins run_id=NULL" || fail "--service run_id leaked"
cleanup_test_db "$SMOKE_DB"

# -----------------------------------------------------------------------
# Case 3: Main loop opens run + closes COMPLETED naturally
# -----------------------------------------------------------------------
echo "=== Case 3: Main loop COMPLETED close ==="
SMOKE_DB=$(setup_test_db) || exit 1
export DB_PATH="$SMOKE_DB"
"$PROJECT_ROOT/bin/db_query.sh" "INSERT INTO services (container_name) VALUES ('stub-a'),('stub-b');" >/dev/null

# Window that includes "now" so the loop will admit jobs.
NOW_HM=$(date +%H:%M)
END_HM=$(date -d "+5 minutes" +%H:%M)

TEST_JOB_SLEEP=1 RESOURCE_THRESHOLD=100 CHECK_INTERVAL=2 START_TIME="$NOW_HM" END_TIME="$END_HM" \
    "$SCHEDULER" >"$TMPDIR/smoke_c3.log" 2>&1 &
SCHED_PID=$!

# Poll for the run to close COMPLETED
for i in $(seq 1 30); do
    STATUS=$("$PROJECT_ROOT/bin/db_query.sh" "SELECT status FROM runs ORDER BY id DESC LIMIT 1;" 2>/dev/null)
    [ "$STATUS" = "COMPLETED" ] && break
    sleep 1
done
kill -TERM "$SCHED_PID" 2>/dev/null; wait "$SCHED_PID" 2>/dev/null
SCHED_PID=""

[ "$STATUS" = "COMPLETED" ] && pass "main loop closes run COMPLETED naturally" || fail "run did not reach COMPLETED (got: $STATUS)"
COMPLETED_COUNT=$("$PROJECT_ROOT/bin/db_query.sh" "SELECT completed_count FROM runs ORDER BY id DESC LIMIT 1;")
[ "$COMPLETED_COUNT" = "2" ] && pass "completed_count=2 (both services)" || fail "completed_count=$COMPLETED_COUNT (expected 2)"
cleanup_test_db "$SMOKE_DB"

# -----------------------------------------------------------------------
# Case 4: PARTIAL on window exit (the integration path uncovered by unit tests)
# -----------------------------------------------------------------------
echo "=== Case 4: Main loop PARTIAL on window exit ==="
SMOKE_DB=$(setup_test_db) || exit 1
export DB_PATH="$SMOKE_DB"
"$PROJECT_ROOT/bin/db_query.sh" "INSERT INTO services (container_name) VALUES ('slow-a'),('slow-b'),('slow-c');" >/dev/null

# Wait for the next minute if fewer than 20 seconds remain in this minute.
# The tight window then allows the main loop to exit with pending services.
NOW_SEC=$((10#$(date +%S)))
if (( NOW_SEC > 40 )); then
    sleep "$((60 - NOW_SEC))"
fi
NOW_HM=$(date +%H:%M)
END_HM=$(date -d "+1 minute" +%H:%M)
WINDOW_DEADLINE_S=$(date -d "$END_HM" +%s)
NOW_S=$(date +%s)

TEST_JOB_SLEEP=30 RESOURCE_THRESHOLD=100 CHECK_INTERVAL=3 MAX_CONCURRENT_JOBS=1 \
    START_TIME="$NOW_HM" END_TIME="$END_HM" \
    "$SCHEDULER" >"$TMPDIR/smoke_c4.log" 2>&1 &
SCHED_PID=$!

# Wait until 5 seconds past the window end, then poll briefly for PARTIAL.
WAIT_UNTIL=$(( WINDOW_DEADLINE_S - NOW_S + 8 ))
sleep "$WAIT_UNTIL"

for i in $(seq 1 10); do
    STATUS=$("$PROJECT_ROOT/bin/db_query.sh" "SELECT status FROM runs ORDER BY id DESC LIMIT 1;" 2>/dev/null)
    [ "$STATUS" = "PARTIAL" ] && break
    sleep 1
done

kill -TERM "$SCHED_PID" 2>/dev/null; wait "$SCHED_PID" 2>/dev/null
SCHED_PID=""

if [ "$STATUS" = "PARTIAL" ]; then
    pass "main loop closes run PARTIAL on window exit"
else
    fail "run did not reach PARTIAL (got: $STATUS)"
    echo "--- last 20 lines of scheduler log ---"
    tail -20 "$TMPDIR/smoke_c4.log"
fi

rm -f "$TMPDIR/smoke_c3.log" "$TMPDIR/smoke_c4.log"
cleanup_test_db "$SMOKE_DB"

# -----------------------------------------------------------------------
echo
echo "=========================================="
echo "Smoke test results: $PASS passed, $FAIL failed"
echo "=========================================="
exit $FAIL
