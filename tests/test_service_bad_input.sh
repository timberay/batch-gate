#!/bin/bash

# tests/test_service_bad_input.sh
# Use case B4 — `scheduler.sh --service <name>` input-handling contract.
#
# The --service branch is the only operator-facing CLI surface that takes a
# free-form name argument, so it is the natural place for an attacker (or
# a typo) to inject shell metacharacters, path traversal, or SQL fragments.
# It also sits in front of the atomic INSERT-if-under-cap-and-not-running
# logic, so any bypass of input validation would feed straight into a SQL
# string interpolation in $DB_QUERY.
#
# This test pins the full input-handling chain for --service:
#
#   B4a  missing arg            → exit 1, usage hint, no DB writes
#   B4b  invalid name (special) → validate_name refuses, no SQL execution,
#                                 no shell-injection side effect
#   B4c  unknown service        → exit 1, "not found" diagnostic, no INSERT
#   B4d  inactive service       → CURRENT CONTRACT: --service IS allowed to
#                                 force-dispatch an is_active=0 service.
#                                 Pinned here so any future change to that
#                                 contract has to update this test
#                                 deliberately (operator "force-run an
#                                 inactive service for testing" use case).
#   B4e  happy path (active)    → exit 0, RUNNING→COMPLETED row, run_id NULL
#   B4f  service already RUNNING→ exit 1, "already running", no duplicate row
#   B4g  cap full (other svc)   → exit 1, "concurrency cap", no INSERT for
#                                 the targeted service
#   B4h  failed DB lookup       → exit 1, not reported as "not found"
#
# and what the main loop does with bad names that are already in the DB:
#
#   B5   the highest-priority services have bad names → they never run and are
#        reported by id, while the valid service runs once. The project path
#        contains a space and the working directory holds files whose names
#        match BG_PIDS[svc-ok] / BG_JOB_IDS[svc-ok] as a glob pattern.
#   B6   the next job or run id is out of range → no row is left RUNNING, the
#        cause is reported, and work resumes after the fix from README.md.

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.sh"

SCHEDULER="$PROJECT_ROOT/bin/scheduler.sh"

echo "[Test] --service bad-input contract (B4a–B4h) and damaged data in the DB (B5–B6)..."

# ------------------------------------------------------------------
# Fresh isolated DB. Single active service "svc-active" plus an
# inactive "svc-inactive" so B4d can probe the is_active=0 contract
# without seeding any extra fixture in the middle of the test.
# ------------------------------------------------------------------
TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"
export LOG_DIR="$PROJECT_ROOT/logs/test"
mkdir -p "$LOG_DIR"
DB_QUERY="$PROJECT_ROOT/bin/db_query.sh"

# Lock file gets created by --service indirectly via lock-detection paths in
# other branches; --service itself never grabs the lock. Clean it preemptively
# anyway so a stale file from a prior run doesn't influence anything.
LOCK_FILE="${TEST_DB}.lock"
rm -f "$LOCK_FILE"

$DB_QUERY "INSERT INTO services (container_name, priority, is_active) VALUES ('svc-active', 1, 1);"
$DB_QUERY "INSERT INTO services (container_name, priority, is_active) VALUES ('svc-inactive', 1, 0);"

# Canary file used to detect shell injection in B4b. If the bad name string
# is ever expanded by the *scheduler's* shell (eval/unquoted expansion), the
# command substitution would create this file. Any test path that creates
# the file is a fail.
CANARY="$PROJECT_ROOT/data/test_b4b_canary_$$"
rm -f "$CANARY"

# Per-sub-case helper: snapshot the jobs table COUNT so we can prove
# refusal paths did not INSERT.
jobs_count() {
    $DB_QUERY "SELECT COUNT(*) FROM jobs;"
}

# ------------------------------------------------------------------
# B4a: missing arg → exit 1, usage hint, no DB write
# ------------------------------------------------------------------
BEFORE=$(jobs_count)
OUT=$("$SCHEDULER" --service 2>&1)
EC=$?
AFTER=$(jobs_count)

