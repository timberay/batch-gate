#!/bin/bash
source "$(dirname "$0")/test_helper.sh"

echo "=== Test: --status after an overnight working window ==="

# Use the same local clock for fixture timestamps and the status command.
printf -v TZ 'UTC%+d' "$((10#$(date -u +%H) - 12))"
export TZ START_TIME=18:00 END_TIME=06:00 MAX_CONCURRENT_JOBS=1
TODAY=$(date +%F)
YESTERDAY=$(date -d yesterday +%F)
WINDOW_START="$YESTERDAY 18:00:00"

TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"
trap 'cleanup_test_db "$TEST_DB"' EXIT

"$DB_QUERY" "INSERT INTO services (id, container_name, is_active, max_attempts_per_window) VALUES
    (1, 'svc-retry', 1, 0),
    (2, 'svc-manual', 1, 0),
    (3, 'svc-old', 1, 0),
    (4, 'svc-never', 1, 0),
    (5, 'svc-running', 1, 0),
    (6, 'svc-boundary', 1, 0),
    (7, 'svc-capped', 1, 1),
    (8, 'svc-cycle', 1, 0),
    (9, 'svc-inactive', 0, 0);
INSERT INTO runs (id, started_at, ended_at, status, total_services, completed_count, failed_count)
VALUES (1, '$WINDOW_START', '$YESTERDAY 23:00:00', 'COMPLETED', 8, 3, 1),
       (2, '$TODAY 01:00:00', '$TODAY 05:00:00', 'PARTIAL', 8, 0, 4);
INSERT INTO jobs (service_id, run_id, status, start_time, message) VALUES
    (1, 1, 'COMPLETED', '$YESTERDAY 19:00:00', 'Earlier success'),
    (1, 2, 'FAILED', '$TODAY 02:00:00', 'Latest retry failed'),
    (2, 1, 'FAILED', '$YESTERDAY 20:00:00', 'Automatic attempt'),
    (2, NULL, 'COMPLETED', '$TODAY 08:00:00', 'Manual success after close'),
    (3, NULL, 'COMPLETED', '$YESTERDAY 17:59:59', 'Before window'),
    (5, NULL, 'RUNNING', '$YESTERDAY 17:00:00', 'Still running'),
    (5, 2, 'FAILED', '$TODAY 03:00:00', 'More recent failure'),
    (6, 1, 'COMPLETED', '$WINDOW_START', 'At window start'),
    (7, 2, 'FAILED', '$TODAY 04:00:00', 'Attempt exhausted'),
    (8, 2, 'FAILED', '$TODAY 04:30:00', 'Cycle failure'),
    (9, 1, 'COMPLETED', '$YESTERDAY 21:00:00', 'Inactive success');" || exit 1

OUTPUT=$("$SCHEDULER" --status) || exit 1
assert_eq "overnight summary counts earlier success and post-close manual success" "1" \
    "$(grep -cxF "Last window: 3/8 succeeded (since $WINDOW_START)" <<< "$OUTPUT")"
assert_eq "one row for each active service" \
    "$(printf '%s\n' svc-retry svc-manual svc-old svc-never svc-running svc-boundary svc-capped svc-cycle | sort)" \
    "$(awk -F ' *[|] *' '/^svc-/ {print $1}' <<< "$OUTPUT" | sort)"
assert_eq "inactive service hidden" "0" "$(grep -cE '^svc-inactive +\|' <<< "$OUTPUT")"
assert_eq "latest retry failure shown despite earlier success" "1" \
    "$(grep -cE '^svc-retry +\| FAILED .*Latest retry failed' <<< "$OUTPUT")"
assert_eq "manual result after close replaces automatic failure" "1" \
    "$(grep -cE '^svc-manual +\| COMPLETED .*Manual success after close' <<< "$OUTPUT")"
assert_eq "job at exact window start included" "1" \
    "$(grep -cE "^svc-boundary +\| COMPLETED .*$WINDOW_START" <<< "$OUTPUT")"
