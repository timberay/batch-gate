#!/bin/bash

# bin/common.sh
# Common environment and helper functions for Batch Gate

# Returns non-zero, without creating or changing anything, if the installation
# or its settings cannot be trusted. Every script that sources this file must
# then stop at once.

# Everything created from here on is private to this account.
umask 077

# 1. Base Directory Discovery
# This script is located in bin/, so PROJECT_ROOT is one level up
PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || return 1
export PROJECT_ROOT

# 2. Path Trust
# require_trusted PATH... (absolute; a regular file, or a directory if it ends in /)
# Fails if another local user could replace or modify any PATH. Every component
# from PATH up to "/" must be owned by this account or root, must not be a
# symbolic link and must not be group- or other-writable. One exception: a
# sticky shared directory such as /tmp may be passed through, but only into an
# existing directory that is private to this account. A PATH that does not
# exist yet is fine when the directories above it pass.
# db_query.sh runs this for every query, so each component is looked at once.
require_trusted() {
    local path item parent record uid mode kind expected problem fix missing
    local -A targets=() info=()
    local -a items=() errors=()

    # List every component once.
    for path in "$@"; do
        expected="regular file"
        [[ "$path" == */ ]] && expected="directory"
        while [[ "$path" == ?*/ ]]; do path="${path%/}"; done
        targets["$path"]="$expected"
        while [ -z "${info["$path"]-}" ]; do
            info["$path"]="missing"
            items+=("$path")
            [ "$path" = "/" ] && break
            path="${path%/*}"
            while [[ "$path" == ?*/ ]]; do path="${path%/}"; done
            path="${path:-/}"
        done
    done

    # Each record is "UID HEXMODE NAME". The last one holds the error messages.
    missing=${#items[@]}
    while IFS= read -r -d '' record; do
        if [[ "$record" == "errors "* ]]; then
            mapfile -t errors <<< "${record#errors }"
            continue
        fi
        item="${record#* }"
        info["${item#* }"]="${record%% *} ${item%% *}"
        missing=$((missing - 1))
    done < <({ record="$(LC_ALL=C stat --printf '%u %f %n\0' -- "${items[@]}" 2>&1 >&3 3>&-)"; } 3>&1
        printf 'errors %s\0' "$record")

    # A path counts as missing only if stat said so. Asking again would not do:
    # SQLite creates and removes -wal and -shm all the time.
    problem=""
    for record in "${errors[@]}"; do
        if [[ "$record" == *": No such file or directory" ]]; then
            missing=$((missing - 1))
        elif [ -n "$record" ]; then
            problem="$record"
        fi
    done
    if [ "$missing" -ne 0 ] || [ -n "$problem" ]; then
        echo "[Error] Refusing to start: a path cannot be checked (${problem:-stat gave no reason}). See \"File Permissions\" in README.md." >&2
        return 1
    fi

    for item in "${items[@]}"; do
        record="${info["$item"]}"
        expected="${targets["$item"]-directory}"
        problem=""
        fix=""
        kind="missing"
        mode=0
        if [ "$record" != "missing" ]; then
            uid="${record% *}"
            mode=$((16#${record#* }))
            case $((mode >> 12)) in
                4) kind="directory" ;;
                8) kind="regular file" ;;
                10) kind="symbolic link" ;;
                *) kind="special file" ;;
            esac
        fi

        if [ "$kind" = "missing" ]; then
            : # fine if the directories above pass
        elif [ "$kind" = "symbolic link" ]; then
            problem="is a symbolic link; use the real path"
        elif [ "$uid" -ne "$EUID" ] && [ "$uid" -ne 0 ]; then
            problem="is owned by another account (uid $uid)"
        elif [ "$kind" != "$expected" ]; then
            problem="is not a $expected"
        elif [ $((mode & 0022)) -ne 0 ]; then
            if [ "$kind" = "directory" ] && [ $((mode & 01000)) -ne 0 ]; then
                # Passing through is judged below, at the component under it.
                [ -n "${targets["$item"]-}" ] && problem="is a shared directory, not a private one"
            else
                problem="is writable by group or others"
                fix="chmod go-w"
                [ "$item" = "$PROJECT_ROOT/.env" ] && [ "$uid" -eq "$EUID" ] && fix="chmod 600"
            fi
        fi

        # Only an existing private directory may be in a sticky shared directory.
        if [ -z "$problem" ] && { [ "$kind" != "directory" ] || [ "$uid" -ne "$EUID" ] || [ $((mode & 0077)) -ne 0 ]; }; then
            parent="${item%/*}"
            while [[ "$parent" == ?*/ ]]; do parent="${parent%/}"; done
            record="${info["${parent:-/}"]}"
            [ "$record" = "missing" ] && continue
            mode=$((16#${record#* }))
            [ $((mode & 01000)) -ne 0 ] && [ $((mode & 0022)) -ne 0 ] &&
                problem="is in a shared directory; use an existing private directory (mode 700) there"
        fi
        if [ -n "$problem" ]; then
            printf -v item '%q' "$item"
            echo "[Error] Refusing to start: $item $problem.${fix:+ Run: $fix $item} See \"File Permissions\" in README.md." >&2
            return 1
        fi
    done
    return 0
}

# 3. Environment Loading
# True only if db_query.sh was told to skip .env. A caller can put a variable in
# the environment, but cannot make it read-only or not exported.
skip_env_active() {
    [[ "${_BATCH_GATE_SKIP_ENV_INTERNAL-}" == "1" ]] &&
        [[ "${_BATCH_GATE_SKIP_ENV_INTERNAL@a}" == *r* ]] &&
        [[ "${_BATCH_GATE_SKIP_ENV_INTERNAL@a}" != *x* ]]
}

# Reads .env as plain KEY=VALUE lines; nothing in it is executed or expanded.
# A value that the shell would have expanded or split is an error, so an
# accepted line means exactly what it meant when this file was sourced.
# Preserves existing environment variables if they are already set
load_env() {
    local env_file="$PROJECT_ROOT/.env"
    require_trusted "$PROJECT_ROOT"/bin/{common,monitor,db_query,migrate_db,scheduler}.sh || return 1
    skip_env_active && return 0
    require_trusted "$env_file" || return 1
    [ -e "$env_file" ] || return 0

    local keys=(
        DB_PATH LOG_DIR LOG_RETENTION_DAYS
        JOB_EXECUTABLE
        START_TIME END_TIME
        RESOURCE_THRESHOLD CHECK_INTERVAL JOB_TIMEOUT_SEC JOB_IDLE_TIMEOUT
        IOWAIT_THRESHOLD SWAP_THRESHOLD INODE_THRESHOLD DISK_THRESHOLD
        DISK_DEVICE NET_INTERFACE MAX_BANDWIDTH
        MAX_CONCURRENT_JOBS KILL_GRACE_SEC
        RUN_RETENTION_MIN RUN_RETENTION_DAYS MANUAL_JOB_RETENTION_DAYS
    )
    local blank='^[[:space:]]*(#.*)?$'
    local plain='[^[:space:]"'\''$`\~;&|<>()]*'
    local quoted=\''[^'\'']*'\''|"[^"$`\]*"'
    local assignment="^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=($quoted|$plain)([[:space:]]+#.*)?[[:space:]]*\$"
    local -A parsed=()
    local -a lines=()
    local number key value unknown=""

    if ! { mapfile -t lines < "$env_file"; } 2>/dev/null; then
        printf '[Error] Refusing to start: %q cannot be read by this account. See "File Permissions" in README.md.\n' "$env_file" >&2
        return 1
    fi
    for number in "${!lines[@]}"; do
        [[ "${lines[number]}" =~ $blank ]] && continue
        if [[ ! "${lines[number]}" =~ $assignment ]]; then
            echo "[Error] $env_file line $((number + 1)) is not a plain KEY=VALUE setting. Variables and commands are not expanded; put a value with special characters in single quotes." >&2
            return 1
        fi
        key="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        [[ "$value" == [\"\']* ]] && value="${value:1:-1}"
        if [[ " ${keys[*]} " == *" $key "* ]]; then
            parsed[$key]="$value"
        else
            unknown+=" $key"
        fi
    done

    # Child scripts that load .env again, such as migrate_db.sh, stay quiet.
    if [ -n "$unknown" ] && [ -z "${RAO_UNKNOWN_KEYS_REPORTED:-}" ]; then
        echo "[Warning] Ignoring unknown settings in $env_file:$unknown" >&2
        export RAO_UNKNOWN_KEYS_REPORTED=1
    fi

    for key in "${keys[@]}"; do
        if [ -n "${!key}" ]; then
            export "$key=${!key}"
        elif [ -n "${parsed[$key]+set}" ]; then
            export "$key=${parsed[$key]}"
        fi
    done
}