if [ "$EC" -eq 1 ] \
   && echo "$OUT" | grep -qiE "provide a container name|Usage:" \
   && [ "$BEFORE" = "$AFTER" ]; then
    echo "[Pass] B4a: missing arg → exit 1 with usage hint, no DB write."
    PASS=$((PASS + 1))
else
    echo "[Fail] B4a: exit=$EC, jobs delta=$BEFORE→$AFTER"
    echo "       output: $OUT"
    FAIL=$((FAIL + 1))
fi

# ------------------------------------------------------------------
# B4b: invalid names (special chars, semi-colon, path traversal,
# command-substitution payload). All must be rejected by validate_name
# BEFORE any SQL is run. The canary file must not exist afterward.
# ------------------------------------------------------------------
# Each entry is a literal string we pass directly via "$VAR" to scheduler.sh.
# Note: command substitution in the SOURCE of $BAD_INPUTS would be evaluated
# by THIS test's shell, which is not what we are testing — we are testing
# whether the scheduler shell expands the bytes it receives. So we keep the
# bytes literal here (single-quoted) and let bash pass them through.
BAD_INPUTS=(
    'foo;bar'                       # command separator
    'foo|bar'                       # pipe
    'foo&bar'                       # background
    'foo$bar'                       # variable expansion attempt
    '../etc/passwd'                 # path traversal
    'foo/bar'                       # directory separator
    "'; DROP TABLE services; --"    # classic SQL injection payload
    "\$(touch $CANARY)"             # command substitution payload (literal)
    '`touch '"$CANARY"'`'           # backtick command substitution
    'foo bar'                       # space (would split into two args inside SQL string)
    'foo*'                          # glob
    'foo?bar'                       # glob ?
    '-foo'                          # looks like an option
    '.foo'                          # hidden file
    $'foo\n'                        # trailing newline
    "$(printf '%0255d' 0)"          # its lock file name would be too long
)

B4B_OK=1
for BAD in "${BAD_INPUTS[@]}"; do
    BEFORE=$(jobs_count)
    OUT=$("$SCHEDULER" --service "$BAD" 2>&1)
    EC=$?
    AFTER=$(jobs_count)

    # Expectations:
    #   - non-zero exit
    #   - jobs table unchanged
    #   - diagnostic mentions "Invalid name" (from validate_name)
    #   - canary not created (shell injection didn't fire)
    if [ "$EC" -eq 0 ] \
       || [ "$BEFORE" != "$AFTER" ] \
       || ! echo "$OUT" | grep -qiE "Invalid name input"; then
        echo "[Fail] B4b: bad input '$BAD' was NOT rejected cleanly."
        echo "       exit=$EC, jobs delta=$BEFORE→$AFTER"
        echo "       output: $OUT"
        B4B_OK=0
    fi

    if [ -e "$CANARY" ]; then
        echo "[Fail] B4b: SHELL INJECTION — canary file created by input '$BAD'."
        rm -f "$CANARY"
        B4B_OK=0
    fi
done

if [ "$B4B_OK" -eq 1 ]; then
    echo "[Pass] B4b: all ${#BAD_INPUTS[@]} bad inputs rejected by validate_name; no DB writes; no shell injection."
    PASS=$((PASS + 1))
else
    FAIL=$((FAIL + 1))
fi

# ------------------------------------------------------------------
# B4c: unknown service → exit 1, "not found" diagnostic, no INSERT
# ------------------------------------------------------------------
BEFORE=$(jobs_count)
OUT=$("$SCHEDULER" --service "svc-does-not-exist" 2>&1)
EC=$?
AFTER=$(jobs_count)

if [ "$EC" -eq 1 ] \
   && echo "$OUT" | grep -qiE "not found in database" \
   && [ "$BEFORE" = "$AFTER" ]; then
    echo "[Pass] B4c: unknown service → exit 1 with 'not found' diagnostic, no INSERT."
    PASS=$((PASS + 1))
else
    echo "[Fail] B4c: exit=$EC, jobs delta=$BEFORE→$AFTER"
    echo "       output: $OUT"
    FAIL=$((FAIL + 1))
fi

