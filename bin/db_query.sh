#!/bin/bash

# bin/db_query.sh
# SQLite3 query execution utility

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
# BATCH_GATE_SKIP_ENV=1 makes common.sh skip .env. It is passed on as a read-only
# variable that is not exported, which no caller can create from outside.
unset -v _BATCH_GATE_SKIP_ENV_INTERNAL 2>/dev/null || true
if [ "${BATCH_GATE_SKIP_ENV-}" = "1" ]; then
    _BATCH_GATE_SKIP_ENV_INTERNAL=1
    export -n _BATCH_GATE_SKIP_ENV_INTERNAL
    declare -r _BATCH_GATE_SKIP_ENV_INTERNAL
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
