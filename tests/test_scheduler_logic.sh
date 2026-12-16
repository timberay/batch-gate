#!/bin/bash

# tests/test_scheduler_logic.sh
# Scheduler Logic Unit Test (Time & Queue)

PROJECT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_ROOT/tests/test_helper.sh"
source "$PROJECT_ROOT/bin/scheduler.sh" --no-run

echo "[Test] Scheduler Logic Test Started..."

# 1. Time range check test
# Mocking current time for testing: 19:00 (Should be in range 18:00~06:00)
IS_IN_RANGE=$(check_time_range "18:00" "06:00" "19:00")
if [ "$IS_IN_RANGE" == "true" ]; then
    echo "[Pass] 19:00 is correctly identified within 18:00~06:00."
else
    echo "[Fail] 19:00 should be in range."
    exit 1
fi

# Mocking 12:00 (Should be out of range)
IS_IN_RANGE=$(check_time_range "18:00" "06:00" "12:00")
if [ "$IS_IN_RANGE" == "false" ]; then
    echo "[Pass] 12:00 is correctly identified outside 18:00~06:00."
else
    echo "[Fail] 12:00 should NOT be in range."
    exit 1
fi

# Mocking 01:00 (Cross day range)
IS_IN_RANGE=$(check_time_range "22:00" "04:00" "01:00")
if [ "$IS_IN_RANGE" == "true" ]; then
    echo "[Pass] 01:00 is correctly identified within 22:00~04:00."
else
    echo "[Fail] 01:00 should be in range."
    exit 1
fi

(
    export TZ=America/New_York
    clock_format='+%s %F %H:%M %S %::z'
    spring_start='2026-03-08 01:00:00'

    clock=$(/bin/date -d '2026-03-08 01:59:50 EST' "$clock_format") || exit 1
    wait_seconds=$(window_wait_limit 01:00 02:30 "$spring_start" 300 "$clock") || exit 1
    if [[ "$wait_seconds" =~ ^[0-9]+$ ]] && (( wait_seconds >= 1 && wait_seconds <= 10 )); then
        echo "[Pass] 봄 전환 전 대기 ${wait_seconds}초 (범위 1~10초)"
    else
        echo "[Fail] 봄 전환 전 예상 대기 1~10초, 실제 ${wait_seconds}초"
        exit 1
    fi

    clock=$(/bin/date -d '2026-03-08 03:00:00 EDT' "$clock_format") || exit 1
    wait_seconds=$(window_wait_limit 01:00 02:30 "$spring_start" 300 "$clock") || exit 1
    assert_eq '봄 전환 후 대기 초' 0 "$wait_seconds"

    clock=$(/bin/date -d '2026-11-01 01:29:55 EST' "$clock_format") || exit 1
    wait_seconds=$(window_wait_limit 01:00 01:30 '2026-11-01 01:00:00' 300 "$clock") || exit 1
    assert_eq '가을에 반복되는 두 번째 01:29:55의 대기 초' 5 "$wait_seconds"
    [ "$FAIL" -eq 0 ]
) || exit 1

echo "[Success] Scheduler logic tests passed!"
exit 0