# ------------------------------------------------------------------
# B4d: inactive service (is_active=0).
#
# CURRENT CONTRACT (pinned here): --service IS allowed to force-dispatch
# a service whose is_active=0. The SERVICE_INFO lookup deliberately does
# not filter on is_active because the operator use case is "force-run an
# inactive service for testing / one-off rerun without re-enabling it
# globally". The main loop's own NEXT_SERVICE_ID query DOES filter on
# is_active, so the inactive service still won't auto-run on the next
# cycle — only the explicit operator trigger fires.
#
# If a future PR changes that contract (e.g. --service should refuse
# inactive services with a clear diagnostic), this assertion will fail
# and force a deliberate update.
# ------------------------------------------------------------------
S_INACTIVE_ID=$($DB_QUERY "SELECT id FROM services WHERE container_name='svc-inactive';")
BEFORE_INACTIVE=$($DB_QUERY "SELECT COUNT(*) FROM jobs WHERE service_id=$S_INACTIVE_ID;")
OUT=$("$SCHEDULER" --service "svc-inactive" 2>&1)
EC=$?
AFTER_INACTIVE=$($DB_QUERY "SELECT COUNT(*) FROM jobs WHERE service_id=$S_INACTIVE_ID;")
FINAL_STATUS=$($DB_QUERY "SELECT status FROM jobs WHERE service_id=$S_INACTIVE_ID ORDER BY id DESC LIMIT 1;")

if [ "$EC" -eq 0 ] \
   && [ "$AFTER_INACTIVE" = "$((BEFORE_INACTIVE + 1))" ] \
   && [ "$FINAL_STATUS" = "COMPLETED" ]; then
    echo "[Pass] B4d: --service force-dispatched inactive service (operator override contract)."
    PASS=$((PASS + 1))
else
    echo "[Fail] B4d: expected operator-override of inactive service to succeed."
    echo "       exit=$EC, jobs for svc-inactive: $BEFORE_INACTIVE→$AFTER_INACTIVE, final status='$FINAL_STATUS'"
    echo "       output: $OUT"
    FAIL=$((FAIL + 1))
fi

# ------------------------------------------------------------------
# B4e: happy path — active service, idle, cap not full, no scheduler.
# Should INSERT, run, finalise COMPLETED with run_id NULL (manual run).
# ------------------------------------------------------------------
S_ACTIVE_ID=$($DB_QUERY "SELECT id FROM services WHERE container_name='svc-active';")
BEFORE_ACTIVE=$($DB_QUERY "SELECT COUNT(*) FROM jobs WHERE service_id=$S_ACTIVE_ID;")
OUT=$("$SCHEDULER" --service "svc-active" 2>&1)
EC=$?
AFTER_ACTIVE=$($DB_QUERY "SELECT COUNT(*) FROM jobs WHERE service_id=$S_ACTIVE_ID;")
FINAL=$($DB_QUERY "SELECT status FROM jobs WHERE service_id=$S_ACTIVE_ID ORDER BY id DESC LIMIT 1;")
RUN_ID_VAL=$($DB_QUERY "SELECT IFNULL(run_id, 'NULL') FROM jobs WHERE service_id=$S_ACTIVE_ID ORDER BY id DESC LIMIT 1;")

if [ "$EC" -eq 0 ] \
   && [ "$AFTER_ACTIVE" = "$((BEFORE_ACTIVE + 1))" ] \
   && [ "$FINAL" = "COMPLETED" ] \
   && [ "$RUN_ID_VAL" = "NULL" ]; then
    echo "[Pass] B4e: happy-path manual dispatch → exit 0, COMPLETED, run_id NULL."
    PASS=$((PASS + 1))
else
    echo "[Fail] B4e: exit=$EC, jobs delta=$BEFORE_ACTIVE→$AFTER_ACTIVE, status='$FINAL', run_id='$RUN_ID_VAL'"
    echo "       output: $OUT"
    FAIL=$((FAIL + 1))
fi

