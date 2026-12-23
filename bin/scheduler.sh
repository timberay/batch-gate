#!/bin/bash

# bin/scheduler.sh
# Batch Gate Main Script

# Handle arguments before checking settings or creating any runtime files.
case "$#:${1-}" in
    0:|1:--sequence|1:--status|1:--init|1:--purge-all|1:--no-run) ;;
    1:--help)
        printf '%s\n' \
            'Usage: scheduler.sh [--help | --sequence | --status | --init | --purge-all | --service NAME]' \
            '' \
            'With no arguments, start the scheduler.' \
            '  --help          Show this help and exit.' \
            '  --sequence      Start the scheduler with one scheduled job at a time.' \
            '  --status        Show working-window progress and job status.' \
            '  --init          Close the open cycle as ABORTED and preserve history.' \
            '  --purge-all     Delete all job and cycle history from the database. Keep service definitions and log files.' \
            '  --service NAME  Run one named service now and return its exit code.'
        exit 0
        ;;
    1:--service|2:--service)
        if [[ -z "${2-}" ]]; then
            printf '[Error] Please provide a container name. See --help for usage.\n' >&2
            exit 1
        elif [[ "$2" == -* ]]; then
            printf '[Error] Invalid name input: %q. Expected a service name after --service.\n' "$2" >&2
            exit 1
        fi
        ;;
    *)
        {
            printf '[Error] Invalid arguments:'
            printf ' %q' "$@"
            printf '\nSee --help for usage.\n'
        } >&2
        exit 1
        ;;
esac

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
# Only run_db_query may skip .env; do not pass a caller's marker on to jobs.
unset -v BATCH_GATE_SKIP_ENV _BATCH_GATE_SKIP_ENV_INTERNAL
# shellcheck source=bin/common.sh
source "$COMMON_SH" || exit 1
validate_settings || exit 1
if [[ "${1-}" == "--service" ]]; then
    validate_name "$2" || exit 1
fi

source "$PROJECT_ROOT/bin/monitor.sh"
DB_QUERY_BIN="$PROJECT_ROOT/bin/db_query.sh"
# The settings are loaded already, so a later edit of .env must not break a query.
run_db_query() {
    BATCH_GATE_SKIP_ENV=1 "$DB_QUERY_BIN" "$@"
}
DB_QUERY=run_db_query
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
SCHEDULER_LOG_DIR="$LOG_DIR/scheduler"
# Keeps the former product name so that logs written before the rename are still recognized.
SCHEDULER_LOG_MARKER='# Resource-Aware Orchestrator scheduler log'

# Function to check if current time is within range
# Supports cross-day ranges (e.g. 18:00 to 06:00)
check_time_range() {
    local START="$1" END="$2" CURRENT="${3:-$(date +%H:%M)}"

    # Compare validated HH:MM values even on days with skipped local times.
    if [[ -n "$CURRENT" ]]; then
        if [[ "$START" > "$END" ]]; then
            if [[ ! "$CURRENT" < "$START" || "$CURRENT" < "$END" ]]; then
                echo true
                return 0
            fi
        elif [[ ! "$CURRENT" < "$START" && "$CURRENT" < "$END" ]]; then
            echo true
            return 0
        fi
    fi
    echo false
    return 1
}

# Resolve the most recent working-window *start* boundary as a
# 'YYYY-MM-DD HH:MM:SS' datetime, suitable for comparing against a run's
# started_at column. Used to gate auto-run reopening to once per window
# session: once a cycle completes within the current session, no new auto
# run opens until the scheduler exits and re-enters the window (the next
# night). Mirrors check_time_range's local time comparison so the two stay
# consistent. For a cross-midnight window (e.g. 18:00->06:00), the post-
# midnight "morning" part belongs to the PREVIOUS calendar day's session,
# so the boundary is yesterday's START. Args: $1=START, $2=END,
# $3=CURRENT (HH:MM), $4=DAY (YYYY-MM-DD). Both default to now.
current_window_start_dt() {
    local START="$1" END="$2" CURRENT="${3:-$(date +%H:%M)}" DAY="${4:-$(date +%F)}"
    if [[ "$START" > "$END" && "$CURRENT" < "$END" ]]; then
        DAY=$(date -u -d "$DAY -1 day" +%F) || return 1
    fi
    printf '%s %s:00\n' "$DAY" "$START"
}

# Resolve the start of the most recently completed working window.
last_window_start_dt() {
    local START="$1" END="$2" CURRENT="${3:-$(date +%H:%M)}" DAY="${4:-$(date +%F)}"
    if [[ "$START" > "$END" || "$CURRENT" < "$END" ]]; then
        DAY=$(date -u -d "$DAY -1 day" +%F) || return 1
    fi
    printf '%s %s:00\n' "$DAY" "$START"
}

# The optional clock snapshot uses the same format as the date call below.
window_wait_limit() {
    local START="$1" END="$2" WINDOW_START="$3" STEP="$4" CLOCK="${5-}"
    local NOW DAY CURRENT SECOND OFFSET REMAINING
    if [[ -z "$CLOCK" ]] && ! CLOCK=$(date '+%s %F %H:%M %S %::z'); then
        echo 1
        return
    fi
    read -r NOW DAY CURRENT SECOND OFFSET <<< "$CLOCK"
    if ! check_time_range "$START" "$END" "$CURRENT" >/dev/null ||
        [[ "$(current_window_start_dt "$START" "$END" "$CURRENT" "$DAY")" != "$WINDOW_START" ]]; then
        echo 0
        return
    fi

    REMAINING=$(( (10#${END:0:2} - 10#${CURRENT:0:2}) * 3600
                 + (10#${END:3:2} - 10#${CURRENT:3:2}) * 60 - 10#$SECOND ))
    if (( REMAINING < 0 )); then
        REMAINING=$((REMAINING + 24 * 60 * 60))
    fi
    if (( STEP > REMAINING )); then
        STEP=$REMAINING
    fi

    # Shorten the sleep near an offset change so the next check uses the new wall clock.
    while (( STEP > 1 )); do
        if [[ "$(date -d "@$((NOW + STEP))" +%::z)" == "$OFFSET" ]]; then
            break
        fi
        STEP=$((STEP / 2))
    done
    printf '%s\n' "$STEP"
}

# SQL condition for the service aliased as s. Each started job counts once,
# regardless of its outcome. A zero limit skips the history scan.
attempt_limit_reached_sql() {
    local WINDOW_START_SQL="$1" LIMIT="${2:-s.max_attempts_per_window}"
    printf "(CASE WHEN %s=0 THEN 0 ELSE (
        SELECT COUNT(*) FROM jobs a
        WHERE a.service_id=s.id
          AND a.status IN ('RUNNING','COMPLETED','FAILED','TIMEOUT','ORPHANED')
          AND a.start_time >= (%s)
    ) >= %s END)" "$LIMIT" "$WINDOW_START_SQL" "$LIMIT"
}

# Status and manual runs can run before the scheduler migrates an older database.
attempt_limit_column_sql() {
    local HAS_COLUMN
    HAS_COLUMN=$("$DB_QUERY" "SELECT EXISTS (SELECT 1 FROM pragma_table_info('services') WHERE name='max_attempts_per_window');") || return 1
    case "$HAS_COLUMN" in
        1) echo 's.max_attempts_per_window' ;;
        0) echo 0 ;;
        *) return 1 ;;
    esac
}

# Use the same local clock as the INSERT after it acquires the database lock.
# An out-of-hours manual start has no window boundary, so no attempts qualify.
window_start_sql() {
    local START="$1" END="$2" CURRENT="time('now','localtime')"
    local TODAY_START="date('now','localtime') || ' $START:00'"
    if [[ "$START" > "$END" ]]; then
        printf "CASE WHEN %s >= '%s:00' THEN %s
                     WHEN %s < '%s:00' THEN date('now','localtime','-1 day') || ' %s:00' END" \
            "$CURRENT" "$START" "$TODAY_START" "$CURRENT" "$END" "$START"
    else
        printf "CASE WHEN %s >= '%s:00' AND %s < '%s:00' THEN %s END" \
            "$CURRENT" "$START" "$CURRENT" "$END" "$TODAY_START"
    fi
}

scheduler_log_has_marker() {
    local HEADER
    # Match the complete first line, including its newline. A NUL ends the read early.
    IFS= read -r -d '' -n "$((${#SCHEDULER_LOG_MARKER} + 1))" HEADER &&
        [[ "$HEADER" == "$SCHEDULER_LOG_MARKER"$'\n' ]]
}

