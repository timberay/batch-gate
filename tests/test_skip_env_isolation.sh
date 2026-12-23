#!/bin/bash
# tests/test_skip_env_isolation.sh
# Tests for task 06: isolate scheduler-invoked db_query.sh from .env re-parsing
# (see docs/prompts/2026-12-23-06-skip-env-isolation.md).
#
# Scenarios:
#   1. Resident main loop survives .env syntax error (BAD LINE) and chmod 666
#   2. Long-running --service survives .env syntax error and chmod 666; DB row verified
#   3. --status/--init/--purge-all, --no-run + DB_PATH change, and db_query_real.sh ($1) wrapper
#   4. Standalone db_query.sh BATCH_GATE_SKIP_ENV value contract, allexport, internal var
#   5. Other entry points ignore markers; startup migrate_db.sh runs without marker
#   6. BATCH_GATE_SKIP_ENV / _BATCH_GATE_SKIP_ENV_INTERNAL not exported or inherited by JOB_EXECUTABLE
#   7. Strict refusal with BATCH_GATE_SKIP_ENV=1 for bad DB_PATH, LOG_DIR, or untrusted paths

set -u
source "$(dirname "$0")/test_helper.sh"
pin_resource_readings

unset -v \
    START_TIME END_TIME \
    RESOURCE_THRESHOLD CHECK_INTERVAL JOB_TIMEOUT_SEC JOB_IDLE_TIMEOUT \
    IOWAIT_THRESHOLD SWAP_THRESHOLD INODE_THRESHOLD DISK_THRESHOLD \
    DISK_DEVICE NET_INTERFACE MAX_BANDWIDTH \
    MAX_CONCURRENT_JOBS KILL_GRACE_SEC \
    LOG_RETENTION_DAYS RUN_RETENTION_MIN RUN_RETENTION_DAYS MANUAL_JOB_RETENTION_DAYS \
    RAO_UNKNOWN_KEYS_REPORTED

echo "=== Test: scheduler db_query.sh .env isolation (Task 06) ==="

# Keep local time near midday so 00:00-23:59 is always inside the window.
printf -v TZ 'UTC%+d' "$((10#$(date -u +%H) - 12))"
export TZ

WORK_ROOT=$(mktemp -d "$TMPDIR/skip_env.XXXXXX") || exit 1
SHARED="$WORK_ROOT/shared"
mkdir -m 1777 "$SHARED" || exit 1

declare -a TRACKED_PIDS=()
declare -a TRACKED_STARTS=()

read_pid_starttime() {
    local pid="$1" stat_line
    [ -r "/proc/$pid/stat" ] || return 1
    stat_line=$(<"/proc/$pid/stat") || return 1
    awk '{print $20}' <<< "${stat_line##*) }"
}

track_pid() {
    local pid="$1" st
    st=$(read_pid_starttime "$pid" 2>/dev/null || echo "")
    [ -n "$st" ] || return 0
    TRACKED_PIDS+=("$pid")
    TRACKED_STARTS+=("$st")
}

untrack_pid() {
    local pid="$1" i
    for i in "${!TRACKED_PIDS[@]}"; do
        if [ "${TRACKED_PIDS[$i]}" = "$pid" ]; then
            TRACKED_PIDS[$i]=""
            TRACKED_STARTS[$i]=""
        fi
    done
}

pid_matches_tracked() {
    local pid="$1" expected_start="$2" cur_start
    [ -n "$expected_start" ] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    cur_start=$(read_pid_starttime "$pid" 2>/dev/null || echo "")
    [ "$cur_start" = "$expected_start" ]
}

CLEANED_UP=0