assert_eq "pre-window completed job excluded" "1" \
    "$(grep -cE '^svc-old +\| NOT RUN .*' <<< "$OUTPUT")"
assert_eq "pre-window result message omitted" "0" "$(grep -cF 'Before window' <<< "$OUTPUT")"
assert_eq "older running job takes precedence over recent failure" "1" \
    "$(grep -cE '^svc-running +\| RUNNING .*Still running' <<< "$OUTPUT")"
assert_eq "never started service shows NOT RUN" "1" \
    "$(grep -cE '^svc-never +\| NOT RUN +\|' <<< "$OUTPUT")"
assert_eq "latest cycle retains its own counters" "1" \
    "$(grep -cE '^Run #2 \[PARTIAL, trigger=auto\].*4/8 done \(C=0 F=4 T=0 O=0\)$' <<< "$OUTPUT")"
assert_eq "outside working hours line retained" "1" \
    "$(grep -cF 'Outside working hours (18:00 to 06:00)' <<< "$OUTPUT")"
assert_eq "total services footer retained" "1" \
    "$(grep -cxF 'Total Services: 9 | Run #2 done: 4/8' <<< "$OUTPUT")"
assert_eq "outside query omits Window progress" "0" "$(grep -cF 'Window progress:' <<< "$OUTPUT")"

# An open cycle, an exhausted attempt limit and a busy worker make all
# three waiting reasons applicable if the in-window rules are reused.
"$DB_QUERY" "UPDATE runs SET status='RUNNING', ended_at=NULL WHERE id=2;" || exit 1
OUTPUT=$("$SCHEDULER" --status) || exit 1
assert_eq "outside query omits attempt limit reason" "0" "$(grep -cF 'Attempt limit reached' <<< "$OUTPUT")"
assert_eq "outside query omits next cycle reason" "0" "$(grep -cF 'Waiting for next cycle' <<< "$OUTPUT")"
assert_eq "outside query omits concurrency cap reason" "0" "$(grep -cF 'Concurrency cap reached' <<< "$OUTPUT")"

"$DB_QUERY" "WITH RECURSIVE numbers(n) AS (
    SELECT 1 UNION ALL SELECT n+1 FROM numbers WHERE n<97
)
INSERT INTO services (container_name) SELECT printf('svc-extra-%03d', n) FROM numbers;" || exit 1
OUTPUT=$("$SCHEDULER" --status) || exit 1
assert_eq "all 105 active services shown with a run" \
    "$("$DB_QUERY" "SELECT container_name FROM services WHERE is_active=1 ORDER BY container_name;")" \
    "$(awk -F ' *[|] *' '/^svc-/ {print $1}' <<< "$OUTPUT" | sort)"
assert_eq "large report summary includes every active service" "1" \
    "$(grep -cxF "Last window: 3/105 succeeded (since $WINDOW_START)" <<< "$OUTPUT")"

# The no-run branch previously truncated at 50 rows. Also verify the
# boundary is derived from the schedule even when no job history exists.
cleanup_test_db "$TEST_DB"
TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"
"$DB_QUERY" "WITH RECURSIVE numbers(n) AS (
    SELECT 1 UNION ALL SELECT n+1 FROM numbers WHERE n<55
)
INSERT INTO services (container_name) SELECT printf('svc-empty-%02d', n) FROM numbers;" || exit 1
OUTPUT=$("$SCHEDULER" --status) || exit 1
assert_eq "empty history still uses previous evening boundary" "1" \
    "$(grep -cxF "Last window: 0/55 succeeded (since $WINDOW_START)" <<< "$OUTPUT")"
assert_eq "all 55 active service rows shown without a run" "55" \
    "$(grep -cE '^svc-empty-[0-9]+ +\|' <<< "$OUTPUT")"
assert_eq "all 55 unstarted services shown without a run" "55" \
    "$(grep -cE '^svc-empty-[0-9]+ +\| NOT RUN +\|' <<< "$OUTPUT")"
assert_eq "no-run footer retained" "1" \
    "$(grep -cxF 'Total Services: 55 | (no runs yet)' <<< "$OUTPUT")"
