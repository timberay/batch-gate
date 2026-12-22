#!/bin/bash
# --status lists trusted job logs of FAILED and TIMEOUT jobs below the table.
# shellcheck source=tests/test_helper.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.sh"

echo "=== Test: --status failed/timeout job logs ==="

export START_TIME=18:00 END_TIME=06:00 MAX_CONCURRENT_JOBS=1
HEADER='Failed/timeout job logs:'
RULE='-------------------------------------------------------------------------------------------------------------'
TABLE_HEADER=$(printf "%-25s | %-12s | %-10s | %-20s | %-12s | %-20s" \
    "Service Name" "Status" "Process" "Start Time" "Duration" "Message")

TEST_DB=''
STUB_DIR=''
cleanup() {
    if [ -n "$TEST_DB" ]; then cleanup_test_db "$TEST_DB"; fi
    if [ -n "$STUB_DIR" ]; then rm -rf -- "$STUB_DIR"; fi
}
trap cleanup EXIT

use_window() {
    local hour=2
    [ "$1" = outside ] && hour=12
    printf -v TZ 'UTC%+d' "$((10#$(date -u +%H) - hour))"
    export TZ
    TODAY=$(date +%F)
    YESTERDAY=$(date -d yesterday +%F)
}

job_log_root_for() {
    local normalized_path digest
    normalized_path=$(realpath -m -- "$1") || return 1
    digest=$(printf '%s' "$normalized_path" | sha256sum) || return 1
    printf '%s/jobs/%s\n' "$LOG_DIR" "${digest%% *}"
}

new_db() {
    if [ -n "$TEST_DB" ]; then cleanup_test_db "$TEST_DB"; fi
    TEST_DB=$(setup_test_db) || exit 1
    export DB_PATH="$TEST_DB"
    JOB_LOG_ROOT_DIR=$(job_log_root_for "$DB_PATH") || exit 1
}

# add_job ID SERVICE STATUS START_TIME [MESSAGE]; ID is the job id, and the service
# id is 100 + ID so that printing the service id as the job number fails.
add_job() {
    "$DB_QUERY" "INSERT INTO services (id, container_name) VALUES ($((100 + $1)), '$2');
        INSERT INTO jobs (id, service_id, status, start_time, message)
        VALUES ($1, $((100 + $1)), '$3', '$4', '${5:-}');" || exit 1
}

log_path() {
    printf '%s/%s/job_%s.log' "$JOB_LOG_ROOT_DIR" "$1" "$2"
}

make_log() {
    local path
    path=$(log_path "$1" "$2")
    mkdir -p -- "${path%/*}" || exit 1
    chmod 700 -- "$LOG_DIR/jobs" "$JOB_LOG_ROOT_DIR" "${path%/*}" || exit 1
    printf 'output of %s\n' "$1" > "$path" || exit 1
    chmod 600 -- "$path" || exit 1
}

# Keeps stdout only; stderr goes to STDERR_FILE.
run_status() {
    OUTPUT=$("$SCHEDULER" --status 2> "$STDERR_FILE")
    RC=$?
}
STDERR_FILE="$TMPDIR/status.stderr"

count_line() { grep -cxF -- "$1" <<< "$OUTPUT"; }
count_text() { grep -cF -- "$1" <<< "$OUTPUT"; }
count_match() { grep -cE -- "$1" <<< "$OUTPUT"; }
# The header and everything after it; everything before it.
section() { awk -v h="$HEADER" '$0 == h { found = 1 } found' <<< "$OUTPUT"; }
before_section() { awk -v h="$HEADER" '$0 == h { exit } { print }' <<< "$OUTPUT"; }

# --- 1: in window, mixed statuses and '|' in a message ---
echo "--- Scenario 1: in window, mixed statuses ---"
use_window inside
new_db
# TIMEOUT started later than FAILED, so table order differs from name and id order.
add_job 1 svc-a-failed FAILED "$TODAY 00:10:00" 'boom | pipe | tail'
add_job 2 svc-b-timeout TIMEOUT "$TODAY 00:20:00" 'too slow'
add_job 3 svc-done COMPLETED "$TODAY 00:30:00"
add_job 4 svc-orphan ORPHANED "$TODAY 00:05:00"
add_job 5 svc-nolog FAILED "$TODAY 00:01:00"
add_job 6 svc-running RUNNING "$TODAY 00:40:00"