log() (
    local LOG_FILE="$SCHEDULER_LOG_DIR/scheduler_$(date +%Y%m%d).log"
    local MESSAGE="[$(date '+%Y-%m-%d %H:%M:%S')] $1"
    local TEMP_FILE='' LINK_ERROR log_fd
    echo "$MESSAGE"

    if [[ ! -e "$LOG_FILE" && ! -L "$LOG_FILE" ]]; then
        require_trusted "$SCHEDULER_LOG_DIR/" || return 1
        if [ ! -d "$SCHEDULER_LOG_DIR" ]; then
            mkdir -p -- "$SCHEDULER_LOG_DIR" || return 1
            require_trusted "$SCHEDULER_LOG_DIR/" || return 1
        fi

        # Publish the complete first record and marker together. A concurrent
        # writer that wins the link leaves a complete file for us to append to.
        trap 'if [ -n "$TEMP_FILE" ]; then rm -f -- "$TEMP_FILE"; fi' EXIT
        trap 'exit 1' HUP INT TERM
        TEMP_FILE=$(mktemp -- "$SCHEDULER_LOG_DIR/.scheduler.XXXXXXXXXX") || return 1
        printf '%s\n%s\n' "$SCHEDULER_LOG_MARKER" "$MESSAGE" >> "$TEMP_FILE" || return 1
        if LINK_ERROR=$(ln -T -- "$TEMP_FILE" "$LOG_FILE" 2>&1); then
            return 0
        fi
        if [[ ! -e "$LOG_FILE" && ! -L "$LOG_FILE" ]]; then
            printf '[Error] Failed to create scheduler log %q: %s\n' "$LOG_FILE" "$LINK_ERROR" >&2
            return 1
        fi
    fi

    require_trusted "$SCHEDULER_LOG_DIR/" "$LOG_FILE" || return 1
    exec {log_fd}<"$LOG_FILE" || return 1
    if ! scheduler_log_has_marker <&"$log_fd"; then
        printf '[Error] Refusing to append to scheduler log %q: missing creation marker.\n' "$LOG_FILE" >&2
        return 1
    fi
    # Append to the file we checked without creating a new file at its path.
    printf '%s\n' "$MESSAGE" >> "/proc/self/fd/$log_fd"
)

scheduler_logs_retention_cleanup() {
    local FILES NAME FILE OLD_FILE ERROR FAILED=0
    if ! ERROR=$(require_trusted "$SCHEDULER_LOG_DIR/" 2>&1); then
        log "[Error] Failed to check scheduler logs in '$SCHEDULER_LOG_DIR': $ERROR"
        return 1
    fi
    [ -d "$SCHEDULER_LOG_DIR" ] || return 0
    if ! FILES=$(LC_ALL=C find -P "$SCHEDULER_LOG_DIR" -maxdepth 1 -type f \
        -name 'scheduler_[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9].log' \
        -mtime +"$LOG_RETENTION_DAYS" -printf '%f\n' 2>&1); then
        log "[Error] Failed to list old scheduler logs in '$SCHEDULER_LOG_DIR': ${FILES:-find returned an error}"
        return 1
    fi
    while IFS= read -r NAME; do
        [ -n "$NAME" ] || continue
        FILE="$SCHEDULER_LOG_DIR/$NAME"
        if ! ERROR=$(
            exec 2>&1
            require_trusted "$FILE" || exit 1
            [ -f "$FILE" ] || exit 0
            exec {log_fd}<"$FILE" || exit 1
            scheduler_log_has_marker <&"$log_fd" || exit 0
            # A writer could have updated the file since candidate selection.
            OLD_FILE=$(LC_ALL=C find -P "$FILE" -maxdepth 0 -type f -mtime +"$LOG_RETENTION_DAYS" -print) || exit 1
            if [[ -n "$OLD_FILE" && ! -L "$FILE" && "$FILE" -ef "/proc/self/fd/$log_fd" ]]; then
                rm -- "$FILE"
            fi
        ); then
            log "[Error] Failed to delete scheduler log '$FILE': ${ERROR:-no reason given}"
            FAILED=1
        fi
    done <<< "$FILES"
    return "$FAILED"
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
    local FILTER=${1:-1} ROWS JID JPID JSTART CNAME CURRENT_START PROBE_ERROR UPDATED
    if ! ROWS=$("$DB_QUERY" "SELECT j.id, pid, pid_starttime, CASE WHEN $VALID_SERVICE THEN s.container_name END
          FROM jobs j LEFT JOIN services s ON s.id=j.service_id
          WHERE status='RUNNING' AND $MANUAL_RUNNING_JOB AND ($FILTER)
          AND j.id BETWEEN 1 AND $MAX_ID
          AND typeof(pid)='integer' AND typeof(pid_starttime)='integer';"); then
        log "[Error] Failed to look up manual jobs to recover."
        return 1
    fi
    while IFS='|' read -r JID JPID JSTART CNAME; do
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
            log "[Recovery] Manual owner lost for job id=$JID (PID=$JPID). Result is unknown.$(job_log_note "$CNAME" "$JID")"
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
# "id|status|pid|starttime|name", with an empty pid or starttime if none was
# recorded, or "id|status|INVALID||" if any of the values is damaged. Callers
# select on the status, so it is one of the known values.
SELECT_JOBS="SELECT j.id, j.status, CASE WHEN $VALID_SERVICE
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
# scheduler start. Returns 1 if the lookup or any close fails, after trying
# every run. Idempotent: the main loop calls it again until it returns 0, and
# a further call is a no-op because every RUNNING row is ABORTED by then.
run_recover_stale() {
    local STALE RESULT=0
    STALE=$("$DB_QUERY" "SELECT id FROM runs WHERE status='RUNNING';") ||
        { log "[Error] run_recover_stale: cannot look up open runs."; return 1; }
    if [ -n "$STALE" ]; then
        while read -r RID; do
            [ -z "$RID" ] && continue
            log "[Recovery] Closing stale RUNNING run #$RID as ABORTED."
            run_close "$RID" ABORTED || RESULT=1
        done <<< "$STALE"
    fi
    return "$RESULT"
}

# Set by the SIGTERM/SIGINT trap. The main loop exits at its next safe point.
STOP_REQUESTED=0

# Job results that are not in the database yet. KEY=JOB_ID,
# VALUE=expected_status|status|end_time|ps_mode|message. ps_mode is E to set
# process_state to EXITED, or - to keep it. An entry has no PID, so a retry
# never waits for or signals a process.
declare -A BG_PENDING_UPDATES=()

# require_bash_wait_p_version [MAJOR] [MINOR]: wait_for_pid needs "wait -p"
# from Bash 5.1. Both default to the running shell.
require_bash_wait_p_version() {
    local MAJOR="${1:-${BASH_VERSINFO[0]}}" MINOR="${2:-${BASH_VERSINFO[1]}}"
    (( MAJOR > 5 || (MAJOR == 5 && MINOR >= 1) ))
}

# wait_for_pid PID: wait for a child and return its exit code, even when a
# trapped signal interrupts the wait. Returns 127 if PID is not a child.
wait_for_pid() {
    local PID="$1" PARENT DONE RC
    # In a subshell, "wait -n" reports a live job of the parent shell as done.
    PARENT=$(awk '/^PPid:/ {print $2}' "/proc/$PID/status" 2>/dev/null)
    if [ -n "$PARENT" ] && [ "$PARENT" != "$BASHPID" ]; then
        return 127
    fi
    while true; do
        wait -n -p DONE "$PID" 2>/dev/null
        RC=$?
        # DONE stays unset unless the child was reaped by this call.
        if [ -z "${DONE:-}" ] && [ "$RC" -gt 128 ]; then
            continue
        elif [ -z "${DONE:-}" ] && [ "$RC" -eq 127 ]; then
            # Bash 5.1 and 5.2 do not find a child that they already reported.
            # A plain wait still has its exit code and does not block.
            wait "$PID" 2>/dev/null
            RC=$?
        fi
        return "$RC"
    done
}

# record_pending_job_update JOB_ID EXPECTED_STATUS STATUS END_TS PS_MODE [MESSAGE]
record_pending_job_update() {
    BG_PENDING_UPDATES["$1"]="$2|$3|$4|$5|${6:-}"
}

# write_pending_job_update JOB_ID: write one pending result. Returns 1 and
# keeps the entry on a database error. Otherwise the entry is dropped, with a
# warning if the row was changed to something else in the meantime.
write_pending_job_update() {
    local JID="$1" EXP_ST NEW_ST END_TS PS_MODE MSG CHANGED ROW
    IFS='|' read -r EXP_ST NEW_ST END_TS PS_MODE MSG <<< "${BG_PENDING_UPDATES[$JID]}"
    [ "$PS_MODE" = E ] && PS_MODE=", process_state='EXITED'" || PS_MODE=""
    # sqlite3 runs without -bail, so changes() alone cannot show an error.
    CHANGED=$("$DB_QUERY" "UPDATE jobs SET status='$NEW_ST'$PS_MODE,
               end_time='$END_TS',
               duration=CAST(strftime('%s', '$END_TS') - strftime('%s', start_time) AS INTEGER)${MSG:+,
               message='$MSG'}
               WHERE id=$JID AND status='$EXP_ST' AND NOT $MANUAL_RUNNING_JOB AND NOT $MANUAL_UNKNOWN_JOB;
               SELECT changes();") || return 1
    case "$CHANGED" in
        1) ;;
        0)
            ROW=$("$DB_QUERY" "SELECT status || '|' || ifnull(process_state, '') FROM jobs WHERE id=$JID;") || return 1
            if [[ "$ROW" != "$NEW_ST|"* || "$ROW" == *"|MANUAL_RUNNING" || "$ROW" == *"|MANUAL_UNKNOWN" ]]; then
                log "[Warning] Not recording $NEW_ST for job id=$JID: expected $EXP_ST, found '${ROW:-no row}'."
            fi
            ;;
        *) return 1 ;;
    esac
    unset "BG_PENDING_UPDATES[$JID]"
}

