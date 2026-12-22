#!/bin/bash
source "$(dirname "$0")/test_helper.sh"

echo "=== Test: --status uses a single clock snapshot across midnight ==="

TEST_DB=""
DATE_STUB_DIR=""
cleanup() {
    if [ -n "$TEST_DB" ]; then
        cleanup_test_db "$TEST_DB"
    fi
    if [ -n "$DATE_STUB_DIR" ]; then
        rm -rf -- "$DATE_STUB_DIR"
    fi
}
trap cleanup EXIT

REAL_DATE=$(command -v date) || exit 1
DATE_STUB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/status-midnight.XXXXXX") || exit 1
DATE_CALLS="$DATE_STUB_DIR/current-calls"

cat > "$DATE_STUB_DIR/date" <<'EOF' || exit 1
#!/bin/bash
# Count only unadorned current-clock queries. Forward date arithmetic and
# unrelated formats (including log timestamps) to the real date unchanged.
if [ "$#" -ne 1 ]; then
    exec "$REAL_DATE" "$@"
fi
case "$1" in
    '+%H:%M'|'+%F'|'+%F %H:%M') ;;
    *) exec "$REAL_DATE" "$@" ;;
esac

# Each line represents one current-clock query, including its format.
printf '%s\n' "$1" >> "$DATE_CALLS" || exit 1
CALLS=$(wc -l < "$DATE_CALLS") || exit 1
if [ "$CALLS" -eq 1 ] && [ "$FIRST_AFTER_MIDNIGHT" -eq 0 ]; then
    DAY=2026-12-22
    CLOCK=23:59
else
    DAY=2026-12-23
    CLOCK=00:00
fi
case "$1" in
    '+%H:%M') printf '%s\n' "$CLOCK" ;;
    '+%F') printf '%s\n' "$DAY" ;;
    '+%F %H:%M') printf '%s %s\n' "$DAY" "$CLOCK" ;;
esac
EOF
chmod u+x "$DATE_STUB_DIR/date" || exit 1

fresh_db() {
    if [ -n "$TEST_DB" ]; then
        cleanup_test_db "$TEST_DB" || exit 1
    fi
    TEST_DB=$(setup_test_db) || exit 1
    export DB_PATH="$TEST_DB"
}

seed_completed_job() {
    "$DB_QUERY" "INSERT INTO services (id, container_name, is_active) VALUES (1, 'svc-a', 1);
INSERT INTO jobs (service_id, status, start_time) VALUES (1, 'COMPLETED', '$1');" || exit 1
}

run_status() {
    : > "$DATE_CALLS" || exit 1
    OUTPUT=$(PATH="$DATE_STUB_DIR:$PATH" REAL_DATE="$REAL_DATE" DATE_CALLS="$DATE_CALLS" \
        FIRST_AFTER_MIDNIGHT="$3" START_TIME="$1" END_TIME="$2" "$SCHEDULER" --status 2>&1)
    RC=$?
}

assert_status_summary() {
    assert_eq "$1: --status exits 0" "0" "$RC"
    assert_eq "$1: window summary" "$2" \
        "$(grep -E '^(Window progress|Last window):' <<< "$OUTPUT")"
    if [ "$RC" -ne 0 ]; then
        printf '%s\n' "$OUTPUT"
    fi
}

assert_single_snapshot() {
    assert_eq "$1: current-clock query count" "1" "$(wc -l < "$DATE_CALLS")"
    assert_eq "$1: combined date and time query" '+%F %H:%M' "$(cat "$DATE_CALLS")"
}

echo "--- 1: inside an overnight window at the midnight boundary ---"
fresh_db
seed_completed_job '2026-12-22 20:00:00'
run_status 18:00 06:00 0
assert_status_summary "1" 'Window progress: 1/1 succeeded (since 2026-12-22 18:00:00)'
assert_single_snapshot "1"

echo "--- 2: outside a daytime window at the midnight boundary ---"
fresh_db
seed_completed_job '2026-12-22 10:00:00'
run_status 09:00 17:00 0
assert_status_summary "2" 'Last window: 1/1 succeeded (since 2026-12-22 09:00:00)'
assert_single_snapshot "2"

echo "--- 3: inside an overnight window immediately after midnight ---"
fresh_db
seed_completed_job '2026-12-22 20:00:00'
run_status 18:00 06:00 1
# Both the old and new implementations must resolve the start to yesterday.
assert_status_summary "3" 'Window progress: 1/1 succeeded (since 2026-12-22 18:00:00)'

echo "--- 4: status query fails because the services table is missing ---"
fresh_db
"$DB_QUERY" 'DROP TABLE services;' || exit 1
run_status 09:00 17:00 0
assert_eq "4: status query failure exits 1" "1" "$RC"
grep -qF 'no such table: services' <<< "$OUTPUT"
ERROR_FOUND=$?
assert_eq "4: failure comes from the SQL query" "0" "$ERROR_FOUND"
if [ "$RC" -ne 1 ] || [ "$ERROR_FOUND" -ne 0 ]; then
    printf '%s\n' "$OUTPUT"
fi

print_test_summary