cleanup() {
    [ "$CLEANED_UP" -eq 1 ] && return 0
    CLEANED_UP=1
    local i pid st try alive
    for i in "${!TRACKED_PIDS[@]}"; do
        pid="${TRACKED_PIDS[$i]}"
        st="${TRACKED_STARTS[$i]}"
        [ -z "$pid" ] && continue
        pid_matches_tracked "$pid" "$st" && kill -TERM "$pid" 2>/dev/null || true
    done
    for ((try = 0; try < 30; try++)); do
        alive=0
        for i in "${!TRACKED_PIDS[@]}"; do
            pid="${TRACKED_PIDS[$i]}"
            st="${TRACKED_STARTS[$i]}"
            [ -z "$pid" ] && continue
            if pid_matches_tracked "$pid" "$st"; then
                alive=1
            fi
        done
        [ "$alive" -eq 0 ] && break
        sleep 0.1
    done
    for i in "${!TRACKED_PIDS[@]}"; do
        pid="${TRACKED_PIDS[$i]}"
        st="${TRACKED_STARTS[$i]}"
        [ -z "$pid" ] && continue
        pid_matches_tracked "$pid" "$st" && kill -KILL "$pid" 2>/dev/null || true
    done
    rm -rf -- "$WORK_ROOT"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM
trap 'cleanup; exit 129' HUP

fresh_copy() {
    local name="$1"
    local inst="$WORK_ROOT/$name"
    rm -rf -- "$inst" || return 1
    mkdir -p "$inst/data" "$inst/logs" || return 1
    cp -r "$PROJECT_ROOT/bin" "$PROJECT_ROOT/sql" "$inst/" || return 1
    sqlite3 -bail "$inst/data/scheduler.db" < "$inst/sql/init_db.sql" >/dev/null || return 1
    cat > "$inst/.env" <<'EOF'
START_TIME=00:00
END_TIME=23:59
CHECK_INTERVAL=1
RESOURCE_THRESHOLD=100
IOWAIT_THRESHOLD=100
SWAP_THRESHOLD=100
INODE_THRESHOLD=100
DISK_THRESHOLD=100
MAX_CONCURRENT_JOBS=2
JOB_TIMEOUT_SEC=30
KILL_GRACE_SEC=1
EOF
    chmod 600 "$inst/.env" || return 1
    chmod 700 "$inst/logs" "$inst/data" || return 1
    echo "$inst"
}

write_gated_job() {
    local job_path="$1" start_flag="$2" release_flag="$3"
    cat > "$job_path" <<EOF
#!/bin/bash
touch "$start_flag"
for _ in \$(seq 1 250); do
    [ -e "$release_flag" ] && exit 0
    sleep 0.1
done
exit 1
EOF
    chmod 700 "$job_path"
}

wait_for_file() {
    local path="$1" max_tenths="${2:-150}" i
    for ((i = 0; i < max_tenths; i++)); do
        [ -e "$path" ] && return 0
        sleep 0.1
    done
    return 1
}

wait_for_sql() {
    local db="$1" sql="$2" expected="$3" max_tenths="${4:-200}" i val
    for ((i = 0; i < max_tenths; i++)); do
        val=$(sqlite3 -batch "$db" "$sql" 2>/dev/null || echo "")
        [ "$val" = "$expected" ] && return 0
        sleep 0.1
    done
    return 1
}

stop_tracked_pid() {
    local pid="$1" i st="" matched_idx="" try
    [ -n "$pid" ] || return 0
    for i in "${!TRACKED_PIDS[@]}"; do
        if [ "${TRACKED_PIDS[$i]}" = "$pid" ] && [ -n "${TRACKED_STARTS[$i]}" ]; then
            matched_idx="$i"
            st="${TRACKED_STARTS[$i]}"
        fi
    done
    [ -n "$matched_idx" ] || return 0
    if pid_matches_tracked "$pid" "$st"; then
        kill -TERM "$pid" 2>/dev/null || true
        for ((try = 0; try < 50; try++)); do
            pid_matches_tracked "$pid" "$st" || break
            sleep 0.1
        done
        pid_matches_tracked "$pid" "$st" && kill -KILL "$pid" 2>/dev/null || true
    fi
    wait "$pid" 2>/dev/null || true
    untrack_pid "$pid"
}

state_snapshot() {
    find "$@" -printf '%p %y %m %s %T@ %l\n' 2>/dev/null | sort
}

# ==============================================================================
# Scenario 1: Resident main loop survives .env syntax and permission corruption
# ==============================================================================
echo "--- Scenario 1: resident main loop .env corruption isolation ---"
S1=$(fresh_copy s1) || exit 1
write_gated_job "$S1/job.sh" "$S1/job_started" "$S1/job_release" || exit 1
echo "JOB_EXECUTABLE=$S1/job.sh" >> "$S1/.env"
sqlite3 -bail "$S1/data/scheduler.db" \
    "INSERT INTO services (container_name, is_active) VALUES ('svc-loop', 1);" || exit 1

env -u DB_PATH -u LOG_DIR -u JOB_EXECUTABLE -u BATCH_GATE_SKIP_ENV -u _BATCH_GATE_SKIP_ENV_INTERNAL \
    "$S1/bin/scheduler.sh" >"$S1/sched.out" 2>"$S1/sched.err" &
S1_PID=$!
track_pid "$S1_PID"

S1_STARTED=0
if wait_for_file "$S1/job_started" 200 && \
   wait_for_sql "$S1/data/scheduler.db" "SELECT status FROM jobs LIMIT 1;" "RUNNING" 100; then
    S1_STARTED=1
fi
assert_eq "S1: precondition job started and RUNNING" "1" "$S1_STARTED"

if [ "$S1_STARTED" -eq 1 ]; then
    printf 'BAD LINE\n' > "$S1/.env"
    sleep 2
    chmod 666 "$S1/.env"
    sleep 2
    touch "$S1/job_release"

    wait_for_sql "$S1/data/scheduler.db" "SELECT status FROM runs ORDER BY id DESC LIMIT 1;" "COMPLETED" 200 || true
    S1_JOB=$(sqlite3 -batch "$S1/data/scheduler.db" \
        "SELECT status || '|' || (end_time IS NOT NULL) FROM jobs ORDER BY id DESC LIMIT 1;" 2>/dev/null || echo "")
    S1_RUN=$(sqlite3 -batch "$S1/data/scheduler.db" \
        "SELECT status FROM runs ORDER BY id DESC LIMIT 1;" 2>/dev/null || echo "")
    assert_eq "S1: job recorded COMPLETED with end_time despite broken .env" "COMPLETED|1" "$S1_JOB"
    assert_eq "S1: run closed COMPLETED despite broken .env" "COMPLETED" "$S1_RUN"
else
    assert_eq "S1: job recorded COMPLETED with end_time despite broken .env" "COMPLETED|1" "NOT_STARTED"
    assert_eq "S1: run closed COMPLETED despite broken .env" "COMPLETED" "NOT_STARTED"
fi
stop_tracked_pid "$S1_PID"

# ==============================================================================
# Scenario 2: Long-running --service survives .env corruption; verify DB row
# ==============================================================================
echo "--- Scenario 2: --service .env corruption isolation ---"
S2=$(fresh_copy s2) || exit 1
write_gated_job "$S2/job.sh" "$S2/job_started" "$S2/job_release" || exit 1
echo "JOB_EXECUTABLE=$S2/job.sh" >> "$S2/.env"
sqlite3 -bail "$S2/data/scheduler.db" \
    "INSERT INTO services (container_name, is_active) VALUES ('svc-manual', 1);" || exit 1

env -u DB_PATH -u LOG_DIR -u JOB_EXECUTABLE -u BATCH_GATE_SKIP_ENV -u _BATCH_GATE_SKIP_ENV_INTERNAL \
    "$S2/bin/scheduler.sh" --service svc-manual >"$S2/man.out" 2>"$S2/man.err" &
S2_PID=$!
track_pid "$S2_PID"

S2_STARTED=0
if wait_for_file "$S2/job_started" 150 && \
   wait_for_sql "$S2/data/scheduler.db" "SELECT status FROM jobs LIMIT 1;" "RUNNING" 100; then
    S2_STARTED=1
fi
assert_eq "S2: precondition --service job started and RUNNING" "1" "$S2_STARTED"

if [ "$S2_STARTED" -eq 1 ]; then
    printf 'BAD LINE\n' > "$S2/.env"
    sleep 0.5
    chmod 666 "$S2/.env"
    sleep 0.5
    touch "$S2/job_release"
fi
S2_RC=0
wait "$S2_PID" || S2_RC=$?
untrack_pid "$S2_PID"
assert_eq "S2: --service exited 0" "0" "$S2_RC"
S2_ROW=$(sqlite3 -batch "$S2/data/scheduler.db" \
    "SELECT status || '|' || (end_time IS NOT NULL) FROM jobs WHERE service_id=(SELECT id FROM services WHERE container_name='svc-manual') ORDER BY id DESC LIMIT 1;" 2>/dev/null || echo "")
assert_eq "S2: DB row shows status=COMPLETED and end_time IS NOT NULL" "COMPLETED|1" "$S2_ROW"

# ==============================================================================
# Scenario 3: Modes, --no-run + DB_PATH change, and db_query_real.sh wrapper
# ==============================================================================
echo "--- Scenario 3: run_db_query across modes, DB_PATH change, wrapper ---"
S3=$(fresh_copy s3) || exit 1
echo "JOB_EXECUTABLE=$PROJECT_ROOT/tests/fixtures/sleep-job.sh" >> "$S3/.env"
sqlite3 -bail "$S3/data/scheduler.db" \
    "INSERT INTO services (container_name, is_active) VALUES ('svc-primary', 1);" || exit 1
S3_DB2="$S3/data/second.db"
sqlite3 -bail "$S3_DB2" < "$S3/sql/init_db.sql" >/dev/null || exit 1
sqlite3 -bail "$S3_DB2" \
    "INSERT INTO services (container_name, is_active) VALUES ('only-in-db2', 1);" || exit 1

mv -- "$S3/bin/db_query.sh" "$S3/bin/db_query_real.sh" || exit 1
cat > "$S3/bin/db_query.sh" <<EOF
#!/bin/bash
one_line="\${1:-}"
one_line="\${one_line//\$'\n'/ }"
printf 'SKIP=%s|DB=%s|ARG1=%s\n' "\${BATCH_GATE_SKIP_ENV-<unset>}" "\${DB_PATH-<unset>}" "\$one_line" >> "$S3/spy.log"
"\${BASH_SOURCE[0]%/*}/db_query_real.sh" "\$@"
EOF
chmod 700 "$S3/bin/db_query.sh" || exit 1

check_mode_spy() {
    local mode="$1" rc=0 total ok
    : > "$S3/spy.log"
    env -u DB_PATH -u LOG_DIR -u BATCH_GATE_SKIP_ENV -u _BATCH_GATE_SKIP_ENV_INTERNAL \
        "$S3/bin/scheduler.sh" "$mode" >/dev/null 2>"$S3/mode.err" || rc=$?
    assert_eq "S3: $mode exit 0" "0" "$rc"
    total=$(wc -l < "$S3/spy.log")
    ok=$(grep -c '^SKIP=1|' "$S3/spy.log" || true)
    assert_eq "S3: $mode invoked db_query at least once" "1" "$([ "$total" -gt 0 ] && echo 1 || echo 0)"
    assert_eq "S3: $mode passed BATCH_GATE_SKIP_ENV=1 on every call" "$total" "$ok"
}
check_mode_spy --status
check_mode_spy --init
check_mode_spy --purge-all

: > "$S3/spy.log"
S3_NORUN_RC=0
S3_NORUN_OUT=$(
    env -u DB_PATH -u LOG_DIR -u BATCH_GATE_SKIP_ENV -u _BATCH_GATE_SKIP_ENV_INTERNAL \
        bash -c '
            source "$1/bin/scheduler.sh" --no-run || exit 1
            [ "${DB_QUERY-}" = "run_db_query" ] || echo "DB_QUERY_FN=no:${DB_QUERY-}"
            [ "${DB_QUERY-}" = "run_db_query" ] && echo "DB_QUERY_FN=yes"
            export DB_PATH="$2"
            res=$("$DB_QUERY" "SELECT container_name FROM services;") || exit 2
            echo "RES=$res"
            echo "CALLER_SKIP=${BATCH_GATE_SKIP_ENV-<unset>}"
            echo "EXPORTED_SKIP=$(declare -p BATCH_GATE_SKIP_ENV 2>/dev/null || echo unset)"
        ' _ "$S3" "$S3_DB2" 2>"$S3/norun.err"
) || S3_NORUN_RC=$?
assert_eq "S3: --no-run + DB_PATH change exit 0" "0" "$S3_NORUN_RC"
assert_eq "S3: DB_QUERY is run_db_query" "DB_QUERY_FN=yes" "$(grep '^DB_QUERY_FN=' <<< "$S3_NORUN_OUT" || echo 'missing')"
assert_eq "S3: query reads changed DB_PATH (only-in-db2)" "RES=only-in-db2" "$(grep '^RES=' <<< "$S3_NORUN_OUT" || echo 'missing')"
assert_eq "S3: BATCH_GATE_SKIP_ENV not leaked to caller" "CALLER_SKIP=<unset>" "$(grep '^CALLER_SKIP=' <<< "$S3_NORUN_OUT" || echo 'missing')"
assert_eq "S3: wrapper received SKIP=1 and changed DB_PATH" "1" \
    "$(grep -cF "SKIP=1|DB=$S3_DB2|ARG1=SELECT container_name FROM services;" "$S3/spy.log" || true)"

# Direct call to renamed db_query_real.sh with broken .env and $1 contract
printf 'BAD LINE\n' > "$S3/.env"
S3_REAL_RC=0
S3_REAL_OUT=$(
    env -u _BATCH_GATE_SKIP_ENV_INTERNAL DB_PATH="$S3_DB2" LOG_DIR="$S3/logs" \
        BATCH_GATE_SKIP_ENV=1 "$S3/bin/db_query_real.sh" "SELECT container_name FROM services;" 2>"$S3/real.err"
) || S3_REAL_RC=$?
assert_eq "S3: renamed db_query_real.sh honors BATCH_GATE_SKIP_ENV=1 exit 0" "0" "$S3_REAL_RC"
assert_eq "S3: renamed db_query_real.sh honors \$1 query contract" "only-in-db2" "$S3_REAL_OUT"

# ==============================================================================
# Scenario 4: External standalone db_query.sh marker behavior & value contract
# ==============================================================================
echo "--- Scenario 4: standalone db_query.sh marker value contract ---"
S4=$(fresh_copy s4) || exit 1

run_s4_query() {
    local out rc=0
    out=$(
        cd "$S4" &&
        env -u DB_PATH -u LOG_DIR -u BATCH_GATE_SKIP_ENV -u _BATCH_GATE_SKIP_ENV_INTERNAL \
            DB_PATH="$S4/data/scheduler.db" LOG_DIR="$S4/logs" \
            "$@" ./bin/db_query.sh 'SELECT 1;' 2>"$S4/q.err"
    ) || rc=$?
    echo "$rc|$out"
}

check_s4_broken_env() {
    local label="$1"
    assert_eq "S4 ($label): BATCH_GATE_SKIP_ENV=1 succeeds" "0|1" \
        "$(run_s4_query BATCH_GATE_SKIP_ENV=1)"
    assert_eq "S4 ($label): SHELLOPTS=allexport + BATCH_GATE_SKIP_ENV=1 succeeds" "0|1" \
        "$(run_s4_query SHELLOPTS=allexport BATCH_GATE_SKIP_ENV=1)"
    assert_eq "S4 ($label): internal=1 + BATCH_GATE_SKIP_ENV=1 succeeds" "0|1" \
        "$(run_s4_query _BATCH_GATE_SKIP_ENV_INTERNAL=1 BATCH_GATE_SKIP_ENV=1)"
    assert_eq "S4 ($label): internal=1 without marker fails" "1" \
        "$(cut -d'|' -f1 <<< "$(run_s4_query _BATCH_GATE_SKIP_ENV_INTERNAL=1)")"

    local v
    assert_eq "S4 ($label): marker unset fails" "1" \
        "$(cut -d'|' -f1 <<< "$(run_s4_query)")"
    for v in "" "0" "false" "yes" " 1 "; do
        assert_eq "S4 ($label): marker='$v' fails" "1" \
            "$(cut -d'|' -f1 <<< "$(run_s4_query "BATCH_GATE_SKIP_ENV=$v")")"
    done
}

# Syntax error in .env
printf 'BAD LINE\n' > "$S4/.env"
chmod 600 "$S4/.env"
check_s4_broken_env "syntax error"

# Permission error in .env
printf 'RESOURCE_THRESHOLD=50\n' > "$S4/.env"
chmod 666 "$S4/.env"
check_s4_broken_env "chmod 666"

# Valid .env: non-"1" values must still follow normal .env path and succeed
printf 'RESOURCE_THRESHOLD=50\n' > "$S4/.env"
chmod 600 "$S4/.env"
assert_eq "S4 (valid .env): marker unset succeeds" "0|1" "$(run_s4_query)"
for v in "" "0" "false" "yes" " 1 "; do
    assert_eq "S4 (valid .env): marker='$v' succeeds" "0|1" \
        "$(run_s4_query "BATCH_GATE_SKIP_ENV=$v")"
done

# ==============================================================================
# Scenario 5: Other entry points ignore markers; startup migration reads .env
# ==============================================================================
echo "--- Scenario 5: other entry points ignore markers & startup migration ---"
S5=$(fresh_copy s5) || exit 1
printf 'BAD LINE\n' > "$S5/.env"
chmod 600 "$S5/.env"

S5_SCHED=$(fresh_copy s5_sched) || exit 1
printf 'BAD LINE\n' > "$S5_SCHED/.env"
chmod 600 "$S5_SCHED/.env"
cat > "$S5_SCHED/bin/migrate_db.sh" <<EOF
#!/bin/bash
touch "$S5_SCHED/mig_called"
exit 0
EOF
chmod 755 "$S5_SCHED/bin/migrate_db.sh" || exit 1

for var_arg in "BATCH_GATE_SKIP_ENV=1" "_BATCH_GATE_SKIP_ENV_INTERNAL=1"; do
    for entry in "migrate_db.sh" "monitor.sh" "scheduler.sh"; do
        rc=0
        if [ "$entry" = "monitor.sh" ]; then
            env -u DB_PATH -u LOG_DIR -u BATCH_GATE_SKIP_ENV -u _BATCH_GATE_SKIP_ENV_INTERNAL \
                DB_PATH="$S5/data/scheduler.db" LOG_DIR="$S5/logs" "$var_arg" \
                timeout 15 bash "$S5/bin/monitor.sh" >/dev/null 2>"$S5/e.err" || rc=$?
            assert_eq "S5: $entry ignores $var_arg on broken .env" "1" "$rc"
            assert_eq "S5: $entry stderr mentions plain KEY=VALUE ($var_arg)" "1" \
                "$(grep -qF 'not a plain KEY=VALUE' "$S5/e.err" && echo 1 || echo 0)"
        elif [ "$entry" = "scheduler.sh" ]; then
            rm -f -- "$S5_SCHED/mig_called"
            env -u DB_PATH -u LOG_DIR -u BATCH_GATE_SKIP_ENV -u _BATCH_GATE_SKIP_ENV_INTERNAL \
                DB_PATH="$S5_SCHED/data/scheduler.db" LOG_DIR="$S5_SCHED/logs" "$var_arg" \
                timeout 15 "$S5_SCHED/bin/scheduler.sh" >/dev/null 2>"$S5_SCHED/e.err" || rc=$?
            assert_eq "S5: $entry ignores $var_arg on broken .env" "1" "$rc"
            assert_eq "S5: $entry stderr mentions plain KEY=VALUE ($var_arg)" "1" \
                "$(grep -qF 'not a plain KEY=VALUE' "$S5_SCHED/e.err" && echo 1 || echo 0)"
            assert_eq "S5: $entry rejected .env before migrate_db.sh ($var_arg)" "0" \
                "$([ -e "$S5_SCHED/mig_called" ] && echo 1 || echo 0)"
        else
            env -u DB_PATH -u LOG_DIR -u BATCH_GATE_SKIP_ENV -u _BATCH_GATE_SKIP_ENV_INTERNAL \
                DB_PATH="$S5/data/scheduler.db" LOG_DIR="$S5/logs" "$var_arg" \
                timeout 15 "$S5/bin/$entry" >/dev/null 2>"$S5/e.err" || rc=$?
            assert_eq "S5: $entry ignores $var_arg on broken .env" "1" "$rc"
            assert_eq "S5: $entry stderr mentions plain KEY=VALUE ($var_arg)" "1" \
                "$(grep -qF 'not a plain KEY=VALUE' "$S5/e.err" && echo 1 || echo 0)"
        fi
    done
done

# Startup migration verification
S5M=$(fresh_copy s5_mig) || exit 1
echo "JOB_EXECUTABLE=$PROJECT_ROOT/tests/fixtures/sleep-job.sh" >> "$S5M/.env"
mv -- "$S5M/bin/migrate_db.sh" "$S5M/bin/migrate_db.real.sh" || exit 1
cat > "$S5M/bin/migrate_db.sh" <<'EOF'
#!/bin/bash
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
printf 'BATCH_GATE_SKIP_ENV=%s\n' "${BATCH_GATE_SKIP_ENV-<unset>}" > "$PROJ_DIR/mig_env.log"
printf 'BAD LINE\n' > "$PROJ_DIR/.env"
"$SCRIPT_DIR/migrate_db.real.sh" "$@"
rc=$?
printf '%s\n' "$rc" > "$PROJ_DIR/mig_rc.log"
exit "$rc"
EOF
chmod 755 "$S5M/bin/migrate_db.sh" || exit 1

S5M_RC=0
env -u DB_PATH -u LOG_DIR -u JOB_EXECUTABLE -u BATCH_GATE_SKIP_ENV -u _BATCH_GATE_SKIP_ENV_INTERNAL \
    timeout 20 "$S5M/bin/scheduler.sh" >"$S5M/sched.out" 2>"$S5M/sched.err" || S5M_RC=$?
assert_eq "S5M: BATCH_GATE_SKIP_ENV unset when :1381 calls migrate_db.sh" "BATCH_GATE_SKIP_ENV=<unset>" \
    "$(cat "$S5M/mig_env.log" 2>/dev/null || echo 'MISSING')"
assert_eq "S5M: migrate_db.real.sh failed with exit 1 on broken .env" "1" \
    "$(cat "$S5M/mig_rc.log" 2>/dev/null || echo 'MISSING')"
assert_eq "S5M: scheduler startup aborted with exit 1" "1" "$S5M_RC"

# ==============================================================================
# Scenario 6: BATCH_GATE_SKIP_ENV / internal var not exported or inherited
# ==============================================================================
echo "--- Scenario 6: no export and no JOB_EXECUTABLE inheritance ---"

check_no_inherit() {
    local label="$1"
    shift
    local inst svc_env_auto svc_env_man internal_env rc=0 pid
    inst=$(fresh_copy "s6_$label") || exit 1
    cat > "$inst/job_env.sh" <<EOF
#!/bin/bash
svc="\$1"
env | grep -E '^(BATCH_GATE_SKIP_ENV|_BATCH_GATE_SKIP_ENV_INTERNAL)=' | sort > "$inst/env_\${svc}.log" || true
touch "$inst/ran_\${svc}"
exit 0
EOF
    chmod 700 "$inst/job_env.sh" || exit 1
    echo "JOB_EXECUTABLE=$inst/job_env.sh" >> "$inst/.env"
    sqlite3 -bail "$inst/data/scheduler.db" \
        "INSERT INTO services (container_name, is_active) VALUES ('svc-auto', 1), ('svc-manual', 1);" || exit 1

    # Check scheduler.sh internal scope via --no-run
    rc=0
    internal_env=$(
        env -u DB_PATH -u LOG_DIR -u JOB_EXECUTABLE -u BATCH_GATE_SKIP_ENV -u _BATCH_GATE_SKIP_ENV_INTERNAL \
            "$@" bash -c '
                source "$1/bin/scheduler.sh" --no-run >/dev/null 2>&1 || exit 1
                env | grep -E "^(BATCH_GATE_SKIP_ENV|_BATCH_GATE_SKIP_ENV_INTERNAL)=" | sort || true
            ' _ "$inst"
    ) || rc=$?
    assert_eq "S6 ($label): --no-run source exited 0" "0" "$rc"
    assert_eq "S6 ($label): neither var exported inside scheduler.sh" "" "$internal_env"

    # Manual --service execution
    rc=0
    env -u DB_PATH -u LOG_DIR -u JOB_EXECUTABLE -u BATCH_GATE_SKIP_ENV -u _BATCH_GATE_SKIP_ENV_INTERNAL \
        "$@" "$inst/bin/scheduler.sh" --service svc-manual >/dev/null 2>"$inst/man.err" || rc=$?
    assert_eq "S6 ($label): --service ran exit 0" "0" "$rc"
    assert_eq "S6 ($label): --service ran JOB_EXECUTABLE" "1" "$([ -e "$inst/ran_svc-manual" ] && echo 1 || echo 0)"
    svc_env_man=$(cat "$inst/env_svc-manual.log" 2>/dev/null || echo "MISSING")
    assert_eq "S6 ($label): --service JOB_EXECUTABLE sees neither var" "" "$svc_env_man"

    # Auto execution via main loop
    env -u DB_PATH -u LOG_DIR -u JOB_EXECUTABLE -u BATCH_GATE_SKIP_ENV -u _BATCH_GATE_SKIP_ENV_INTERNAL \
        "$@" "$inst/bin/scheduler.sh" >"$inst/sched.out" 2>"$inst/sched.err" &
    pid=$!
    track_pid "$pid"
    assert_eq "S6 ($label): auto JOB_EXECUTABLE ran" "1" "$(wait_for_file "$inst/ran_svc-auto" 200 && echo 1 || echo 0)"
    svc_env_auto=$(cat "$inst/env_svc-auto.log" 2>/dev/null || echo "MISSING")
    assert_eq "S6 ($label): auto JOB_EXECUTABLE sees neither var" "" "$svc_env_auto"
    stop_tracked_pid "$pid"
}

check_no_inherit "skip_only" BATCH_GATE_SKIP_ENV=1
check_no_inherit "both_vars" BATCH_GATE_SKIP_ENV=1 _BATCH_GATE_SKIP_ENV_INTERNAL=1

# ==============================================================================
# Scenario 7: Strict refusal when BATCH_GATE_SKIP_ENV=1
# ==============================================================================
echo "--- Scenario 7: strict refusal with BATCH_GATE_SKIP_ENV=1 ---"

TARGETS="$WORK_ROOT/targets"
mkdir -m 700 "$TARGETS" || exit 1

assert_strict_refuse() {
    local desc="$1" inst="$2"
    shift 2
    local before after rc=0 err_file="$WORK_ROOT/s7.err"
    before=$(state_snapshot "$inst" "$SHARED" "$TARGETS")
    : > "$err_file"
    (
        cd "$inst" || exit 99
        env -u DB_PATH -u LOG_DIR -u _BATCH_GATE_SKIP_ENV_INTERNAL \
            "$@" BATCH_GATE_SKIP_ENV=1 ./bin/db_query.sh 'SELECT 1;' >/dev/null 2>"$err_file"
    ) || rc=$?
    after=$(state_snapshot "$inst" "$SHARED" "$TARGETS")
    assert_eq "S7 $desc: exit 1" "1" "$rc"
    assert_eq "S7 $desc: stderr has [Error]" "1" "$(grep -qF '[Error]' "$err_file" && echo 1 || echo 0)"
    assert_eq "S7 $desc: no file created or changed" "" "$(diff <(printf '%s\n' "$before") <(printf '%s\n' "$after"))"
}

# (a) DB_PATH unset, empty, relative (valid default DB & LOG_DIR already exist)
S7A=$(fresh_copy s7a) || exit 1
assert_strict_refuse "(a) DB_PATH unset" "$S7A" LOG_DIR="$S7A/logs"
assert_strict_refuse "(a) DB_PATH empty" "$S7A" DB_PATH="" LOG_DIR="$S7A/logs"
assert_strict_refuse "(a) DB_PATH relative" "$S7A" DB_PATH="data/scheduler.db" LOG_DIR="$S7A/logs"

# (b) LOG_DIR unset, empty, relative (valid default DB & LOG_DIR already exist)
S7B=$(fresh_copy s7b) || exit 1
assert_strict_refuse "(b) LOG_DIR unset" "$S7B" DB_PATH="$S7B/data/scheduler.db"
assert_strict_refuse "(b) LOG_DIR empty" "$S7B" DB_PATH="$S7B/data/scheduler.db" LOG_DIR=""
assert_strict_refuse "(b) LOG_DIR relative" "$S7B" DB_PATH="$S7B/data/scheduler.db" LOG_DIR="logs"

# (c) Untrusted scripts, DB, sidecar files, and LOG_DIR
for script in db_query.sh scheduler.sh monitor.sh; do
    S7C=$(fresh_copy "s7c_scr_${script%.sh}") || exit 1
    chmod go+w "$S7C/bin/$script" || exit 1
    assert_strict_refuse "(c) bin/$script go+w" "$S7C" DB_PATH="$S7C/data/scheduler.db" LOG_DIR="$S7C/logs"
done

S7C=$(fresh_copy s7c_db_link) || exit 1
mv -- "$S7C/data/scheduler.db" "$TARGETS/s7c_db_target" || exit 1
ln -s -- "$TARGETS/s7c_db_target" "$S7C/data/scheduler.db" || exit 1
assert_strict_refuse "(c) DB_PATH symlink" "$S7C" DB_PATH="$S7C/data/scheduler.db" LOG_DIR="$S7C/logs"
rm -f -- "$TARGETS/s7c_db_target"

S7C=$(fresh_copy s7c_db_mode) || exit 1
chmod go+w "$S7C/data/scheduler.db" || exit 1
assert_strict_refuse "(c) DB_PATH go+w" "$S7C" DB_PATH="$S7C/data/scheduler.db" LOG_DIR="$S7C/logs"

for suffix in wal shm journal; do
    S7C=$(fresh_copy "s7c_db_${suffix}") || exit 1
    touch "$S7C/data/scheduler.db-${suffix}" || exit 1
    chmod go+w "$S7C/data/scheduler.db-${suffix}" || exit 1
    assert_strict_refuse "(c) DB_PATH-${suffix} go+w" "$S7C" DB_PATH="$S7C/data/scheduler.db" LOG_DIR="$S7C/logs"
done

S7C=$(fresh_copy s7c_log_link) || exit 1
mv -- "$S7C/logs" "$TARGETS/s7c_log_target" || exit 1
ln -s -- "$TARGETS/s7c_log_target" "$S7C/logs" || exit 1
assert_strict_refuse "(c) LOG_DIR symlink" "$S7C" DB_PATH="$S7C/data/scheduler.db" LOG_DIR="$S7C/logs"
rm -rf -- "$TARGETS/s7c_log_target"

S7C=$(fresh_copy s7c_log_mode) || exit 1
chmod go+w "$S7C/logs" || exit 1
assert_strict_refuse "(c) LOG_DIR go+w" "$S7C" DB_PATH="$S7C/data/scheduler.db" LOG_DIR="$S7C/logs"

S7C=$(fresh_copy s7c_log_shared) || exit 1
assert_strict_refuse "(c) LOG_DIR is shared sticky dir" "$S7C" DB_PATH="$S7C/data/scheduler.db" LOG_DIR="$SHARED"
assert_strict_refuse "(c) LOG_DIR missing under shared dir" "$S7C" DB_PATH="$S7C/data/scheduler.db" LOG_DIR="$SHARED/missing_logs"
mkdir -m 755 "$SHARED/open_logs" || exit 1
assert_strict_refuse "(c) LOG_DIR non-700 under shared dir" "$S7C" DB_PATH="$S7C/data/scheduler.db" LOG_DIR="$SHARED/open_logs"

print_test_summary
