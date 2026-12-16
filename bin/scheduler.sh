#!/bin/bash

# bin/scheduler.sh
# Resource-Aware Orchestrator Main Script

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
validate_settings || exit 1

source "$PROJECT_ROOT/bin/monitor.sh"
DB_QUERY="$PROJECT_ROOT/bin/db_query.sh"
JOB_TIMEOUT_SEC="${JOB_TIMEOUT_SEC:-36000}"
export JOB_TIMEOUT_SEC
JOB_IDLE_TIMEOUT="${JOB_IDLE_TIMEOUT:-0}"
export JOB_IDLE_TIMEOUT

# If LOG_DIR is relative, prepend PROJECT_ROOT
if [[ "$LOG_DIR" != /* ]]; then
    LOG_DIR="$PROJECT_ROOT/$LOG_DIR"
fi

mkdir -p "$LOG_DIR"
# Check the result too: a default ACL can override umask.
require_trusted "$LOG_DIR/" || exit 1

# Function to check if current time is within range
# Supports cross-day ranges (e.g. 18:00 to 06:00)
check_time_range() {
    local START=$1
    local END=$2
    local CURRENT=${3:-$(date +%H:%M)}
    
    # Convert to minutes from midnight
    local S_MIN=$(( $(date -d "$START" +%-H)*60 + $(date -d "$START" +%-M) ))
    local E_MIN=$(( $(date -d "$END" +%-H)*60 + $(date -d "$END" +%-M) ))
    local C_MIN=$(( $(date -d "$CURRENT" +%-H)*60 + $(date -d "$CURRENT" +%-M) ))
    
    if [ "$S_MIN" -le "$E_MIN" ]; then
        if [ "$C_MIN" -ge "$S_MIN" ] && [ "$C_MIN" -lt "$E_MIN" ]; then
            echo "true"; return 0
        fi
    else
        # Cross-day (e.g. 18:00 to 06:00)
        if [ "$C_MIN" -ge "$S_MIN" ] || [ "$C_MIN" -lt "$E_MIN" ]; then
            echo "true"; return 0
        fi
    fi
    echo "false"; return 1
}

# Resolve the most recent working-window *start* boundary as a
# 'YYYY-MM-DD HH:MM:SS' datetime, suitable for comparing against a run's
# started_at column. Used to gate auto-run reopening to once per window
# session: once a cycle completes within the current session, no new auto
# run opens until the scheduler exits and re-enters the window (the next
# night). Mirrors check_time_range's minute-of-day math so the two stay
# consistent. For a cross-midnight window (e.g. 18:00->06:00), the post-
# midnight "morning" part belongs to the PREVIOUS calendar day's session,
# so the boundary is yesterday's START. Args: $1=START, $2=END,
# $3=CURRENT (HH:MM, defaults to now — overridable for tests).
current_window_start_dt() {
    local START=$1
    local END=$2
    local CURRENT=${3:-$(date +%H:%M)}
    local S_MIN=$(( $(date -d "$START" +%-H)*60 + $(date -d "$START" +%-M) ))
    local E_MIN=$(( $(date -d "$END" +%-H)*60 + $(date -d "$END" +%-M) ))
    local C_MIN=$(( $(date -d "$CURRENT" +%-H)*60 + $(date -d "$CURRENT" +%-M) ))
    local DAY="today"
    if [ "$S_MIN" -gt "$E_MIN" ] && [ "$C_MIN" -lt "$E_MIN" ]; then
        DAY="yesterday"
    fi
    echo "$(date -d "$DAY" +%Y-%m-%d) $START:00"
}

# Subroutine to log to console and DB if needed
log() {
    local LOG_FILE="$LOG_DIR/scheduler_$(date +%Y%m%d).log"
    local MESSAGE="[$(date '+%Y-%m-%d %H:%M:%S')] $1"
    echo "$MESSAGE"
    echo "$MESSAGE" >> "$LOG_FILE"
}

# Helper to format duration
format_duration() {
    local SECS=$1
    if [ -z "$SECS" ]; then echo "-"; return; fi
    local H=$((SECS / 3600))
    local M=$(( (SECS % 3600) / 60 ))
    local S=$((SECS % 60))
    printf "%dh %dm %ds" "$H" "$M" "$S"
}

# Values read from the database are checked twice: by the query, so that a name
# or number with a newline or '|' in it cannot pass for other rows or columns,
# and again by the shell before they are used.
MAX_ID=999999999999999 # 15 digits, the most validate_integer accepts

# valid_id VALUE [MIN]: a number such as a job id, PID or starttime. MIN is 1.
valid_id() {
    validate_integer "$1" "${2:-1}" "$MAX_ID" 2>/dev/null
}

MANUAL_RUNNING_JOB="(run_id IS NULL AND process_state IS 'MANUAL_RUNNING')"
MANUAL_UNKNOWN_JOB="(run_id IS NULL AND process_state IS 'MANUAL_UNKNOWN')"

# The caller holds svc_lock_fd until it closes its copy. A dispatched child
# inherits the descriptor, so its copy can keep the lock through a crash.
acquire_service_lock() {
    local LOCK_FILE="${DB_PATH}.svc.$1.lock" LOCK_EXIT
    exec {svc_lock_fd}>>"$LOCK_FILE" || return 2
    flock -n -x "$svc_lock_fd" && return 0
    LOCK_EXIT=$?
    exec {svc_lock_fd}>&-
    return "$LOCK_EXIT"
}

# Only the manual owner records an exit status. Recovery marks the result
# unknown after confirmed loss and leaves unreadable identities for a later check.
recover_manual_jobs() {
    local FILTER=${1:-1} ROWS JID JPID JSTART CURRENT_START PROBE_ERROR UPDATED
    if ! ROWS=$("$DB_QUERY" "SELECT id, pid, pid_starttime FROM jobs
          WHERE status='RUNNING' AND $MANUAL_RUNNING_JOB AND ($FILTER)
          AND id BETWEEN 1 AND $MAX_ID
          AND typeof(pid)='integer' AND typeof(pid_starttime)='integer';"); then
        log "[Error] Failed to look up manual jobs to recover."
        return 1
    fi
    while IFS='|' read -r JID JPID JSTART; do
        if ! valid_id "$JID" || ! valid_id "$JPID" || ! valid_id "$JSTART"; then
            continue
        fi
        case "$(get_process_state "$JPID")" in
            EXITED)
                # /proc can hide a live process. Only a confirmed absence
                # from the signal-0 probe is enough to mark the owner lost.
                if PROBE_ERROR=$(LC_ALL=C builtin kill -0 "$JPID" 2>&1) ||
                   [[ "$PROBE_ERROR" != *" No such process" ]]; then
                    continue
                fi
                ;;
            ZOMBIE) ;;
            *)
                verify_pid_identity "$JPID" "$JSTART" && continue
                CURRENT_START=$(get_pid_starttime "$JPID")
                if ! valid_id "$CURRENT_START" || [ "$CURRENT_START" = "$JSTART" ]; then
                    continue
                fi
                ;;
        esac
        if ! UPDATED=$("$DB_QUERY" "UPDATE jobs SET status='ORPHANED', process_state='MANUAL_UNKNOWN'
              WHERE id=$JID AND pid=$JPID AND pid_starttime=$JSTART
              AND status='RUNNING' AND $MANUAL_RUNNING_JOB; SELECT changes();"); then
            log "[Error] Failed to mark manual job id=$JID as ORPHANED."
        elif [ "$UPDATED" = "1" ]; then
            log "[Recovery] Manual owner lost for job id=$JID (PID=$JPID). Result is unknown."
        fi
    done <<< "$ROWS"
}

# SQL condition: service row "s" has a usable id and a name that validate_name
# accepts. The two lengths differ if the name has a NUL, where GLOB stops.
VALID_SERVICE="(s.id BETWEEN 1 AND $MAX_ID
    AND typeof(s.container_name)='text'
    AND s.container_name GLOB '[a-zA-Z0-9]*'
    AND s.container_name NOT GLOB '*[^a-zA-Z0-9._-]*'
    AND length(s.container_name) = length(CAST(s.container_name AS BLOB))
    AND length(s.container_name) <= $(service_name_max))"

# Query for jobs and their services; callers append conditions. Prints
# "id|pid|starttime|name", with an empty pid or starttime if none was recorded,
# or "id|INVALID||" if any of the values is damaged.
SELECT_JOBS="SELECT j.id, CASE WHEN $VALID_SERVICE
        AND (j.pid IS NULL OR (typeof(j.pid)='integer' AND j.pid BETWEEN 2 AND $MAX_ID))
        AND (j.pid_starttime IS NULL OR (typeof(j.pid_starttime)='integer' AND j.pid_starttime BETWEEN 1 AND $MAX_ID))
    THEN ifnull(j.pid, '') || '|' || ifnull(j.pid_starttime, '') || '|' || s.container_name
    ELSE 'INVALID||' END
    FROM jobs j JOIN services s ON j.service_id=s.id"

# valid_job PID STARTTIME NAME: check the values of one SELECT_JOBS row.
valid_job() {
    { [ -z "$1" ] || valid_id "$1" 2; } && { [ -z "$2" ] || valid_id "$2"; } && validate_name "$3" 2>/dev/null
}

# next_id_ok TABLE: SQL condition that the next AUTOINCREMENT id of TABLE is one
# that valid_id accepts. Inserts depend on it, because a row that the shell
# refuses after the commit would stay RUNNING without a process.
next_id_ok() {
    echo "max(ifnull((SELECT max(id) FROM $1), 0), ifnull((SELECT max(seq) FROM sqlite_sequence WHERE name='$1'), 0)) < $MAX_ID"
}

log_out_of_range() {
    log "[Error] Cannot start jobs: an id in the $1 table is out of range. See \"Fix Ids Out of Range\" in README.md."
}

# Run lifecycle helpers — cycle-based history.
# Each "run" is one scheduling cycle: opened on window entry (idempotent),
# closed when all services have a row OR the window ends OR the scheduler
# shuts down. State machine: RUNNING → {COMPLETED | PARTIAL | ABORTED}.

# Open a new run if none is currently RUNNING. Idempotent: returns the
# existing run id when called repeatedly within the same cycle. Race-safe
# under concurrent callers — the eligibility check (no other RUNNING run)
# runs *inside* the IMMEDIATE-locked transaction via WHERE NOT EXISTS,
# matching the job-admission pattern at the bottom of the main loop.
# Args: $1 = triggered_by value ('auto' | 'manual' | 'init'). Defaults to 'auto'.
# Stdout: the run id (integer). Returns non-zero on error (with empty stdout);
# 2 means that the run id would be out of range, which the caller reports.
run_open_if_none() {
    local TRIGGERED_BY="${1:-auto}"
    case "$TRIGGERED_BY" in
        auto|manual|init) ;;
        *) log "[Error] run_open_if_none: invalid triggered_by '$TRIGGERED_BY' (must be auto|manual|init)"; return 1 ;;
    esac

    local RESULT
    RESULT=$("$DB_QUERY" "BEGIN IMMEDIATE; \
INSERT INTO runs (started_at, status, triggered_by, total_services) \
SELECT datetime('now', 'localtime'), 'RUNNING', '$TRIGGERED_BY', \
       (SELECT COUNT(*) FROM services WHERE is_active=1) \
WHERE NOT EXISTS (SELECT 1 FROM runs WHERE status='RUNNING') \
  AND $(next_id_ok runs); \
SELECT CASE WHEN changes() > 0 \
            THEN last_insert_rowid() \
            ELSE ifnull((SELECT id FROM runs WHERE status='RUNNING' AND id BETWEEN 1 AND $MAX_ID \
                         ORDER BY id DESC LIMIT 1), 'OUT_OF_RANGE') \
       END; \
COMMIT;") || { log "[Error] run_open_if_none: db query failed"; return 1; }

    [ "$RESULT" = "OUT_OF_RANGE" ] && return 2
    if ! valid_id "$RESULT"; then
        log "[Error] run_open_if_none: unexpected DB result '$RESULT'"
        return 1
    fi
    echo "$RESULT"
}

# Return the id of the currently RUNNING run, or empty if none.
run_current_id() {
    "$DB_QUERY" "SELECT id FROM runs WHERE status='RUNNING' ORDER BY id DESC LIMIT 1;"
}

# Close a run: aggregate per-status job counts into the row, set ended_at,
# and switch status. Args: $1 = run id, $2 = terminal status
# (COMPLETED | PARTIAL | ABORTED). Returns non-zero if args are missing or
# invalid, or the DB call fails.
run_close() {
    local RUN_ID="$1"
    local FINAL_STATUS="$2"
    if ! valid_id "$RUN_ID" || [ -z "$FINAL_STATUS" ]; then
        log "[Error] run_close: missing or invalid args (run_id='$RUN_ID', status='$FINAL_STATUS')"
        return 1
    fi
    case "$FINAL_STATUS" in
        COMPLETED|PARTIAL|ABORTED) ;;
        *) log "[Error] run_close: invalid status '$FINAL_STATUS' (must be COMPLETED|PARTIAL|ABORTED)"; return 1 ;;
    esac
    "$DB_QUERY" "UPDATE runs SET
        status='$FINAL_STATUS',
        ended_at=datetime('now', 'localtime'),
        completed_count=(SELECT COUNT(*) FROM jobs WHERE run_id=$RUN_ID AND status='COMPLETED'),
        failed_count=(SELECT COUNT(*) FROM jobs WHERE run_id=$RUN_ID AND status='FAILED'),
        timeout_count=(SELECT COUNT(*) FROM jobs WHERE run_id=$RUN_ID AND status='TIMEOUT'),
        orphaned_count=(SELECT COUNT(*) FROM jobs WHERE run_id=$RUN_ID AND status='ORPHANED')
        WHERE id=$RUN_ID;" || { log "[Error] run_close: db update failed for run_id=$RUN_ID"; return 1; }
    return 0
}

# The main loop's candidate query returns no row once there are no pending
# services for this run. This helper also checks for in-flight jobs in the run
# before permitting a natural close.
# Args: $1 = run id. Returns 0 (closable) when in-flight count is zero, 1
# otherwise. Treats a missing/non-numeric count as "in-flight" defensively
# so a transient DB hiccup never causes a wrongful close.
run_can_close_naturally() {
    local RUN_ID="$1"
    if ! valid_id "$RUN_ID"; then
        return 1
    fi
    local IN_FLIGHT
    IN_FLIGHT=$("$DB_QUERY" "SELECT COUNT(*) FROM jobs WHERE run_id=$RUN_ID AND status='RUNNING';")
    if ! [[ "$IN_FLIGHT" =~ ^[0-9]+$ ]]; then
        return 1
    fi
    [ "$IN_FLIGHT" -eq 0 ]
}

# Sweep stale RUNNING runs left over from a prior crashed scheduler. Mirrors
# the ORPHANED-jobs recovery sweep below — both run unconditionally on
# scheduler start. Idempotent: a second call is a no-op because the first
# already moved every RUNNING row to ABORTED.
run_recover_stale() {
    local STALE
    STALE=$("$DB_QUERY" "SELECT id FROM runs WHERE status='RUNNING';")
    if [ -n "$STALE" ]; then
        while read -r RID; do
            [ -z "$RID" ] && continue
            log "[Recovery] Closing stale RUNNING run #$RID as ABORTED."
            run_close "$RID" ABORTED
        done <<< "$STALE"
    fi
}

# Drain every PID tracked in BG_PIDS: terminate its process tree and
# transition the matching DB job row to a terminal status. Shared by the
# SIGTERM/SIGINT shutdown trap and the end-of-window transition so neither
# path leaves RUNNING DB rows (which would otherwise linger until 2×
# JOB_TIMEOUT_SEC) or live background processes consuming off-hours
# resources. Reads BG_PIDS / BG_PREV_STATE / BG_LAST_CPU / BG_IDLE_SINCE
# from the caller's scope via bash dynamic scoping — callers in the main
# loop have them declared; tests can declare local arrays of the same
# names and exercise this function in isolation.
# Args: $1 = terminal status (ORPHANED|FAILED|TIMEOUT). Default ORPHANED.
#       $2 = human-readable message stored on the job row. Default 'Drained'.
drain_bg_jobs() {
    local STATUS="${1:-ORPHANED}"
    local MSG="${2:-Drained}"
    case "$STATUS" in
        ORPHANED|FAILED|TIMEOUT) ;;
        *) log "[Error] drain_bg_jobs: invalid status '$STATUS' (must be ORPHANED|FAILED|TIMEOUT)"; return 1 ;;
    esac
    # Reject SQL-meta in the message to keep this safe even if a future
    # caller passes operator-supplied text — the value is inlined into the
    # UPDATE statement.
    if [[ "$MSG" == *\'* ]]; then
        log "[Error] drain_bg_jobs: message must not contain single quotes"
        return 1
    fi
    local CNAME PID
    for CNAME in "${!BG_PIDS[@]}"; do
        PID=${BG_PIDS[$CNAME]}
        log "Draining $CNAME (PID=$PID): $MSG"
        kill_process_tree "$PID"
        "$DB_QUERY" "UPDATE jobs SET status='$STATUS', process_state='EXITED',
                   end_time=datetime('now', 'localtime'),
                   duration=CAST((julianday('now', 'localtime') - julianday(start_time)) * 86400 AS INTEGER),
                   message='$MSG' WHERE pid=$PID AND status='RUNNING' AND NOT $MANUAL_RUNNING_JOB;"
        unset "BG_PIDS[$CNAME]"
        unset "BG_PREV_STATE[$CNAME]"
        unset "BG_LAST_CPU[$CNAME]"
        unset "BG_IDLE_SINCE[$CNAME]"
    done
}

# Daily retention sweep — keeps MAX(RUN_RETENTION_MIN runs, RUN_RETENTION_DAYS days)
# of finished runs and their jobs. RUNNING runs are never touched. Manual jobs
# (run_id IS NULL) follow MANUAL_JOB_RETENTION_DAYS independently. Idempotent.
runs_retention_cleanup() {
    local MIN_KEEP="${RUN_RETENTION_MIN:-90}"
    local KEEP_DAYS="${RUN_RETENTION_DAYS:-90}"
    local MANUAL_DAYS="${MANUAL_JOB_RETENTION_DAYS:-30}"

    # A finished run is KEPT if it is in either retention set:
    #   (a) the most-recent MIN_KEEP finished runs by id, OR
    #   (b) within the last KEEP_DAYS by started_at.
    # It is DELETED only when it falls outside BOTH sets — that is exactly
    # MAX(N runs, X days) of preserved history. RUNNING runs are never touched.
    # Tie-safe: identical timestamps stay together because membership in the
    # top-N window is by id, not by timestamp comparison.
    #
    # Cascade is bounded: only jobs older than the day window are pruned when
    # their run is missing. This avoids nuking jobs that reference a run row
    # that will be inserted shortly (e.g. test seeds, or a race between the
    # job-INSERT and the run-INSERT in a concurrent scenario).
    "$DB_QUERY" "
DELETE FROM runs
WHERE status != 'RUNNING'
  AND id NOT IN (
      SELECT id FROM runs
      WHERE status != 'RUNNING'
      ORDER BY id DESC LIMIT $MIN_KEEP
  )
  AND started_at < datetime('now','localtime','-$KEEP_DAYS days');

-- Cascade: remove old jobs whose run is gone (orphaned by the delete above).
-- Bounded by the day window so we never touch fresh jobs whose run row may
-- not have been written yet.
DELETE FROM jobs
WHERE run_id IS NOT NULL
  AND start_time < datetime('now','localtime','-$KEEP_DAYS days')
  AND run_id NOT IN (SELECT id FROM runs);

-- Manual jobs follow their own day-based retention.
DELETE FROM jobs
WHERE run_id IS NULL
  AND NOT (status='RUNNING' AND $MANUAL_RUNNING_JOB)
  AND start_time < datetime('now','localtime','-$MANUAL_DAYS days');
"
}

validate_job_executable() {
    if [ -z "${JOB_EXECUTABLE:-}" ]; then
        echo "[Error] Refusing to start: set JOB_EXECUTABLE to the path of an executable file." >&2
        return 1
    fi
    require_trusted "$JOB_EXECUTABLE" || return 1
    if [ ! -f "$JOB_EXECUTABLE" ] || [ ! -x "$JOB_EXECUTABLE" ]; then
        printf '[Error] Refusing to start: JOB_EXECUTABLE %q must be an existing executable file.\n' "$JOB_EXECUTABLE" >&2
        return 1
    fi
}

# Function to execute indexing task and return exit code
run_indexing_task() {
    local CONTAINER_NAME=$1 MAX_DURATION=${JOB_TIMEOUT_SEC:-36000}

    # The file may have changed since the scheduler started.
    validate_job_executable || return 1
    # Actual command execution (Keep stdin isolated, run with absolute timeout)
    # --kill-after=10s: SIGTERM the whole process group at MAX_DURATION; if any group
    # member is still alive 10s later, escalate to SIGKILL. Prevents grandchild leaks
    # when the wrapped command spawns subprocesses that ignore SIGTERM.
    timeout --kill-after=10s "$MAX_DURATION" "$JOB_EXECUTABLE" "$CONTAINER_NAME" < /dev/null 2>&1
}

# Kill an entire process tree: SIGTERM first, SIGKILL after grace period.
# Args: PID [EXPECTED_STARTTIME]
#
# Refuses invalid/reserved PIDs (empty / non-numeric / <=1) — see comments
# above the regex for the threats those represent.
#
# When EXPECTED_STARTTIME is supplied, the function re-verifies (PID,
# starttime) identity immediately before each signal pass. This narrows
# the TOCTOU window between an upstream identity check (e.g. stale-expire)
# and the actual `kill` syscall: if the original process exited and the
# kernel recycled the PID to an unrelated process during that gap,
# verify_pid_identity now fails and the kill is aborted. The window is
# not closed entirely (signals are still individual syscalls), but it
# shrinks from "hundreds of microseconds of bash interpretation" to
# "the gap between two consecutive kill calls".
kill_process_tree() {
    local ROOT_PID=$1
    local EXPECTED_STARTTIME=$2
    if ! [[ "$ROOT_PID" =~ ^[0-9]+$ ]] || [ "$ROOT_PID" -le 1 ]; then
        echo "[Error] kill_process_tree: refusing invalid/reserved PID '$ROOT_PID'" >&2
        return 1
    fi
    if [ -n "$EXPECTED_STARTTIME" ] && ! verify_pid_identity "$ROOT_PID" "$EXPECTED_STARTTIME"; then
        echo "[Warning] kill_process_tree: PID $ROOT_PID identity check failed before SIGTERM, aborting kill." >&2
        return 1
    fi
    local DESCENDANTS
    DESCENDANTS=$(get_descendant_pids "$ROOT_PID")

    # Kill leaf-to-root order: descendants first, then root
    local ALL_PIDS_REVERSED=""
    for PID in $DESCENDANTS; do
        ALL_PIDS_REVERSED="$PID $ALL_PIDS_REVERSED"
    done

    # SIGTERM to all (descendants first, then root)
    for PID in $ALL_PIDS_REVERSED $ROOT_PID; do
        kill -TERM "$PID" 2>/dev/null
    done

    # Grace period — generous enough to span timeout(1)'s own --kill-after
    # escalation so SIGTERM-respecting workloads can finish cleanup before
    # we escalate to SIGKILL.
    sleep "${KILL_GRACE_SEC:-10}"

    # Re-verify identity once more before SIGKILL — last chance to bail
    # out if the original process exited and the PID was recycled during
    # the grace period.
    if [ -n "$EXPECTED_STARTTIME" ] && ! verify_pid_identity "$ROOT_PID" "$EXPECTED_STARTTIME"; then
        echo "[Warning] kill_process_tree: PID $ROOT_PID identity check failed before SIGKILL, aborting." >&2
        return 1
    fi

    # SIGKILL any survivors
    for PID in $ALL_PIDS_REVERSED $ROOT_PID; do
        kill -0 "$PID" 2>/dev/null && kill -9 "$PID" 2>/dev/null
    done
}

# Main Execution Loop (Only run if not sourced with --no-run)
if [[ "$1" != "--no-run" ]]; then

    MODE_SEQUENCE=false
    for arg in "$@"; do
        if [[ "$arg" == "--sequence" ]]; then
            MODE_SEQUENCE=true
        fi
    done

    # Handle --status argument
    if [[ "$1" == "--status" ]]; then
        echo "[Batch Job Execution Summary]"
        echo "-------------------------------------------------------------------------------------------------------------"

        # Latest run summary on a single line, if a run exists
        RUN_LINE=$("$DB_QUERY" "SELECT id, status, triggered_by, started_at, ended_at, completed_count, failed_count, timeout_count, orphaned_count, total_services FROM runs ORDER BY id DESC LIMIT 1;")
        if [ -n "$RUN_LINE" ]; then
            IFS='|' read -r RID RST RTR RSTART REND RC RF RT RO RTOT <<< "$RUN_LINE"
            DONE=$((RC + RF + RT + RO))
            printf "Run #%s [%s, trigger=%s] %s ~ %s | %s/%s done (C=%s F=%s T=%s O=%s)\n" \
                "$RID" "$RST" "$RTR" "${RSTART:--}" "${REND:--}" "$DONE" "${RTOT:-?}" "$RC" "$RF" "$RT" "$RO"
            echo "-------------------------------------------------------------------------------------------------------------"
        fi

        printf "%-25s | %-12s | %-10s | %-20s | %-12s | %-20s\n" "Service Name" "Status" "Process" "Start Time" "Duration" "Message"
        echo "-------------------------------------------------------------------------------------------------------------"

        # Per-service table — scoped to the latest run if one exists, else last 50 rows
        if [ -n "$RID" ]; then
            QUERY="SELECT s.container_name, j.status, COALESCE(j.process_state, '-'), j.start_time, j.duration, j.message
                   FROM services s
                   LEFT JOIN jobs j ON s.id = j.service_id AND j.run_id = $RID
                   ORDER BY (j.start_time IS NULL), j.start_time DESC LIMIT 100;"
        else
            QUERY="SELECT s.container_name, j.status, COALESCE(j.process_state, '-'), j.start_time, j.duration, j.message
                   FROM services s
                   LEFT JOIN jobs j ON s.id = j.service_id
                   ORDER BY j.start_time DESC LIMIT 50;"
        fi

        "$DB_QUERY" "$QUERY" | while IFS='|' read -r name status proc_state start duration msg; do
            [[ -z "$name" ]] && continue
            F_DURATION=$(format_duration "$duration")
            printf "%-25s | %-12s | %-10s | %-20s | %-12s | %-20s\n" "$name" "${status:-WAITING}" "$proc_state" "${start:--}" "$F_DURATION" "${msg:--}"
        done
        echo "-------------------------------------------------------------------------------------------------------------"

        TOTAL=$("$DB_QUERY" "SELECT count(*) FROM services;")
        if [ -n "$RID" ]; then
            echo "Total Services: $TOTAL | Run #$RID done: $DONE/$RTOT"
        else
            echo "Total Services: $TOTAL | (no runs yet)"
        fi
        exit 0
    fi

    # --- Single-instance lock (advisory flock) ---
    # Taken by the main loop, --init and --purge-all, and held until the
    # process exits. Two main loops would race recovery logic and SIGKILL each
    # other's tracked PIDs. Changing runs and jobs under an active main loop
    # would not stop its background jobs, and its next iteration would open a
    # fresh run and dispatch the same services again.
    # The lock is per-DB so isolated test DBs do not collide with the
    # production scheduler. flock is bound to the file descriptor's lifetime,
    # so crashes also release it.
    # Args: $1 = what is refused if the lock is taken, for the diagnostic.
    acquire_scheduler_lock() {
        local LOCK_FILE="${DB_PATH}.lock" OTHER_PID
        exec {SCHEDULER_LOCK_FD}>>"$LOCK_FILE" || {
            echo "[Error] Failed to open lock file: $LOCK_FILE" >&2
            exit 1
        }
        if ! flock -n "$SCHEDULER_LOCK_FD"; then
            OTHER_PID=$(head -1 "$LOCK_FILE" 2>/dev/null)
            echo "[Error] $1 refused: another scheduler instance is already running (PID=${OTHER_PID:-unknown}, lock=$LOCK_FILE)." >&2
            exit 1
        fi
        # Record our PID for diagnostics only. Truncates via a separate FD; the
        # advisory lock is on the inode, so write-truncation does not break it.
        printf '%s\n' "$$" >"$LOCK_FILE"
    }

    # Handle --init argument — non-destructive: closes current run only.
    # When proceeding, also marks the open run's still-RUNNING jobs as
    # ORPHANED so `--status` immediately reflects a coherent picture
    # (instead of waiting for the next scheduler boot's recovery sweep).
    if [[ "$1" == "--init" ]]; then
        acquire_scheduler_lock "--init"

        log "Aborting in-flight run (if any). History preserved."
        if ! OPEN_RUN=$("$DB_QUERY" "SELECT id FROM runs WHERE status='RUNNING' ORDER BY id DESC LIMIT 1;"); then
            log "[Error] --init failed: cannot look up the open run."
            exit 1
        fi
        if [ -n "$OPEN_RUN" ]; then
            # Mark stale RUNNING rows ORPHANED. No kill is issued from
            # --init: blindly signalling recorded PIDs from a separate
            # process risks killing recycled-PID workloads. The next
            # scheduler boot's recovery sweep will reconcile any genuinely
            # live PIDs via (PID, starttime) identity verification.
            # One line, so that sqlite3 skips COMMIT after an error and the
            # whole change is undone.
            if ! RUNNING_JOBS=$("$DB_QUERY" "BEGIN IMMEDIATE; \
UPDATE jobs SET status='ORPHANED', process_state='UNKNOWN', \
end_time=datetime('now','localtime'), \
duration=CAST((julianday('now', 'localtime') - julianday(start_time)) * 86400 AS INTEGER), \
message='Aborted by --init' \
WHERE run_id=$OPEN_RUN AND status='RUNNING'; \
SELECT changes(); \
UPDATE runs SET status='ABORTED', ended_at=datetime('now','localtime') WHERE id=$OPEN_RUN; \
COMMIT;"); then
                log "[Error] --init failed. Use --status to check whether run #$OPEN_RUN and its jobs were changed."
                exit 1
            fi
            if [ "$RUNNING_JOBS" -gt 0 ]; then
                log "[Warning] $RUNNING_JOBS jobs in run #$OPEN_RUN were still RUNNING in the DB. Marked them ORPHANED."
            fi
            log "Run #$OPEN_RUN marked ABORTED."
        else
            log "No in-flight run to abort."
        fi
        exit 0
    fi

    # Handle --purge-all argument — total wipe (was the old --init behavior).
    # Use this only when you genuinely want to discard ALL history.
    # Needs the scheduler lock: the per-service NOT EXISTS guard at INSERT time
    # can't stop an active main loop from dispatching every service again — the
    # rows it checks are precisely what we just deleted.
    if [[ "$1" == "--purge-all" ]]; then
        acquire_scheduler_lock "--purge-all"
        log "[Warning] --purge-all: deleting ALL jobs and runs. This cannot be undone."
        # One line, so that sqlite3 skips COMMIT after an error.
        if ! "$DB_QUERY" "BEGIN IMMEDIATE; DELETE FROM jobs; DELETE FROM runs; COMMIT;"; then
            log "[Error] --purge-all failed. Use --status to check whether anything was deleted."
            exit 1
        fi
        log "All jobs and runs cleared. Services table preserved (configuration is not history)."
        exit 0
    fi

    validate_job_executable || exit 1

    # Handle --service argument
    if [[ "$1" == "--service" ]]; then
        TARGET_CONTAINER=$2
        if [ -z "$TARGET_CONTAINER" ]; then
            echo "[Error] Please provide a container name. Usage: $0 --service <container_name>"
            exit 1
        fi
        
        validate_name "$TARGET_CONTAINER" || exit 1
        
        S_NAME="$TARGET_CONTAINER"
        if ! S_ID=$("$DB_QUERY" "SELECT id FROM services WHERE container_name='$S_NAME';"); then
            echo "[Error] Failed to look up service '$S_NAME' in database."
            exit 1
        fi
        if [ -z "$S_ID" ]; then
            echo "[Error] Service '$S_NAME' not found in database."
            exit 1
        fi
        if ! valid_id "$S_ID"; then
            echo "[Error] Service '$S_NAME' has an invalid id in database."
            exit 1
        fi

        acquire_service_lock "$S_NAME"
        case $? in
            0) trap 'exec {svc_lock_fd}>&-' EXIT ;;
            1) log "[Error] Service already running: '$S_NAME' is locked. Refusing duplicate dispatch."; exit 1 ;;
            *) log "[Error] Failed to acquire the per-service lock for '$S_NAME'."; exit 1 ;;
        esac

        # Capture the owner before command substitution creates another shell.
        MANUAL_OWNER_PID=$BASHPID
        MANUAL_OWNER_START=$(get_pid_starttime "$MANUAL_OWNER_PID")
        if ! valid_id "$MANUAL_OWNER_PID" || ! valid_id "$MANUAL_OWNER_START" ||
           ! verify_pid_identity "$MANUAL_OWNER_PID" "$MANUAL_OWNER_START"; then
            log "[Error] Failed to verify the manual job owner's process identity for '$S_NAME'."
            exit 1
        fi

        # Concurrency cap applies to manual trigger too — prevents bypassing the ceiling
        # that protects against indexing-phase thundering herd.
        # 0 starts no new job.
        MANUAL_MAX_CONCURRENT=${MAX_CONCURRENT_JOBS:-3}

        # Keep the guarded insert atomic and leave run_id unset so the job
        # counts toward the concurrency cap and stays out of cycle statistics.
        JOB_ID=$("$DB_QUERY" "BEGIN IMMEDIATE; \
INSERT INTO jobs (service_id, status, start_time, pid, pid_starttime, process_state) \
SELECT $S_ID, 'RUNNING', datetime('now', 'localtime'), $MANUAL_OWNER_PID, $MANUAL_OWNER_START, 'MANUAL_RUNNING' \
WHERE (SELECT COUNT(*) FROM jobs WHERE status='RUNNING') < $MANUAL_MAX_CONCURRENT \
  AND NOT EXISTS (SELECT 1 FROM jobs WHERE service_id=$S_ID AND status='RUNNING') \
  AND $(next_id_ok jobs); \
SELECT CASE WHEN changes() > 0 THEN last_insert_rowid() WHEN $(next_id_ok jobs) THEN 0 ELSE 'OUT_OF_RANGE' END; \
COMMIT;") || JOB_ID=""

        if [ "$JOB_ID" = "OUT_OF_RANGE" ]; then
            log_out_of_range jobs
            exit 1
        elif ! valid_id "$JOB_ID" 0; then
            log "[Error] Failed to create job record in database for $S_NAME. Skipping..."
            exit 1
        fi

        if [ "$JOB_ID" = "0" ]; then
            # Distinguish the two refusal reasons. Check the per-service
            # guard first: if a RUNNING row exists for this service, that
            # is the more specific (and more actionable) diagnostic.
            ALREADY=$("$DB_QUERY" "SELECT COUNT(*) FROM jobs WHERE service_id=$S_ID AND status='RUNNING';")
            if [ "${ALREADY:-0}" -gt 0 ]; then
                log "[Error] Service already running: '$S_NAME' has a RUNNING job. Refusing duplicate dispatch."
            else
                CURRENT=$("$DB_QUERY" "SELECT COUNT(*) FROM jobs WHERE status='RUNNING';")
                log "[Error] Concurrency cap reached: $CURRENT/$MANUAL_MAX_CONCURRENT jobs already running. Cannot start '$S_NAME'."
            fi
            exit 1
        fi

        log "Manually starting batch job for $S_NAME..."
        run_indexing_task "$S_NAME"
        REAP_EXIT=$?

        case "$REAP_EXIT" in
            0)
                MANUAL_STATUS=COMPLETED
                MANUAL_MESSAGE=NULL
                RESULT_LOG="Batch job $S_NAME completed successfully."
                ;;
            124)
                MANUAL_STATUS=TIMEOUT
                MANUAL_MESSAGE="'Max duration limit exceeded'"
                RESULT_LOG="[Warning] Batch job $S_NAME timed out after ${JOB_TIMEOUT_SEC}s."
                ;;
            *)
                MANUAL_STATUS=FAILED
                MANUAL_MESSAGE="'Exit code $REAP_EXIT'"
                RESULT_LOG="Batch job $S_NAME failed with exit code $REAP_EXIT."
                ;;
        esac

        if UPDATED=$("$DB_QUERY" "UPDATE jobs SET status='$MANUAL_STATUS', process_state='EXITED',
              end_time=datetime('now', 'localtime'),
              duration=CAST((julianday('now', 'localtime') - julianday(start_time)) * 86400 AS INTEGER),
              message=$MANUAL_MESSAGE WHERE id=$JOB_ID AND status='RUNNING'
              AND pid=$MANUAL_OWNER_PID AND pid_starttime=$MANUAL_OWNER_START AND $MANUAL_RUNNING_JOB;
              SELECT changes();") && [ "$UPDATED" = "1" ]; then
            log "$RESULT_LOG"
        else
            log "[Error] Failed to record result for manual job id=$JOB_ID ($S_NAME, exit code $REAP_EXIT)."
        fi

        exit "$REAP_EXIT"
    fi

    acquire_scheduler_lock "Start"

    log "Resource-Aware Orchestrator Started."
    MISSING_TOOLS=$(check_monitor_deps 2>&1) || log "$MISSING_TOOLS"

    # Automatic Log Cleanup moved to loop
    LAST_LOG_CLEANUP=""

    # Run Database Migration (ensure schema is up-to-date)
    if ! "$PROJECT_ROOT/bin/migrate_db.sh"; then
        log "[Error] Database migration failed. Refusing to start."
        exit 1
    fi
    
    # PID Tracking and State Management
    declare -A BG_PIDS       # KEY=CONTAINER_NAME, VALUE=PID
    declare -A BG_PREV_STATE  # KEY=CONTAINER_NAME, VALUE=last known state
    declare -A BG_LAST_CPU    # KEY=CONTAINER_NAME, VALUE=last sampled CPU jiffies
    declare -A BG_IDLE_SINCE  # KEY=CONTAINER_NAME, VALUE=epoch when idle started (0=active)

    # Graceful shutdown handler
    cleanup_and_exit() {
        log "Received shutdown signal. Cleaning up..."
        drain_bg_jobs ORPHANED "Scheduler shutdown"
        # Close the in-flight run (if any) so a future scheduler restart
        # does not see a stale RUNNING row and refuse to open a fresh run
        # on the next window entry. Read from DB (not $CURRENT_RUN_ID)
        # because the trap may fire after a PARTIAL-close has already
        # cleared the cached id.
        local OPEN_RUN
        OPEN_RUN=$(run_current_id)
        if [ -n "$OPEN_RUN" ]; then
            log "Closing run #$OPEN_RUN as ABORTED (scheduler shutdown)."
            run_close "$OPEN_RUN" ABORTED
        fi
        log "Shutdown complete."
        exit 0
    }
    trap cleanup_and_exit SIGTERM SIGINT

    reap_bg_processes() {
        for CNAME in "${!BG_PIDS[@]}"; do
            local PID=${BG_PIDS[$CNAME]}
            local STATE=$(get_process_state "$PID")
            local PREV=${BG_PREV_STATE[$CNAME]:-""}

            # Update DB only when state changes
            if [ "$STATE" != "$PREV" ]; then
                "$DB_QUERY" "UPDATE jobs SET process_state='$STATE' WHERE pid=$PID AND status='RUNNING' AND NOT $MANUAL_RUNNING_JOB;"
                BG_PREV_STATE["$CNAME"]="$STATE"
            fi

            case "$STATE" in
                EXITED)
                    wait "$PID" 2>/dev/null
                    local REAP_EXIT=$?
                    log "Process finished: $CNAME (PID=$PID, exit=$REAP_EXIT)"
                    if [ "$REAP_EXIT" -eq 124 ]; then
                        "$DB_QUERY" "UPDATE jobs SET status='TIMEOUT', process_state='EXITED', end_time=datetime('now', 'localtime'), duration=CAST((julianday('now', 'localtime') - julianday(start_time)) * 86400 AS INTEGER), message='Max duration limit exceeded' WHERE pid=$PID AND status='RUNNING' AND NOT $MANUAL_RUNNING_JOB;"
                    elif [ "$REAP_EXIT" -eq 0 ]; then
                        "$DB_QUERY" "UPDATE jobs SET status='COMPLETED', process_state='EXITED', end_time=datetime('now', 'localtime'), duration=CAST((julianday('now', 'localtime') - julianday(start_time)) * 86400 AS INTEGER) WHERE pid=$PID AND status='RUNNING' AND NOT $MANUAL_RUNNING_JOB;"
                    else
                        "$DB_QUERY" "UPDATE jobs SET status='FAILED', process_state='EXITED', end_time=datetime('now', 'localtime'), duration=CAST((julianday('now', 'localtime') - julianday(start_time)) * 86400 AS INTEGER), message='Exit code $REAP_EXIT' WHERE pid=$PID AND status='RUNNING' AND NOT $MANUAL_RUNNING_JOB;"
                    fi
                    unset "BG_PIDS[$CNAME]"
                    unset "BG_PREV_STATE[$CNAME]"
                    unset "BG_LAST_CPU[$CNAME]"
                    unset "BG_IDLE_SINCE[$CNAME]"
                    ;;
                ZOMBIE)
                    wait "$PID" 2>/dev/null
                    local REAP_EXIT=$?
                    log "[Warning] Zombie reaped: $CNAME (PID=$PID, exit=$REAP_EXIT)"
                    if [ "$REAP_EXIT" -eq 124 ]; then
                        "$DB_QUERY" "UPDATE jobs SET status='TIMEOUT', process_state='EXITED',
                                   end_time=datetime('now', 'localtime'),
                                   duration=CAST((julianday('now', 'localtime') - julianday(start_time)) * 86400 AS INTEGER),
                                   message='Zombie reaped - timeout' WHERE pid=$PID AND status='RUNNING' AND NOT $MANUAL_RUNNING_JOB;"
                    elif [ "$REAP_EXIT" -eq 0 ]; then
                        "$DB_QUERY" "UPDATE jobs SET status='COMPLETED', process_state='EXITED',
                                   end_time=datetime('now', 'localtime'),
                                   duration=CAST((julianday('now', 'localtime') - julianday(start_time)) * 86400 AS INTEGER)
                                   WHERE pid=$PID AND status='RUNNING' AND NOT $MANUAL_RUNNING_JOB;"
                    else
                        "$DB_QUERY" "UPDATE jobs SET status='FAILED', process_state='EXITED',
                                   end_time=datetime('now', 'localtime'),
                                   duration=CAST((julianday('now', 'localtime') - julianday(start_time)) * 86400 AS INTEGER),
                                   message='Zombie reaped - exit $REAP_EXIT' WHERE pid=$PID AND status='RUNNING' AND NOT $MANUAL_RUNNING_JOB;"
                    fi
                    unset "BG_PIDS[$CNAME]"
                    unset "BG_PREV_STATE[$CNAME]"
                    unset "BG_LAST_CPU[$CNAME]"
                    unset "BG_IDLE_SINCE[$CNAME]"
                    ;;
                STOPPED)
                    log "[Warning] Process stopped: $CNAME (PID=$PID). Terminating process tree..."
                    kill -CONT "$PID" 2>/dev/null
                    kill_process_tree "$PID"
                    wait "$PID" 2>/dev/null
                    "$DB_QUERY" "UPDATE jobs SET status='FAILED', process_state='EXITED', end_time=datetime('now', 'localtime'), duration=CAST((julianday('now', 'localtime') - julianday(start_time)) * 86400 AS INTEGER), message='Process was stopped (SIGSTOP), terminated' WHERE pid=$PID AND status='RUNNING' AND NOT $MANUAL_RUNNING_JOB;"
                    unset "BG_PIDS[$CNAME]"
                    unset "BG_PREV_STATE[$CNAME]"
                    unset "BG_LAST_CPU[$CNAME]"
                    unset "BG_IDLE_SINCE[$CNAME]"
                    ;;
                DISK_WAIT)
                    log "[Warning] Process in uninterruptible I/O: $CNAME (PID=$PID). Will retry on next reap cycle."
                    ;;
                RUNNING|SLEEPING)
                    # Idle detection: sample CPU time across process tree
                    if [ "${JOB_IDLE_TIMEOUT:-0}" -gt 0 ]; then
                        local CURRENT_CPU
                        CURRENT_CPU=$(get_tree_cpu_time "$PID")

                        # Validate: if process vanished mid-sample, skip this cycle
                        if [[ ! "$CURRENT_CPU" =~ ^[0-9]+$ ]]; then
                            BG_LAST_CPU["$CNAME"]=""
                            continue
                        fi

                        local LAST_CPU=${BG_LAST_CPU[$CNAME]:-""}

                        if [ -n "$LAST_CPU" ] && [ "$CURRENT_CPU" -eq "$LAST_CPU" ]; then
                            # CPU time unchanged — process tree may be idle
                            if [ "${BG_IDLE_SINCE[$CNAME]:-0}" -eq 0 ]; then
                                BG_IDLE_SINCE["$CNAME"]=$(date +%s)
                                log "[Idle] $CNAME (PID=$PID): CPU time unchanged at $CURRENT_CPU jiffies. Monitoring..."
                            else
                                local NOW
                                NOW=$(date +%s)
                                local ELAPSED=$(( NOW - BG_IDLE_SINCE[$CNAME] ))
                                if [ "$ELAPSED" -ge "$JOB_IDLE_TIMEOUT" ]; then
                                    log "[Idle Timeout] $CNAME (PID=$PID): idle for ${ELAPSED}s (limit: ${JOB_IDLE_TIMEOUT}s). Terminating..."
                                    kill_process_tree "$PID"
                                    wait "$PID" 2>/dev/null
                                    "$DB_QUERY" "UPDATE jobs SET status='TIMEOUT', process_state='EXITED', end_time=datetime('now', 'localtime'), duration=CAST((julianday('now', 'localtime') - julianday(start_time)) * 86400 AS INTEGER), message='Idle timeout after ${ELAPSED}s' WHERE pid=$PID AND status='RUNNING' AND NOT $MANUAL_RUNNING_JOB;"
                                    unset "BG_PIDS[$CNAME]"
                                    unset "BG_PREV_STATE[$CNAME]"
                                    unset "BG_LAST_CPU[$CNAME]"
                                    unset "BG_IDLE_SINCE[$CNAME]"
                                fi
                            fi
                        else
                            # CPU time changed or first sample — reset idle timer
                            BG_IDLE_SINCE["$CNAME"]=0
                        fi

                        BG_LAST_CPU["$CNAME"]=$CURRENT_CPU
                    fi
                    ;;
            esac
        done
    }

    # Pause between two iterations of the main loop: SHORT_INTERVAL after a job
    # was started, otherwise INTERVAL, cut short once a tracked job has ended.
    # INTERVAL is also the shortest pause if it is below SHORT_INTERVAL.
    SHORT_INTERVAL=10
    wait_for_next_check() {
        local LEFT=$INTERVAL STEP PID
        while [ "$LEFT" -gt 0 ]; do
            STEP=$((LEFT < SHORT_INTERVAL ? LEFT : SHORT_INTERVAL))
            sleep "$STEP"
            LEFT=$((LEFT - STEP))
            [ "$JOB_STARTED" = true ] && return
            for PID in "${BG_PIDS[@]}"; do
                case "$(get_process_state "$PID")" in
                    EXITED|ZOMBIE) return ;;
                esac
            done
        done
    }

    # Detect legacy RUNNING rows lacking pid_starttime (left over from a
    # pre-(PID,starttime) scheduler version). They cannot be identity-verified
    # and will be marked ORPHANED below; surface a single explicit log line
    # so the operator knows the cause is a one-shot upgrade artifact, not a
    # routine recovery failure.
    LEGACY_COUNT=$("$DB_QUERY" "SELECT COUNT(*) FROM jobs WHERE status='RUNNING' AND pid IS NOT NULL AND pid_starttime IS NULL AND NOT $MANUAL_RUNNING_JOB;")
    if [ -n "$LEGACY_COUNT" ] && [ "$LEGACY_COUNT" -gt 0 ]; then
        log "[Migration] Found $LEGACY_COUNT legacy RUNNING job(s) without recorded starttime. They will be marked ORPHANED (no kill issued). If their underlying processes are still running, terminate them manually or wait for stale auto-expire."
    fi

    # Attempt to recover previously RUNNING jobs by checking process identity.
    # We compare the recorded (PID, starttime) tuple against /proc — comm
    # alone was insufficient because common names like 'bash'/'sleep' produce
    # false matches against unrelated user processes that happen to inherit
    # a recycled PID, and a successful match would lead us to SIGKILL them.
    log "Attempting to recover previously RUNNING jobs..."
    recover_manual_jobs
    RECOVER_JOBS=$("$DB_QUERY" "$SELECT_JOBS WHERE j.status='RUNNING' AND j.pid IS NOT NULL AND NOT $MANUAL_RUNNING_JOB;") ||
        log "[Error] Failed to look up jobs to recover."
    RECOVERED_PIDS=()
    if [ -n "$RECOVER_JOBS" ]; then
        while IFS='|' read -r JID JPID JSTART JCNAME; do
            if ! valid_id "$JID"; then
                log "[Error] Skipping a RUNNING job with an invalid id."
            elif ! valid_job "$JPID" "$JSTART" "$JCNAME"; then
                log "[Error] Job id=$JID has an invalid service name, PID or starttime. Marking ORPHANED without kill."
                "$DB_QUERY" "UPDATE jobs SET status='ORPHANED', process_state='UNKNOWN' WHERE id=$JID;"
            elif [ -n "$JSTART" ] && verify_pid_identity "$JPID" "$JSTART"; then
                log "[Recovery] Restored job tracking for $JCNAME (PID=$JPID, starttime=$JSTART)"
                BG_PIDS["$JCNAME"]=$JPID
                BG_PREV_STATE["$JCNAME"]="RUNNING"
                RECOVERED_PIDS+=("$JPID")
            else
                log "[Warning] PID $JPID for $JCNAME failed identity check (missing or mismatched starttime). Marking ORPHANED without kill."
                "$DB_QUERY" "UPDATE jobs SET status='ORPHANED', process_state='UNKNOWN' WHERE id=$JID;"
            fi
        done <<< "$RECOVER_JOBS"
    fi

    # Mark any remaining RUNNING jobs as ORPHANED, excluding recovered PIDs
    if [ ${#RECOVERED_PIDS[@]} -gt 0 ]; then
        PID_LIST=$(IFS=','; echo "${RECOVERED_PIDS[*]}")
        "$DB_QUERY" "UPDATE jobs SET status='ORPHANED', process_state='UNKNOWN'
                   WHERE status='RUNNING'
                   AND NOT $MANUAL_RUNNING_JOB
                   AND (process_state IS NULL OR process_state NOT IN ('COMPLETED', 'FAILED'))
                   AND (pid IS NULL OR pid NOT IN ($PID_LIST));"
    else
        "$DB_QUERY" "UPDATE jobs SET status='ORPHANED', process_state='UNKNOWN'
                   WHERE status='RUNNING'
                   AND NOT $MANUAL_RUNNING_JOB
                   AND (process_state IS NULL OR process_state NOT IN ('COMPLETED', 'FAILED'));"
    fi

    # Mirrors the ORPHANED-jobs sweep above: any leftover RUNNING run row from
    # a crashed prior process is closed without touching that cycle's job
    # rows, so a clean run can be opened on next window entry.
    run_recover_stale

    CURRENT_RUN_ID=""
    OUT_OF_RANGE_REPORTED=""  # table named in the last out-of-range error
    while true; do
        JOB_STARTED=false

        # Log Cleanup (Keep last N days)
        CUR_DATE=$(date +%Y%m%d)
        if [ "$LAST_LOG_CLEANUP" != "$CUR_DATE" ]; then
            LOG_RETENTION_DAYS=${LOG_RETENTION_DAYS:-30}
            if LOG_CLEANUP_ERROR=$(LC_ALL=C find -P "$LOG_DIR" -maxdepth 1 -type f \
                -name 'scheduler_[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9].log' \
                -mtime +"$LOG_RETENTION_DAYS" -delete 2>&1); then
                log "Cleaned up logs older than ${LOG_RETENTION_DAYS} days."
            else
                log "[Error] Failed to clean up scheduler logs in '$LOG_DIR': ${LOG_CLEANUP_ERROR:-find returned an error}"
            fi
            # Cycle history retention — runs older than the policy are pruned,
            # along with their jobs. Manual jobs follow a separate day-based rule.
            runs_retention_cleanup
            log "Cleaned up runs older than max(${RUN_RETENTION_MIN:-90} runs, ${RUN_RETENTION_DAYS:-90} days); manual jobs older than ${MANUAL_JOB_RETENTION_DAYS:-30} days."
            LAST_LOG_CLEANUP="$CUR_DATE"
        fi

        # 0. Update Heartbeat (Signal liveness)
        "$DB_QUERY" "REPLACE INTO heartbeat (id, last_pulse) VALUES (1, datetime('now', 'localtime'));"
        
        reap_bg_processes

        # 0. Auto-expire stale RUNNING jobs (no activity for 2x timeout duration)
        STALE_LIMIT=$((${JOB_TIMEOUT_SEC:-36000} * 2))
        IS_STALE="status IN ('RUNNING', 'ORPHANED') AND start_time < datetime('now', 'localtime', '-${STALE_LIMIT} seconds')"
        recover_manual_jobs "$IS_STALE"
        IS_AUTO_STALE="$IS_STALE AND NOT $MANUAL_RUNNING_JOB AND NOT $MANUAL_UNKNOWN_JOB"
        # Rows whose id the shell does not accept are expired inside the
        # database, without a signal. Only their number is returned.
        EXPIRED=$("$DB_QUERY" "UPDATE jobs SET status='TIMEOUT', end_time=datetime('now', 'localtime'), duration=CAST((julianday('now', 'localtime') - julianday(start_time)) * 86400 AS INTEGER), message='Stale auto-expired' WHERE id NOT BETWEEN 1 AND $MAX_ID AND $IS_AUTO_STALE; SELECT changes();")
        if valid_id "$EXPIRED"; then
            log "[Error] Expired $EXPIRED stale job(s) with an invalid id, without kill."
        fi
        STALE_JOBS=$("$DB_QUERY" "$SELECT_JOBS WHERE $IS_AUTO_STALE;") ||
            log "[Error] Failed to look up stale jobs."
        if [ -n "$STALE_JOBS" ]; then
            while IFS='|' read -r JID JPID JSTART JCNAME; do
                if ! valid_id "$JID"; then
                    log "[Error] Skipping a stale job with an invalid id."
                    continue
                fi
                if ! valid_job "$JPID" "$JSTART" "$JCNAME"; then
                    log "[Error] Job id=$JID has an invalid service name, PID or starttime. Expiring it without kill."
                    "$DB_QUERY" "UPDATE jobs SET status='TIMEOUT', end_time=datetime('now', 'localtime'), duration=CAST((julianday('now', 'localtime') - julianday(start_time)) * 86400 AS INTEGER), message='Stale auto-expired' WHERE id=$JID;"
                    continue
                fi
                log "[Warning] Expiring stale job id=$JID ($JCNAME, PID=$JPID)."
                # Only kill if PID identity still matches. After 2x JOB_TIMEOUT_SEC
                # (default 20h) the original PID has almost certainly been recycled
                # to a different process; killing it blindly would tear down an
                # unrelated process tree.
                if [ -n "$JPID" ] && [ -n "$JSTART" ]; then
                    # Pass starttime so kill_process_tree re-verifies identity
                    # immediately before SIGTERM and again before SIGKILL,
                    # narrowing the TOCTOU window if the PID was recycled
                    # between this select and the actual kill syscalls.
                    kill_process_tree "$JPID" "$JSTART" || \
                        log "[Warning] Skipped kill for $JCNAME: identity check failed (PID=$JPID likely recycled)."
                elif [ -n "$JPID" ]; then
                    log "[Warning] Skipping kill for $JCNAME: PID=$JPID has no recorded starttime (legacy row)."
                fi
                "$DB_QUERY" "UPDATE jobs SET status='TIMEOUT', end_time=datetime('now', 'localtime'), duration=CAST((julianday('now', 'localtime') - julianday(start_time)) * 86400 AS INTEGER), message='Stale auto-expired' WHERE id=$JID;"
                unset "BG_PIDS[$JCNAME]" 2>/dev/null
                unset "BG_PREV_STATE[$JCNAME]" 2>/dev/null
                unset "BG_LAST_CPU[$JCNAME]" 2>/dev/null
                unset "BG_IDLE_SINCE[$JCNAME]" 2>/dev/null
            done <<< "$STALE_JOBS"
        fi

        # 1. Load Config (Use environment variables with defaults)
        START=${START_TIME:-18:00}
        END=${END_TIME:-06:00}
        THRESHOLD=${RESOURCE_THRESHOLD:-70}
        INTERVAL=${CHECK_INTERVAL:-300}
        MAX_CONCURRENT=${MAX_CONCURRENT_JOBS:-3}  # 0 starts no new job

        # 2. Check Time Range — also tracks run lifecycle transitions.
        if ! check_time_range "$START" "$END" > /dev/null; then
            # If we just exited the window with an open run that still has
            # incomplete services, drain in-flight background jobs (so no
            # RUNNING DB rows or off-hours processes linger) and then mark
            # the run PARTIAL.
            #
            # Read from DB via run_current_id rather than the in-memory
            # $CURRENT_RUN_ID — this path must survive a scheduler restart
            # mid-night without leaking a stale RUNNING row.
            OPEN_RUN=$(run_current_id)
            if [ -n "$OPEN_RUN" ]; then
                if [ ${#BG_PIDS[@]} -gt 0 ]; then
                    log "Window closed with ${#BG_PIDS[@]} in-flight job(s) in run #$OPEN_RUN — draining."
                    drain_bg_jobs ORPHANED "Window closed"
                fi
                log "Window closed with run #$OPEN_RUN still open — marking PARTIAL."
                run_close "$OPEN_RUN" PARTIAL
                CURRENT_RUN_ID=""
            fi
            log "Outside working hours ($START ~ $END). Sleeping..."
        else
            # Per-service, once-per-session success gate.
            #
            # A service must run at least once per working-window session, and
            # a service that has already SUCCEEDED (COMPLETED) within the
            # current session must NOT run again until the next window — but a
            # service that FAILED (or never finished) stays eligible to retry
            # while we are still inside the window. PENDING counts active
            # services that have no COMPLETED job since the window opened.
            #
            # When PENDING is 0 and no run is in flight, every active service
            # has succeeded this session: the night's work is done, so we do
            # NOT open a fresh run (which would otherwise re-dispatch everything
            # — the user-reported "it runs again the same day" symptom). We wait
            # for the next window entry instead. History-driven and DB-backed,
            # so the decision survives a scheduler restart mid-window.
            #
            # COMPLETED jobs from any path count — including manual --service
            # successes inside the window — so an operator-triggered success is
            # not redundantly re-indexed by the auto loop the same night.
            #
            # A service with an invalid name or id can never run. It is left
            # out here as well as in the candidate query below, or PENDING
            # would stay above 0 and open one empty run after another.
            WINDOW_START=$(current_window_start_dt "$START" "$END")
            SESSION_STATE=$("$DB_QUERY" "SELECT \
    COUNT(CASE WHEN $VALID_SERVICE \
               AND NOT EXISTS (SELECT 1 FROM jobs j \
                               WHERE j.service_id=s.id \
                                 AND j.status='COMPLETED' \
                                 AND j.start_time >= '$WINDOW_START') THEN 1 END), \
    (SELECT COUNT(*) FROM runs WHERE status='RUNNING'), \
    group_concat(CASE WHEN NOT $VALID_SERVICE THEN s.id END, ' ') \
FROM services s WHERE s.is_active=1;")
            IFS='|' read -r PENDING OPEN_RUNS INVALID_IDS <<< "$SESSION_STATE"
            if ! valid_id "$PENDING" 0 || ! valid_id "$OPEN_RUNS" 0; then
                log "[Error] Failed to check pending-services state. Retrying in 30s..."
                sleep 30
                continue
            fi
            if [ -n "$INVALID_IDS" ]; then
                log "[Error] Not running active services with an invalid name or id: $INVALID_IDS. See \"Add Your Batch Jobs\" in README.md."
            fi
            if [ "$PENDING" -eq 0 ] && [ "$OPEN_RUNS" -eq 0 ]; then
                log "All ${INVALID_IDS:+other }active services completed for this window session (since $WINDOW_START). Waiting for next window..."
                CURRENT_RUN_ID=""
                sleep "$INTERVAL"
                continue
            fi

            # Idempotent: opens a new run only if none is currently RUNNING.
            CURRENT_RUN_ID=$(run_open_if_none auto)
            RUN_OPEN_EXIT=$?
            if [ "$RUN_OPEN_EXIT" -eq 2 ]; then
                # Only an operator can fix this, so say it once.
                [ "$OUT_OF_RANGE_REPORTED" = "runs" ] || log_out_of_range runs
                OUT_OF_RANGE_REPORTED="runs"
                sleep 30
                continue
            elif ! valid_id "$CURRENT_RUN_ID"; then
                log "[Error] Failed to open or recover a run. Retrying in 30s..."
                sleep 30
                continue
            fi

            # 3. Select a pending service that can start. Return WAITING if all
            # pending services have running jobs, so the run stays open.
            QUERY="WITH pending AS (
                       SELECT s.id, s.container_name, s.priority FROM services s
                       WHERE s.is_active=1
                       AND $VALID_SERVICE
                       AND NOT EXISTS (
                           SELECT 1 FROM jobs j
                           WHERE j.service_id = s.id AND j.run_id = $CURRENT_RUN_ID
                       )
                       AND NOT EXISTS (
                           SELECT 1 FROM jobs j
                           WHERE j.service_id = s.id
                           AND j.status='COMPLETED'
                           AND j.start_time >= '$WINDOW_START'
                       )
                   ), next_service AS (
                       SELECT s.id, s.container_name FROM pending s
                       LEFT JOIN (
                           SELECT service_id, AVG(duration) AS avg_duration
                           FROM jobs
                           WHERE status='COMPLETED'
                           GROUP BY service_id
                       ) j_stats ON s.id = j_stats.service_id
                       WHERE NOT EXISTS (
                           SELECT 1 FROM jobs j
                           WHERE j.service_id = s.id AND j.status='RUNNING'
                       )
                       ORDER BY s.priority DESC, COALESCE(j_stats.avg_duration, -1) DESC, s.container_name ASC
                       LIMIT 1
                   )
                   SELECT id, container_name FROM next_service
                   UNION ALL
                   SELECT 'WAITING', ''
                   WHERE EXISTS (SELECT 1 FROM pending)
                   AND NOT EXISTS (SELECT 1 FROM next_service);"
            NEXT_SERVICE=$("$DB_QUERY" "$QUERY")
            if [ $? -ne 0 ]; then
                log "[Error] Database query failed while fetching next service. Retrying in 30s..."
                sleep 30
                continue
            fi
            
            IFS='|' read -r NEXT_SERVICE_ID CONTAINER_NAME <<< "$NEXT_SERVICE"
            if [ "$NEXT_SERVICE_ID" = "WAITING" ]; then
                log "Run #$CURRENT_RUN_ID waiting: all pending services have running jobs."
            elif [ -z "$NEXT_SERVICE" ]; then
                # Nothing left to dispatch in this run: every active service
                # either already has a row in this run or has already succeeded
                # this session. Close the run COMPLETED only once nothing is
                # still RUNNING — closing while a background job is in flight
                # would let the next iteration's per-session gate re-evaluate
                # against a not-yet-final job state. If a service FAILED this
                # run, the per-session gate decides on the next iteration
                # whether to open a retry run (still pending) or wait for the
                # next window (all succeeded).
                if [ -n "$CURRENT_RUN_ID" ]; then
                    if run_can_close_naturally "$CURRENT_RUN_ID"; then
                        log "Run #$CURRENT_RUN_ID closed COMPLETED (all dispatched services reached a terminal status)."
                        run_close "$CURRENT_RUN_ID" COMPLETED
                        CURRENT_RUN_ID=""
                        # The full interval even if a tracked job ends: the next
                        # iteration may retry the services that failed.
                        sleep "$INTERVAL"
                        continue
                    else
                        IN_FLIGHT=$("$DB_QUERY" "SELECT COUNT(*) FROM jobs WHERE run_id=$CURRENT_RUN_ID AND status='RUNNING';")
                        log "All services dispatched in run #$CURRENT_RUN_ID; waiting for ${IN_FLIGHT:-?} in-flight job(s) to finish."
                    fi
                fi
            elif ! valid_id "$NEXT_SERVICE_ID" || ! validate_name "$CONTAINER_NAME" 2>/dev/null; then
                log "[Error] The next service has an invalid name or id. Not starting it."
            else
                # 4. Concurrency cap and sequence mode come before the resource
                #    check, so nothing is measured while no job may start. The
                #    cap is a fast-path count check here (race-protected by the
                #    atomic INSERT below).
                CURRENT_RUNNING=$("$DB_QUERY" "SELECT COUNT(*) FROM jobs WHERE status='RUNNING';")
                if [ "${CURRENT_RUNNING:-0}" -ge "$MAX_CONCURRENT" ]; then
                    log "Concurrency cap reached: $CURRENT_RUNNING/$MAX_CONCURRENT jobs running. '$CONTAINER_NAME' is waiting..."
                elif [[ "$MODE_SEQUENCE" == "true" ]] && [[ ${#BG_PIDS[@]} -gt 0 ]]; then
                    log "Process check skip: Sequence mode is enabled and ${#BG_PIDS[@]} job(s) already running."
                else
                    # 5. Check Resources (a failed reading stays empty)
                    read -r CPU IOWAIT <<< "$(get_cpu_and_iowait)"
                    MEM=$(get_mem_usage)
                    DISK=$(get_disk_usage)
                    DISKIO=$(get_diskio_usage)
                    NET=$(get_bandwidth_usage)
                    PROC=$(get_proc_usage)
                    LOAD=$(get_cpu_load_average)
                    SWAP=$(get_swap_usage)
                    INODE=$(get_inode_usage)

                    check_thresholds "$CPU" "$MEM" "$DISK" "$DISKIO" "$NET" "$PROC" "$LOAD" "$IOWAIT" "$SWAP" "$INODE" "$THRESHOLD"
                    RESOURCE_STATE=$?
                    if [ "$RESOURCE_STATE" -eq 2 ]; then
                        log "[Error] Cannot measure: $LAST_BYPASS_REASON. See \"What You Need\" in README.md. Container '$CONTAINER_NAME' is waiting..."
                    elif [ "$RESOURCE_STATE" -ne 0 ]; then
                        log "Resource limit exceeded: $LAST_BYPASS_REASON. Container '$CONTAINER_NAME' is waiting..."
                    # 6. Double Check: Is there already a process running for this container?
                    elif [[ -n "${BG_PIDS[$CONTAINER_NAME]}" ]] && kill -0 "${BG_PIDS[$CONTAINER_NAME]}" 2>/dev/null; then
                        log "Process check skip: $CONTAINER_NAME is already being indexed. Skipping..."
                    elif [[ -n "${BG_PIDS[$CONTAINER_NAME]}" ]]; then
                        # BG_PIDS still holds an entry but `kill -0` says the
                        # PID is gone. This is the reap/dispatch race window:
                        # the tracked PID died between the top-of-loop
                        # reap_bg_processes call and this check (the gap is
                        # the resource-sampling phase, which can take several
                        # seconds via vmstat/iostat). Without intervention,
                        # we would dispatch a new background job that
                        # overwrites BG_PIDS[$CONTAINER_NAME] before reap
                        # ever observed the old PID as EXITED — leaving the
                        # old job DB row permanently RUNNING (until 2x
                        # JOB_TIMEOUT_SEC stale-expire).
                        # Force one more reap pass now: get_process_state
                        # will return EXITED for the dead PID, and reap will
                        # finalise the old job row, clear BG_PIDS. We defer
                        # the new dispatch to the next iteration so the
                        # reap's DB commit is durable and CURRENT_RUNNING is
                        # re-sampled cleanly. (Falls through to the natural
                        # pause at the bottom of the main loop.)
                        log "[Reap] BG_PID for $CONTAINER_NAME (PID=${BG_PIDS[$CONTAINER_NAME]}) is dead but unreaped; reaping before re-dispatch."
                        reap_bg_processes
                    else
                        acquire_service_lock "$CONTAINER_NAME"
                        LOCK_EXIT=$?
                        if [ "$LOCK_EXIT" -eq 1 ]; then
                            log "Process check skip: external svc-lock held for $CONTAINER_NAME (orphan subshell from prior crash?). Skipping..."
                        elif [ "$LOCK_EXIT" -ne 0 ]; then
                            log "[Error] Failed to acquire the per-service lock for '$CONTAINER_NAME'."
                        elif ! JOB_EXECUTABLE_ERROR=$(validate_job_executable 2>&1); then
                            log "Automatic dispatch deferred for '$CONTAINER_NAME' (JOB_EXECUTABLE). $JOB_EXECUTABLE_ERROR"
                            exec {svc_lock_fd}>&-
                        else
                            # 7. Recheck admission under the lock. A manual run
                            # can succeed between candidate selection and now.
                            JOB_ID=$("$DB_QUERY" "BEGIN IMMEDIATE; \
INSERT INTO jobs (service_id, run_id, status, start_time) \
SELECT $NEXT_SERVICE_ID, $CURRENT_RUN_ID, 'RUNNING', datetime('now', 'localtime') \
WHERE (SELECT COUNT(*) FROM jobs WHERE status='RUNNING') < $MAX_CONCURRENT \
  AND NOT EXISTS (SELECT 1 FROM jobs WHERE service_id=$NEXT_SERVICE_ID AND status='RUNNING') \
  AND NOT EXISTS (SELECT 1 FROM jobs WHERE service_id=$NEXT_SERVICE_ID AND status='COMPLETED' AND start_time >= '$WINDOW_START') \
  AND $(next_id_ok jobs); \
SELECT CASE WHEN changes() > 0 THEN last_insert_rowid() WHEN $(next_id_ok jobs) THEN 0 ELSE 'OUT_OF_RANGE' END; \
COMMIT;") || JOB_ID=""

                            if [ "$JOB_ID" = "OUT_OF_RANGE" ]; then
                                [ "$OUT_OF_RANGE_REPORTED" = "jobs" ] || log_out_of_range jobs
                                OUT_OF_RANGE_REPORTED="jobs"
                                exec {svc_lock_fd}>&-
                            elif ! valid_id "$JOB_ID" 0; then
                                log "[Error] Failed to create job record in database for $CONTAINER_NAME. Skipping..."
                                exec {svc_lock_fd}>&-
                            elif [ "$JOB_ID" = "0" ]; then
                                log "Automatic dispatch skipped for '$CONTAINER_NAME': eligibility changed before insertion."
                                exec {svc_lock_fd}>&-
                            else
                                # Wrap the spawn in a subshell that ignores SIGTERM/SIGINT.
                                # Under systemd KillMode=control-group or a tty Ctrl+C, every
                                # process in the unit/PG receives the signal simultaneously.
                                # Without this trap the subshell would exit before
                                # cleanup_and_exit could walk BG_PIDS and kill each tree, and
                                # the wrapped `timeout` child would be reparented to init and
                                # keep running. The trap blocks the broadcast SIGTERM, giving
                                # cleanup_and_exit time to issue explicit kill_process_tree
                                # calls; the SIGKILL fallback in kill_process_tree still works
                                # because SIGKILL cannot be trapped.
                                # The subshell inherits svc_lock_fd at fork time and keeps
                                # the lock alive across any scheduler-side crash.
                                ( trap '' SIGTERM SIGINT; run_indexing_task "$CONTAINER_NAME" ) &
                                PID=$!
                                JOB_STARTED=true
                                # Capture starttime alongside PID. PID alone is ambiguous
                                # because the kernel recycles PID numbers, so identity
                                # checks during recovery / stale-expire compare against
                                # the (PID, starttime) tuple to avoid SIGKILLing an
                                # unrelated process that happens to occupy the same PID.
                                PID_STARTTIME=$(get_pid_starttime "$PID")
                                BG_PIDS["$CONTAINER_NAME"]=$PID
                                BG_PREV_STATE["$CONTAINER_NAME"]="RUNNING"
                                # Update DB with PID + starttime for crash-safe recovery
                                "$DB_QUERY" "UPDATE jobs SET pid=$PID, pid_starttime=${PID_STARTTIME:-NULL}, process_state='RUNNING' WHERE id=$JOB_ID;"
                                log "Background PID=$PID started for $CONTAINER_NAME (Job ID: $JOB_ID)"
                                OUT_OF_RANGE_REPORTED=""
                                BG_LAST_CPU["$CONTAINER_NAME"]=""
                                BG_IDLE_SINCE["$CONTAINER_NAME"]=0
                                # Close the scheduler-side FD; the subshell
                                # inherited its own copy at fork time and now
                                # owns the lock for the lifetime of the job.
                                exec {svc_lock_fd}>&-
                            fi
                        fi
                    fi
                fi
            fi
        fi
        
        wait_for_next_check
        
    done
fi
