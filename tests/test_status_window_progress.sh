#!/bin/bash
source "$(dirname "$0")/test_helper.sh"

echo "=== Test: --status reports working-window progress ==="

# Simulate the morning part of an overnight window using a whole-hour
# offset shared by GNU date and SQLite. The actual system clock is untouched.
printf -v TZ 'UTC%+d' "$((10#$(date -u +%H) - 2))"
export TZ START_TIME=18:00 END_TIME=06:00 MAX_CONCURRENT_JOBS=1
TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"
trap 'cleanup_test_db "$TEST_DB"' EXIT

"$DB_QUERY" "WITH RECURSIVE numbers(n) AS (
    SELECT 1 UNION ALL SELECT n+1 FROM numbers WHERE n<71
)
INSERT INTO services (container_name, is_active)
SELECT printf('svc-%02d', n), n<=70 FROM numbers;
INSERT INTO runs (started_at, ended_at, status, total_services, completed_count)
VALUES (datetime(date('now','localtime','-1 day') || ' 18:00:00'),
        datetime('now','localtime','-1 hour'), 'COMPLETED', 70, 68);
INSERT INTO jobs (service_id, run_id, status, start_time)
SELECT id, 1, 'COMPLETED', date('now','localtime','-1 day') || ' 18:00:00'
FROM services WHERE id<=68;
INSERT INTO jobs (service_id, status, start_time) VALUES
    (1, 'COMPLETED', datetime('now','localtime','-1 hour')),
    (70, 'COMPLETED', date('now','localtime','-1 day') || ' 17:59:59'),
    (71, 'COMPLETED', datetime('now','localtime','-1 hour'));" || exit 1

# Exercise the actual manual command. Its success is not assigned to a run.
TEST_JOB_SLEEP=0 "$SCHEDULER" --service svc-69 || exit 1

"$DB_QUERY" "INSERT INTO runs (started_at, status, total_services)
    VALUES (datetime('now','localtime'), 'RUNNING', 70);
INSERT INTO jobs (service_id, run_id, status, start_time, message)
    VALUES (70, 2, 'FAILED', datetime('now','localtime'), 'Sample failure');" || exit 1

OUTPUT=$("$SCHEDULER" --status) || exit 1
assert_eq "69 services succeeded before retry" "1" "$(grep -cF 'Window progress: 69/70 succeeded' <<< "$OUTPUT")"
assert_eq "current cycle failure is counted before closure" "1" "$(grep -cE 'Run #2.*1/70 done .*F=1' <<< "$OUTPUT")"
assert_eq "failed service is shown first with retry reason" "1" \
    "$(grep -E '^svc-[0-9]+ +\|' <<< "$OUTPUT" | head -n 1 | grep -cE '^svc-70 +\| FAILED .*Waiting for next cycle')"

"$DB_QUERY" "UPDATE runs SET status='COMPLETED', ended_at=datetime('now','localtime'), failed_count=1 WHERE id=2;
INSERT INTO runs (started_at, status, total_services) VALUES (datetime('now','localtime'), 'RUNNING', 70);
INSERT INTO jobs (service_id, run_id, status, start_time)
    VALUES (70, 3, 'RUNNING', datetime('now','localtime'));" || exit 1

OUTPUT=$("$SCHEDULER" --status) || exit 1
assert_eq "69 services still succeeded during retry" "1" "$(grep -cF 'Window progress: 69/70 succeeded' <<< "$OUTPUT")"
assert_eq "one row per active service" "70" "$(grep -cE '^svc-[0-9]+ +\|' <<< "$OUTPUT")"
assert_eq "inactive service is excluded" "0" "$(grep -cE '^svc-71 +\|' <<< "$OUTPUT")"
assert_eq "running retry is shown first" "1" \
    "$(grep -E '^svc-[0-9]+ +\|' <<< "$OUTPUT" | head -n 1 | grep -cE '^svc-70 +\| RUNNING')"
assert_eq "manual success is visible despite the open cycle" "1" "$(grep -cE '^svc-69 +\| COMPLETED' <<< "$OUTPUT")"

"$DB_QUERY" "UPDATE services SET is_active=1 WHERE id=71;
DELETE FROM jobs WHERE service_id=71;" || exit 1
OUTPUT=$("$SCHEDULER" --status) || exit 1
assert_eq "undispatched service shows the concurrency cap" "1" \
    "$(grep -cE '^svc-71 +\| WAITING .*Concurrency cap reached' <<< "$OUTPUT")"

"$DB_QUERY" "UPDATE services SET is_active=0 WHERE id=71;
UPDATE jobs SET status='COMPLETED' WHERE run_id=3;" || exit 1
OUTPUT=$("$SCHEDULER" --status) || exit 1
assert_eq "success count updates while the cycle is still open" "1" "$(grep -cF 'Window progress: 70/70 succeeded' <<< "$OUTPUT")"
assert_eq "current cycle completion is counted before closure" "1" "$(grep -cE 'Run #3.*1/70 done .*C=1' <<< "$OUTPUT")"

"$DB_QUERY" "INSERT INTO services (container_name) VALUES ('invalid service');" || exit 1
OUTPUT=$("$SCHEDULER" --status) || exit 1
assert_eq "invalid active service shows why it cannot start" "1" \
    "$(grep -cE '^invalid service +\| WAITING .*Invalid service name or id' <<< "$OUTPUT")"

# Place a worker completion after the status snapshot without timing or sleeps.
# A consistent report must show the state it read before that completion.
"$DB_QUERY" "UPDATE services SET is_active=0 WHERE container_name='invalid service';
UPDATE jobs SET status='RUNNING' WHERE run_id=3;" || exit 1
mv -- "$DB_QUERY" "$PROJECT_ROOT/bin/db_query_real.sh" || exit 1
cat > "$DB_QUERY" <<'EOF'
#!/bin/bash
real_query="${BASH_SOURCE[0]%/*}/db_query_real.sh"
"$real_query" "$@" || exit "$?"
if [[ "$1" == 'BEGIN;'* ]]; then
    "$real_query" "UPDATE jobs SET status='COMPLETED' WHERE run_id=3;"
fi
EOF
chmod u+x "$DB_QUERY" || exit 1

OUTPUT=$("$SCHEDULER" --status) || exit 1
assert_eq "status header still shows the pre-completion count" "1" "$(grep -cE 'Run #3.*0/70 done .*C=0' <<< "$OUTPUT")"
assert_eq "window progress uses the same pre-completion snapshot" "1" "$(grep -cF 'Window progress: 69/70 succeeded' <<< "$OUTPUT")"
assert_eq "service table uses the same pre-completion snapshot" "1" "$(grep -cE '^svc-70 +\| RUNNING' <<< "$OUTPUT")"
assert_eq "worker completion was committed during status output" "COMPLETED" \
    "$("$PROJECT_ROOT/bin/db_query_real.sh" "SELECT status FROM jobs WHERE run_id=3;")"

print_test_summary