# ------------------------------------------------------------------
# B4f: service already RUNNING → refused with "already running" exit 1.
#
# Simulate a pre-existing RUNNING row (as if the main loop had dispatched
# it) and confirm the per-service guard at bin/scheduler.sh:529 fires.
# Cap is set high so the cap path can't mask the per-service path.
# ------------------------------------------------------------------
export MAX_CONCURRENT_JOBS=5
$DB_QUERY "INSERT INTO jobs (service_id, status, start_time, pid) VALUES ($S_ACTIVE_ID, 'RUNNING', datetime('now','localtime'), 99992);"
BEFORE_RUNNING=$($DB_QUERY "SELECT COUNT(*) FROM jobs WHERE service_id=$S_ACTIVE_ID AND status='RUNNING';")
OUT=$("$SCHEDULER" --service "svc-active" 2>&1)
EC=$?
AFTER_RUNNING=$($DB_QUERY "SELECT COUNT(*) FROM jobs WHERE service_id=$S_ACTIVE_ID AND status='RUNNING';")

if [ "$EC" -ne 0 ] \
   && [ "$BEFORE_RUNNING" = "$AFTER_RUNNING" ] \
   && echo "$OUT" | grep -qiE "already running"; then
    echo "[Pass] B4f: duplicate dispatch refused with per-service diagnostic."
    PASS=$((PASS + 1))
else
    echo "[Fail] B4f: exit=$EC, RUNNING for svc-active: $BEFORE_RUNNING→$AFTER_RUNNING"
    echo "       output: $OUT"
    FAIL=$((FAIL + 1))
fi

# Clean up the synthetic RUNNING row from B4f before moving on.
$DB_QUERY "DELETE FROM jobs WHERE service_id=$S_ACTIVE_ID AND status='RUNNING' AND pid=99992;"

# ------------------------------------------------------------------
# B4g: cap full from OTHER services → refused with "concurrency cap"
# message (and NOT the "already running" message; svc-active has no
# RUNNING row at this point). Distinguishes the two refusal diagnostics.
# ------------------------------------------------------------------
export MAX_CONCURRENT_JOBS=1
# Fill the cap with an unrelated RUNNING row (svc-inactive is fine for this).
$DB_QUERY "INSERT INTO jobs (service_id, status, start_time, pid) VALUES ($S_INACTIVE_ID, 'RUNNING', datetime('now','localtime'), 99993);"
BEFORE_TOTAL=$(jobs_count)
OUT=$("$SCHEDULER" --service "svc-active" 2>&1)
EC=$?
AFTER_TOTAL=$(jobs_count)

if [ "$EC" -ne 0 ] \
   && [ "$BEFORE_TOTAL" = "$AFTER_TOTAL" ] \
   && echo "$OUT" | grep -qiE "concurrency cap" \
   && ! echo "$OUT" | grep -qiE "Service already running"; then
    # Note: we look for the specific B1-collision diagnostic
    # "Service already running" rather than the substring "already running",
    # because the cap-message itself reads "1/1 jobs already running"
    # which would false-match a naive "already running" grep.
    echo "[Pass] B4g: cap-full refusal fires with correct diagnostic (not collision msg)."
    PASS=$((PASS + 1))
else
    echo "[Fail] B4g: exit=$EC, jobs delta=$BEFORE_TOTAL→$AFTER_TOTAL"
    echo "       output: $OUT"
    FAIL=$((FAIL + 1))
fi

# ------------------------------------------------------------------
# B4h: the lookup itself fails (no services table) → not "not found".
# ------------------------------------------------------------------
: > "$PROJECT_ROOT/data/empty.db"
OUT=$(DB_PATH="$PROJECT_ROOT/data/empty.db" "$SCHEDULER" --service "svc-active" 2>&1)
assert_eq "B4h: failed lookup exits 1" "1" "$?"
assert_eq "B4h: failed lookup is reported as such" "1 0" \
    "$(grep -c 'Failed to look up' <<< "$OUT") $(grep -c 'not found in database' <<< "$OUT")"

