#!/bin/bash

# bin/db_query.sh
# SQLite3 query execution utility

# Do not execute a common.sh that another local user could have changed.
# common.sh checks everything else and fails if it cannot be trusted.
COMMON_SH="$(dirname "${BASH_SOURCE[0]}")/common.sh"
if [ -z "$(find "$COMMON_SH" -maxdepth 0 -type f \( -uid "$EUID" -o -uid 0 \) ! -perm /022)" ]; then
    echo "[Error] Refusing to start: $COMMON_SH must be a regular file owned by you or root and not writable by group or others. See \"File Permissions\" in README.md." >&2
    exit 1
fi
# shellcheck source=bin/common.sh
source "$COMMON_SH" || exit 1

# Ensure the database is initialized
if [ ! -f "$DB_PATH" ]; then
    echo "[Error] Database not found at $DB_PATH" >&2
    exit 1
fi

# Execute Query
# Execute Query with Concurrency Optimizations
# Use heredoc and skip PRAGMA output lines
set -o pipefail
STDERR_FILE=$(mktemp)

# Execute commands: PRAGMAs set up the connection, then run the query
# Skip first 2 lines (10000 from busy_timeout, wal from journal_mode)
sqlite3 -batch "$DB_PATH" <<EOSQL 2>"$STDERR_FILE" | tail -n +3
PRAGMA busy_timeout=10000;
PRAGMA journal_mode=WAL;
$1
EOSQL

# Capture sqlite3 exit code (first element of PIPESTATUS)
QUERY_EXIT=${PIPESTATUS[0]}

# Output errors to stderr (filter init noise)
if [ -s "$STDERR_FILE" ]; then
    grep -vE "^(-- Loading resources)$" "$STDERR_FILE" >&2
fi

rm -f "$STDERR_FILE"
set +o pipefail
exit $QUERY_EXIT
