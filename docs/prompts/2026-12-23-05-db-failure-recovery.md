# 05 DB 기록 실패 메모리 보류 및 복구

- 작업표: [05번](../tasks/2026-12-22-reliability-diagnostics-task.md)
- 설계: [신뢰성·진단성 개선 설계](../designs/2026-12-22-reliability-diagnostics-design.md)의 「검토한 선택지와 고른 이유」 3번, 「정해진 동작」 05번, 「제약」, 「구현자에게 맡긴 것」
- 작업 폴더: `~/workspace/worktree/batch-gate/reliability-diagnostics`
- 브랜치: `fix/reliability-diagnostics`
- 기준 커밋: `780dd49`
- 선행 작업: 04번

## 변경 목록

아래 변수·함수 이름, 갱신 조건, 처리 순서, 시험 방식과 시험 파일 이름은 상위 에이전트와 `reasoner`가 정했다.  
줄 번호는 기준 커밋 `780dd49` 기준이다.

DB는 데이터베이스, PID는 프로세스 식별자, `JID`는 작업 식별자(`job_id`)다.  
"보류"는 DB에 아직 기록하지 못해 메모리에 남겨 둔 작업 결과를 뜻한다.

### 1. 최상위 상태와 도우미 함수 (`bin/scheduler.sh`)

`--no-run` 검사(`bin/scheduler.sh:859`)보다 위쪽 최상위에 정의한다.  
단위 시험과, `awk`로 추출한 `reap_bg_processes`가 모두 호출할 수 있어야 한다.

- `STOP_REQUESTED=0`
- `declare -A BG_PENDING_UPDATES=()`
  - 단일 메모리 보류 연관 배열이다. 별도 다중 보류 배열을 두지 않는다.
  - 키는 `job_id`, 값은 `expected_status|status|end_time|ps_mode|message`다.
  - `ps_mode`가 `E`이면 종료 시 `process_state='EXITED'`를 설정한다(회수·정리용).
  - `ps_mode`가 `-`이면 기존 `process_state`를 유지한다(오래된 작업 자동 만료용).
- `wait_for_pid "$PID"`
  - Bash 5.1 이상을 요구한다(`wait -p`는 5.1 이상에서 지원, 호스트는 Bash 5.3.9). 버전 검사는 아래 「Bash 버전 검사」를 따른다.
  - Bash 5.1 이상 공식 형태인 `wait -n -p DONE "$PID" 2>/dev/null`을 사용한다.
  - `wait -p`는 할당 전에 변수를 해제하므로, `set -u`(미정의 변수 참조를 오류로 처리) 호환을 위해 `${DONE:-}`로 비어 있음 여부를 검사한다.
  - `wait -n -p DONE "$PID" 2>/dev/null` 실행 뒤 다음과 같이 판정한다.
    - `[ -z "${DONE:-}" ] && [ "$RC" -gt 128 ]`이면 트랩 신호에 의한 중단으로 판정해 대기를 재개한다.
    - `[ -z "${DONE:-}" ] && [ "$RC" -eq 127 ]`이면 Bash 5.1·5.2에서 `wait -n`이 이미 종료 통지가 끝난 자식에 대해 `127`을 돌려주는 문제를 피하기 위해 일반 `wait "$PID" 2>/dev/null`로 폴백(대체)해 저장된 실제 종료 코드(비자식이면 `127`)를 차단 없이 반환한다. 자식이 실제 종료 코드 `127`로 끝난 경우에는 `DONE`이 설정되므로 폴백 없이 `127`을 그대로 반환한다.
    - 그 외에는 `$RC`를 그대로 돌려준다(실제 종료 코드 `0`·`1`·`124`·`127`·`130`·`143`).
  - 호스트 Bash 5.3.9 및 `ubuntu:24.04` Bash 5.2.21에서 실측 검증된 패턴이다.
- Bash 버전 검사
  - `require_bash_wait_p_version [MAJOR] [MINOR]` 함수를 `--no-run` 검사(`bin/scheduler.sh:859`) 위 최상위에 명시적으로 정의한다.
  - 인자를 생략하면 `BASH_VERSINFO[0]`·`BASH_VERSINFO[1]`을 기본값으로 사용한다.
  - `(( MAJOR > 5 || (MAJOR == 5 && MINOR >= 1) ))`이면 `0`, 미만이면 `1`을 반환한다.
  - 주 실행 블록 기동 시(`bin/scheduler.sh` 주 루프 진입 전) 이 함수를 호출하고, 실패하면 명확한 오류 로그 뒤 `exit 1`로 기동을 거부한다. `wait -p`를 지원하지 않는 환경에서 옵션 오류의 종료 코드 `2`가 `FAILED Exit code 2`로 잘못 기록되는 사고를 막기 위해서다.
  - `README.md`의 요구 사항 절(`README.md:73` 부근)에도 Bash 5.1 이상 요건을 함께 적는다.
- `record_pending_job_update "$JID" "$EXPECTED_STATUS" "$STATUS" "$END_TS" "$PS_MODE" ["$MSG"]`
  - `BG_PENDING_UPDATES["$JID"]="${EXPECTED_STATUS}|${STATUS}|${END_TS}|${PS_MODE}|${MSG}"`로 등록한다.
- `write_pending_job_update "$JID"`: 보류 항목 1건을 DB에 기록한다.
  - 조건: `WHERE id=$JID AND status='$EXP_ST' AND NOT $MANUAL_RUNNING_JOB AND NOT $MANUAL_UNKNOWN_JOB; SELECT changes();`
  - `end_time='$END_TS'`, `duration=CAST(strftime('%s', '$END_TS') - strftime('%s', start_time) AS INTEGER)`로 기록한다. `END_TS`는 사건 시점의 `date '+%F %H:%M:%S'` 값으로 고정한다.
    - `julianday` 차이를 쓰지 않는 것은 초 단위 시각에서 `julianday` 부동소수점 절삭으로 1초 작업이 0초로 기록되는 오차를 막기 위해서다.
  - `status`는 보류한 목표 상태, `process_state`는 `ps_mode`를 따른다. `message`는 현재 코드(`bin/scheduler.sh:546-547`)처럼 값이 있을 때만 갱신한다.
  - `bin/db_query.sh`는 `sqlite3`에 `-bail`(오류 즉시 중단)을 쓰지 않으므로 반드시 `"$DB_QUERY"`의 종료 코드를 먼저 확인한다.
  - 종료 코드가 0이 아니거나 출력이 예상 밖이면 DB 오류로 보고 보류를 유지하며 `1`을 반환한다.
  - 종료 코드 `0`이고 `changes() == 1`이면 `unset "BG_PENDING_UPDATES[$JID]"` 뒤 `0`을 반환한다.
  - 종료 코드 `0`이고 `changes() == 0`이면 `SELECT status || '|' || ifnull(process_state, '') FROM jobs WHERE id=$JID;`로 현재 행을 다시 조회한다.
    - 재조회가 실패하면 보류를 유지하고 `1`을 반환한다.
    - 행이 이미 목표 상태(`$NEW_ST`)이고 수동 작업(`MANUAL_RUNNING`/`MANUAL_UNKNOWN`)이 아니면 경고 없이 `unset` 뒤 `0`을 반환한다.
    - 충돌 상태(다른 상태·수동 작업·행 삭제)면 `[Warning]` 로그를 남기고 `unset` 뒤 `0`을 반환한다.
