#!/bin/bash
source "$(dirname "$0")/test_helper.sh"

echo "=== Test: --status last scheduler check ==="

export START_TIME=18:00 END_TIME=06:00 MAX_CONCURRENT_JOBS=1
RECENT_PULSE='2026-12-18 23:10:05'
OLD_PULSE='2026-01-01 00:00:00'
TEST_DB=''
trap 'if [ -n "$TEST_DB" ]; then cleanup_test_db "$TEST_DB"; fi' EXIT

setup_window() {
    local hour="$1"

    # Use the same local clock for fixture generation and status queries.
    printf -v TZ 'UTC%+d' "$((10#$(date -u +%H) - hour))"
    export TZ
    WINDOW_START="$(date -d yesterday +%F) 18:00:00"

    if [ "$hour" -eq 12 ]; then
        WINDOW=outside
        SUMMARY="Last window: 1/2 succeeded (since $WINDOW_START)"
        WAIT_STATUS='NOT RUN'
        EXPECTED_LINES=$((2 + 9))
    else
        WINDOW=inside
        SUMMARY="Window progress: 1/2 succeeded (since $WINDOW_START)"
        WAIT_STATUS='WAITING'
        EXPECTED_LINES=$((2 + 8))
    fi

    if [ -n "$TEST_DB" ]; then cleanup_test_db "$TEST_DB"; fi
    TEST_DB=$(setup_test_db) || exit 1
    export DB_PATH="$TEST_DB"
    "$DB_QUERY" "INSERT INTO services (id, container_name) VALUES
        (1, 'svc-done'), (2, 'svc-wait');
    INSERT INTO jobs (service_id, status, start_time)
        VALUES (1, 'COMPLETED', '$WINDOW_START');" || exit 1
}

check_report() {
    local scenario="$1"
    local expected_check="Last scheduler check: $2"

    OUTPUT=$("$SCHEDULER" --status)
    RC=$?
    assert_eq "$WINDOW $scenario: status exits 0" "0" "$RC"
    assert_eq "$WINDOW $scenario: exact last check line only once" "$expected_check" \
        "$(grep '^Last scheduler check:' <<< "$OUTPUT")"
    assert_eq "$WINDOW $scenario: last check immediately follows progress" "$expected_check" \
        "$(awk -v summary="$SUMMARY" '$0 == summary { getline; print }' <<< "$OUTPUT")"
    assert_eq "$WINDOW $scenario: progress retained" "1" \
        "$(grep -cxF "$SUMMARY" <<< "$OUTPUT")"
    assert_eq "$WINDOW $scenario: service header retained" "1" \
        "$(grep -cE '^Service Name +\| Status +\| Process +\| Start Time +\| Duration +\| Message *$' <<< "$OUTPUT")"
    assert_eq "$WINDOW $scenario: completed service retained" "1" \
        "$(grep -cE "^svc-done +\| COMPLETED .*$WINDOW_START" <<< "$OUTPUT")"
    assert_eq "$WINDOW $scenario: unstarted service retained" "1" \
        "$(grep -cE "^svc-wait +\| $WAIT_STATUS +\|" <<< "$OUTPUT")"
}

# First exercise the normal report after an overnight window and during it.
for hour in 12 2; do
    setup_window "$hour"
    "$DB_QUERY" "INSERT INTO heartbeat (id, last_pulse) VALUES
        (1, '$RECENT_PULSE'), (2, '2026-12-19 00:00:00');" || exit 1
    check_report recent "$RECENT_PULSE"
    RECENT_OUTPUT="$OUTPUT"
    assert_eq "$WINDOW recent: no-run report line count" "$EXPECTED_LINES" \
        "$(wc -l <<< "$OUTPUT")"

    # Only the stored pulse changes; neither report may infer liveness.
    "$DB_QUERY" "UPDATE heartbeat SET last_pulse='$OLD_PULSE' WHERE id=1;" || exit 1
    check_report old "$OLD_PULSE"
    assert_eq "$WINDOW old: no-run report line count" "$EXPECTED_LINES" \
        "$(wc -l <<< "$OUTPUT")"
    assert_eq "$WINDOW old: only last check line changes" \
        "$(printf '%s\n' "Last scheduler check: $RECENT_PULSE" "Last scheduler check: $OLD_PULSE")" \
        "$(diff --old-line-format='%L' --new-line-format='%L' --unchanged-line-format='' \
            <(printf '%s\n' "$RECENT_OUTPUT") <(printf '%s\n' "$OUTPUT"))"
done

# Missing records and pre-migration databases must still report services.
for hour in 12 2; do
    setup_window "$hour"
    check_report empty 'none recorded'
    "$DB_QUERY" "DROP TABLE heartbeat;" || exit 1
    check_report missing-table 'none recorded'
done

# An unrelated query failure must keep its existing error exit.
setup_window 12
"$DB_QUERY" "ALTER TABLE services RENAME COLUMN container_name TO name;" || exit 1
OUTPUT=$("$SCHEDULER" --status 2>&1)
RC=$?
assert_eq "status query failure exits 1" "1" "$RC"
assert_eq "status failure comes from SQL query" "1" \
    "$(grep -cF 'no such column' <<< "$OUTPUT")"

print_test_summary
