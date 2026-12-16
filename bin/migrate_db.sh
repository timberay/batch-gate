#!/bin/bash

# bin/migrate_db.sh
# SQLite3 Schema Migration Utility
# This script ensures the database schema is up-to-date by adding missing columns.

# Before executing common.sh, check it and every directory above it by the rules
# of require_trusted in common.sh: owned by us or root, no symbolic link, not
# writable by group or others, and a sticky shared directory such as /tmp only
# right above a private one. Once all of them pass, no other account can swap
# the file between this check and "source", so nothing more is needed.
check_common_sh() {
    local path="$1" kinds
    local -a paths=()
    while [ -n "$path" ]; do
        paths+=("$path")
        path="${path%/*}"
    done
    paths+=("/")
    # One letter per path: Private dir, File, Dir, Shared dir, X = not trusted.
    # A path that find cannot look up gets none, so the letters are counted.
    kinds="$(find "${paths[@]}" -maxdepth 0 \( \
        -type d -uid "$EUID" ! -perm /077 -printf P \
        -o ! -uid "$EUID" ! -uid 0 -printf X \
        -o -type f ! -perm /022 -printf F \
        -o -type d ! -perm /022 -printf D \
        -o -type d -perm -1000 -printf S \
        -o -printf X \))"
    if [ "${#kinds}" -ne "${#paths[@]}" ]; then
        printf '[Error] Refusing to start: %q or a directory above it cannot be looked up. See "File Permissions" in README.md.\n' "$1" >&2
        return 1
    fi
    kinds="${kinds//PS/PP}"
    [[ "$kinds" =~ ^F[PD]+$ ]] && return 0
    kinds="${kinds%%[XS]*}"
    printf '[Error] Refusing to start: %q must be owned by you or root, not be a symbolic link and not be writable by group or others. See "File Permissions" in README.md.\n' "${paths[${#kinds}]:-$1}" >&2
    return 1
}
COMMON_SH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
check_common_sh "$COMMON_SH" || exit 1
# shellcheck source=bin/common.sh
source "$COMMON_SH" || exit 1

# Ensure database exists
if [ ! -f "$DB_PATH" ]; then
    # If DB doesn't exist, we skip migration as it will be created by init_db.sql later
    exit 0
fi

# Helper function for safe concurrent DB access
# Pass SQL as an argument, never on stdin: sqlite3 then stops at the first error
# and an open transaction is rolled back when it exits.
migrate_query() {
    sqlite3 "$DB_PATH" "PRAGMA busy_timeout=10000; PRAGMA journal_mode=WAL; $1"
}

# Function to add column if it doesn't exist
add_column_if_missing() {
    local TABLE=$1
    local COLUMN=$2
    local TYPE_AND_DEFAULT=$3

    # A failed lookup must not pass for a missing column
    local TABLE_INFO
    if ! TABLE_INFO=$(migrate_query "PRAGMA table_info($TABLE);"); then
        echo "[Migration] [Error] Failed to read the columns of '$TABLE'." >&2
        return 1
    fi

    if ! grep -q "|$COLUMN|" <<<"$TABLE_INFO"; then
        echo "[Migration] Adding column '$COLUMN' to table '$TABLE'..."
        migrate_query "ALTER TABLE $TABLE ADD COLUMN $COLUMN $TYPE_AND_DEFAULT;"
        if [ $? -eq 0 ]; then
            echo "[Migration] Successfully added '$COLUMN' to '$TABLE'."
        else
            echo "[Migration] [Error] Failed to add '$COLUMN' to '$TABLE'." >&2
            return 1
        fi
    fi
    return 0
}

echo "[Migration] Checking database schema for $DB_PATH..."

# 1. Services Table Migrations
add_column_if_missing "services" "is_active" "INTEGER DEFAULT 1" || exit 1
add_column_if_missing "services" "max_attempts_per_window" \
    "INTEGER NOT NULL DEFAULT 0 CHECK (typeof(max_attempts_per_window)='integer' AND max_attempts_per_window BETWEEN 0 AND 999999999)" || exit 1