- `flush_pending_job_updates`
  - `"${!BG_PENDING_UPDATES[@]}"`의 모든 보류 항목에 `write_pending_job_update`를 시도한다. 실행 중에는 재시도 횟수로 포기하지 않는다.
  - 실패가 1건이라도 있으면 `1`, 모두 해소되면 `0`을 반환한다.
- `untrack_job_by_id "$JID"`: `JID`가 일치하는 추적을 서비스명 키와 무관하게 모두 해제하는 최상위 도우미다.
  - `for K in "${!BG_JOB_IDS[@]}"; do [ "${BG_JOB_IDS[$K]}" = "$JID" ] && untrack_job "$K"; done`
- `finish_tracked_job "$CNAME" "$JID" "$STATUS" ["$MSG"]` (현재 `bin/scheduler.sh:541-549`)
  - 유효하지 않은 `JID`는 04번 계약대로 `[Error]` 로그 → `untrack_job "$CNAME"` → `return 0`.
  - 유효한 `JID`는 다음 순서로 고정한다.
    1. 사건 시각 `END_TS=$(date '+%F %H:%M:%S')` 확보
    2. `record_pending_job_update "$JID" RUNNING "$STATUS" "$END_TS" E "$MSG"`
    3. `untrack_job "$CNAME"`
    4. `write_pending_job_update "$JID"`
- `drain_bg_jobs` (현재 `bin/scheduler.sh:551-586`)
  - 기존 인자 검증(`ORPHANED|FAILED|TIMEOUT`만 허용, 작은따옴표 거부)을 유지한다.
  - 처리를 다음 2단계로 분리한다.
  - 1단계(DB 조회·기록 없음, 생존 작업 일괄 종료): `"${!BG_PIDS[@]}"`의 모든 생존 작업에 대해 다음 순서로 처리한다.
    1. `job_log_note "$CNAME" "$JID"`(DB 조회 없음, `bin/scheduler.sh:682-686`)를 써서 `Draining $CNAME (PID=$PID): $MSG$(job_log_note "$CNAME" "$JID")` 로그를 먼저 남긴다.
    2. `kill_process_tree "$PID"`를 실행한 직후 `get_process_state "$PID"`로 상태를 확인한다.
       - `DISK_WAIT`(중단 불가 입출력 대기, `SIGKILL`로도 즉시 종료되지 않음)이면 `wait_for_pid "$PID"`를 건너뛴다. 나머지 생존 작업 정리와 2단계 일괄 재기록이 무기한 멈추지 않게 하기 위해서다.
       - 그 외 상태에서는 `wait_for_pid "$PID"`를 호출해 종료된 자식을 회수한다.
    3. 유효한 `JID`면 사건 시각 `END_TS=$(date '+%F %H:%M:%S')` 확보 → `record_pending_job_update "$JID" RUNNING "$STATUS" "$END_TS" E "$MSG"` → `untrack_job "$CNAME"`을 수행한다.
    4. 유효하지 않은 `JID`면 `finish_tracked_job`과 같은 `[Error]` 로그 → `untrack_job "$CNAME"`을 수행한다.
  - 1단계에서는 `tracked_job_log_note`나 `write_pending_job_update`처럼 DB에 접근하는 호출을 하지 않는다.
  - 2단계(일괄 1회 재기록): 모든 생존 작업의 종료·보류 등록·추적 해제를 마친 뒤 `flush_pending_job_updates || true`를 한 번 호출한다. 이로써 방금 정리한 생존 작업과 기존 `BG_PENDING_UPDATES` 항목을 `kill_process_tree` 없이, 중복 재시도 없이 각 1회씩 DB에 기록한다.
  - 별도 종료 재기록 시간 한도는 설계 범위 밖이므로 두지 않는다.
  - 정상 인자 반환값 `0`을 유지한다(`tests/test_window_end_drain.sh`, `tests/test_job_id_tracking.sh` 호환).

### 2. `SELECT_JOBS` (`bin/scheduler.sh:391-396`)와 두 사용처

- `SELECT j.id, j.status, CASE WHEN ...`로 `j.status` 열을 `CASE` 앞에 추가한다. `valid_job` 실패 분기에서도 원래 상태(`RUNNING`·`ORPHANED`)를 확보하기 위해서다.
- 재시작 복구(`bin/scheduler.sh:1424`)는 `while IFS='|' read -r JID _ JPID JSTART JCNAME; do`로 바꾼다.
- 오래된 작업 자동 만료(`bin/scheduler.sh:1501`)는 `while IFS='|' read -r JID JSTATUS JPID JSTART JCNAME; do`로 바꾼다.

### 3. `run_recover_stale` (`bin/scheduler.sh:506-520`)와 기동 호출부

- `SELECT id FROM runs WHERE status='RUNNING';` 조회가 실패하면 오류 로그 뒤 즉시 `1`을 반환한다.
- 개별 `run_close "$RID" ABORTED`가 하나라도 실패하면 실패를 누적해 마지막에 `1`을 반환한다. 모두 성공하거나 대상이 없으면 `0`이다.
- 기동 시 호출부(`bin/scheduler.sh:1457-1463`)는 다음과 같이 둔다.
  - `STALE_RECOVERY_PENDING=0; run_recover_stale || STALE_RECOVERY_PENDING=1`
  - `CURRENT_RUN_ID=""`, `PENDING_CLOSE_RUN_ID=""`, `PENDING_CLOSE_STATUS=""`
