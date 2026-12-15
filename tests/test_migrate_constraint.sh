#!/bin/bash

# tests/test_migrate_constraint.sh
# Test that migrate_db.sh correctly updates the status CHECK constraint

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_ROOT/tests/test_helper.sh"

echo "=============================="
echo "[Test] Migration: Status Constraint Update"
echo "=============================="

# --- Case 1: Old schema (without ORPHANED/TIMEOUT) gets migrated ---
echo ""
echo "[Case 1] Old schema without ORPHANED/TIMEOUT gets updated"

TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"

# Recreate jobs table with OLD schema (no ORPHANED, no TIMEOUT in CHECK)
sqlite3 "$TEST_DB" <<'SQL'
DROP TABLE IF EXISTS jobs;
CREATE TABLE jobs (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    service_id INTEGER NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('WAITING', 'RUNNING', 'COMPLETED', 'FAILED')),
    pid INTEGER,
    process_state TEXT DEFAULT 'UNKNOWN',
    start_time DATETIME,
    end_time DATETIME,
    duration INTEGER,
    message TEXT,
    FOREIGN KEY (service_id) REFERENCES services(id)
);
SQL

# Insert a test row to verify data preservation
sqlite3 "$TEST_DB" "INSERT INTO services (container_name, priority) VALUES ('migrate_test', 1);"
sqlite3 "$TEST_DB" "INSERT INTO jobs (service_id, status, start_time) VALUES (1, 'COMPLETED', datetime('now'));"

# Run migration
"$PROJECT_ROOT/bin/migrate_db.sh"
MIGRATE_EXIT=$?

assert_eq "migrate_db.sh exits successfully" "0" "$MIGRATE_EXIT"

# Verify ORPHANED is now accepted
sqlite3 "$TEST_DB" "INSERT INTO jobs (service_id, status, start_time) VALUES (1, 'ORPHANED', datetime('now'));" 2>/dev/null
ORPHAN_EXIT=$?
assert_eq "ORPHANED status accepted after migration" "0" "$ORPHAN_EXIT"

# Verify TIMEOUT is now accepted
sqlite3 "$TEST_DB" "INSERT INTO jobs (service_id, status, start_time) VALUES (1, 'TIMEOUT', datetime('now'));" 2>/dev/null
TIMEOUT_EXIT=$?
assert_eq "TIMEOUT status accepted after migration" "0" "$TIMEOUT_EXIT"

# Verify old data was preserved
OLD_ROW=$(sqlite3 "$TEST_DB" "SELECT status FROM jobs WHERE id=1;")
assert_eq "Pre-existing COMPLETED row preserved" "COMPLETED" "$OLD_ROW"

# --- Case 2: Current schema (already has ORPHANED/TIMEOUT) is a no-op ---
echo ""
echo "[Case 2] Current schema is a no-op (no error)"

TEST_DB2=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB2"
"$PROJECT_ROOT/bin/migrate_db.sh"
NOOP_EXIT=$?
assert_eq "migrate_db.sh on current schema exits successfully" "0" "$NOOP_EXIT"

# Print the columns of an index on jobs in order, e.g. "service_id,status,start_time"
index_columns() {
    sqlite3 "$1" "SELECT group_concat(name) FROM (SELECT name FROM pragma_index_info('$2') ORDER BY seqno);"
}

# Replace jobs with the old CHECK constraint (no ORPHANED/TIMEOUT, but PENDING),
# linked to runs and indexed. Rows: 1 linked to run 7, 2 manual, 3 from "$2".
seed_old_constraint() {
    sqlite3 -bail "$1" <<SQL || exit 1
DROP TABLE jobs;
CREATE TABLE jobs (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    service_id INTEGER NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('WAITING', 'RUNNING', 'COMPLETED', 'FAILED', 'PENDING')),
    pid INTEGER,
    pid_starttime INTEGER,
    process_state TEXT DEFAULT 'UNKNOWN',
    start_time DATETIME,
    end_time DATETIME,
    duration INTEGER,
    message TEXT,
    run_id INTEGER REFERENCES runs(id),
    FOREIGN KEY (service_id) REFERENCES services(id)
);
CREATE INDEX idx_jobs_run_id ON jobs(run_id);
INSERT INTO services (container_name) VALUES ('migrate_test');
INSERT INTO runs (id, started_at, status) VALUES (7, datetime('now', 'localtime'), 'RUNNING');
INSERT INTO jobs (id, service_id, status, run_id, message) VALUES
    (1, 1, 'RUNNING', 7, 'linked'), (2, 1, 'COMPLETED', NULL, 'manual'), (3, 1, '$2', 7, 'last');
