#!/bin/bash
# Verify that both dispatch paths require and use the configured executable.

# The shared helper is checked separately from this test.
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/test_helper.sh" || exit 1

TEST_DB=$(setup_test_db) || exit 1
export DB_PATH="$TEST_DB"
unset JOB_EXECUTABLE
export JOB_CALLS="$TMPDIR/calls"
touch "$JOB_CALLS" || exit 1
cd "$TMPDIR" || exit 1

"$DB_QUERY" "INSERT INTO services (container_name) VALUES ('manual-ok'), ('manual-fail'), ('manual-timeout');" || exit 1

job_dir="$PROJECT_ROOT/operator commands"
job="$job_dir/run index"
mkdir -p "$job_dir" || exit 1
cat > "$job" <<'JOB'
#!/bin/bash
printf '%s|%s\n' "$#" "$1" >> "$JOB_CALLS"
case "$1" in
    manual-fail) exit 7 ;;
    manual-timeout) exec sleep 30 ;;
esac
JOB

expect_refusal() {
    local description="$1" code

    timeout 15 "$SCHEDULER" --service manual-ok > "$TMPDIR/manual.log" 2>&1
    code=$?
    if [ "$code" -eq 0 ] || [ "$code" -ge 124 ] || ! grep -qF JOB_EXECUTABLE "$TMPDIR/manual.log"; then
        assert_eq "수동 실행 즉시 거부 ($description, 종료 코드 $code)" 1 0
        cat "$TMPDIR/manual.log"
    else
        assert_eq "수동 실행 거부 ($description)" 1 1
    fi

    timeout 15 "$SCHEDULER" > "$TMPDIR/auto.log" 2>&1
    code=$?
    if [ "$code" -eq 0 ] || [ "$code" -ge 124 ] || ! grep -qF JOB_EXECUTABLE "$TMPDIR/auto.log"; then
        assert_eq "자동 실행 즉시 거부 ($description, 종료 코드 $code)" 1 0
        cat "$TMPDIR/auto.log"
    else
        assert_eq "자동 실행 거부 ($description)" 1 1
    fi

    assert_eq "작업 기록 없음 ($description)" 0 "$("$DB_QUERY" "SELECT COUNT(*) FROM jobs;")"
    assert_eq "실행 파일 호출 없음 ($description)" '' "$(cat "$JOB_CALLS")"
}

expect_refusal '설정 없음'
printf "JOB_EXECUTABLE='operator commands/absent'\n" > "$PROJECT_ROOT/.env"
expect_refusal '파일 없음'
printf "JOB_EXECUTABLE='operator commands/run index'\n" > "$PROJECT_ROOT/.env"
chmod 0600 "$job" || exit 1
expect_refusal '실행 권한 없음'
"$SCHEDULER" --status > "$TMPDIR/status.log" 2>&1
assert_eq '실행 불가 설정에서도 상태 조회 가능' 0 "$?"

chmod 0700 "$job" || exit 1
"$SCHEDULER" --service manual-ok > "$TMPDIR/manual-ok.log" 2>&1
assert_eq '수동 작업 성공' 0 "$?"
"$SCHEDULER" --service manual-fail > "$TMPDIR/manual-fail.log" 2>&1
assert_eq '수동 작업 실패 코드 전달' 7 "$?"
JOB_TIMEOUT_SEC=1 "$SCHEDULER" --service manual-timeout > "$TMPDIR/manual-timeout.log" 2>&1
assert_eq '수동 작업 시간 제한 유지' 124 "$?"
assert_eq '수동 실행 결과 기록' 'COMPLETED|FAILED|TIMEOUT' \
    "$("$DB_QUERY" "SELECT group_concat(status, '|') FROM (SELECT status FROM jobs ORDER BY id);")"

# Install a fresh copy of the scheduler without touching local settings or the job.
cp -p "$SCHEDULER" "$TMPDIR/scheduler.sh" &&
    mv -- "$TMPDIR/scheduler.sh" "$SCHEDULER" || exit 1
"$DB_QUERY" "UPDATE services SET is_active=0; INSERT INTO services (container_name) VALUES ('auto-ok');" || exit 1
pin_resource_readings
export START_TIME END_TIME
START_TIME=$(date -d '1 hour ago' +%H:%M)
END_TIME=$(date -d '1 hour' +%H:%M)
CHECK_INTERVAL=1 KILL_GRACE_SEC=0 "$SCHEDULER" > "$TMPDIR/auto.log" 2>&1 &
scheduler_pid=$!
latest_auto_status() {
    "$DB_QUERY" "SELECT j.status FROM jobs j JOIN services s ON s.id=j.service_id WHERE s.container_name='$1' ORDER BY j.id DESC LIMIT 1;"
}
auto_completed() {
    [ "$(latest_auto_status "$1")" = COMPLETED ]
}
wait_for() {
    local deadline=$((SECONDS + 25))
    until "$@"; do
        kill -0 "$scheduler_pid" 2>/dev/null || return 1
        [ "$SECONDS" -lt "$deadline" ] || return 1
        sleep 0.25
    done
}

wait_for auto_completed auto-ok
assert_eq '본체 교체 후 자동 작업 성공' COMPLETED "$(latest_auto_status auto-ok)"

# A scheduler already running must wait until the configured job is usable again.
chmod 0600 "$job" || exit 1
"$DB_QUERY" "INSERT INTO services (container_name) VALUES ('auto-restored');" || exit 1
wait_for grep -qF JOB_EXECUTABLE "$TMPDIR/auto.log"
assert_eq '실행 중 권한 제거 안내' 0 "$?"
assert_eq '실행 불가 상태에서 새 작업 행 없음' 0 \
    "$("$DB_QUERY" "SELECT COUNT(*) FROM jobs j JOIN services s ON s.id=j.service_id WHERE s.container_name='auto-restored';")"
chmod 0700 "$job" || exit 1
wait_for auto_completed auto-restored
assert_eq '권한 복원 후 스케줄러 재시작 없이 작업 완료' COMPLETED "$(latest_auto_status auto-restored)"
kill -TERM "$scheduler_pid" 2>/dev/null
wait "$scheduler_pid" 2>/dev/null
assert_eq '공백 경로의 실행 파일에 각 서비스 이름을 인수 하나로 전달' \
    $'1|manual-ok\n1|manual-fail\n1|manual-timeout\n1|auto-ok\n1|auto-restored' "$(cat "$JOB_CALLS")"
[ "$FAIL" -eq 0 ] || tail -n 25 "$TMPDIR/auto.log"

print_test_summary