- 재시도 표시는 단일 플래그(`STALE_RECOVERY_PENDING`)만 둔다. 별도 다중 보류 배열은 두지 않는다.

### 4. 종료 신호와 대기 (`bin/scheduler.sh:1263-1281`, `:1377-1401`)

트랩은 종료 플래그만 설정한다(`bin/scheduler.sh:1281` 교체).

```bash
request_stop() { STOP_REQUESTED=1; }
trap request_stop SIGTERM SIGINT
check_stop_requested() { [ "${STOP_REQUESTED:-0}" -eq 1 ] && cleanup_and_exit; }
```

- `check_stop_requested`는 안전한 지점에서만 호출한다.
  - 주 루프 첫머리
  - `reap_bg_processes` 직후 2곳(호출부 `bin/scheduler.sh:1485`, `:1745`)
  - `wait_for_next_check` 대기 전후
  - 자원 측정 직후·서비스 잠금 획득(`acquire_service_lock`, `bin/scheduler.sh:1747`) 직전
    - 자원 측정(`bin/scheduler.sh:1701-1709`) 중 `SIGTERM`/`SIGINT`가 도착했을 때 새 작업 `INSERT`와 포크를 건너뛰고 즉시 종료 경로로 들어가기 위해서다.
- 작업 기동(포크)부터 `BG_JOB_IDS`·`BG_PIDS` 등록까지(`bin/scheduler.sh:1795-1804`)는 종료 지점을 두지 않는다.
- `wait_for_next_check`
  - 포그라운드 장기 `sleep`을 없애고 `STEP` 내부를 1초 단위(`sleep 1`)로 나눈다.
  - 매 초 전후에 `STOP_REQUESTED=1`이면 즉시 `return 0`한다. 명시적 간격 `30`과 `$INTERVAL`(기본 300초) 대기도 같다.
  - `SHORT_INTERVAL=10`, `window_wait_limit`, `JOB_STARTED=true`, `EXITED|ZOMBIE` 조기 반환 계약은 그대로 유지한다.
- `cleanup_and_exit`는 다음 순서를 따른다.
  1. `drain_bg_jobs ORPHANED "Scheduler shutdown"`: 생존 작업을 정리하고 보류 작업을 마지막으로 다시 기록한다. 보류 항목에는 `kill_process_tree`를 쓰지 않는다.
  2. `[ "${#BG_PENDING_UPDATES[@]}" -gt 0 ]`이면 `run_close`를 호출하지 않고 `[Error]` 로그 뒤 `exit 1`.
  3. `[ "${STALE_RECOVERY_PENDING:-0}" -eq 1 ]`이면 `run_recover_stale`을 한 번 더 시도하고, 실패하면 `[Error]` 로그 뒤 `exit 1`.
  4. `[ -n "${PENDING_CLOSE_RUN_ID:-}" ]`이면 최초 결정한 `$PENDING_CLOSE_STATUS`(`COMPLETED` 또는 `PARTIAL`)로 `run_close`를 호출한다. 실패하면 `[Error]` 로그 뒤 `exit 1`.
  5. 아니면 `OPEN_RUN=$(run_current_id)`로 조회한다. 조회가 실패하면 `[Error]` 로그 뒤 `exit 1`. `[ -n "$OPEN_RUN" ]`이면 `run_close "$OPEN_RUN" ABORTED`를 호출하고, 실패하면 `[Error]` 로그 뒤 `exit 1`.
  6. 정상 종료는 `exit 0`을 유지한다.

### 5. `reap_bg_processes` (`bin/scheduler.sh:1283-1375`)

- `EXITED`·`ZOMBIE`·`STOPPED`·유휴 타임아웃의 모든 `wait "$PID" 2>/dev/null`(`:1301`, `:1313`, `:1328`, `:1360`)을 `wait_for_pid "$PID"`로 바꾼다.
- 상태 변경 선행 갱신(`bin/scheduler.sh:1291-1296`)은 비종료 상태(`RUNNING`·`SLEEPING`·`DISK_WAIT` 등)에만 `update_tracked_job`을 호출한다.
  - 종료 분기(`EXITED`·`ZOMBIE`·`STOPPED`)에서는 `process_state` 선행 DB 갱신을 생략한다. `BG_PREV_STATE["$CNAME"]="$STATE"` 갱신은 유지한다.
  - 종료 분기 자체가 곧바로 `finish_tracked_job`으로 `process_state='EXITED'`를 기록하므로, 불필요한 선행 DB 잠금 대기로 `wait_for_pid`와 `END_TS` 확보가 지연되는 것을 막기 위해서다.
- 함수 위치와 4칸 들여쓰기 경계를 유지한다(`tests/test_job_id_tracking.sh`의 `awk` 추출 호환).
- `finish_tracked_job` 호출로 다음 순서를 보장한다: `wait_for_pid` → 결과·시각 확보 → 보류 등록 → 추적 해제 → DB 기록 → 성공 시 보류 해제.

### 6. 오래된 작업 자동 만료 (`bin/scheduler.sh:1487-1531`)

- `valid_id "$JID"` 확인 직후 `[[ -n "${BG_PENDING_UPDATES[$JID]+x}" ]]`이면 보류 중인 작업이므로 `continue`로 제외한다.
- 아래 세 분기 모두 다음과 같이 처리한다.
  - `JSTATUS`(`RUNNING` 또는 `ORPHANED`)를 `expected_status`로 하여 사건 시각 `END_TS=$(date '+%F %H:%M:%S')`와 함께 `record_pending_job_update "$JID" "$JSTATUS" TIMEOUT "$END_TS" - "Stale auto-expired"`를 먼저 등록한다.
  - 분기 1·2·3 모두 보류 등록 뒤 `untrack_job_by_id "$JID"`를 호출해 추적을 해제한다. 실행 중 서비스명이 바뀌어도 기존 키의 추적이 남지 않게 하기 위해서다.
  - 그 뒤 `write_pending_job_update "$JID"`를 호출한다.
- 분기 1: 유효한 `JID`가 있으나 `valid_job` 검증 실패로 프로세스 종료를 건너뛴 뒤(`:1506-1510`)
  - 유효한 `JID`가 `BG_JOB_IDS`에 추적 중일 수도 있으므로, 보류 등록 뒤 `untrack_job_by_id "$JID"`로 일치하는 추적을 해제해 생존 추적과 보류에 동시에 남지 않게 한다.
