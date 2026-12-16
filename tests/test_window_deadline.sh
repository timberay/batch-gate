#!/bin/bash
# Exercise the real scheduler at the window boundary with its default interval.

# shellcheck source=tests/test_helper.sh
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.sh"
pin_resource_readings
# shellcheck source=bin/monitor.sh
source "$PROJECT_ROOT/bin/monitor.sh"

export RESOURCE_THRESHOLD=100 MAX_CONCURRENT_JOBS=1 JOB_IDLE_TIMEOUT=0
export JOB_TIMEOUT_SEC=120 KILL_GRACE_SEC=1
export JOB_EXECUTABLE="$TMPDIR/deadline-job.sh"
cat > "$JOB_EXECUTABLE" <<'JOB' || exit 1
#!/bin/bash
printf '%s\n' "$$" > "$TMPDIR/workload-started" || exit 1
exec sleep 120
JOB
chmod +x "$JOB_EXECUTABLE" || exit 1

# POSIX TZ uses the sign of the displacement from local time to UTC.
# Shift the clock display only, so real sleep and SQLite see the same boundary.
align_clock() {
    local end_seconds="$1" lead="$2" now offset sign=+ local_at_start sqlite_at_start
    now=$(/bin/date +%s) || return 1
    boundary=$((now + lead))
    offset=$(((boundary % 86400 - end_seconds + 129600) % 86400 - 43200))
    if ((offset < 0)); then
        offset=$((-offset))
        sign=-
    fi
    TZ=$(printf 'RAO%s%02d:%02d:%02d' "$sign" "$((offset / 3600))" \
        "$((offset / 60 % 60))" "$((offset % 60))")
    export TZ
    local_at_start=$(/bin/date -d "@$now" '+%F %T') || return 1
    sqlite_at_start=$(sqlite3 :memory: "SELECT datetime($now,'unixepoch','localtime');") || return 1
    assert_eq '/bin/date와 SQLite의 초 단위 현지 시각 일치' "$local_at_start" "$sqlite_at_start"
    local_end=$(/bin/date -d "@$boundary" '+%F %T') || return 1
    assert_eq '종료 경계 현지 시각' "$END_TIME:00" "${local_end#* }"
    [ "$FAIL" -eq 0 ]
}

query() {
    sqlite3 -batch -bail -cmd '.timeout 500' "$DB_PATH" "$1"
}

process_is_live() {
    verify_pid_identity "$1" "$2" || return 1
    case "$(get_process_state "$1")" in
        EXITED|ZOMBIE) return 1 ;;
    esac
}