# 4. Path Normalization
resolve_paths() {
    # Without .env there is nothing to guess from: the caller gives both paths.
    if skip_env_active; then
        local key
        for key in DB_PATH LOG_DIR; do
            if [[ "${!key-}" != /* ]]; then
                printf '[Error] Refusing to start: %s must be an absolute path when BATCH_GATE_SKIP_ENV=1, not %q.\n' "$key" "${!key-}" >&2
                return 1
            fi
        done
    else
        # DB_PATH resolution
        DB_PATH="${DB_PATH:-$PROJECT_ROOT/data/scheduler.db}"
        if [[ "$DB_PATH" != /* ]]; then
            DB_PATH="$PROJECT_ROOT/$DB_PATH"
        fi
        export DB_PATH

        # LOG_DIR resolution
        LOG_DIR="${LOG_DIR:-$PROJECT_ROOT/logs}"
        if [[ "$LOG_DIR" != /* ]]; then
            LOG_DIR="$PROJECT_ROOT/$LOG_DIR"
        fi
        export LOG_DIR

        if [[ -n "${JOB_EXECUTABLE:-}" && "$JOB_EXECUTABLE" != /* ]]; then
            export JOB_EXECUTABLE="$PROJECT_ROOT/$JOB_EXECUTABLE"
        fi
    fi

    # Includes the files SQLite opens along with the database.
    require_trusted "$DB_PATH" "$DB_PATH"-{wal,shm,journal} "$LOG_DIR/"
}

# Initial Execution
load_env && resolve_paths || return 1

# Cycle history retention (used by daily cleanup in scheduler main loop).
# Keep at least RUN_RETENTION_MIN runs OR RUN_RETENTION_DAYS days of runs,
# whichever preserves more history. Manual jobs (run_id IS NULL) are kept
# for MANUAL_JOB_RETENTION_DAYS days.
RUN_RETENTION_MIN=${RUN_RETENTION_MIN:-90}
RUN_RETENTION_DAYS=${RUN_RETENTION_DAYS:-90}
MANUAL_JOB_RETENTION_DAYS=${MANUAL_JOB_RETENTION_DAYS:-30}
export RUN_RETENTION_MIN RUN_RETENTION_DAYS MANUAL_JOB_RETENTION_DAYS

# --- Input Validation Helpers ---

# Validate if input is a whole number from MIN (default 0) to MAX
# Args: VALUE [MIN [MAX]]
# A leading zero is refused because bash arithmetic would read 010 as 8, and the
# length is limited so that the comparison cannot overflow.
validate_integer() {
    local val="$1" min="${2:-0}" max="${3:-999999999}"
    if [[ ! "$val" =~ ^(0|[1-9][0-9]{0,14})$ ]] || [ "$val" -lt "$min" ] || [ "$val" -gt "$max" ]; then
        echo "[Error] Invalid integer input: '$val'" >&2
        return 1
    fi
    return 0
}

# Print the length limit of a service name: the name of its lock file,
# "<database>.svc.<name>.lock", must fit in the 255 bytes of a file name.
service_name_max() {
    local LC_ALL=C
    local lock_name="${DB_PATH##*/}.svc..lock"
    echo $((255 - ${#lock_name}))
}

# Validate if input is a safe service name: a letter or digit, then letters,
# digits, '.', '_' and '-'. VALID_SERVICE in scheduler.sh is the same rule in SQL.
validate_name() {
    local val="$1" max
    max="$(service_name_max)"
    if [[ ! "$val" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || [ "${#val}" -gt "$max" ]; then
        echo "[Error] Invalid name input: '$val'. A name starts with a letter or digit, then only alphanumeric, '.', '_', and '-' are allowed, up to $max characters." >&2
        return 1
    fi
    return 0
}

# Check every setting that has a value; an empty one gets its default where it
# is used. Reports all wrong settings and returns non-zero if there is any.
# Scripts that use these settings call this before anything else. It does not
# run on "source": db_query.sh does not use them. It skips .env when scheduler.sh
# calls it, and reads .env again when it is run on its own.
validate_settings() {
    local key value min max need failed=0
    for key in START_TIME END_TIME DISK_DEVICE NET_INTERFACE MAX_BANDWIDTH \
        RESOURCE_THRESHOLD IOWAIT_THRESHOLD SWAP_THRESHOLD INODE_THRESHOLD DISK_THRESHOLD \
        CHECK_INTERVAL JOB_TIMEOUT_SEC JOB_IDLE_TIMEOUT KILL_GRACE_SEC MAX_CONCURRENT_JOBS \
        LOG_RETENTION_DAYS RUN_RETENTION_MIN RUN_RETENTION_DAYS MANUAL_JOB_RETENTION_DAYS; do
        value="${!key-}"
        [ -z "$value" ] && continue
        min=0
        max=999999999
        case "$key" in
            START_TIME | END_TIME)
                [[ "$value" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] && continue
                need="a 24-hour time with two-digit hours and minutes, such as 09:00"
                ;;
            DISK_DEVICE | NET_INTERFACE)
                [[ "$value" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] && continue
                need="a plain device name, such as sda or eth0"
                ;;
            *)
                case "$key" in
                    *_THRESHOLD) max=100 ;;
                    CHECK_INTERVAL | JOB_TIMEOUT_SEC) min=1 ;;
                    MAX_BANDWIDTH) max=999999999999 ;;
                esac
                validate_integer "$value" "$min" "$max" 2>/dev/null && continue
                need="a whole number from $min to $max without leading zeros"
                ;;
        esac
        printf '[Error] Refusing to start: %s must be %s, not %q. See "Changing the Rules" in README.md.\n' "$key" "$need" "$value" >&2
        failed=1
    done
    return "$failed"
}