- 분기 2: 신원 검사 실패 또는 `pid_starttime` 부재(`JPID`가 비어 있는 경우 포함)로 프로세스 종료를 건너뛴 뒤(`:1516-1526`)
- 분기 3: `kill_process_tree`로 프로세스를 종료한 뒤(`:1516-1526`)

### 7. 주 루프의 복구와 주기 종료 유예 (`bin/scheduler.sh:1464-1826`)

반복 안의 처리 순서는 다음과 같다.

1. `check_stop_requested`
2. 로그·보존 정리와 `heartbeat`(생존 신호)
3. `flush_pending_job_updates`
4. `reap_bg_processes`
5. `check_stop_requested`
6. 오래된 작업 자동 만료
7. 설정 적재(`RETRY_WAIT=$(( INTERVAL < 30 ? INTERVAL : 30 ))` 계산 포함)
8. `STALE_RECOVERY_PENDING=1`이고 `[ "${#BG_PENDING_UPDATES[@]}" -eq 0 ]`인 경우에만 `run_recover_stale` 재시도(성공하면 `STALE_RECOVERY_PENDING=0`)
   - 작업표·설계의 “반복 첫머리에서 `run_recover_stale` 전체를 다시 호출”과 “보류 항목이 남아 있는 동안 `run_close` 유예” 요구를 함께 충족하도록, 반복 상단의 정리 구간인 `flush_pending_job_updates`·`reap_bg_processes`·자동 만료·설정 적재 직후에 보류가 0건일 때 다시 호출한다.
   - 이 위치는 시간대 판정·새 주기 생성·신규 작업 시작보다 앞서며, `run_close ABORTED`가 미반영 작업 보류를 빠뜨린 채 집계를 확정하지 않도록 의도적으로 정했다.
9. `PENDING_CLOSE_RUN_ID`가 비어 있지 않으면 `try_close_pending_run` 호출
   - `try_close_pending_run`은 보류 작업이 0건일 때만 `run_close`를 시도하고, 성공하면 `PENDING_CLOSE_RUN_ID`와 `PENDING_CLOSE_STATUS`를 비운다.
   - 유예됐던 `PENDING_CLOSE_STATUS="COMPLETED"` 닫기가 여기서 성공하면 같은 반복에서 실패 서비스를 즉시 재기동하지 않고 `check_stop_requested; wait_for_next_check "$INTERVAL"; check_stop_requested; continue`로 전체 간격을 기다린다(`tests/test_dispatch_speed.sh:110-114` 계약 유지).
   - 유예됐던 `PENDING_CLOSE_STATUS="COMPLETED"` 닫기가 여기서 성공하면 `wait_for_next_check "$INTERVAL"` 직전에 `read -r CUR_DAY CUR_TIME <<< "$(date '+%F %H:%M')"`로 현재 시각을 확인해, 시간대 안이면 `WINDOW_START=$(current_window_start_dt "$START" "$END" "$CUR_TIME" "$CUR_DAY")`로 설정하고 시간대 밖이면 `WINDOW_START=""`로 둔다(`bin/scheduler.sh:1387-1390`, `README.md:444` 준수).

유예 게이트:

- `[ "$STALE_RECOVERY_PENDING" -eq 1 ] || [ -n "$PENDING_CLOSE_RUN_ID" ]`이면 설계서 135-136행대로 `WINDOW_START=""`로 두고 `check_stop_requested; wait_for_next_check "$RETRY_WAIT"; check_stop_requested; continue`를 수행해 시간대 재판정·새 주기 생성·신규 작업 시작을 유예한다.
- `BG_PENDING_UPDATES`만 남아 있고 `PENDING_CLOSE_RUN_ID`가 비어 있을 때는 다음과 같이 처리한다.
  - 시간대 밖: 시간대 종료 감지와 생존 작업 정리(`drain_bg_jobs`)를 허용한다.
  - 시간대 안(`else` 분기, `bin/scheduler.sh:1563-1686`): `BG_PENDING_UPDATES`가 비어 있지 않아도 기존 열린 주기(`CURRENT_RUN_ID`가 비어 있지 않음)의 자연 종료 판정에는 도달할 수 있어야 한다. 즉 `NEXT_SERVICE`가 비어 있으면 `run_can_close_naturally`를 거쳐 `PENDING_CLOSE_RUN_ID`와 `COMPLETED`를 보존한 뒤 `run_close`를 유예한다(시나리오 6(a2)).
  - `PENDING=0 && OPEN_RUNS=0` 분기(`:1590-1599`)에서 `[ "${#BG_PENDING_UPDATES[@]}" -gt 0 ]`이면 `$INTERVAL` 대신 `$RETRY_WAIT`로 대기해 보류 재기록을 지연시키지 않는다.
  - `run_open_if_none auto` 호출부(`:1602-1614`)는 다음 세 경우로 나눈다.
    - `[ "${#BG_PENDING_UPDATES[@]}" -gt 0 ]`이고 `[ -z "$CURRENT_RUN_ID" ]`이면 새 주기 생성을 차단하고 `WINDOW_START`를 유지한 채 `check_stop_requested; wait_for_next_check "$RETRY_WAIT"; check_stop_requested; continue`로 대기한다.
    - `[ "${#BG_PENDING_UPDATES[@]}" -gt 0 ]`이고 `[ -n "$CURRENT_RUN_ID" ]`이면 `run_open_if_none auto`를 호출하지 않고 기존 `$CURRENT_RUN_ID`를 유지한 채 `NEXT_SERVICE` 조회·자연 종료 판정으로 진행한다(신규 작업 배정 직전에는 기존대로 차단).
    - `[ "${#BG_PENDING_UPDATES[@]}" -eq 0 ]`이면 `OPENED_RUN_ID=$(run_open_if_none auto); RUN_OPEN_EXIT=$?`로 받아 `RUN_OPEN_EXIT -eq 0`이고 `valid_id "$OPENED_RUN_ID"`일 때만 `CURRENT_RUN_ID="$OPENED_RUN_ID"`로 갱신한다. 실패 시 기존 `CURRENT_RUN_ID`를 덮어쓰지 않는다.
      - 기존 `RUN_OPEN_EXIT -eq 2` 분기(`bin/scheduler.sh:1604-1609`)의 `OUT_OF_RANGE_REPORTED="runs"`, `log_out_of_range runs` 1회 출력, `wait_for_next_check 30`, `continue`를 그대로 유지한다. 그 외 `valid_id` 실패 분기(`:1610-1614`)의 오류 로그, `wait_for_next_check 30`, `continue`도 그대로 유지한다(`tests/test_service_bad_input.sh:421-422` 호환).
  - 시간대 안에서 `[ "${#BG_PENDING_UPDATES[@]}" -gt 0 ]`일 때 차단하는 대상은 다음 두 가지다.
    1. 새 주기 생성: `run_open_if_none` 직전에 `[ -z "$CURRENT_RUN_ID" ]`이면 차단하고 대기한다.
    2. 신규 작업 시작: 배정 직전에 차단하고 대기한다.
  - 위 두 경우의 대기는 `wait_for_next_check "$RETRY_WAIT"`로 하며, `WINDOW_START`를 비우지 않고 유지한다. 그래야 `window_wait_limit`의 시간대 종료 경계 제한이 계속 적용된다.
  - 위의 유예 게이트(`STALE_RECOVERY_PENDING`·`PENDING_CLOSE_RUN_ID`)에서는 생존 작업 유무와 관계없이 `WINDOW_START=""`로 둔다.