# ------------------------------------------------------------------
# B5: bad names already in the DB, a project path with a space, and a
# working directory with files that match BG_PIDS[svc-ok] / BG_JOB_IDS[svc-ok] as a glob.
# ------------------------------------------------------------------
pin_resource_readings
SPACED="$TMPDIR/my project"
mkdir -p "$SPACED/data" "$SPACED/cwd"
cp -r "$PROJECT_ROOT/bin" "$PROJECT_ROOT/sql" "$SPACED/"
touch "$SPACED/cwd/"{BG_PIDS,BG_JOB_IDS,BG_PREV_STATE,BG_LAST_CPU,BG_IDLE_SINCE}s
export DB_PATH="$SPACED/data/scheduler.db" LOG_DIR="$SPACED/logs"
sqlite3 -bail "$DB_PATH" < "$SPACED/sql/init_db.sql" >/dev/null || exit 1
sqlite3 "$DB_PATH" "INSERT INTO services (id, container_name, priority, is_active) VALUES
    (1, 'svc-ok', 1, 1),
    (2, 'bad' || char(10) || '1|svc-ok', 90, 1),
    (3, 'bad|name', 80, 1),
    (4, '-bad', 70, 1),
    (5, 'bad' || char(10), 60, 1),
    (6, 'bad' || char(0) || 'name', 50, 1),
    (7, x'626164', 40, 1),
    (8, '$(printf '%0255d' 0)', 30, 1),
    (9, '../bad', 20, 0);"

OUT="$TMPDIR/b5.log"
(cd "$SPACED/cwd" && START_TIME=00:00 END_TIME=23:59 CHECK_INTERVAL=1 MAX_CONCURRENT_JOBS=3 \
    KILL_GRACE_SEC=0 JOB_IDLE_TIMEOUT=0 exec ../bin/scheduler.sh) > "$OUT" 2>&1 &
SCHED_PID=$!
# Three idle iterations after the last job show that nothing more happens.
for ((i = 0; i < 60; i++)); do
    [ "$(grep -c 'services completed for this window session' "$OUT")" -ge 3 ] && break
    kill -0 "$SCHED_PID" 2>/dev/null || break
    sleep 1
done
kill -TERM "$SCHED_PID" 2>/dev/null
wait "$SCHED_PID" 2>/dev/null

assert_eq "B5: only the valid service ran, once" "1|COMPLETED" \
    "$("$DB_QUERY" "SELECT service_id, status FROM jobs;")"
assert_eq "B5: one run, which counts the bad services but not as completed" "COMPLETED|1|8" \
    "$("$DB_QUERY" "SELECT status, completed_count, total_services FROM runs;")"
assert_eq "B5: the job was reaped exactly once" "1" "$(grep -c 'Process finished: svc-ok ' "$OUT")"
assert_eq "B5: no lock file for a bad name" "scheduler.db.svc.svc-ok.lock" \
    "$(cd "$SPACED/data" && echo *.svc.*)"
assert_eq "B5: every active bad service is reported by id" "yes" \
    "$(grep -q '\[Error\].*invalid name.*: 2 3 4 5 6 7 8\.' "$OUT" && echo yes || echo no)"
assert_eq "B5: no bad name reaches the log" "0" "$(grep -cE 'bad|0{50}' "$OUT")"
assert_eq "B5: completion is not claimed for all services" "0" "$(grep -c 'All active services completed' "$OUT")"
(cd "$SPACED/cwd" && ../bin/scheduler.sh --service svc-ok) >/dev/null 2>&1
assert_eq "B5: --service works from a path with a space" "0" "$?"
[ "$FAIL" -eq 0 ] || cat "$OUT"

# ------------------------------------------------------------------
# B6: ids out of range. A past row, even a deleted one, moves the
# AUTOINCREMENT sequence beyond the ids that the scheduler accepts.
# ------------------------------------------------------------------
export DB_PATH="$PROJECT_ROOT/data/sequence.db" LOG_DIR="$PROJECT_ROOT/logs/sequence"
sqlite3 -bail "$DB_PATH" < "$PROJECT_ROOT/sql/init_db.sql" >/dev/null || exit 1
BAD_ID=1234567890123456
sqlite3 "$DB_PATH" "INSERT INTO services (id, container_name) VALUES (1, 'svc-ok');
    INSERT INTO jobs (id, service_id, status) VALUES ($BAD_ID, 1, 'FAILED');
    INSERT INTO runs (id, started_at, status) VALUES ($BAD_ID, '2026-01-01 00:00:00', 'COMPLETED');
    DELETE FROM runs;"