# Without any log file the report has no section; adding logs must only append.
run_status
assert_eq "1 baseline: exit 0" 0 "$RC"
assert_eq "1 baseline: no header without log files" 0 "$(count_line "$HEADER")"
BASELINE="$OUTPUT"

make_log svc-a-failed 1
make_log svc-b-timeout 2
make_log svc-done 3
make_log svc-orphan 4
make_log svc-running 6
TIMEOUT_LINE="  svc-b-timeout (TIMEOUT, job #2): $(log_path svc-b-timeout 2)"
FAILED_LINE="  svc-a-failed (FAILED, job #1): $(log_path svc-a-failed 1)"

run_status
assert_eq "1: exit 0" 0 "$RC"
assert_eq "1: six-column table header kept" 1 "$(count_line "$TABLE_HEADER")"
assert_eq "1: message containing '|' kept intact" 1 \
    "$(count_match "^svc-a-failed +\| FAILED .*\| boom \| pipe \| tail\. Concurrency cap reached \(1/1\)\$")"
assert_eq "1: header printed once" 1 "$(count_line "$HEADER")"
assert_eq "1: header directly follows the closing rule" "$RULE" \
    "$(awk -v h="$HEADER" '$0 == h { print prev } { prev = $0 }' <<< "$OUTPUT")"
assert_eq "1: section holds only FAILED and TIMEOUT with logs, in table order" \
    "$(printf '%s\n' "$HEADER" "$TIMEOUT_LINE" "$FAILED_LINE")" "$(section)"
for excluded in svc-done:3 svc-orphan:4 svc-nolog:5 svc-running:6; do
    assert_eq "1: ${excluded%:*} not listed" 0 \
        "$(section | grep -cF -- "  ${excluded%:*} (")"
done
assert_eq "1: existing output unchanged, section appended without blank line" \
    "$(printf '%s\n' "$BASELINE" "$HEADER" "$TIMEOUT_LINE" "$FAILED_LINE")" "$OUTPUT"

# --- 2: outside window, section follows the Total Services footer ---
echo "--- Scenario 2: outside window ---"
use_window outside
new_db
add_job 1 svc-failed FAILED "$YESTERDAY 20:00:00" 'night failure'
make_log svc-failed 1
ENTRY="  svc-failed (FAILED, job #1): $(log_path svc-failed 1)"

check_outside() {
    local label="$1" footer="$2"
    run_status
    assert_eq "2 $label: exit 0" 0 "$RC"
    assert_eq "2 $label: Total Services footer kept" 1 "$(count_line "$footer")"
    assert_eq "2 $label: footer, header, entry are the last lines in order" \
        "$(printf '%s\n' "$footer" "$HEADER" "$ENTRY")" "$(tail -n 3 <<< "$OUTPUT")"
}
check_outside "no runs" 'Total Services: 1 | (no runs yet)'
"$DB_QUERY" "INSERT INTO runs (id, started_at, ended_at, status, total_services, failed_count)
    VALUES (1, '$YESTERDAY 19:00:00', '$YESTERDAY 21:00:00', 'COMPLETED', 1, 1);
    UPDATE jobs SET run_id=1;" || exit 1
check_outside "with run" 'Total Services: 1 | Run #1 done: 1/1'

# --- 3a: nothing to list ---
echo "--- Scenario 3a: nothing to list ---"
for window in inside outside; do
    use_window "$window"
    new_db
    if [ "$window" = inside ]; then
        start="$TODAY 00:10:00" unstarted=WAITING
    else
        start="$YESTERDAY 20:00:00" unstarted='NOT RUN'
    fi
    add_job 1 svc-done COMPLETED "$start"
    add_job 2 svc-failed FAILED "$start"
    add_job 3 svc-timeout TIMEOUT "$start"
    "$DB_QUERY" "INSERT INTO services (id, container_name) VALUES (4, 'svc-new');" || exit 1
    make_log svc-done 1
    run_status
    assert_eq "3a $window: exit 0" 0 "$RC"
    assert_eq "3a $window: unstarted row shown as $unstarted" 1 \
        "$(count_match "^svc-new +\| $unstarted +\|")"
    assert_eq "3a $window: header omitted" 0 "$(count_text "$HEADER")"
done

# --- 3b: logs that fail require_trusted ---
echo "--- Scenario 3b: untrusted logs ---"
use_window inside

# Turns the existing log of SERVICE ID into one that require_trusted rejects.
break_trust() {
    local mode="$1" path
    path=$(log_path "$2" "$3")
    case "$mode" in
        symlink)
            mv -- "$path" "$path.target" && ln -s -- "$path.target" "$path" || exit 1 ;;
        group-writable) chmod g+w -- "$path" || exit 1 ;;
        other-writable) chmod o+w -- "$path" || exit 1 ;;
    esac
}

