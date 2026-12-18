#!/bin/bash
# shellcheck source=tests/test_helper.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.sh"

printf -v TZ 'UTC%+d' "$((10#$(date -u +%H) - 12))"
export TZ
DB_PATH=$(setup_test_db) || exit 1
export DB_PATH LOG_DIR="$TMPDIR/missing-logs" START_TIME=18:00 END_TIME=06:00
export CLI_DB_TOUCHED="$TMPDIR/database-accessed"
sqlite3 -bail "$DB_PATH" "INSERT INTO services (container_name) VALUES ('svc-test');
    INSERT INTO jobs (service_id, status) VALUES (1, 'COMPLETED');" || exit 1

# Track attempted access as well as logical changes, using only the sandbox copy.
mv -- "$DB_QUERY" "$PROJECT_ROOT/bin/db_query_real.sh" || exit 1
cat > "$DB_QUERY" <<'QUERY'
#!/bin/bash
: > "$CLI_DB_TOUCHED"
exec "${BASH_SOURCE[0]%/*}/db_query_real.sh" "$@"
QUERY
chmod u+x "$DB_QUERY" || exit 1

stdout="$TMPDIR/cli.stdout"
stderr="$TMPDIR/cli.stderr"

expect_help() {
    local label="$1" option
    timeout --kill-after=1s 1s "$SCHEDULER" --help > "$stdout" 2> "$stderr"
    assert_eq "$label exits successfully" 0 "$?"
    grep -Eiq '^usage:' "$stdout"
    assert_eq "$label prints usage on stdout" 0 "$?"
    assert_eq "$label leaves stderr empty" '' "$(cat "$stderr")"
    for option in --help --sequence --status --init --purge-all --service; do
        grep -Fq -- "$option" "$stdout"
        assert_eq "$label documents $option" 0 "$?"
    done
}

expect_error() {
    local label status
    printf -v label '%q ' "$@"
    label=${label% }
    timeout --kill-after=1s 1s "$SCHEDULER" "$@" > "$stdout" 2> "$stderr"
    status=$?
    assert_eq "$label exits with an argument error (exit $status)" 1 \
        "$((status != 0 && status != 124 && status != 137))"
    assert_eq "$label writes no stdout" '' "$(cat "$stdout")"
    grep -Eiq 'error|invalid|unknown|unexpected|usage' "$stderr"
    assert_eq "$label identifies the error on stderr" 0 "$?"
}

sqlite3 -bail "$DB_PATH" .dump > "$TMPDIR/before.sql" || exit 1
expect_help '--help'
expect_error --stats
expect_error svc-test
expect_error ''
expect_error --help --status
expect_error --sequence --sequence
expect_error --status --sequence
expect_error --init --help
expect_error --purge-all --help
expect_error --service
expect_error --service ''
expect_error --service --status
expect_error --service svc-test extra
expect_error --no-run --help

printf '%s\n' 'this is not a setting' > "$PROJECT_ROOT/.env" || exit 1
expect_help '--help with invalid configuration'
expect_error --stats
grep -Fq -- '--stats' "$stderr"
assert_eq 'invalid option takes precedence over invalid configuration' 0 "$?"

sqlite3 -bail "$DB_PATH" .dump > "$TMPDIR/after.sql" || exit 1
cmp -s "$TMPDIR/before.sql" "$TMPDIR/after.sql"
assert_eq 'database rows are unchanged' 0 "$?"
assert_eq 'scheduler never invokes its database helper' '' "$(find "$CLI_DB_TOUCHED" -print 2>/dev/null)"
assert_eq 'log directory was never created' '' "$(find "$LOG_DIR" -print 2>/dev/null)"
assert_eq 'scheduler never creates an execution lock' '' "$(find "${DB_PATH%/*}" -name '*.lock' -print)"

print_test_summary