주기 종료:

- 시간대 종료(`:1552-1561`)
  - `! check_time_range`에 진입하면 기존 계약(`OPEN_RUN`이 있을 때만 `drain_bg_jobs`)에 맞춰 다음과 같이 처리한다.
    - `OPEN_RUN=$(run_current_id); RUN_ID_RC=$?`로 조회한다.
    - `RUN_ID_RC -ne 0`(조회 실패)이면 `[Error]` 로그를 남기고 `OPEN_RUN="$CURRENT_RUN_ID"`로 대체한다. `[ -n "$OPEN_RUN" ]`이면 생존 작업이 있을 때 `drain_bg_jobs ORPHANED "Window closed"`를 호출하고 즉시 `PENDING_CLOSE_RUN_ID="$OPEN_RUN"`, `PENDING_CLOSE_STATUS="PARTIAL"`, `CURRENT_RUN_ID=""`로 보존한 뒤 `try_close_pending_run`을 호출한다. 그 뒤 `check_stop_requested; wait_for_next_check "$RETRY_WAIT"; check_stop_requested; continue`로 빠르게 재시도한다.
    - `RUN_ID_RC -eq 0`이고 `[ -n "$OPEN_RUN" ]`이면 생존 작업이 있을 때 `drain_bg_jobs ORPHANED "Window closed"`를 호출하고 즉시 `PENDING_CLOSE_RUN_ID="$OPEN_RUN"`, `PENDING_CLOSE_STATUS="PARTIAL"`, `CURRENT_RUN_ID=""`로 보존한 뒤 `try_close_pending_run`을 호출한다. 여전히 `[ -n "$PENDING_CLOSE_RUN_ID" ]`이면 `check_stop_requested; wait_for_next_check "$RETRY_WAIT"; check_stop_requested; continue`로 대기한다.
    - `RUN_ID_RC -eq 0`이고 `[ -z "$OPEN_RUN" ]`이면 열린 주기가 없으므로 `drain_bg_jobs`를 호출하지 않고(`bin/scheduler.sh:1553-1557`, `tests/test_orphan_recovery_fix.sh:46-78` 계약 유지) `CURRENT_RUN_ID=""`로 비운다. `[ "${#BG_PENDING_UPDATES[@]}" -gt 0 ]`이면 `check_stop_requested; wait_for_next_check "$RETRY_WAIT"; check_stop_requested; continue`로 보류를 빠르게 재시도하고, 보류가 없으면 기존대로 시간대 밖 대기(`$INTERVAL`)로 진행한다.
- 자연 종료(`:1673-1682`)
  - `run_can_close_naturally "$CURRENT_RUN_ID"`를 통과하면 즉시 `PENDING_CLOSE_RUN_ID="$CURRENT_RUN_ID"`, `PENDING_CLOSE_STATUS="COMPLETED"`, `CURRENT_RUN_ID=""`로 보존하고 `try_close_pending_run`을 호출한다.
  - 성공하면 기존대로 `wait_for_next_check "$INTERVAL"`을 수행한다. 유예 뒤 주 루프 상단의 재시도에서 성공한 경우에도 전체 간격을 기다린다(위 9번).
  - 유예되거나 실패하면 `WINDOW_START=""`로 둔 뒤 `wait_for_next_check "$RETRY_WAIT"`을 수행한다.
- 모든 `wait_for_next_check` 호출(`:1584`, `:1597`, `:1608`, `:1612`, `:1656`, `:1680`, `:1825`와 새로 추가하는 호출) 앞뒤에 `check_stop_requested`를 둔다.

### 8. 기존 주석과 시험

- `bin/scheduler.sh`의 다음 주석을 바뀐 동작에 맞게 갱신한다.
  - `SELECT_JOBS`(`:388-390`)
  - `run_recover_stale`(`:506-509`)
  - `drain_bg_jobs`(`:551-562`)
  - `cleanup_and_exit`(`:1263`, `:1267-1271`)
  - `wait_for_next_check`(`:1378-1379`)
  - 기동 `run_recover_stale` 호출부(`:1457-1459`)
  - 자연 종료 `run_close` 호출부(`:1664-1672`, `:1678-1679`)
  - 사전 회수(`bin/scheduler.sh:1737-1743`, 기준 커밋 `526c956`의 `:1699-1702`)
- `tests/test_sigterm_mid_window.sh:9-13`의 주석을 갱신한다.
- 다음 회귀 시험은 그대로 통과해야 한다.
  - `tests/test_sigterm_mid_window.sh:190-227`
  - `tests/test_run_recovery.sh`
  - `tests/test_run_lifecycle.sh`
  - `tests/test_window_end_drain.sh`
  - `tests/test_job_id_tracking.sh`
  - `tests/test_window_deadline.sh`
  - `tests/test_dispatch_speed.sh`
  - `tests/test_orphan_recovery_fix.sh`

### 9. 새 시험 등록과 문서