# 2. Jobs Table Migrations
add_column_if_missing "jobs" "pid" "INTEGER" || exit 1
add_column_if_missing "jobs" "pid_starttime" "INTEGER" || exit 1
add_column_if_missing "jobs" "process_state" "TEXT DEFAULT 'UNKNOWN'" || exit 1

# 3.1 Runs Table — cycle-based history (added 2026-04)
echo "[Migration] Ensuring runs table exists..."
migrate_query "CREATE TABLE IF NOT EXISTS runs (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    started_at      DATETIME NOT NULL,
    ended_at        DATETIME,
    status          TEXT NOT NULL CHECK(status IN ('RUNNING','COMPLETED','PARTIAL','ABORTED')),
    triggered_by    TEXT NOT NULL DEFAULT 'auto' CHECK(triggered_by IN ('auto','manual','init')),
    total_services  INTEGER,
    completed_count INTEGER DEFAULT 0,
    failed_count    INTEGER DEFAULT 0,
    timeout_count   INTEGER DEFAULT 0,
    orphaned_count  INTEGER DEFAULT 0
);" || exit 1
migrate_query "CREATE INDEX IF NOT EXISTS idx_runs_status ON runs(status);" || exit 1
migrate_query "CREATE INDEX IF NOT EXISTS idx_runs_started_at ON runs(started_at);" || exit 1

# 3.2 Jobs.run_id — FK into runs, plus the indexes on jobs (also used in step 4)
add_column_if_missing "jobs" "run_id" "INTEGER REFERENCES runs(id)" || exit 1
JOBS_INDEXES="CREATE INDEX IF NOT EXISTS idx_jobs_run_id ON jobs(run_id);
CREATE INDEX IF NOT EXISTS idx_jobs_service_status_start ON jobs(service_id, status, start_time);"
migrate_query "$JOBS_INDEXES" || exit 1

# 3. Heartbeat Table Migration
echo "[Migration] Ensuring heartbeat table exists..."
migrate_query "CREATE TABLE IF NOT EXISTS heartbeat (id INTEGER PRIMARY KEY, last_pulse DATETIME);" || exit 1

# 4. Jobs Table Status Constraint Migration (Requires table recreation in SQLite)
check_and_update_status_constraint() {
    local SCHEMA
    if ! SCHEMA=$(migrate_query "SELECT sql FROM sqlite_master WHERE type='table' AND name='jobs';"); then
        echo "[Migration] [Error] Failed to read the schema of 'jobs'." >&2
        return 1
    fi
    if ! echo "$SCHEMA" | grep -q "ORPHANED" || ! echo "$SCHEMA" | grep -q "TIMEOUT"; then
        echo "[Migration] Updating status CHECK constraint in 'jobs' table..."

        # The indexes follow jobs to its old name, so they are recreated after the drop
        if migrate_query "PRAGMA foreign_keys=OFF;
BEGIN TRANSACTION;

ALTER TABLE jobs RENAME TO jobs_old;

CREATE TABLE jobs (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    service_id INTEGER NOT NULL,
    run_id INTEGER REFERENCES runs(id),
    status TEXT NOT NULL CHECK(status IN ('WAITING', 'RUNNING', 'COMPLETED', 'FAILED', 'TIMEOUT', 'ORPHANED')),
    pid INTEGER,
    pid_starttime INTEGER,
    process_state TEXT DEFAULT 'UNKNOWN',
    start_time DATETIME,
    end_time DATETIME,
    duration INTEGER,
    message TEXT,
    FOREIGN KEY (service_id) REFERENCES services(id)
);

INSERT INTO jobs (id, service_id, run_id, status, pid, pid_starttime, process_state, start_time, end_time, duration, message)
    SELECT id, service_id, run_id, status, pid, pid_starttime, process_state, start_time, end_time, duration, message FROM jobs_old;

DROP TABLE jobs_old;

$JOBS_INDEXES

COMMIT;"; then
            echo "[Migration] Successfully updated status constraint."
        else
            echo "[Migration] [Error] Failed to update status constraint." >&2
            return 1
        fi
    fi
    return 0
}

check_and_update_status_constraint || exit 1

echo "[Migration] Database schema is up-to-date."
exit 0