# Try every pending result once. Returns 1 if any is still pending.
flush_pending_job_updates() {
    local JID RESULT=0
    for JID in "${!BG_PENDING_UPDATES[@]}"; do
        write_pending_job_update "$JID" || RESULT=1
    done
    return "$RESULT"
}

# check_tracked_job_id CNAME JOB_ID: log an error if the id is not usable.
check_tracked_job_id() {
    valid_id "$2" && return 0
    log "[Error] Skipping DB update for $1: missing or invalid job id '$2'."
    return 1
}

# update_tracked_job CNAME JOB_ID ASSIGNMENTS: update the RUNNING row of a
# tracked job. Without a valid id, log an error and leave the DB unchanged.
update_tracked_job() {
    check_tracked_job_id "$1" "$2" || return 1
    "$DB_QUERY" "UPDATE jobs SET $3 WHERE id=$2 AND status='RUNNING' AND NOT $MANUAL_RUNNING_JOB;"
}

# untrack_job CNAME: drop the service from every tracking array.
untrack_job() {
    unset "BG_PIDS[$1]"
    unset "BG_JOB_IDS[$1]"
    unset "BG_PREV_STATE[$1]"
    unset "BG_LAST_CPU[$1]"
    unset "BG_IDLE_SINCE[$1]"
}

# untrack_job_by_id JOB_ID: drop the job under any service name, which may have
# changed since the job started.
untrack_job_by_id() {
    local K
    for K in "${!BG_JOB_IDS[@]}"; do
        [ "${BG_JOB_IDS[$K]}" = "$1" ] && untrack_job "$K"
    done
}

# defer_tracked_job CNAME JOB_ID STATUS [MESSAGE]: keep the result of a job that
# has just ended as pending and stop tracking its process, without using the
# DB. Without a valid id, only stop tracking and return 1.
defer_tracked_job() {
    if ! check_tracked_job_id "$1" "$2"; then
        untrack_job "$1"
        return 1
    fi
    record_pending_job_update "$2" RUNNING "$3" "$(date '+%F %H:%M:%S')" E "${4:-}"
    untrack_job "$1"
}

# finish_tracked_job CNAME JOB_ID STATUS [MESSAGE]: record the end of a
# tracked job and stop tracking it. If the DB update fails, the result stays
# pending for the next check.
finish_tracked_job() {
    defer_tracked_job "$@" || return 0
    write_pending_job_update "$2"
}

# expire_stale_job JOB_ID STATUS: record a stale job as TIMEOUT. STATUS is its
# current status, RUNNING or ORPHANED.
expire_stale_job() {
    record_pending_job_update "$1" "$2" TIMEOUT "$(date '+%F %H:%M:%S')" - "Stale auto-expired"
    untrack_job_by_id "$1"
    write_pending_job_update "$1"
}

# Drain every PID tracked in BG_PIDS: terminate its process tree and
# transition the matching DB job row to a terminal status. All processes end
# before the first DB access, so a slow or failing DB cannot keep them alive.
# Then every pending result, including earlier ones, is written once; those
# that fail stay in BG_PENDING_UPDATES for the caller. Shared by the
# SIGTERM/SIGINT shutdown path and the end-of-window transition so neither
# path leaves RUNNING DB rows (which would otherwise linger until 2×
# JOB_TIMEOUT_SEC) or live background processes consuming off-hours
# resources. Reads BG_PIDS / BG_JOB_IDS / BG_PREV_STATE / BG_LAST_CPU /
# BG_IDLE_SINCE from the caller's scope via bash dynamic scoping — callers
# in the main loop have them declared; tests can declare local arrays of the
# same names and exercise this function in isolation. The job row is matched
# by job id; without a valid id only the DB update is skipped.
# Returns 0 for valid arguments, even if a result stays pending.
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
    local CNAME PID JID
    for CNAME in "${!BG_PIDS[@]}"; do
        PID=${BG_PIDS[$CNAME]}
        JID=${BG_JOB_IDS[$CNAME]:-}
        log "Draining $CNAME (PID=$PID): $MSG$(job_log_note "$CNAME" "$JID")"
        kill_process_tree "$PID"
        # Even SIGKILL does not end a process in uninterruptible I/O. Waiting
        # for it could block the other jobs and the DB writes indefinitely.
        [ "$(get_process_state "$PID")" = DISK_WAIT ] || wait_for_pid "$PID"
        defer_tracked_job "$CNAME" "$JID" "$STATUS" "$MSG"
    done
    flush_pending_job_updates || true
    return 0
}

# Daily retention sweep — keeps MAX(RUN_RETENTION_MIN runs, RUN_RETENTION_DAYS days)
# of finished runs and their jobs. RUNNING runs are never touched. Manual jobs
# (run_id IS NULL) follow MANUAL_JOB_RETENTION_DAYS independently. Idempotent.
runs_retention_cleanup() {
    local MIN_KEEP="${RUN_RETENTION_MIN:-90}"
    local KEEP_DAYS="${RUN_RETENTION_DAYS:-90}"
    local MANUAL_DAYS="${MANUAL_JOB_RETENTION_DAYS:-30}"
    local START="${START_TIME:-18:00}" END="${END_TIME:-06:00}" CLOCK DAY CURRENT WINDOW_START
    local PROTECTED_WINDOW_JOB KEEP_WINDOW_RUNS="" KEEP_WINDOW_JOBS=""

    # Protect active-window successes, attempts for services with a positive limit,
    # and their parent runs from zero-day retention until the window closes.
    if [ "$KEEP_DAYS" -eq 0 ] || [ "$MANUAL_DAYS" -eq 0 ]; then
        CLOCK=$(date '+%F %H:%M') || return 1
        read -r DAY CURRENT <<< "$CLOCK"
        if check_time_range "$START" "$END" "$CURRENT" >/dev/null; then
            WINDOW_START=$(current_window_start_dt "$START" "$END" "$CURRENT" "$DAY") || return 1
            PROTECTED_WINDOW_JOB="jobs.start_time >= '$WINDOW_START'
                AND (jobs.status='COMPLETED' OR (jobs.status<>'WAITING'
                    AND EXISTS (SELECT 1 FROM services s WHERE s.id=jobs.service_id AND s.max_attempts_per_window>0)))"
            KEEP_WINDOW_RUNS="AND NOT EXISTS (
                SELECT 1 FROM jobs WHERE jobs.run_id=runs.id AND $PROTECTED_WINDOW_JOB
            )"
            KEEP_WINDOW_JOBS="AND NOT ($PROTECTED_WINDOW_JOB)"
        fi
    fi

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
  AND started_at < datetime('now','localtime','-$KEEP_DAYS days')
  $KEEP_WINDOW_RUNS;

-- Cascade: remove old jobs whose run is gone (orphaned by the delete above).
-- Bounded by the day window so we never touch fresh jobs whose run row may
-- not have been written yet.
DELETE FROM jobs
WHERE run_id IS NOT NULL
  AND start_time < datetime('now','localtime','-$KEEP_DAYS days')
  AND run_id NOT IN (SELECT id FROM runs)
  $KEEP_WINDOW_JOBS;

-- Manual jobs follow their own day-based retention.
DELETE FROM jobs
WHERE run_id IS NULL
  AND NOT (status='RUNNING' AND $MANUAL_RUNNING_JOB)
  AND start_time < datetime('now','localtime','-$MANUAL_DAYS days')
  $KEEP_WINDOW_JOBS;
"
}

# Job ids are local to a database. Keep jobs from different DBs separate
# even when their scheduler logs share a directory. The final dot keeps a
# trailing newline in the path from being stripped by command substitution.
# Returns 1 if the path cannot be resolved, 2 if it cannot be hashed.
resolve_job_log_root() {
    local CANONICAL_DB_PATH DB_LOG_KEY
    CANONICAL_DB_PATH=$(realpath -m -- "$DB_PATH" && printf '.') || return 1
    CANONICAL_DB_PATH=${CANONICAL_DB_PATH%$'\n.'}
    DB_LOG_KEY=$(printf '%s' "$CANONICAL_DB_PATH" | sha256sum) || return 2
    JOB_LOG_ROOT="$LOG_DIR/jobs/${DB_LOG_KEY%% *}"
}

job_log_path() {
    printf '%s/%s/job_%s.log' "$JOB_LOG_ROOT" "$1" "$2"
}

# Older jobs may have no file. Only link to an existing trusted log.
trusted_job_log_path() {
    local FILE
    [ -n "${JOB_LOG_ROOT:-}" ] || return 1
    validate_name "$1" 2>/dev/null && valid_id "$2" || return 1
    FILE=$(job_log_path "$1" "$2")
    [ -f "$FILE" ] && require_trusted "$FILE" 2>/dev/null || return 1
    printf '%s' "$FILE"
}