- 새 시험 파일 `tests/test_db_failure_recovery.sh`를 만들고 실행 권한을 `755`로 둔다.
- `tests/run_all.sh`의 `TESTS` 배열에 `db_failure_recovery`를 알파벳순(`db_error_handling`과 `db_init` 사이)으로 등록한다.
- `README.md`의 `# Process & Recovery` 시험 목록(`README.md:566-580`)에 `./tests/test_db_failure_recovery.sh`를 등록한다.
- 설계 문서 「제약」에 따라 `README.md` 본문 절을 바뀐 동작에 맞게 갱신한다.
  - `README.md:73` 부근(요구 사항 절): Bash 5.1 이상이 필요하다.
  - `README.md:21`: 종료 시 보존된 `PARTIAL`/`COMPLETED` 상태를 유지한다.
  - `README.md:211-213`: 종료 시 최종 DB 기록이나 주기 닫기가 실패하면 종료 코드 `1`이다.

## 정해진 동작

설계 문서 「정해진 동작」 05번을 따른다. 새 동작은 추가하지 않는다.

- 정상: `SIGTERM`/`SIGINT`는 종료 요청만 표시하고, 안전한 지점에서 `cleanup_and_exit`를 한 번 수행한다. 작업 결과는 메모리에 보류한 뒤 DB에 기록하고, 실패하면 다음 점검 주기에 다시 기록한다. 보류나 `run_close` 실패가 있으면 주기 식별자와 최초 결정한 종료 상태를 보존한 채 새 주기와 신규 작업을 유예한다. 최초 결정한 종료 상태는 종료 신호가 와도 덮어쓰지 않는다.
- 실패: 실행 중에는 재시도 횟수로 포기하지 않는다. 종료 시 마지막 재기록, `run_current_id` 조회, `run_close` 중 하나가 실패하면 오류 로그를 남기고 종료 코드 1로 끝낸다. 강제 종료나 재시작으로 메모리 보류가 사라진 작업은 기존 재시작 복구 규칙대로 `ORPHANED`로 처리한다.

## 시험이 부를 대상과 출력

- 대상은 새 도우미 함수(`wait_for_pid`, `record_pending_job_update`, `write_pending_job_update`, `flush_pending_job_updates`), `drain_bg_jobs`, `reap_bg_processes`, `run_recover_stale`과 실제 `bin/scheduler.sh` 실행이다. 격리 사본에서 실행하며 운영 DB는 쓰지 않는다.
- 새 시험 `tests/test_db_failure_recovery.sh`는 `test_helper.sh`를 불러온 직후 `pin_resource_readings`를 호출해 호스트 부하에 막히지 않게 한다.
- 장애 주입: `DB_QUERY`는 `bin/scheduler.sh:83`에 고정돼 있다. 따라서 통합 시험은 격리 사본의 `bin/db_query.sh`를 제어 파일로 실패와 복구를 전환하는 래퍼(감싸는 스크립트)로 교체하거나 SQLite 트리거를 사용해 검증한다. 교체한 래퍼는 `require_trusted`(파일 신뢰 검사)를 통과하는 권한 `755`/`700`을 유지한다.
- 로그 머리말은 `[Error]`와 `[Warning]`이다. 영문 문구는 기존 출력의 어투를 따른다(설계 문서 「구현자에게 맡긴 것」).

## 먼저 쓸 시험

`tests/test_db_failure_recovery.sh`에 다음 8개 시나리오를 먼저 쓴다.  
구현 전(Red 단계)의 기대 결과는 다음과 같이 구분한다.

- 구현 전 실패: 1번(300초 포그라운드 `sleep`으로 10초 이내 미종료), 2번(`wait_for_pid` 미정의), 3번(보류 구조·재기록 미구현), 4번(`flush_pending_job_updates` 미정의), 5번(보류 제외·만료 3분기 보류 미구현), 6번(전용 쌍 유예·`SIGTERM` 시 `PARTIAL` 유지 미구현), 7번(`run_recover_stale` 실패 전파·`STALE_RECOVERY_PENDING` 재시도 미구현), 8번 (a)·(b)(종료 중 DB 실패 시 `run_close` 미호출 및 종료 코드 `1` 미구현).
- 구현 전 통과(회귀 보호): 8번 (c)(`SIGKILL` 강제 종료·재시작 시 `ORPHANED` 처리 — 기존 재시작 복구 규칙 유지 확인).

1. 기본 간격 대기 중 빠른 종료
   - 입력: 기본 간격(`CHECK_INTERVAL=300`)의 실제 `bin/scheduler.sh`를 시간대 안에서 실행한다. 시험 시작 시 `END_TIME`까지 최소 300초 이상 남도록 시간대를 설정해, `window_wait_limit`이 기존 300초 대기를 단축해 구현 전 Red 시험이 우연히 통과하는 일을 막는다. 모든 활성 서비스가 완료돼 명시적 `wait_for_next_check "$INTERVAL"`(`bin/scheduler.sh:1597` 또는 `:1680`)에 진입하게 한다. 로그(`Waiting for next window...` 또는 `closed COMPLETED`)는 `wait_for_next_check "$INTERVAL"` 직전에 찍히므로(`bin/scheduler.sh:1594`, `:1675`), 로그를 확인한 뒤 `pgrep -P "$SCHED_PID" -x sleep >/dev/null`로 실제 `sleep` 자식이 뜬 것까지 확인한 다음 `SIGTERM`을 보낸다.
   - 기대: 10초 안에 종료 코드 `0`으로 끝난다(`README.md:204-205`의 `TimeoutStopSec=120` 준수).
2. 신호로 중단된 `wait_for_pid`의 재개와 Bash 5.1+ 버전 검사
   - 버전 검사: 최상위 `require_bash_wait_p_version` 도우미에 `5 0`을 넘기면 실패(`1`), `5 1`·현재 호스트 버전을 넘기면 성공(`0`)임을 단언한다.
   - 입력: `SIGTERM` 트랩이 걸린 상태에서 대기 중 신호를 보내고, 자식은 각각 `42`와 `143`으로 종료한다.
   - 기대: 대기를 재개해 실제 종료 코드 `42`와 `143`을 잃지 않는다.
   - 이미 종료된 자식: `(exit 42) & P=$!; sleep 0.2; wait_for_pid "$P"`가 실제 종료 코드 `42`를 보존함을 단언한다.
   - 비자식 PID: `wait_for_pid`가 `127`을 반환함을 단언한다.