SQL
}

# --- Case 3: run links and indexes survive the table recreation, twice ---
echo ""
echo "[Case 3] run_id and indexes are kept when the table is recreated"

TEST_DB3=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB3"
seed_old_constraint "$TEST_DB3" FAILED
BEFORE=$(sqlite3 "$TEST_DB3" "SELECT id, status, run_id, message FROM jobs ORDER BY id;")
for pass in first second; do
    "$PROJECT_ROOT/bin/migrate_db.sh" >/dev/null
    assert_eq "$pass migration exits successfully" "0" "$?"
done
assert_eq "constraint was updated" "1" \
    "$(sqlite3 "$TEST_DB3" "SELECT sql LIKE '%ORPHANED%' FROM sqlite_master WHERE name='jobs';")"
assert_eq "rows keep their run_id, set or NULL" "$BEFORE" \
    "$(sqlite3 "$TEST_DB3" "SELECT id, status, run_id, message FROM jobs ORDER BY id;")"
assert_eq "run_id still references runs" "runs" \
    "$(sqlite3 "$TEST_DB3" "SELECT \"table\" FROM pragma_foreign_key_list('jobs') WHERE \"from\"='run_id';")"
assert_eq "idx_jobs_run_id columns" "run_id" "$(index_columns "$TEST_DB3" idx_jobs_run_id)"
assert_eq "idx_jobs_service_status_start columns" "service_id,status,start_time" \
    "$(index_columns "$TEST_DB3" idx_jobs_service_status_start)"

# --- Case 4: a failed copy keeps the original and stops the scheduler ---
echo ""
echo "[Case 4] Failed copy: original kept, scheduler does not start"

TEST_DB4=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB4"
seed_old_constraint "$TEST_DB4" PENDING  # refused by the new CHECK
BEFORE=$(sqlite3 "$TEST_DB4" "SELECT * FROM jobs ORDER BY id; SELECT * FROM runs;")
"$PROJECT_ROOT/bin/migrate_db.sh" >/dev/null 2>&1
assert_eq "migration reports the failure" "1" "$?"

# The window is always open, so a scheduler that started would recover and dispatch.
OUTPUT=$(START_TIME=00:00 END_TIME=23:59 timeout -k 2 10 "$SCHEDULER" 2>&1)
assert_eq "scheduler exits 1" "1" "$?"
assert_eq "scheduler names the cause" "1" "$(grep -c '\[Error\] Database migration failed' <<<"$OUTPUT")"
assert_eq "rows, links and the open run are untouched" "$BEFORE" \
    "$(sqlite3 "$TEST_DB4" "SELECT * FROM jobs ORDER BY id; SELECT * FROM runs;")"
assert_eq "original index kept" "run_id" "$(index_columns "$TEST_DB4" idx_jobs_run_id)"
assert_eq "no leftover jobs_old" "0" \
    "$(sqlite3 "$TEST_DB4" "SELECT COUNT(*) FROM sqlite_master WHERE name='jobs_old';")"

# --- Case 5: a failed lookup is not taken for a missing column ---
echo ""
echo "[Case 5] Unreadable database"

TEST_DB5="$PROJECT_ROOT/data/unreadable_$$.db"
echo "this is not a database, only a text file" > "$TEST_DB5"
OUTPUT=$(DB_PATH="$TEST_DB5" "$PROJECT_ROOT/bin/migrate_db.sh" 2>&1)
assert_eq "migration of an unreadable DB fails" "1" "$?"
assert_eq "no column is added after a failed lookup" "0" "$(grep -c 'Adding column' <<<"$OUTPUT")"

cleanup_test_db "$TEST_DB"
cleanup_test_db "$TEST_DB2"
cleanup_test_db "$TEST_DB3"
cleanup_test_db "$TEST_DB4"
cleanup_test_db "$TEST_DB5"

print_test_summary
exit $?