"$DB_QUERY" "INSERT INTO jobs (service_id, status, start_time, message) VALUES
    (1, 'COMPLETED', '$YESTERDAY 17:59:59', 'Old manual result'),
    (2, 'COMPLETED', '$TODAY 08:00:00', 'New manual result'),
    (2, 'FAILED', '$TODAY 07:00:00', 'Earlier manual attempt');" || exit 1
OUTPUT=$("$SCHEDULER" --status) || exit 1
assert_eq "no-run history excludes old result" "0" "$(grep -cF 'Old manual result' <<< "$OUTPUT")"
assert_eq "no-run history includes recent manual success" "1" \
    "$(grep -cE '^svc-empty-02 +\| COMPLETED .*New manual result' <<< "$OUTPUT")"
assert_eq "one row per service even with multiple manual attempts" "1" \
    "$(grep -cE '^svc-empty-02 +\|' <<< "$OUTPUT")"
assert_eq "manual-only success included in summary" "1" \
    "$(grep -cxF "Last window: 1/55 succeeded (since $WINDOW_START)" <<< "$OUTPUT")"

# Direct function contract: use explicit dates around the end boundary and
# both sides of a non-overnight window, then exercise optional arguments.
source "$PROJECT_ROOT/bin/scheduler.sh" --no-run
assert_eq "overnight at 10:00 resolves to previous evening" "2026-12-17 18:00:00" \
    "$(last_window_start_dt 18:00 06:00 10:00 2026-12-18)"
assert_eq "same-day after close resolves to same morning" "2026-12-18 09:00:00" \
    "$(last_window_start_dt 09:00 17:00 20:00 2026-12-18)"
assert_eq "same-day before opening resolves to previous morning" "2026-12-17 09:00:00" \
    "$(last_window_start_dt 09:00 17:00 08:00 2026-12-18)"
assert_eq "overnight exact closing boundary resolves to previous evening" "2026-12-17 18:00:00" \
    "$(last_window_start_dt 18:00 06:00 06:00 2026-12-18)"
assert_eq "same-day exact closing boundary resolves to same morning" "2026-12-18 09:00:00" \
    "$(last_window_start_dt 09:00 17:00 17:00 2026-12-18)"
assert_eq "omitted day defaults to local date" "$WINDOW_START" \
    "$(last_window_start_dt 18:00 06:00 12:00)"
assert_eq "omitted current and day match overnight report boundary" "$WINDOW_START" \
    "$(last_window_start_dt 18:00 06:00)"

# In-window behavior uses a fresh DB and the 02:00 local clock for both
# fixture generation and the status call.
cleanup_test_db "$TEST_DB"
printf -v TZ 'UTC%+d' "$((10#$(date -u +%H) - 2))"
TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"
WINDOW_START="$(date -d yesterday +%F) 18:00:00"
"$DB_QUERY" "INSERT INTO services (container_name) VALUES ('svc-done'), ('svc-wait');
INSERT INTO jobs (service_id, status, start_time) VALUES (1, 'COMPLETED', '$WINDOW_START');" || exit 1
OUTPUT=$("$SCHEDULER" --status) || exit 1
assert_eq "inside window progress retained" "1" \
    "$(grep -cxF "Window progress: 1/2 succeeded (since $WINDOW_START)" <<< "$OUTPUT")"
assert_eq "inside window undispatched service still WAITING" "1" \
    "$(grep -cE '^svc-wait +\| WAITING +\|' <<< "$OUTPUT")"

# Break a column needed by the status query in the isolated test DB.
cleanup_test_db "$TEST_DB"
printf -v TZ 'UTC%+d' "$((10#$(date -u +%H) - 12))"
TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"
"$DB_QUERY" "ALTER TABLE services RENAME COLUMN container_name TO name;" || exit 1
OUTPUT=$("$SCHEDULER" --status 2>&1)
RC=$?
assert_eq "status query failure exits 1" "1" "$RC"
assert_eq "status failure comes from SQL query" "1" "$(grep -cF 'no such column' <<< "$OUTPUT")"

print_test_summary