job_log_note() {
    local FILE
    FILE=$(trusted_job_log_path "$1" "$2") || return 0
    printf ' Job log: %s' "$FILE"
}

tracked_job_log_note() {
    local JID
    validate_name "$1" 2>/dev/null && valid_id "$2" || return 0
    JID=$("$DB_QUERY" "SELECT j.id FROM jobs j JOIN services s ON s.id=j.service_id
         WHERE j.id=$2 AND s.container_name='$1' AND j.status='RUNNING' AND NOT $MANUAL_RUNNING_JOB;") || return 1
    job_log_note "$1" "$JID"
}

# Hold the lock on the log's open file description, which the workload also
# inherits. Retention can then detect a live writer even after a restart.
job_logs_retention_cleanup() {
    local ROOT="$JOB_LOG_ROOT" FILES RELATIVE FILE ERROR LOCK_BUSY=75
    [ -e "$ROOT" ] || [ -L "$ROOT" ] || return 0
    if ! ERROR=$(require_trusted "$ROOT/" 2>&1); then
        log "[Error] Failed to check job logs in '$ROOT': $ERROR"
        return 1
    fi
    if ! FILES=$(LC_ALL=C find -P "$ROOT" -regextype posix-extended -mindepth 2 -maxdepth 2 -type f \
        -regex '.*/[a-zA-Z0-9][a-zA-Z0-9._-]*/job_[1-9][0-9]{0,14}\.log' \
        -mtime +"$LOG_RETENTION_DAYS" -printf '%P\n' 2>&1); then
        log "[Error] Failed to list old job logs in '$ROOT': $FILES"
        return 1
    fi
    while IFS= read -r RELATIVE; do
        [ -n "$RELATIVE" ] || continue
        validate_name "${RELATIVE%/*}" 2>/dev/null || continue
        FILE="$ROOT/$RELATIVE"
        if ! ERROR=$(
            exec 2>&1
            require_trusted "$FILE" && exec {log_fd}<"$FILE" || exit 1
            flock -n -E "$LOCK_BUSY" "$log_fd"
            case $? in
                0) ;;
                "$LOCK_BUSY") exit 0 ;;
                *) exit 1 ;;
            esac
            # A writer could have updated the file since candidate selection.
            OLD_FILE=$(LC_ALL=C find -P "$FILE" -maxdepth 0 -type f -mtime +"$LOG_RETENTION_DAYS" -print) || exit 1
            if [[ -n "$OLD_FILE" && "$FILE" -ef "/proc/self/fd/$log_fd" ]]; then
                rm -- "$FILE"
            fi
        ); then
            log "[Error] Failed to delete job log '$FILE': ${ERROR:-no reason given}"
        fi
    done <<< "$FILES"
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

run_indexing_task_with_log() {
    local NAME="$1" JID="$2" FILE ERROR RESULT
    FILE=$(job_log_path "$NAME" "$JID")
    ERROR=$(
        exec 2>&1
        require_trusted "${FILE%/*}/" || exit 1
        mkdir -p -- "${FILE%/*}" || exit 1
        require_trusted "$FILE" || exit 1
        set -C
        exec {log_fd}>"$FILE" || exit 1
        set +C
        if ! flock -n "$log_fd"; then
            echo 'Could not lock the job log for writing.'
            exit 1
        fi
        run_indexing_task "$NAME" >&"$log_fd" 2>&1
    )
    RESULT=$?
    if [ -n "$ERROR" ]; then
        log "[Error] Failed to open job log '$FILE': $ERROR"
    elif [ "$RESULT" -ne 0 ]; then
        log "[Warning] Job id=$JID ($NAME) failed with exit code $RESULT. Job log: $FILE"
    fi
    return "$RESULT"
}