3. 작업 종료 DB 기록 실패와 복구
   - 입력: 작업 종료 시점의 DB 기록을 실패시켜 보류 상태로 만든 뒤, 같은 PID(또는 생존 감시 프로세스)를 두고 다음 점검 주기에 장애를 해제한다.
   - 기대: `BG_PENDING_UPDATES`에 보류 등록되고 살아 있는 추적 배열(`BG_PIDS` 등)은 해제된다. 재대기·재종료·PID 재사용 오살이 없으며, 장애 해제 후 사건 시점의 `end_time`과 `duration`으로 자동 재기록되고 보류가 해제된다.
4. `flush_pending_job_updates`의 0행 갱신과 DB 오류
   - (a) 이미 같은 목표 상태면 경고 없이 해제한다.
   - (b) 충돌 상태(`COMPLETED` 등)·수동 작업(`MANUAL_RUNNING`/`MANUAL_UNKNOWN`)·행 삭제면 `[Warning]` 로그 뒤 해제한다.
   - (c) DB 오류(비0 종료)면 보류를 유지한다. 원래 상태 `RUNNING` 조건과 `ORPHANED` 조건을 구분해 검증한다(`expected_status=RUNNING` 보류는 `ORPHANED` 행을 덮어쓰지 않고 충돌로 처리, `expected_status=ORPHANED` 보류는 `ORPHANED` 행만 갱신).
5. 오래된 작업 자동 만료의 보류 제외와 `TIMEOUT` 기록 실패
   - (a) `BG_PENDING_UPDATES`에 있는 작업은 오래된 작업 자동 만료 대상에서 제외된다.
   - (b) 프로세스를 종료한 뒤 `TIMEOUT` 기록 실패 시 원래 상태와 함께 보류.
   - (c) 신원 불일치 또는 `pid_starttime` 부재로 종료를 건너뛴 뒤 `TIMEOUT` 기록 실패 시 원래 상태(`ORPHANED` 포함)와 함께 보류.
   - (d) 유효한 `JID`이지만 `valid_job` 실패로 종료를 건너뛴 뒤 `TIMEOUT` 기록 실패 시 원래 상태와 함께 보류.
   - (b)~(d) 기대: 장애 해제 후 모두 `TIMEOUT`으로 복구되고 보류가 해제된다. `TIMEOUT` 확인만으로 끝내지 않고 다음을 함께 단언한다.
     - 최초 만료 시점의 `end_time`이 장애 해제 뒤에도 보존된다.
     - 보류 중인 동안 `Expiring stale job id=$JID` 로그와 `kill_process_tree`가 반복 실행되지 않는다(재만료가 아니라 메모리 보류 재기록으로 복구됨).
     - (d)의 분기 1(`valid_job` 실패)은 `bin/scheduler.sh:1507`의 `has an invalid service name, PID or starttime. Expiring it without kill.` 로그를 출력하고 `continue`한다. 따라서 (d)에서는 이 오류 로그가 정확히 1회만 출력됨(보류 중인 동안 반복 출력되지 않음)과 최초 `end_time` 보존을 함께 단언한다.
6. 주기 종료 유예와 전용 쌍(`PENDING_CLOSE_RUN_ID`·`PENDING_CLOSE_STATUS`) 보존
   - (a) `COMPLETED` 유예: (a1) `run_can_close_naturally` 통과 뒤 `run_close` 실패 시, 그리고 (a2) 다른 주기의 보류 작업이 `BG_PENDING_UPDATES`에 남아 있는 동안 `run_close` 유예 시, 복구 전에는 새 주기 생성과 신규 작업 시작을 차단하고 해소 후 `COMPLETED`로 닫는다.
     - (a2)는 추가로 다음 세 하위 단언을 둔다. 각 단언은 적힌 순서대로 신호·복구를 일으킨다.
       1. DB 복구 후 다음 재기록 전(`RETRY_WAIT` 대기 중) `SIGTERM` 도착: `cleanup_and_exit`가 보류를 해소하고 `PENDING_CLOSE_RUN_ID`를 `ABORTED`·`PARTIAL`이 아닌 `COMPLETED`로 닫으며 종료 코드 `0`.
       2. DB가 계속 실패하는 상태에서 `SIGTERM` 도착: `cleanup_and_exit`가 보류 재기록 실패로 `run_close`를 호출하지 않고(주기는 `ABORTED`·`PARTIAL`로 덮어쓰이지 않고 `RUNNING` 유지) `[Error]` 로그 뒤 종료 코드 `1`.
       3. 시간대 종료 경계 초과: `PENDING_CLOSE_RUN_ID`(`COMPLETED`)가 유예된 상태로 시간대가 닫힌 뒤 DB가 복구돼도 `PARTIAL`이 아니라 `COMPLETED`로 닫힘을 단언한다.
   - (b) `PARTIAL` 유예 중 신호 유지: 다음 순서로 검증한다.
     1. 시간대 종료로 `PARTIAL`을 결정하고, 보류 작업 또는 `run_close` 실패로 유예한다.
     2. DB를 복구한다.
     3. 다음 재기록 전(`RETRY_WAIT` 대기 중)에 `SIGTERM`을 보낸다.
     4. `ABORTED`로 덮어쓰지 않고 보류 해소 후 `PARTIAL`로 닫는다(종료 코드 `0`).
7. 기동 복구 실패 전파와 재시도
   - 입력: `run_recover_stale`의 목록 조회 실패 및 개별 `run_close ABORTED` 실패.
   - 실패 누적: `RUNNING` 주기를 2개 두고 첫 번째 `run_close ABORTED`는 실패, 두 번째 `run_close ABORTED`는 성공하게 만들어도 `run_recover_stale`이 실패를 누적해 `1`을 반환함을 검증한다.
   - 기대: `run_recover_stale`이 0이 아닌 값을 반환한다. 주 루프는 복구 전까지 새 주기 생성과 신규 작업 시작을 유예한다. DB가 복구되면 남은 `RUNNING` 주기를 모두 `ABORTED`로 닫고 정상 동작을 재개한다.