check_boundary() (
    local mode="$1" end_seconds="$2" lead="$3"
    local boundary local_end scheduler_pid run_state job_pid='' job_start=''
    local workload_pid='' workload_start='' early late result observed=missing waiting=missing signal_file
    export TMPDIR="$TMPDIR/$mode"
    export START_TIME="$4" END_TIME="$5"
    mkdir -p "$TMPDIR" || exit 1

    DB_PATH=$(setup_test_db) || exit 1
    export DB_PATH
    query "INSERT INTO services (container_name) VALUES ('deadline-svc');" || exit 1
    scheduler_log="$TMPDIR/$mode.log"
    trap '
        result=$?
        if [ -n "$scheduler_pid" ]; then
            kill -TERM "$scheduler_pid" 2>/dev/null
            wait "$scheduler_pid" 2>/dev/null
        fi
        if [ "$result" -ne 0 ]; then tail -60 "$scheduler_log"; fi
    ' EXIT

    align_clock "$end_seconds" "$lead" || exit 1
    export WINDOW_TEST_BOUNDARY="$boundary"
    env -u CHECK_INTERVAL timeout -k 3s 35s "$SCHEDULER" > "$scheduler_log" 2>&1 &
    scheduler_pid=$!

    case "$mode" in
        midnight) signal_file=measurement-start ;;
        insert) signal_file=insert-request ;;
    esac
    while (( $(/bin/date +%s) < boundary )); do
        run_state=$(query 'SELECT status FROM runs;') || exit 1
        if [ "$run_state" = RUNNING ]; then
            if [ "$mode" = drain ]; then
                result=$(query "SELECT pid,pid_starttime FROM jobs WHERE run_id IS NOT NULL AND status='RUNNING';") || exit 1
                IFS='|' read -r job_pid job_start <<< "$result"
                if [ -n "$job_start" ] && [ -s "$TMPDIR/workload-started" ]; then
                    read -r workload_pid < "$TMPDIR/workload-started"
                    workload_start=$(get_pid_starttime "$workload_pid")
                    if process_is_live "$job_pid" "$job_start" && process_is_live "$workload_pid" "$workload_start"; then
                        observed=running
                        if grep -Eq 'All services dispatched in run #[0-9]+; waiting for 1 in-flight job' "$scheduler_log"; then
                            waiting=observed
                            break
                        fi
                    fi
                fi
            elif [ -s "$TMPDIR/$signal_file" ]; then
                observed=running
                break
            fi
        fi
        sleep 0.1
    done
    assert_eq '종료 경계 전에 열린 주기와 작업 또는 측정 확인' running "$observed"

    # Read the close result while the scheduler is still live, before timeout
    # or a termination signal can cause a separate cleanup path.
    while (( $(/bin/date +%s) <= boundary + 7 )); do
        result=$(query "SELECT status, ended_at BETWEEN '$local_end' AND datetime('$local_end','+7 seconds')
            FROM runs WHERE triggered_by='auto';") || exit 1
        [ "$result" = 'RUNNING|' ] || [ -z "$result" ] || break
        sleep 0.1
    done
    assert_eq '자동 주기가 종료 경계부터 7초 이내 부분 완료' 'PARTIAL|1' "$result"
    if [ "$mode" = drain ]; then
        assert_eq '첫 짧은 점검 이후 작업이 실행 중인 상태로 긴 대기 진입' observed "$waiting"
        assert_eq '실행 기록이 창 종료로 정리됨' 'ORPHANED|Window closed|1' "$(query \
            'SELECT status,message,end_time IS NOT NULL FROM jobs;')"
        process_is_live "$job_pid" "$job_start"
        assert_eq '창 종료 후 자동 작업 관리 프로세스 종료' 1 "$?"
        process_is_live "$workload_pid" "$workload_start"
        assert_eq '창 종료 후 실제 작업 프로세스 종료' 1 "$?"
    else
        if [ "$mode" = midnight ]; then
            early=$(cat "$TMPDIR/measurement-start")
            late=$(cat "$TMPDIR/measurement-end")
        else
            early=$(cat "$TMPDIR/insert-request")
            late=$(cat "$TMPDIR/insert-forwarded")
            assert_eq '실제 삽입 트랜잭션이 실행 기록 없이 성공적으로 반환' '0|0' \
                "$(cat "$TMPDIR/insert-result")"
        fi
        result=missing
        if [[ "$early" =~ ^[0-9]+$ && "$late" =~ ^[0-9]+$ ]] &&
            ((early < boundary && late >= boundary)); then
            result=crossed
        fi
        if [ "$mode" = midnight ]; then
            assert_eq '자정 경계 전 측정 시작과 경계 이후 반환 확인' crossed "$result"
        else
            assert_eq '경계 전 삽입 요청과 경계 이후 실제 질의 실행 확인' crossed "$result"
        fi
        assert_eq '실행 기록 없음' 0 "$(query 'SELECT COUNT(*) FROM jobs;')"
        result=absent
        [ ! -e "$TMPDIR/workload-started" ] || result=present
        assert_eq '실행 시작 표식 없음' absent "$result"
    fi
    print_test_summary
)

result=0
check_boundary drain 43200 18 11:00 12:00 || result=1

# Delay the actual automatic INSERT without changing its SQL or result.
mv -- "$DB_QUERY" "$PROJECT_ROOT/bin/db_query_real.sh" || exit 1
cat > "$DB_QUERY" <<'QUERY' || exit 1
#!/bin/bash
real_query="${BASH_SOURCE[0]%/*}/db_query_real.sh"
if [[ "$1" == *'INSERT INTO jobs (service_id, run_id,'* ]]; then
    /bin/date +%s > "$TMPDIR/insert-request" || exit 1
    while (( $(/bin/date +%s) < WINDOW_TEST_BOUNDARY )); do
        sleep 0.1
    done
    /bin/date +%s > "$TMPDIR/insert-forwarded" || exit 1
    output=$("$real_query" "$@")
    rc=$?
    printf '%s|%s\n' "$rc" "$output" > "$TMPDIR/insert-result"
    printf '%s\n' "$output"
    exit "$rc"
fi
exec "$real_query" "$@"
QUERY
chmod +x "$DB_QUERY" || exit 1
check_boundary insert 43200 9 11:00 12:00 || result=1
mv -- "$PROJECT_ROOT/bin/db_query_real.sh" "$DB_QUERY" || exit 1

# Hold the first resource reading across midnight while all readings stay idle.
cat >> "$PROJECT_ROOT/bin/monitor.sh" <<'MONITOR' || exit 1
get_cpu_and_iowait() {
    /bin/date +%s > "$TMPDIR/measurement-start"
    sleep 12
    /bin/date +%s > "$TMPDIR/measurement-end"
    echo '0 0'
}
MONITOR
check_boundary midnight 0 9 23:00 00:00 || result=1
exit "$result"