# The fix documented in README.md, for one table.
fix_ids() {
    "$DB_QUERY" "DELETE FROM $1 WHERE id NOT BETWEEN 1 AND 999999999999999;
UPDATE sqlite_sequence SET seq=(SELECT ifnull(max(id), 0) FROM $1) WHERE name='$1';"
}
# Wait until the main loop has passed its heartbeat N more times.
wait_iterations() {
    local n="$1" last now i
    last="$("$DB_QUERY" "SELECT last_pulse FROM heartbeat;")"
    for ((i = 0; i < 60 && n > 0; i++)); do
        sleep 1
        now="$("$DB_QUERY" "SELECT last_pulse FROM heartbeat;")"
        [ "$now" = "$last" ] || n=$((n - 1))
        last="$now"
    done
    [ "$n" -eq 0 ]
}
wait_log() {
    local i
    for ((i = 0; i < 60; i++)); do
        grep -q "$1" "$OUT" && return 0
        sleep 1
    done
    return 1
}

OUT=$("$SCHEDULER" --service svc-ok 2>&1)
assert_eq "B6: --service exits 1" "1" "$?"
assert_eq "B6: --service names the cause" "1" "$(grep -c 'id.* jobs table.*out of range.*README.md' <<< "$OUT")"
assert_eq "B6: --service leaves no new job row" "$BAD_ID|FAILED" "$("$DB_QUERY" "SELECT id, status FROM jobs;")"

# Shorten the 30s error retry in this private copy.
sed -i 's/^\( *\)sleep 30$/\1sleep 1/' "$SCHEDULER"
assert_eq "B6: error retry shortened for this test" "0" "$(grep -c 'sleep 30' "$SCHEDULER")"
OUT="$TMPDIR/b6.log"
START_TIME=00:00 END_TIME=23:59 CHECK_INTERVAL=1 MAX_CONCURRENT_JOBS=1 KILL_GRACE_SEC=0 JOB_IDLE_TIMEOUT=0 \
    "$SCHEDULER" > "$OUT" 2>&1 &
SCHED_PID=$!
wait_log 'runs table.*out of range' && wait_iterations 2
assert_eq "B6: the main loop kept checking with a bad run id" "0" "$?"
assert_eq "B6: no run is left open" "0" "$("$DB_QUERY" "SELECT COUNT(*) FROM runs;")"
fix_ids runs
wait_log 'jobs table.*out of range' && wait_iterations 2
assert_eq "B6: the main loop kept checking with a bad job id" "0" "$?"
assert_eq "B6: no job row is added" "$BAD_ID|FAILED" "$("$DB_QUERY" "SELECT id, status FROM jobs;")"
assert_eq "B6: the open run counts nothing as completed" "1|RUNNING|0" \
    "$("$DB_QUERY" "SELECT id, status, completed_count FROM runs;")"
assert_eq "B6: the service lock is free" "0" "$(flock -n "$DB_PATH.svc.svc-ok.lock" true; echo $?)"
fix_ids jobs
wait_log 'services completed for this window session'
kill -TERM "$SCHED_PID" 2>/dev/null
wait "$SCHED_PID" 2>/dev/null
assert_eq "B6: after the fix the job runs in the open run" "1|1|COMPLETED" \
    "$("$DB_QUERY" "SELECT id, run_id, status FROM jobs;")"
assert_eq "B6: each cause is reported once" "1 1" \
    "$(grep -c 'runs table.*out of range' "$OUT") $(grep -c 'jobs table.*out of range' "$OUT")"
"$SCHEDULER" --service svc-ok >/dev/null 2>&1
assert_eq "B6: after the fix --service works" "0|2" "$?|$("$DB_QUERY" "SELECT max(id) FROM jobs WHERE status='COMPLETED';")"
[ "$FAIL" -eq 0 ] || cat "$OUT"
export DB_PATH="$TEST_DB"

# Final teardown — drop the synthetic cap-filler row, kill any stray test
# artifacts, and wipe the test DB.
$DB_QUERY "DELETE FROM jobs WHERE pid=99993;"
rm -f "$CANARY"
rm -f "$LOCK_FILE"
cleanup_test_db "$TEST_DB"

print_test_summary
exit $?
