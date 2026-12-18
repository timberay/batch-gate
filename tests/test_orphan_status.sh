#!/bin/bash

# tests/test_orphan_status.sh
# Tests for ORPHANED status lifecycle

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_ROOT/tests/test_helper.sh"

DB_QUERY="$PROJECT_ROOT/bin/db_query.sh"

printf -v TZ 'UTC%+d' "$((10#$(date -u +%H) - 12))"
export TZ START_TIME=18:00 END_TIME=06:00

# Setup isolated test DB
TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"

echo "[Test] ORPHANED Status Lifecycle Tests Started..."

# --- Setup ---
$DB_QUERY "INSERT INTO services (container_name, priority) VALUES ('orphan-svc-1', 10);"
SVC_ID=$($DB_QUERY "SELECT id FROM services WHERE container_name='orphan-svc-1';")

# ============================================================
# Test 1: Startup cleanup marks RUNNING → ORPHANED
# ============================================================
echo ""
echo "--- Test 1: Startup cleanup ---"

$DB_QUERY "INSERT INTO jobs (service_id, status, pid, start_time) VALUES ($SVC_ID, 'RUNNING', 99999, datetime('now', 'localtime'));"
JOB1_ID=$($DB_QUERY "SELECT id FROM jobs WHERE service_id=$SVC_ID AND status='RUNNING' AND pid=99999;")

$DB_QUERY "UPDATE jobs SET status='ORPHANED', process_state='UNKNOWN' WHERE status='RUNNING' AND (process_state IS NULL OR process_state NOT IN ('COMPLETED', 'FAILED'));"

STATUS=$($DB_QUERY "SELECT status FROM jobs WHERE id=$JOB1_ID;")
PSTATE=$($DB_QUERY "SELECT process_state FROM jobs WHERE id=$JOB1_ID;")

assert_eq "RUNNING job transitions to ORPHANED on startup" "ORPHANED" "$STATUS"
assert_eq "process_state set to UNKNOWN" "UNKNOWN" "$PSTATE"

# ============================================================
# Test 2: COMPLETED/FAILED process_state jobs are NOT orphaned
# ============================================================
echo ""
echo "--- Test 2: COMPLETED process_state preserved ---"

$DB_QUERY "INSERT INTO jobs (service_id, status, pid, process_state, start_time) VALUES ($SVC_ID, 'RUNNING', 88888, 'COMPLETED', datetime('now', 'localtime'));"
JOB2_ID=$($DB_QUERY "SELECT id FROM jobs WHERE service_id=$SVC_ID AND pid=88888;")

$DB_QUERY "UPDATE jobs SET status='ORPHANED', process_state='UNKNOWN' WHERE status='RUNNING' AND (process_state IS NULL OR process_state NOT IN ('COMPLETED', 'FAILED'));"

STATUS=$($DB_QUERY "SELECT status FROM jobs WHERE id=$JOB2_ID;")
assert_eq "RUNNING job with process_state=COMPLETED is NOT orphaned" "RUNNING" "$STATUS"

# ============================================================
# Test 3: ORPHANED jobs are included in auto-expire
# ============================================================
echo ""
echo "--- Test 3: ORPHANED auto-expire ---"

$DB_QUERY "INSERT INTO jobs (service_id, status, process_state, start_time) VALUES ($SVC_ID, 'ORPHANED', 'UNKNOWN', datetime('now', 'localtime', '-2 hours'));"
JOB3_ID=$($DB_QUERY "SELECT id FROM jobs WHERE service_id=$SVC_ID AND status='ORPHANED' AND start_time < datetime('now', 'localtime', '-1 hour') LIMIT 1;")

STALE_LIMIT=600
STALE=$($DB_QUERY "SELECT id FROM jobs WHERE status IN ('RUNNING', 'ORPHANED') AND start_time < datetime('now', 'localtime', '-${STALE_LIMIT} seconds') AND id=$JOB3_ID;")
assert_eq "ORPHANED job older than STALE_LIMIT is found by expire query" "$JOB3_ID" "$STALE"

# ============================================================
# Test 4: ORPHANED service is excluded from next-job query
# ============================================================
echo ""
echo "--- Test 4: ORPHANED blocks re-scheduling ---"

$DB_QUERY "INSERT INTO services (container_name, priority, is_active) VALUES ('orphan-svc-2', 5, 1);"
SVC2_ID=$($DB_QUERY "SELECT id FROM services WHERE container_name='orphan-svc-2';")