8. 종료 신호 처리 중 DB 실패와 강제 종료 재시작
   - (a) 보류 작업의 마지막 재기록이 실패하면 보류 항목에 `kill_process_tree`를 호출하지 않고 `run_close`도 호출하지 않으며 `[Error]` 로그 뒤 종료 코드 `1`로 끝난다.
   - (b) 보류를 해소한 뒤 `run_current_id` 조회나 `run_close`가 실패하면 `[Error]` 로그 뒤 종료 코드 `1`로 끝난다.
   - (c) 강제 종료(`SIGKILL`) 뒤 재시작해 메모리 보류가 사라진 작업은 기존 재시작 복구 규칙대로 `ORPHANED`로 처리한다.

## 검증

작업표 05번의 검증 항목:

- `SIGTERM`/`SIGINT` 트랩은 `STOP_REQUESTED=1`만 설정하고, `cleanup_and_exit`는 루프 첫머리·`reap_bg_processes` 직후·`wait_for_next_check` 대기 전후·자원 측정 직후의 서비스 잠금 획득(`acquire_service_lock`, `bin/scheduler.sh:1747`) 직전의 안전한 지점에서만 한 번 수행
- 작업 기동부터 `BG_PIDS`·`BG_JOB_IDS` 등록까지는 종료 지점 없음
- `STOP_REQUESTED=1`이면 `wait_for_next_check`는 남은 대기 없이 바로 반환하고, 명시적 간격 대기도 즉시 중단 가능
- 기본 간격(300초) 대기 중 `SIGTERM`을 보내 짧은 시간 안에 종료되는 시험 추가(`README.md:204-205` 권장 설정 준수)
- 종료 회수는 `wait`(신호로 중단된 대기는 재개, 지원 Bash 버전 확인) → 결과·시각 확보 → 메모리 보류 등록 → 프로세스 추적 해제 → DB 기록 → 성공 시 보류 해제 순서
- 보류 구조에 `job_id`·상태·사유·종료 시각·허용되는 원래 상태를 보관해 재대기·재종료·PID 재사용 오살이 없음
- 오래된 작업 자동 만료의 `TIMEOUT` 갱신 실패는 세 분기 모두 원래 상태와 함께 보류
- 재기록은 `WHERE id=<job_id> AND status='<expected_status>'` 조건을 사용하고 원래 상태 `RUNNING`과 `ORPHANED`를 구분
- 보류 중인 작업은 오래된 작업 자동 만료에서 제외
- 매 점검 주기 첫머리에 재기록하고, 성공했거나 0행 갱신 뒤 이미 같은 상태임을 확인한 항목만 제거. 충돌 상태면 경고 로그를 남기고 해제
- 보류 항목이 남아 있는 동안 `run_close` 유예
- `run_close`가 실패하거나 보류 때문에 유예하는 시점에 주기 식별자와 최초 결정한 종료 상태를 `CURRENT_RUN_ID`와 별도의 전용 한 쌍에 즉시 보존
- 매 반복에서 보류 작업을 먼저 해소한 뒤 `run_close`를 재시도하고, 성공 전에는 시간대 재판정·새 주기 생성·신규 작업 시작을 유예. 최초 결정한 종료 상태는 종료 신호가 와도 유지
- `run_recover_stale`은 목록 조회나 `run_close ABORTED`가 하나라도 실패하면 0이 아닌 값을 반환하고, 주 루프는 단일 플래그로 전체를 다시 호출하며 모두 닫힐 때까지 유예
- 작업표·설계의 반복 첫머리 전체 재호출과 보류 항목이 남아 있는 동안 `run_close` 유예를 함께 충족하도록, 재시도는 반복 상단의 `flush_pending_job_updates`·`reap_bg_processes`·자동 만료·설정 적재 직후 보류가 0건일 때, 시간대 판정·새 주기 생성·신규 작업 시작보다 앞선 위치에 의도적으로 배치
- 실행 중에는 재시도 횟수로 포기하지 않음
- 종료 신호 처리에서 생존 작업을 정리하고 보류 작업은 `kill_process_tree` 없이 마지막 재기록만 시도. 실패하면 `run_close`를 호출하지 않고 오류 로그 뒤 종료 코드 1
- 보류가 모두 해소되면 보류된 주기는 보존한 상태로 닫고, 없으면 `run_current_id`로 조회한 열린 주기를 `ABORTED`로 닫음. 조회나 `run_close`가 실패하면 종료 코드 1
- 정상 종료는 종료 코드 0 유지
- 강제 종료·재시작으로 메모리 보류가 사라진 작업은 기존 재시작 복구 규칙대로 `ORPHANED` 처리
- 포그라운드 장기 `sleep`을 쓰지 않고 별도 다중 보류 배열을 두지 않음(구현 뒤 독립 검토의 변경분 확인)
- 해당 시험과 `bash tests/run_all.sh` 통과

실행 명령은 `bash tests/test_db_failure_recovery.sh`, `bash tests/test_sigterm_mid_window.sh`, `bash tests/test_run_recovery.sh`, `bash tests/test_run_lifecycle.sh`, `bash tests/test_window_end_drain.sh`, `bash tests/test_job_id_tracking.sh`, `bash tests/test_window_deadline.sh`, `bash tests/test_dispatch_speed.sh`, `bash tests/test_orphan_recovery_fix.sh`, `bash tests/run_all.sh`다.  
시험은 샌드박스 밖에서 실행한다.  
샌드박스 안에서는 `/tmp` 소유자 검사에 걸려 스크립트가 시작을 거부한다.

## 제약과 하지 않을 것

- Bash 스크립트와 SQLite3(WAL, 미리 쓰기 로그) 구성을 유지하고 DB 스키마는 바꾸지 않는다(설계 문서 「제약」).
- 보류는 동일 프로세스의 메모리에만 둔다. 스케줄러 재시작을 넘는 영속 보류 큐는 도입하지 않는다.
- 별도 다중 보류 배열을 두지 않고, 포그라운드 장기 `sleep`을 쓰지 않는다.
- `README.md`는 시험 목록 등록(`README.md:566-580`)과 바뀐 동작에 해당하는 본문(`README.md:21`, `:73` 부근, `:211-213`)을 갱신한다(`README.md:204-205`는 `TimeoutStopSec=120` 준수 참조 대상).
- 스케줄러 경유 `db_query.sh`의 `.env` 재파싱 격리는 06번 작업의 영역이므로 구현하지 않는다.
- 기존 2026-12-18 설계의 제외 항목인 작업 정리 병렬화, 실패 알림·종료 훅, 지속적 통합(CI) 도입, `23:59` 시험 방식 일괄 변경은 계속 하지 않는다.