for mode in symlink group-writable other-writable; do
    new_db
    add_job 1 svc-bad FAILED "$TODAY 00:30:00"
    make_log svc-bad 1
    break_trust "$mode" svc-bad 1
    run_status
    assert_eq "3b $mode alone: exit 0" 0 "$RC"
    assert_eq "3b $mode alone: row still shown" 1 "$(count_match '^svc-bad +\| FAILED ')"
    assert_eq "3b $mode alone: header omitted" 0 "$(count_text "$HEADER")"
    assert_eq "3b $mode alone: no error on stdout" 0 "$(count_text '[Error]')"

    # Untrusted rows before and after the good one in table order.
    add_job 2 svc-good TIMEOUT "$TODAY 00:20:00"
    add_job 3 svc-bad-late FAILED "$TODAY 00:10:00"
    make_log svc-good 2
    make_log svc-bad-late 3
    break_trust "$mode" svc-bad-late 3
    run_status
    good="  svc-good (TIMEOUT, job #2): $(log_path svc-good 2)"
    assert_eq "3b $mode mixed: exit 0" 0 "$RC"
    assert_eq "3b $mode mixed: trusted entry is printed" 1 "$(count_line "$good")"
    assert_eq "3b $mode mixed: only the trusted entry is listed" \
        "$(printf '%s\n' "$HEADER" "$good")" "$(section)"
    assert_eq "3b $mode mixed: no error on stdout" 0 "$(count_text '[Error]')"
done

# A name that job_log_note would reject is not linked, even if a file exists.
new_db
add_job 1 'bad name' FAILED "$TODAY 00:10:00"
make_log 'bad name' 1
run_status
assert_eq "3c invalid name: exit 0" 0 "$RC"
assert_eq "3c invalid name: header omitted" 0 "$(count_text "$HEADER")"

# --- 4: JOB_LOG_ROOT calculation failure ---
echo "--- Scenario 4: realpath / sha256sum failure ---"
use_window inside
new_db
add_job 1 svc-failed FAILED "$TODAY 00:10:00" 'stub case'
make_log svc-failed 1
ENTRY="  svc-failed (FAILED, job #1): $(log_path svc-failed 1)"

run_status
assert_eq "4 control: exit 0" 0 "$RC"
assert_eq "4 control: header printed" 1 "$(count_line "$HEADER")"
assert_eq "4 control: entry printed" 1 "$(count_line "$ENTRY")"
# The control report up to the section is what a stubbed run must still print.
WITHOUT_SECTION=$(before_section)

STUB_DIR=$(mktemp -d "$TMPDIR/stubs.XXXXXX") || exit 1
for tool in realpath sha256sum; do
    mkdir -- "$STUB_DIR/$tool" || exit 1
    printf '#!/bin/bash\necho "stub %s failure" >&2\nexit 1\n' "$tool" > "$STUB_DIR/$tool/$tool"
    chmod 755 "$STUB_DIR/$tool/$tool" || exit 1

    # The stub applies to this one command only.
    OUTPUT=$(PATH="$STUB_DIR/$tool:$PATH" "$SCHEDULER" --status 2> "$STDERR_FILE")
    RC=$?
    assert_eq "4 $tool stub: exit 0" 0 "$RC"
    assert_eq "4 $tool stub: table row kept" 1 "$(count_match '^svc-failed +\| FAILED .*stub case')"
    assert_eq "4 $tool stub: summary kept" 1 "$(count_match '^Window progress: 0/1 succeeded ')"
    assert_eq "4 $tool stub: header omitted" 0 "$(count_text "$HEADER")"
    assert_eq "4 $tool stub: no error text on stdout" 0 "$(count_match "stub $tool failure|\[Error\]")"
    assert_eq "4 $tool stub: stdout equals the report without the section" \
        "$WITHOUT_SECTION" "$OUTPUT"

    # The moved calculation keeps its error exit for --service.
    case "$tool" in
        realpath) message="[Error] Failed to resolve database path for job logs: '$DB_PATH'." ;;
        sha256sum) message="[Error] Failed to compute job log directory for database '$DB_PATH'." ;;
    esac
    OUTPUT=$(PATH="$STUB_DIR/$tool:$PATH" "$SCHEDULER" --service svc-failed 2>&1)
    RC=$?
    assert_eq "4 $tool stub: --service still exits 1" 1 "$RC"
    assert_eq "4 $tool stub: --service keeps its error message" 1 "$(count_text "$message")"