# Kill an entire process tree: SIGTERM first, SIGKILL if any survive the grace period.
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
    if ! [[ "$ROOT_PID" =~ ^[0-9]+$ ]] || ! [ "$ROOT_PID" -gt 1 ]; then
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

    # Wait up to the grace period, checking for all targets to exit each second.
    # Zombies count as exited because their parents may not have reaped them yet.
    local GRACE_SEC=${KILL_GRACE_SEC:-10} WAITED=0 ALL_EXITED
    while [ "$WAITED" -lt "$GRACE_SEC" ]; do
        sleep 1
        WAITED=$((WAITED + 1))
        ALL_EXITED=true
        for PID in $ALL_PIDS_REVERSED $ROOT_PID; do
            case "$(get_process_state "$PID")" in
                EXITED|ZOMBIE) ;;
                *) ALL_EXITED=false; break ;;
            esac
        done
        if [ "$ALL_EXITED" = true ]; then
            return 0
        fi
    done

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
if [[ "${1-}" != "--no-run" ]]; then

    MODE_SEQUENCE=false
    if [[ "${1-}" == "--sequence" ]]; then
        MODE_SEQUENCE=true
    fi

    # Handle --status argument
    if [[ "${1-}" == "--status" ]]; then
        # Without a job log root, only the job log section is left out.
        JOB_LOG_ROOT=""
        resolve_job_log_root 2>/dev/null || JOB_LOG_ROOT=""

        echo "[Batch Job Execution Summary]"
        echo "-------------------------------------------------------------------------------------------------------------"

        # Latest run summary on a single line, if a run exists
        RUN_QUERY="WITH latest_run AS (
            SELECT * FROM runs ORDER BY id DESC LIMIT 1
        ), live_counts AS (
            SELECT COUNT(CASE WHEN j.status='COMPLETED' THEN 1 END) AS completed,
                   COUNT(CASE WHEN j.status='FAILED' THEN 1 END) AS failed,
                   COUNT(CASE WHEN j.status='TIMEOUT' THEN 1 END) AS timed_out,
                   COUNT(CASE WHEN j.status='ORPHANED' THEN 1 END) AS orphaned
            FROM latest_run r JOIN jobs j ON j.run_id=r.id
            WHERE r.status='RUNNING'
        )
        SELECT id, status, triggered_by, started_at, ended_at,
               CASE WHEN status='RUNNING' THEN completed ELSE completed_count END,
               CASE WHEN status='RUNNING' THEN failed ELSE failed_count END,
               CASE WHEN status='RUNNING' THEN timed_out ELSE timeout_count END,
               CASE WHEN status='RUNNING' THEN orphaned ELSE orphaned_count END,
               total_services, (SELECT COUNT(*) FROM services)
        FROM live_counts LEFT JOIN latest_run ON 1;"

        START=${START_TIME:-18:00}
        END=${END_TIME:-06:00}
        read -r CURRENT_DAY CURRENT_TIME <<< "$(date '+%F %H:%M')"
        if check_time_range "$START" "$END" "$CURRENT_TIME" >/dev/null; then
            IN_WINDOW=true
            WINDOW_SUMMARY='Window progress'
            WINDOW_START=$(current_window_start_dt "$START" "$END" "$CURRENT_TIME" "$CURRENT_DAY")
            MAX_CONCURRENT=${MAX_CONCURRENT_JOBS:-3}
            ATTEMPT_LIMIT=$(attempt_limit_column_sql) || exit 1
            UNSTARTED_STATUS='WAITING'
            ADMISSION_COLUMNS=",
                       $VALID_SERVICE AS valid,
                       $ATTEMPT_LIMIT AS attempt_limit,
                       $(attempt_limit_reached_sql "'$WINDOW_START'" "$ATTEMPT_LIMIT") AS attempt_limit_reached"
            ADMISSION_JOIN="CROSS JOIN (
                SELECT COUNT(*) AS running_count,
                       (SELECT id FROM runs WHERE status='RUNNING' ORDER BY id DESC LIMIT 1) AS open_run
                FROM jobs WHERE status='RUNNING'
            ) a"
            STATUS_REASON="CASE
                       WHEN j.status='RUNNING' THEN ''
                       WHEN NOT s.valid THEN 'Invalid service name or id'
                       WHEN s.succeeded THEN CASE WHEN j.status<>'COMPLETED' THEN 'Already succeeded in this window' END
                       WHEN s.attempt_limit_reached THEN 'Attempt limit reached (' || s.attempt_limit || '); waiting for next window'
                       WHEN EXISTS (SELECT 1 FROM jobs WHERE service_id=s.id AND run_id=a.open_run)
                           THEN 'Waiting for next cycle'
                       WHEN a.running_count >= $MAX_CONCURRENT
                           THEN 'Concurrency cap reached (' || a.running_count || '/$MAX_CONCURRENT)'
                       ELSE 'Waiting for next scheduler check'
                   END"
        else
            IN_WINDOW=false
            WINDOW_SUMMARY='Last window'
            WINDOW_START=$(last_window_start_dt "$START" "$END" "$CURRENT_TIME" "$CURRENT_DAY") || exit 1
            UNSTARTED_STATUS='NOT RUN'
            ADMISSION_COLUMNS=""
            ADMISSION_JOIN=""
            STATUS_REASON="''"
        fi

        # The total, successful services and detail rows use one snapshot.
        # Keep success independent of the most recent attempt.
        QUERY="WITH active_services AS (
                SELECT s.id,
                       replace(replace(replace(s.container_name, '|', '?'), char(10), ' '), char(13), ' ') AS name,
                       EXISTS (SELECT 1 FROM jobs
                               WHERE service_id=s.id AND status='COMPLETED' AND start_time >= '$WINDOW_START') AS succeeded,
                       (SELECT id FROM jobs
                        WHERE service_id=s.id AND (status='RUNNING' OR start_time >= '$WINDOW_START')
                        ORDER BY (status='RUNNING') DESC, start_time DESC, id DESC LIMIT 1) AS latest_job$ADMISSION_COLUMNS
                FROM services s WHERE s.is_active=1
            )
            SELECT SUM(s.succeeded) OVER (), COUNT(*) OVER (), s.name,
                   COALESCE(j.status, '$UNSTARTED_STATUS'), COALESCE(j.process_state, '-'), j.start_time, j.duration,
                   $STATUS_REASON,
                   j.id,
                   replace(replace(j.message, char(10), ' '), char(13), ' ')
            FROM active_services s LEFT JOIN jobs j ON j.id=s.latest_job $ADMISSION_JOIN
            ORDER BY CASE j.status
                         WHEN 'RUNNING' THEN 0
                         WHEN 'FAILED' THEN 1 WHEN 'TIMEOUT' THEN 1 WHEN 'ORPHANED' THEN 1
                         WHEN 'COMPLETED' THEN 3 ELSE 2 END,
                     j.start_time DESC, s.name, s.id;"

        # Keep the run summary, progress and table on the same read snapshot.
        STATUS_SNAPSHOT=$("$DB_QUERY" "BEGIN; $RUN_QUERY $QUERY COMMIT;") || exit 1
        HAS_HEARTBEAT=$("$DB_QUERY" "SELECT EXISTS (SELECT 1 FROM sqlite_master WHERE type='table' AND name='heartbeat');") || exit 1
        case "$HAS_HEARTBEAT" in
            1) LAST_CHECK=$("$DB_QUERY" "SELECT COALESCE((SELECT last_pulse FROM heartbeat WHERE id=1), 'none recorded');") || exit 1 ;;
            0) LAST_CHECK='none recorded' ;;
            *) exit 1 ;;
        esac
        RUN_LINE=${STATUS_SNAPSHOT%%$'\n'*}
        IFS='|' read -r RID RST RTR RSTART REND RC RF RT RO RTOT TOTAL <<< "$RUN_LINE"
        STATUS_ROWS=${STATUS_SNAPSHOT#"$RUN_LINE"}
        STATUS_ROWS=${STATUS_ROWS#$'\n'}

        if [ -n "$RID" ]; then
            DONE=$((RC + RF + RT + RO))
            printf "Run #%s [%s, trigger=%s] %s ~ %s | %s/%s done (C=%s F=%s T=%s O=%s)\n" \
                "$RID" "$RST" "$RTR" "${RSTART:--}" "${REND:--}" "$DONE" "${RTOT:-?}" "$RC" "$RF" "$RT" "$RO"
        fi

        IFS='|' read -r WINDOW_SUCCEEDED WINDOW_TOTAL _ <<< "$STATUS_ROWS"
        printf '%s: %s/%s succeeded (since %s)\n' "$WINDOW_SUMMARY" "${WINDOW_SUCCEEDED:-0}" "${WINDOW_TOTAL:-0}" "$WINDOW_START"
        printf 'Last scheduler check: %s\n' "$LAST_CHECK"
        if [ "$IN_WINDOW" = true ]; then
            printf 'For resource measurements and limits, see the scheduler logs in %s.\n' "$SCHEDULER_LOG_DIR"
        else
            printf 'Outside working hours (%s to %s). Waiting for next window.\n' "$START" "$END"
        fi

        if [ -n "$RID" ]; then
            echo "-------------------------------------------------------------------------------------------------------------"
        fi

        printf "%-25s | %-12s | %-10s | %-20s | %-12s | %-20s\n" "Service Name" "Status" "Process" "Start Time" "Duration" "Message"
        echo "-------------------------------------------------------------------------------------------------------------"
        JOB_LOG_LINES=""
        while IFS='|' read -r _ _ name status proc_state start duration reason job_id msg; do
            [[ -z "$name" && -z "$status" ]] && continue
            if [ -n "$reason" ]; then
                msg="${msg:+$msg. }$reason"
            fi
            F_DURATION=$(format_duration "$duration")
            printf "%-25s | %-12s | %-10s | %-20s | %-12s | %-20s\n" "$name" "${status:-WAITING}" "$proc_state" "${start:--}" "$F_DURATION" "${msg:--}"
            if [[ "$status" == FAILED || "$status" == TIMEOUT ]] && job_log=$(trusted_job_log_path "$name" "$job_id"); then
                JOB_LOG_LINES+="  $name ($status, job #$job_id): $job_log"$'\n'
            fi
        done <<< "$STATUS_ROWS"
        echo "-------------------------------------------------------------------------------------------------------------"

        if [ "$IN_WINDOW" = false ]; then
            if [ -n "$RID" ]; then
                echo "Total Services: $TOTAL | Run #$RID done: $DONE/$RTOT"
            else
                echo "Total Services: $TOTAL | (no runs yet)"
            fi
        fi

        if [ -n "$JOB_LOG_LINES" ]; then
            printf 'Failed/timeout job logs:\n%s' "$JOB_LOG_LINES"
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
    # ORPHANED and stores the run's job counts, so `--status` immediately
    # reflects a coherent picture
    # (instead of waiting for the next scheduler boot's recovery sweep).
    if [[ "${1-}" == "--init" ]]; then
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
            # The job counts match run_close and include the rows just marked.
            # One line, so that sqlite3 skips COMMIT after an error and the
            # whole change is undone.
            if ! RUNNING_JOBS=$("$DB_QUERY" "BEGIN IMMEDIATE; \
UPDATE jobs SET status='ORPHANED', process_state='UNKNOWN', \
end_time=datetime('now','localtime'), \
duration=CAST((julianday('now', 'localtime') - julianday(start_time)) * 86400 AS INTEGER), \
message='Aborted by --init' \
WHERE run_id=$OPEN_RUN AND status='RUNNING'; \
SELECT changes(); \
UPDATE runs SET status='ABORTED', ended_at=datetime('now','localtime'), \
completed_count=(SELECT COUNT(*) FROM jobs WHERE run_id=$OPEN_RUN AND status='COMPLETED'), \
failed_count=(SELECT COUNT(*) FROM jobs WHERE run_id=$OPEN_RUN AND status='FAILED'), \
timeout_count=(SELECT COUNT(*) FROM jobs WHERE run_id=$OPEN_RUN AND status='TIMEOUT'), \
orphaned_count=(SELECT COUNT(*) FROM jobs WHERE run_id=$OPEN_RUN AND status='ORPHANED') \
WHERE id=$OPEN_RUN; \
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
    if [[ "${1-}" == "--purge-all" ]]; then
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

    resolve_job_log_root
    case $? in
        1)
            log "[Error] Failed to resolve database path for job logs: '$DB_PATH'."
            exit 1
            ;;
        2)
            log "[Error] Failed to compute job log directory for database '$DB_PATH'."
            exit 1
            ;;
    esac

    # Handle --service argument
    if [[ "${1-}" == "--service" ]]; then
        S_NAME="$2"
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
        MANUAL_ATTEMPT_LIMIT=$(attempt_limit_column_sql) || exit 1
        MANUAL_WINDOW_START=$(window_start_sql "${START_TIME:-18:00}" "${END_TIME:-06:00}")
        MANUAL_ATTEMPT_LIMIT_REACHED="EXISTS (SELECT 1 FROM services s WHERE s.id=$S_ID
            AND $(attempt_limit_reached_sql "$MANUAL_WINDOW_START" "$MANUAL_ATTEMPT_LIMIT"))"

        # Keep the guarded insert atomic and leave run_id unset so the job
        # counts toward the concurrency cap and stays out of cycle statistics.
        JOB_ID=$("$DB_QUERY" "BEGIN IMMEDIATE; \
INSERT INTO jobs (service_id, status, start_time, pid, pid_starttime, process_state) \
SELECT $S_ID, 'RUNNING', datetime('now', 'localtime'), $MANUAL_OWNER_PID, $MANUAL_OWNER_START, 'MANUAL_RUNNING' \
WHERE (SELECT COUNT(*) FROM jobs WHERE status='RUNNING') < $MANUAL_MAX_CONCURRENT \
  AND NOT EXISTS (SELECT 1 FROM jobs WHERE service_id=$S_ID AND status='RUNNING') \
  AND NOT $MANUAL_ATTEMPT_LIMIT_REACHED \
  AND $(next_id_ok jobs); \
SELECT CASE WHEN changes() > 0 THEN last_insert_rowid() \
            WHEN $MANUAL_ATTEMPT_LIMIT_REACHED THEN 'ATTEMPT_LIMIT_REACHED' \
            WHEN $(next_id_ok jobs) THEN 0 ELSE 'OUT_OF_RANGE' END; \
COMMIT;") || JOB_ID=""

        if [ "$JOB_ID" = "ATTEMPT_LIMIT_REACHED" ]; then
            log "[Error] Attempt limit reached for '$S_NAME'. Waiting for next window."
            exit 1
        elif [ "$JOB_ID" = "OUT_OF_RANGE" ]; then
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
        run_indexing_task_with_log "$S_NAME" "$JOB_ID"
        REAP_EXIT=$?

        case "$REAP_EXIT" in
            0)
                MANUAL_STATUS=COMPLETED
                MANUAL_MESSAGE=NULL
                RESULT_LOG="Batch job $S_NAME completed successfully.$(job_log_note "$S_NAME" "$JOB_ID")"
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

    if ! require_bash_wait_p_version; then
        log "[Error] Bash 5.1 or later is required (found $BASH_VERSION). Refusing to start."
        exit 1
    fi

    acquire_scheduler_lock "Start"

    log "Batch Gate Started."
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
    declare -A BG_JOB_IDS    # KEY=CONTAINER_NAME, VALUE=JOB_ID
    declare -A BG_PREV_STATE  # KEY=CONTAINER_NAME, VALUE=last known state
    declare -A BG_LAST_CPU    # KEY=CONTAINER_NAME, VALUE=last sampled CPU jiffies
    declare -A BG_IDLE_SINCE  # KEY=CONTAINER_NAME, VALUE=epoch when idle started (0=active)

    # Log why the shutdown could not record everything, and exit with 1.
    fail_shutdown() {
        log "[Error] Shutdown incomplete: $1"
        exit 1
    }

    # Graceful shutdown. Runs once, from check_stop_requested.
    cleanup_and_exit() {
        log "Received shutdown signal. Cleaning up..."
        drain_bg_jobs ORPHANED "Scheduler shutdown"
        # Closing a run stores its job counts, so leave it open for the next
        # start if a job result is still missing.
        if [ "${#BG_PENDING_UPDATES[@]}" -gt 0 ]; then
            fail_shutdown "${#BG_PENDING_UPDATES[@]} job result(s) not recorded. The open run is left as is."
        fi
        if [ "${STALE_RECOVERY_PENDING:-0}" -eq 1 ]; then
            run_recover_stale || fail_shutdown "stale runs could not be closed."
        fi
        # Close the in-flight run (if any) so a future scheduler restart
        # does not see a stale RUNNING row and refuse to open a fresh run
        # on the next window entry. A run whose close was deferred keeps the
        # status decided first. Otherwise read from DB (not $CURRENT_RUN_ID),
        # because the cached id may be unset while a run is open.
        if [ -n "${PENDING_CLOSE_RUN_ID:-}" ]; then
            try_close_pending_run || fail_shutdown "run #$PENDING_CLOSE_RUN_ID could not be closed as $PENDING_CLOSE_STATUS."
        else
            local OPEN_RUN
            OPEN_RUN=$(run_current_id) || fail_shutdown "cannot look up the open run."
            if [ -n "$OPEN_RUN" ]; then
                log "Closing run #$OPEN_RUN as ABORTED (scheduler shutdown)."
                run_close "$OPEN_RUN" ABORTED || fail_shutdown "run #$OPEN_RUN could not be closed as ABORTED."
            fi
        fi
        log "Shutdown complete."
        exit 0
    }

    # The trap only sets a flag, so a signal cannot interrupt a job start or
    # the recording of a result. check_stop_requested marks the safe points.
    request_stop() { STOP_REQUESTED=1; }
    trap request_stop SIGTERM SIGINT
    check_stop_requested() { [ "${STOP_REQUESTED:-0}" -eq 1 ] && cleanup_and_exit; }

    # defer_run_close RUN_ID STATUS: hand the current run over for closing. The
    # id and the status decided first are kept until the close succeeds.
    defer_run_close() {
        PENDING_CLOSE_RUN_ID="$1"
        PENDING_CLOSE_STATUS="$2"
        CURRENT_RUN_ID=""
    }

    # Close the run kept by defer_run_close. Returns 1 while a job result is
    # pending, because the stored job counts would miss it, or if the DB fails.
    try_close_pending_run() {
        local REASON="all dispatched services reached a terminal status"
        [ "${#BG_PENDING_UPDATES[@]}" -eq 0 ] || return 1
        run_close "$PENDING_CLOSE_RUN_ID" "$PENDING_CLOSE_STATUS" || return 1
        [ "$PENDING_CLOSE_STATUS" = PARTIAL ] && REASON="working window closed"
        log "Run #$PENDING_CLOSE_RUN_ID closed $PENDING_CLOSE_STATUS ($REASON)."
        PENDING_CLOSE_RUN_ID=""
        PENDING_CLOSE_STATUS=""
    }

    reap_bg_processes() {
        for CNAME in "${!BG_PIDS[@]}"; do
            local PID=${BG_PIDS[$CNAME]}
            local JID=${BG_JOB_IDS[$CNAME]:-}
            local STATE=$(get_process_state "$PID")
            local PREV=${BG_PREV_STATE[$CNAME]:-""}

            # Update DB only when state changes
            if [ "$STATE" != "$PREV" ]; then
                # The terminal branches below record the final state themselves.
                # A DB wait here would only delay the end time that they take.
                if [[ ! "$STATE" =~ ^(EXITED|ZOMBIE|STOPPED)$ ]]; then
                    update_tracked_job "$CNAME" "$JID" "process_state='$STATE'"
                fi
                BG_PREV_STATE["$CNAME"]="$STATE"
            fi

            case "$STATE" in
                EXITED)
                    wait_for_pid "$PID"
                    local REAP_EXIT=$?
                    log "Process finished: $CNAME (PID=$PID, exit=$REAP_EXIT)"
                    if [ "$REAP_EXIT" -eq 124 ]; then
                        finish_tracked_job "$CNAME" "$JID" TIMEOUT "Max duration limit exceeded"
                    elif [ "$REAP_EXIT" -eq 0 ]; then
                        finish_tracked_job "$CNAME" "$JID" COMPLETED
                    else
                        finish_tracked_job "$CNAME" "$JID" FAILED "Exit code $REAP_EXIT"
                    fi
                    ;;
                ZOMBIE)
                    wait_for_pid "$PID"
                    local REAP_EXIT=$?
                    log "[Warning] Zombie reaped: $CNAME (PID=$PID, exit=$REAP_EXIT)"
                    if [ "$REAP_EXIT" -eq 124 ]; then
                        finish_tracked_job "$CNAME" "$JID" TIMEOUT "Zombie reaped - timeout"
                    elif [ "$REAP_EXIT" -eq 0 ]; then
                        finish_tracked_job "$CNAME" "$JID" COMPLETED
                    else
                        finish_tracked_job "$CNAME" "$JID" FAILED "Zombie reaped - exit $REAP_EXIT"
                    fi
                    ;;
                STOPPED)
                    log "[Warning] Process stopped: $CNAME (PID=$PID). Terminating process tree...$(tracked_job_log_note "$CNAME" "$JID")"
                    kill -CONT "$PID" 2>/dev/null
                    kill_process_tree "$PID"
                    wait_for_pid "$PID"
                    finish_tracked_job "$CNAME" "$JID" FAILED "Process was stopped (SIGSTOP), terminated"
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
                                    log "[Idle Timeout] $CNAME (PID=$PID): idle for ${ELAPSED}s (limit: ${JOB_IDLE_TIMEOUT}s). Terminating...$(tracked_job_log_note "$CNAME" "$JID")"
                                    kill_process_tree "$PID"
                                    wait_for_pid "$PID"
                                    finish_tracked_job "$CNAME" "$JID" TIMEOUT "Idle timeout after ${ELAPSED}s"
                                    continue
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

    SHORT_INTERVAL=10
    # With no argument, check for job events between short sleeps. An explicit
    # interval keeps the usual full retry delay unless the window closes. Both
    # return within about a second of a stop request, because a shell runs its
    # trap only after the current sleep.
    wait_for_next_check() {
        local LEFT=${1:-$INTERVAL} STEP PID TICK
        while (( LEFT > 0 )); do
            STEP=$LEFT
            if [ "$#" -eq 0 ] && (( STEP > SHORT_INTERVAL )); then
                STEP=$SHORT_INTERVAL
            fi
            if [ -n "$WINDOW_START" ]; then
                STEP=$(window_wait_limit "$START" "$END" "$WINDOW_START" "$STEP")
                (( STEP > 0 )) || return 0
            fi
            for (( TICK = 0; TICK < STEP; TICK++ )); do
                [ "$STOP_REQUESTED" -eq 1 ] && return 0
                sleep 1
            done
            [ "$STOP_REQUESTED" -eq 1 ] && return 0
            LEFT=$((LEFT - STEP))
            [ "$#" -eq 0 ] || continue
            [ "$JOB_STARTED" = true ] && return
            for PID in "${BG_PIDS[@]}"; do
                case "$(get_process_state "$PID")" in
                    EXITED|ZOMBIE) return ;;
                esac
            done
        done
    }

    # pause_main_loop [SECONDS]: wait_for_next_check between two safe points.
    pause_main_loop() {
        check_stop_requested
        wait_for_next_check "$@"
        check_stop_requested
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
        while IFS='|' read -r JID _ JPID JSTART JCNAME; do
            if ! valid_id "$JID"; then
                log "[Error] Skipping a RUNNING job with an invalid id."
            elif ! valid_job "$JPID" "$JSTART" "$JCNAME"; then
                log "[Error] Job id=$JID has an invalid service name, PID or starttime. Marking ORPHANED without kill."
                "$DB_QUERY" "UPDATE jobs SET status='ORPHANED', process_state='UNKNOWN' WHERE id=$JID;"
            elif [ -n "$JSTART" ] && verify_pid_identity "$JPID" "$JSTART"; then
                log "[Recovery] Restored job tracking for $JCNAME (PID=$JPID, starttime=$JSTART)$(job_log_note "$JCNAME" "$JID")"
                BG_JOB_IDS["$JCNAME"]=$JID BG_PIDS["$JCNAME"]=$JPID
                BG_PREV_STATE["$JCNAME"]="RUNNING"
                RECOVERED_PIDS+=("$JPID")
            else
                log "[Warning] PID $JPID for $JCNAME failed identity check (missing or mismatched starttime). Marking ORPHANED without kill.$(job_log_note "$JCNAME" "$JID")"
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
    # rows, so a clean run can be opened on next window entry. If any of them
    # stays open, the main loop retries before it opens a run or starts a job.
    STALE_RECOVERY_PENDING=0
    run_recover_stale || STALE_RECOVERY_PENDING=1

    CURRENT_RUN_ID=""
    PENDING_CLOSE_RUN_ID=""   # run waiting for run_close, see defer_run_close
    PENDING_CLOSE_STATUS=""   # its final status: COMPLETED or PARTIAL
    OUT_OF_RANGE_REPORTED=""  # table named in the last out-of-range error
    while true; do
        check_stop_requested
        JOB_STARTED=false

        # Log Cleanup (Keep last N days)
        CUR_DATE=$(date +%Y%m%d)
        if [ "$LAST_LOG_CLEANUP" != "$CUR_DATE" ]; then
            LOG_RETENTION_DAYS=${LOG_RETENTION_DAYS:-30}
            if scheduler_logs_retention_cleanup; then
                log "Cleaned up logs older than ${LOG_RETENTION_DAYS} days."
            fi
            job_logs_retention_cleanup
            # Cycle history retention — runs older than the policy are pruned,
            # along with their jobs. Manual jobs follow a separate day-based rule.
            runs_retention_cleanup
            log "Cleaned up runs older than max(${RUN_RETENTION_MIN:-90} runs, ${RUN_RETENTION_DAYS:-90} days); manual jobs older than ${MANUAL_JOB_RETENTION_DAYS:-30} days."
            LAST_LOG_CLEANUP="$CUR_DATE"
        fi

        # 0. Update Heartbeat (Signal liveness)
        "$DB_QUERY" "REPLACE INTO heartbeat (id, last_pulse) VALUES (1, datetime('now', 'localtime'));"
        
        flush_pending_job_updates
        reap_bg_processes
        check_stop_requested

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
            while IFS='|' read -r JID JSTATUS JPID JSTART JCNAME; do
                if ! valid_id "$JID"; then
                    log "[Error] Skipping a stale job with an invalid id."
                    continue
                fi
                # Already expired or finished; only the DB write is missing.
                if [[ -n "${BG_PENDING_UPDATES[$JID]+x}" ]]; then
                    continue
                fi
                if ! valid_job "$JPID" "$JSTART" "$JCNAME"; then
                    log "[Error] Job id=$JID has an invalid service name, PID or starttime. Expiring it without kill."
                    expire_stale_job "$JID" "$JSTATUS"
                    continue
                fi
                log "[Warning] Expiring stale job id=$JID ($JCNAME, PID=$JPID).$(job_log_note "$JCNAME" "$JID")"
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
                expire_stale_job "$JID" "$JSTATUS"
            done <<< "$STALE_JOBS"
        fi

        # 1. Load Config (Use environment variables with defaults)
        START=${START_TIME:-18:00}
        END=${END_TIME:-06:00}
        THRESHOLD=${RESOURCE_THRESHOLD:-70}
        INTERVAL=${CHECK_INTERVAL:-300}
        MAX_CONCURRENT=${MAX_CONCURRENT_JOBS:-3}  # 0 starts no new job
        RETRY_WAIT=$(( INTERVAL < 30 ? INTERVAL : 30 ))  # after a failed DB write

        # Finish earlier runs before looking at the window, so that jobs and
        # counts of different cycles do not mix. Both need every job result.
        if [ "$STALE_RECOVERY_PENDING" -eq 1 ] && [ "${#BG_PENDING_UPDATES[@]}" -eq 0 ]; then
            run_recover_stale && STALE_RECOVERY_PENDING=0
        fi
        if [ -n "$PENDING_CLOSE_RUN_ID" ]; then
            CLOSING_STATUS="$PENDING_CLOSE_STATUS"
            if try_close_pending_run && [ "$CLOSING_STATUS" = COMPLETED ]; then
                # As after an immediate close: wait the full interval before
                # failed services are retried, but not past the window end.
                WINDOW_START=""
                read -r CUR_DAY CUR_TIME <<< "$(date '+%F %H:%M')"
                if check_time_range "$START" "$END" "$CUR_TIME" >/dev/null; then
                    WINDOW_START=$(current_window_start_dt "$START" "$END" "$CUR_TIME" "$CUR_DAY")
                fi
                pause_main_loop "$INTERVAL"
                continue
            fi
        fi
        if [ "$STALE_RECOVERY_PENDING" -eq 1 ] || [ -n "$PENDING_CLOSE_RUN_ID" ]; then
            log "[Warning] An earlier run is not closed yet. Not starting jobs. Retrying in ${RETRY_WAIT}s..."
            WINDOW_START=""
            pause_main_loop "$RETRY_WAIT"
            continue
        fi

        # 2. Check Time Range — also tracks run lifecycle transitions.
        read -r CURRENT_DAY CURRENT_TIME <<< "$(date '+%F %H:%M')"
        WINDOW_START=""
        if ! check_time_range "$START" "$END" "$CURRENT_TIME" >/dev/null; then
            # If we just exited the window with an open run that still has
            # incomplete services, drain in-flight background jobs (so no
            # RUNNING DB rows or off-hours processes linger) and then mark
            # the run PARTIAL.
            #
            # Read from DB via run_current_id rather than the in-memory
            # $CURRENT_RUN_ID — this path must survive a scheduler restart
            # mid-night without leaking a stale RUNNING row. The cached id is
            # only a substitute when the lookup fails.
            OPEN_RUN=$(run_current_id)
            RUN_ID_RC=$?
            if [ "$RUN_ID_RC" -ne 0 ]; then
                log "[Error] Failed to look up the open run at the end of the window."
                OPEN_RUN="$CURRENT_RUN_ID"
            fi
            if [ -n "$OPEN_RUN" ]; then
                if [ ${#BG_PIDS[@]} -gt 0 ]; then
                    log "Window closed with ${#BG_PIDS[@]} in-flight job(s) in run #$OPEN_RUN — draining."
                    drain_bg_jobs ORPHANED "Window closed"
                fi
                log "Window closed with run #$OPEN_RUN still open — marking PARTIAL."
                defer_run_close "$OPEN_RUN" PARTIAL
                try_close_pending_run
            elif [ "$RUN_ID_RC" -eq 0 ]; then
                CURRENT_RUN_ID=""
            fi
            if [ "$RUN_ID_RC" -ne 0 ] || [ -n "$PENDING_CLOSE_RUN_ID" ] || [ "${#BG_PENDING_UPDATES[@]}" -gt 0 ]; then
                log "[Warning] Outside working hours with unrecorded results. Retrying in ${RETRY_WAIT}s..."
                pause_main_loop "$RETRY_WAIT"
                continue
            fi
            log "Outside working hours ($START ~ $END). Sleeping..."
        else
            # Use history to count valid services still eligible for this
            # window. Success and the attempt limit both survive a restart.
            # Both manual and automatic jobs contribute to these checks.
            WINDOW_START=$(current_window_start_dt "$START" "$END" "$CURRENT_TIME" "$CURRENT_DAY")
            ATTEMPT_LIMIT_REACHED=$(attempt_limit_reached_sql "'$WINDOW_START'")
            SESSION_STATE=$("$DB_QUERY" "WITH service_state AS (
    SELECT s.id, $VALID_SERVICE AS valid,
           EXISTS (SELECT 1 FROM jobs j WHERE j.service_id=s.id
                   AND j.status='COMPLETED' AND j.start_time >= '$WINDOW_START') AS succeeded,
           $ATTEMPT_LIMIT_REACHED AS attempt_limit_reached
    FROM services s WHERE s.is_active=1
)
SELECT COUNT(CASE WHEN valid AND NOT succeeded AND NOT attempt_limit_reached THEN 1 END),
    (SELECT COUNT(*) FROM runs WHERE status='RUNNING'), \
    COUNT(CASE WHEN valid AND NOT succeeded THEN 1 END),
    group_concat(CASE WHEN NOT valid THEN id END, ' ')
FROM service_state;")
            IFS='|' read -r PENDING OPEN_RUNS UNSUCCEEDED INVALID_IDS <<< "$SESSION_STATE"
            if ! valid_id "$PENDING" 0 || ! valid_id "$OPEN_RUNS" 0 || ! valid_id "$UNSUCCEEDED" 0; then
                log "[Error] Failed to check pending-services state. Retrying in 30s..."
                pause_main_loop 30
                continue
            fi
            if [ -n "$INVALID_IDS" ]; then
                log "[Error] Not running active services with an invalid name or id: $INVALID_IDS. See \"Add Your Batch Jobs\" in README.md."
            fi
            if [ "$PENDING" -eq 0 ] && [ "$OPEN_RUNS" -eq 0 ]; then
                if [ "$UNSUCCEEDED" -gt 0 ]; then
                    log "Attempt limit reached for $UNSUCCEEDED service(s) in this window (since $WINDOW_START). Waiting for next window..."
                else
                    log "All ${INVALID_IDS:+other }active services completed for this window session (since $WINDOW_START). Waiting for next window..."
                fi
                CURRENT_RUN_ID=""
                if [ "${#BG_PENDING_UPDATES[@]}" -gt 0 ]; then
                    pause_main_loop "$RETRY_WAIT"
                else
                    pause_main_loop "$INTERVAL"
                fi
                continue
            fi

            if [ "${#BG_PENDING_UPDATES[@]}" -eq 0 ]; then
                # Idempotent: opens a new run only if none is currently RUNNING.
                OPENED_RUN_ID=$(run_open_if_none auto)
                RUN_OPEN_EXIT=$?
                if [ "$RUN_OPEN_EXIT" -eq 2 ]; then
                    # Only an operator can fix this, so say it once.
                    [ "$OUT_OF_RANGE_REPORTED" = "runs" ] || log_out_of_range runs
                    OUT_OF_RANGE_REPORTED="runs"
                    pause_main_loop 30
                    continue
                elif [ "$RUN_OPEN_EXIT" -ne 0 ] || ! valid_id "$OPENED_RUN_ID"; then
                    log "[Error] Failed to open or recover a run. Retrying in 30s..."
                    pause_main_loop 30
                    continue
                fi
                CURRENT_RUN_ID="$OPENED_RUN_ID"
            elif [ -z "$CURRENT_RUN_ID" ]; then
                log "[Warning] ${#BG_PENDING_UPDATES[@]} job result(s) not recorded yet. Not opening a run. Retrying in ${RETRY_WAIT}s..."
                pause_main_loop "$RETRY_WAIT"
                continue
            fi

            # 3. Select a pending service that can start. Return WAITING if all
            # pending services have running jobs, so the run stays open.
            QUERY="WITH pending AS (
                       SELECT s.id, s.container_name, s.priority FROM services s
                       WHERE s.is_active=1
                       AND $VALID_SERVICE
                       AND NOT $ATTEMPT_LIMIT_REACHED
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
                pause_main_loop 30
                continue
            fi
            
            IFS='|' read -r NEXT_SERVICE_ID CONTAINER_NAME <<< "$NEXT_SERVICE"
            if [ "$NEXT_SERVICE_ID" = "WAITING" ]; then
                log "Run #$CURRENT_RUN_ID waiting: all pending services have running jobs."
            elif [ -z "$NEXT_SERVICE" ]; then
                # Nothing left to dispatch in this run: every active service
                # already has a row in this run, succeeded this session, or
                # exhausted its attempts. Close the run COMPLETED once nothing is
                # still RUNNING — closing while a background job is in flight
                # would let the next iteration's per-session gate re-evaluate
                # against a not-yet-final job state. If a service FAILED this
                # run, the per-session gate decides on the next iteration
                # whether to open a retry run (still pending) or wait for the
                # next window. The close is deferred while a job result is
                # pending or the DB fails; the top of the loop then retries it
                # with the same status, before anything else can start.
                if [ -n "$CURRENT_RUN_ID" ]; then
                    if run_can_close_naturally "$CURRENT_RUN_ID"; then
                        defer_run_close "$CURRENT_RUN_ID" COMPLETED
                        if try_close_pending_run; then
                            # The full interval even if a tracked job ends: the
                            # next iteration may retry the services that failed.
                            pause_main_loop "$INTERVAL"
                        else
                            log "[Warning] Run #$PENDING_CLOSE_RUN_ID cannot be closed as COMPLETED yet. Retrying in ${RETRY_WAIT}s..."
                            WINDOW_START=""
                            pause_main_loop "$RETRY_WAIT"
                        fi
                        continue
                    else
                        IN_FLIGHT=$("$DB_QUERY" "SELECT COUNT(*) FROM jobs WHERE run_id=$CURRENT_RUN_ID AND status='RUNNING';")
                        log "All services dispatched in run #$CURRENT_RUN_ID; waiting for ${IN_FLIGHT:-?} in-flight job(s) to finish."
                    fi
                fi
            elif ! valid_id "$NEXT_SERVICE_ID" || ! validate_name "$CONTAINER_NAME" 2>/dev/null; then
                log "[Error] The next service has an invalid name or id. Not starting it."
            elif [ "${#BG_PENDING_UPDATES[@]}" -gt 0 ]; then
                log "[Warning] ${#BG_PENDING_UPDATES[@]} job result(s) not recorded yet. '$CONTAINER_NAME' is waiting. Retrying in ${RETRY_WAIT}s..."
                pause_main_loop "$RETRY_WAIT"
                continue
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

                    if [ "$(window_wait_limit "$START" "$END" "$WINDOW_START" 1)" -eq 0 ]; then
                        log "Automatic dispatch skipped: working window closed."
                        continue
                    fi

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
                        # reap's DB commit is durable, or its result is
                        # pending and blocks the dispatch, and CURRENT_RUNNING
                        # is re-sampled cleanly. (Falls through to the natural
                        # pause at the bottom of the main loop.)
                        log "[Reap] BG_PID for $CONTAINER_NAME (PID=${BG_PIDS[$CONTAINER_NAME]}) is dead but unreaped; reaping before re-dispatch."
                        reap_bg_processes
                        check_stop_requested
                    else
                        # The last safe point before a job starts. The resource
                        # check above can take several seconds.
                        check_stop_requested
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
                            # can succeed or use an attempt after selection, and
                            # the window can close while waiting for SQLite.
                            JOB_ID=$("$DB_QUERY" "BEGIN IMMEDIATE; \
INSERT INTO jobs (service_id, run_id, status, start_time) \
SELECT $NEXT_SERVICE_ID, $CURRENT_RUN_ID, 'RUNNING', datetime('now', 'localtime') \
WHERE ($(window_start_sql "$START" "$END")) = '$WINDOW_START' \
  AND (SELECT COUNT(*) FROM jobs WHERE status='RUNNING') < $MAX_CONCURRENT \
  AND NOT EXISTS (SELECT 1 FROM jobs WHERE service_id=$NEXT_SERVICE_ID AND status='RUNNING') \
  AND NOT EXISTS (SELECT 1 FROM jobs WHERE service_id=$NEXT_SERVICE_ID AND status='COMPLETED' AND start_time >= '$WINDOW_START') \
  AND NOT EXISTS (SELECT 1 FROM services s WHERE s.id=$NEXT_SERVICE_ID AND $ATTEMPT_LIMIT_REACHED) \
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
                                ( trap '' SIGTERM SIGINT; run_indexing_task_with_log "$CONTAINER_NAME" "$JOB_ID" ) &
                                PID=$!
                                JOB_STARTED=true
                                # Capture starttime alongside PID. PID alone is ambiguous
                                # because the kernel recycles PID numbers, so identity
                                # checks during recovery / stale-expire compare against
                                # the (PID, starttime) tuple to avoid SIGKILLing an
                                # unrelated process that happens to occupy the same PID.
                                PID_STARTTIME=$(get_pid_starttime "$PID")
                                BG_JOB_IDS["$CONTAINER_NAME"]=$JOB_ID BG_PIDS["$CONTAINER_NAME"]=$PID
                                BG_PREV_STATE["$CONTAINER_NAME"]="RUNNING"
                                # Update DB with PID + starttime for crash-safe recovery
                                if ! "$DB_QUERY" "UPDATE jobs SET pid=$PID, pid_starttime=${PID_STARTTIME:-NULL}, process_state='RUNNING' WHERE id=$JOB_ID;"; then
                                    log "[Warning] Failed to record PID=$PID for $CONTAINER_NAME (Job ID: $JOB_ID)."
                                fi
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
        
        pause_main_loop
        
    done
fi