NEXT=$($DB_QUERY "SELECT s.id FROM services s
    WHERE s.is_active=1
    AND NOT EXISTS (
        SELECT 1 FROM jobs j
        WHERE j.service_id = s.id
        AND j.start_time > datetime('now', 'localtime', '-23 hours')
        AND j.status IN ('RUNNING', 'COMPLETED', 'ORPHANED')
    )
    ORDER BY s.priority DESC LIMIT 1;")

assert_eq "ORPHANED service excluded; next job selects svc-2" "$SVC2_ID" "$NEXT"

# ============================================================
# Test 5: CHECK constraint accepts ORPHANED and TIMEOUT
# ============================================================
echo ""
echo "--- Test 5: CHECK constraint ---"

$DB_QUERY "INSERT INTO jobs (service_id, status, start_time) VALUES ($SVC_ID, 'ORPHANED', datetime('now', 'localtime'));" 2>/dev/null
ORPHAN_OK=$?
assert_eq "INSERT with status=ORPHANED succeeds" "0" "$ORPHAN_OK"

$DB_QUERY "INSERT INTO jobs (service_id, status, start_time) VALUES ($SVC_ID, 'TIMEOUT', datetime('now', 'localtime'));" 2>/dev/null
TIMEOUT_OK=$?
assert_eq "INSERT with status=TIMEOUT succeeds" "0" "$TIMEOUT_OK"

# ============================================================
# Test 6: --status output shows ORPHANED
# ============================================================
echo ""
echo "--- Test 6: --status output ---"

# A service without a running job has a recent orphaned manual result.
# The latest automatic cycle belongs to a different service.
"$DB_QUERY" "INSERT INTO runs (started_at, ended_at, status, total_services, completed_count)
    VALUES (datetime('now','localtime','-2 hours'), datetime('now','localtime','-1 hour'), 'COMPLETED', 1, 1);
INSERT INTO jobs (service_id, run_id, status, start_time)
    VALUES ($SVC_ID, 1, 'COMPLETED', datetime('now','localtime','-2 hours')),
           ($SVC2_ID, NULL, 'ORPHANED', datetime('now','localtime','-1 hour'));" || exit 1
OUTPUT=$($PROJECT_ROOT/bin/scheduler.sh --status 2>/dev/null) || exit 1
if echo "$OUTPUT" | grep -qE '^orphan-svc-2 +\| ORPHANED +\|'; then
    echo "[Pass] --status output contains ORPHANED"
    PASS=$((PASS + 1))
else
    echo "[Fail] --status output does not show ORPHANED"
    echo "$OUTPUT"
    FAIL=$((FAIL + 1))
fi

# ============================================================
# Test 7: Damaged rows never lead to a signal or to another job's row
# ============================================================
echo ""
echo "--- Test 7: damaged rows at recovery and expiry ---"

cleanup_test_db "$TEST_DB"
TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"

# Unrelated processes that the damaged rows point at, with their real identity.
sleep 300 &
VICTIM1=$!
sleep 300 &
VICTIM2=$!
START1=$(cut -d' ' -f22 "/proc/$VICTIM1/stat")
START2=$(cut -d' ' -f22 "/proc/$VICTIM2/stat")

# Service 2 has a name that would read as one more row: "20|VICTIM1|START1|forged".
# Jobs 31 and 41 have a pid that would push VICTIM2 and START2 into the next columns.
# Jobs -5, -6 and 1234567890123456 have an id that the shell does not accept.
"$DB_QUERY" "INSERT INTO services (id, container_name) VALUES
    (1, 'svc-good'), (2, 'x' || char(10) || '20|$VICTIM1|$START1|forged'), (3, 'svc-text');
INSERT INTO jobs (id, service_id, status, pid, pid_starttime, start_time) VALUES
    (20, 1, 'COMPLETED', NULL, NULL, datetime('now','localtime')),
    (30, 2, 'RUNNING', 99999, 1, datetime('now','localtime')),
    (31, 3, 'RUNNING', '$VICTIM2|$START2|forged', 1, datetime('now','localtime')),
    (32, 3, 'RUNNING', $VICTIM2, '$START2|x', datetime('now','localtime')),
    (33, 3, 'RUNNING', 1, 1, datetime('now','localtime')),
    (34, 1, 'RUNNING', 99999, NULL, datetime('now','localtime')),
    (40, 2, 'ORPHANED', 99999, 1, datetime('now','localtime','-3 hours')),
    (41, 3, 'ORPHANED', '$VICTIM2|$START2|forged', 1, datetime('now','localtime','-3 hours')),
    (42, 3, 'ORPHANED', $VICTIM2, 1.5, datetime('now','localtime','-3 hours')),
    (43, 1, 'ORPHANED', NULL, NULL, datetime('now','localtime','-3 hours')),
    (-5, 1, 'RUNNING', $VICTIM1, $START1, datetime('now','localtime','-3 hours')),
    (-6, 1, 'ORPHANED', NULL, NULL, datetime('now','localtime')),
    (1234567890123456, 1, 'ORPHANED', $VICTIM1, $START1, datetime('now','localtime','-3 hours'));"

# The configured local noon is outside the working window.
OUT="$TMPDIR/damaged.log"
CHECK_INTERVAL=1 JOB_TIMEOUT_SEC=3600 KILL_GRACE_SEC=0 \
    "$PROJECT_ROOT/bin/scheduler.sh" > "$OUT" 2>&1 &
SCHED_PID=$!
# Three iterations show whether an expired row is reported again.
for ((i = 0; i < 30; i++)); do
    [ "$(grep -c 'Outside working hours' "$OUT")" -ge 3 ] && break
    sleep 1
done
kill -TERM "$SCHED_PID"
wait "$SCHED_PID"

assert_eq "process named by a forged row is alive" "yes" "$(kill -0 "$VICTIM1" 2>/dev/null && echo yes || echo no)"
assert_eq "process named by shifted columns is alive" "yes" "$(kill -0 "$VICTIM2" 2>/dev/null && echo yes || echo no)"
assert_eq "the job a forged row points at is unchanged" "COMPLETED" "$("$DB_QUERY" "SELECT status FROM jobs WHERE id=20;")"
assert_eq "running rows end as ORPHANED" "30 31 32 33 34" \
    "$("$DB_QUERY" "SELECT group_concat(id, ' ') FROM jobs WHERE id BETWEEN 30 AND 39 AND status='ORPHANED';")"
assert_eq "expired rows end as TIMEOUT" "40 41 42 43" \
    "$("$DB_QUERY" "SELECT group_concat(id, ' ') FROM jobs WHERE id BETWEEN 40 AND 49 AND status='TIMEOUT';")"
assert_eq "only expired rows with an invalid id end as TIMEOUT" "-6|ORPHANED -5|TIMEOUT 1234567890123456|TIMEOUT" \
    "$("$DB_QUERY" "SELECT id, status FROM jobs WHERE id < 1 OR id > 100 ORDER BY id;" | paste -sd' ')"
assert_eq "they are reported once, by number of rows" "1 0" \
    "$(grep -c 'Expired 2 stale job(s) with an invalid id' "$OUT") $(grep -c 'Skipping a stale job' "$OUT")"
assert_eq "damaged rows are reported by id, unrecorded values are not" "30 31 32 33 40 41 42" \
    "$(grep -oP '\[Error\] Job id=\K[0-9]+(?= has an invalid)' "$OUT" | sort -n | paste -sd' ')"
assert_eq "no raw value of a damaged row is logged" "0" "$(grep -cE 'forged|99999\|' "$OUT")"

# A failed query is not the same as "no jobs". The renamed column breaks the
# lookups but not the migration, which would keep the scheduler from starting.
RENAMED="$PROJECT_ROOT/data/renamed.db"
sqlite3 -bail "$RENAMED" < "$PROJECT_ROOT/sql/init_db.sql" || exit 1
sqlite3 "$RENAMED" "ALTER TABLE services RENAME COLUMN container_name TO name;" || exit 1
(DB_PATH="$RENAMED" CHECK_INTERVAL=1 exec "$PROJECT_ROOT/bin/scheduler.sh") > "$OUT" 2>&1 &
SCHED_PID=$!
for ((i = 0; i < 30; i++)); do
    grep -q 'Outside working hours' "$OUT" && break
    sleep 1
done
kill -TERM "$SCHED_PID"
wait "$SCHED_PID"
assert_eq "failed recovery and expiry lookups are reported" "1 1" \
    "$(grep -c 'Failed to look up jobs to recover' "$OUT") $(grep -m1 -c 'Failed to look up stale jobs' "$OUT")"
[ "$FAIL" -eq 0 ] || cat "$OUT"
kill "$VICTIM1" "$VICTIM2" 2>/dev/null

# --- Cleanup ---
cleanup_test_db "$TEST_DB"

print_test_summary
exit $?