done

# --- 5: a real failed --service job ---
echo "--- Scenario 5: real --service failure ---"
use_window inside
new_db
"$DB_QUERY" "INSERT INTO services (id, container_name, is_active) VALUES (100, 'svc-real', 1);" || exit 1
cat > "$TMPDIR/workload" <<'JOB'
#!/bin/bash
echo "workload $1"
exit 7
JOB
chmod u+x "$TMPDIR/workload" || exit 1
JOB_EXECUTABLE="$TMPDIR/workload" "$SCHEDULER" --service svc-real > "$TMPDIR/service.out" 2>&1
assert_eq "5: --service returns the workload exit code" 7 "$?"
JOB_ID=$("$DB_QUERY" "SELECT id FROM jobs WHERE status='FAILED';") || exit 1
assert_eq "5: job id differs from the service id 100" 1 "$JOB_ID"
REAL_LOG=$(log_path svc-real "$JOB_ID")
assert_eq "5: real log file written at the documented path" 0 \
    "$(grep -Fxq 'workload svc-real' "$REAL_LOG"; echo $?)"
run_status
assert_eq "5: exit 0" 0 "$RC"
assert_eq "5: real log path listed under the header" \
    "$(printf '%s\n' "$HEADER" "  svc-real (FAILED, job #$JOB_ID): $REAL_LOG")" "$(section)"
# A non-canonical DB_PATH must hash to the same job log root as --service.
OUTPUT=$(DB_PATH="$PROJECT_ROOT/data/../data/${TEST_DB##*/}" "$SCHEDULER" --status 2> "$STDERR_FILE")
RC=$?
assert_eq "5 non-canonical DB_PATH: exit 0" 0 "$RC"
assert_eq "5 non-canonical DB_PATH: real log path listed under the header" \
    "$(printf '%s\n' "$HEADER" "  svc-real (FAILED, job #$JOB_ID): $REAL_LOG")" "$(section)"

# --- 6: special characters in LOG_DIR are printed unchanged ---
echo "--- Scenario 6: special characters in LOG_DIR ---"
use_window inside
new_db
export LOG_DIR="$TMPDIR/log dir |%s\\n:"
mkdir -p -- "$LOG_DIR" || exit 1
chmod 700 -- "$LOG_DIR" || exit 1
JOB_LOG_ROOT_DIR=$(job_log_root_for "$DB_PATH") || exit 1
add_job 1 svc-failed FAILED "$TODAY 00:10:00"
make_log svc-failed 1
run_status
assert_eq "6: exit 0" 0 "$RC"
assert_eq "6: path printed unchanged" 1 \
    "$(count_line "  svc-failed (FAILED, job #1): $(log_path svc-failed 1)")"

# --- 7: a failing status query still exits 1 ---
echo "--- Scenario 7: status query failure ---"
new_db
"$DB_QUERY" "ALTER TABLE services RENAME COLUMN container_name TO name;" || exit 1
run_status
assert_eq "7: query failure exits 1" 1 "$RC"
assert_eq "7: failure comes from the SQL query" 1 "$(grep -cF 'no such column' "$STDERR_FILE")"
assert_eq "7: header omitted" 0 "$(count_text "$HEADER")"

# --- 8: a trailing newline in DB_PATH stays part of the hashed path ---
echo "--- Scenario 8: DB_PATH ending in a newline ---"
use_window inside
cleanup_test_db "$TEST_DB"
TEST_DB="$PROJECT_ROOT/data/newline.db"$'\n'
export DB_PATH="$TEST_DB"
sqlite3 -bail "$DB_PATH" < "$PROJECT_ROOT/sql/init_db.sql" > /dev/null || exit 1
# job_log_root_for would lose the newline, so hash the whole path here.
digest=$(printf '%s' "$DB_PATH" | sha256sum) || exit 1
JOB_LOG_ROOT_DIR="$LOG_DIR/jobs/${digest%% *}"
add_job 1 svc-failed FAILED "$TODAY 00:10:00"
make_log svc-failed 1
run_status
assert_eq "8: exit 0" 0 "$RC"
assert_eq "8: log found under the hash of the unchanged path" 1 \
    "$(count_line "  svc-failed (FAILED, job #1): $(log_path svc-failed 1)")"

print_test_summary
