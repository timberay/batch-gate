# 04 작업 종료 기록의 ID(식별자) 기준화

- 작업표: [04번](../tasks/2026-12-22-reliability-diagnostics-task.md)
- 설계: [신뢰성·진단성 개선 설계](../designs/2026-12-22-reliability-diagnostics-design.md)의 「검토한 선택지와 고른 이유」 3번, 「정해진 동작」 04번, 「제약」, 「구현자에게 맡긴 것」
- 작업 폴더: `~/workspace/worktree/batch-gate/reliability-diagnostics`
- 브랜치: `fix/reliability-diagnostics`
- 기준 커밋: `dc7e652`
- 선행 작업: 03번

## 변경 목록

아래 배열 이름, 갱신 조건, 검증 방식, 시험 호출 방식과 시험 파일 이름은 상위 에이전트와 `reasoner`가 정했다.  
줄 번호는 기준 커밋 `dc7e652` 기준이다.

여기서 "5개 추적 배열"은 `BG_PIDS`, `BG_JOB_IDS`, `BG_PREV_STATE`, `BG_LAST_CPU`, `BG_IDLE_SINCE`다.  
PID는 프로세스 식별자, DB는 데이터베이스다.

### 1. 추적 배열 선언 (`bin/scheduler.sh:1232-1236`)

- `declare -A BG_JOB_IDS    # KEY=CONTAINER_NAME, VALUE=JOB_ID`를 추가한다.

### 2. 신규 포크와 PID 기록 (`bin/scheduler.sh:1798-1812`)

- `BG_JOB_IDS["$CONTAINER_NAME"]=$JOB_ID`를 `BG_PIDS`·`BG_PREV_STATE` 등록과 함께 채운다.
- PID 기록 `UPDATE`가 실패하면(`if ! "$DB_QUERY" ...; then`) 경고 로그(`[Warning] ...`)를 남긴다.
  - 5개 추적 배열 등록(`BG_PIDS`, `BG_JOB_IDS`, `BG_PREV_STATE`, `BG_LAST_CPU`, `BG_IDLE_SINCE`)과 `svc_lock_fd` 해제는 그대로 유지한다.
  - 종료 갱신이 `id` 기준이므로 PID가 `NULL`이어도 고착되지 않는다.

### 3. 재시작 복구 (`bin/scheduler.sh:1415-1433`)

- `bin/scheduler.sh:1427-1429`에서 `BG_JOB_IDS["$JCNAME"]=$JID`를 함께 채운다.
- `bin/scheduler.sh:1436-1450`의 `RECOVERED_PIDS` 일괄 `ORPHANED` 전환 조건은 이번 작업 범위 밖이므로 바꾸지 않는다.

### 4. `tracked_job_log_note` (`bin/scheduler.sh:663-670`, 호출 `:550`, `:1313`, `:1350`)

- 두 번째 인자를 `job_id`로 바꾸고, 세 호출부(`bin/scheduler.sh:550`, `:1313`, `:1350`)도 `"$JID"`를 넘긴다.
- `valid_id "$2"`로 검증한다(최솟값 1, 기존 PID용 최솟값 `2` 제거). `job_id=1`을 허용하고, 비정상 `job_id`는 조회와 출력 없이 `0`을 반환한다.
- DB 조회 조건을 `WHERE j.id=$2 AND s.container_name='$1' AND j.status='RUNNING' AND NOT $MANUAL_RUNNING_JOB;`으로 바꾼다(`ORDER BY`·`LIMIT` 제거).
- `job_log_note "$1" "$JID"` 호출은 유지한다.

### 5. `drain_bg_jobs` (`bin/scheduler.sh:522-561`)

- 주석(`bin/scheduler.sh:522-531`)에 `BG_JOB_IDS`와 `job_id` 기준 갱신을 반영한다.
- `local CNAME PID JID`를 선언하고 `JID=${BG_JOB_IDS[$CNAME]:-}`를 읽는다.
- `kill_process_tree "$PID"`는 항상 수행한다.
- `valid_id "$JID"`를 통과하면 `UPDATE jobs ... WHERE id=$JID AND status='RUNNING' AND NOT $MANUAL_RUNNING_JOB;`을 실행한다. `pid=` 대체 경로는 두지 않는다.
- `valid_id "$JID"`에 실패하면 `[Error]` 로그를 남기고 DB `UPDATE`만 생략한다. 루프는 계속 돌아 나머지 서비스도 정리하며 정상 인자라면 반환값 `0`을 유지한다.
- 항상 5개 추적 배열의 해당 항목을 큰따옴표로 감싸 `unset`한다.

### 6. `reap_bg_processes` (`bin/scheduler.sh:1258-1370`)

- `local PID=${BG_PIDS[$CNAME]}`, `local JID=${BG_JOB_IDS[$CNAME]:-}`를 사용한다(바깥 `JID` 덮어쓰기 방지).
- 상태 변경(`if [ "$STATE" != "$PREV" ]`):
  - `valid_id "$JID"`를 통과하면 `UPDATE jobs SET process_state='$STATE' WHERE id=$JID AND status='RUNNING' AND NOT $MANUAL_RUNNING_JOB;`을 실행한다.
  - 실패하면 `STATE`가 `EXITED|ZOMBIE|STOPPED`가 아닐 때만 `[Error]` 로그를 남긴다(종료 분기와 중복 오류 방지). DB `UPDATE`는 생략한다.
  - 어느 경우든 `BG_PREV_STATE["$CNAME"]="$STATE"`는 갱신해 반복 로그를 막는다.
- 종료 분기(`EXITED`, `ZOMBIE`, `STOPPED`, `RUNNING|SLEEPING` 유휴 타임아웃):
  - 기존 `wait`·`kill -CONT`·`kill_process_tree` 동작을 유지한다.
  - `valid_id "$JID"`를 통과하면 `WHERE id=$JID AND status='RUNNING' AND NOT $MANUAL_RUNNING_JOB;`으로 갱신한다. `pid=` 대체 경로는 두지 않는다.
  - 실패하면 `[Error]` 로그를 남기고 DB `UPDATE`만 생략한다.
  - 항상 5개 추적 배열의 해당 항목을 큰따옴표로 감싸 `unset`한다.
- 유휴 타임아웃 분기(`bin/scheduler.sh:1349-1359`)에서는 5개 추적 배열을 `unset`한 직후 `continue`를 두어 `bin/scheduler.sh:1365`의 `BG_LAST_CPU["$CNAME"]=$CURRENT_CPU`가 해제된 키를 되살리지 않게 한다.

### 7. 오래된 작업 자동 만료 (`bin/scheduler.sh:1482-1527`)

- `bin/scheduler.sh:1522-1525`의 추적 배열 해제를 `if [ "${BG_JOB_IDS[$JCNAME]:-}" = "$JID" ]; then ... fi` 조건으로 감싼다.
- 일치할 때 5개 추적 배열(`BG_JOB_IDS` 포함)의 해당 항목을 큰따옴표로 감싸 `unset`한다.
- `bin/scheduler.sh:1501-1505`의 `valid_job` 실패 분기는 기존대로 유지한다.

### 8. 기존 시험과 주석

- `tests/test_window_end_drain.sh:12-14`, `:34-61`, `:99-112`
  - 두 준비부에 `BG_JOB_IDS`를 선언하고 등록한다. 실제 `job_id`는 `INSERT ...; SELECT last_insert_rowid();`로 확보한다.
  - `tests/test_window_end_drain.sh:46`의 주석을 `job_id` 기준 갱신으로 고친다.
  - `BG_JOB_IDS` 해제 단언을 추가하고 기존 단언은 모두 유지한다.
- `tests/test_service_deactivated_mid_cycle.sh:14-15`: 주석에 `BG_PIDS`·`BG_JOB_IDS`와 `WHERE id=$JID AND status='RUNNING'`을 반영한다.
- `tests/test_service_bad_input.sh:36`, `:308`, `:314`: glob(와일드카드) 회귀 대상 파일 목록에 `BG_JOB_IDS`를 추가하고(`{BG_PIDS,BG_JOB_IDS,BG_PREV_STATE,BG_LAST_CPU,BG_IDLE_SINCE}s`) 주석을 갱신한다.
- `tests/test_pid_reuse_defense.sh`: 기존 5개 단언을 유지한다. 마지막 단언(`tests/test_pid_reuse_defense.sh:133-146`)은 종료 전 `RUNNING` 복구까지만 확인하며, 복구 뒤 종료 행의 `job_id` 기준 갱신 검증은 새 시험 시나리오 6번이 담당한다.

### 9. 새 시험 등록과 문서

- 새 시험 파일 `tests/test_job_id_tracking.sh`를 만들고 실행 권한을 `755`로 둔다.
- `tests/run_all.sh`의 `TESTS` 배열에 `job_id_tracking`을 알파벳순(`job_executable`과 `job_logs` 사이)으로 등록한다.
- `README.md`의 `# Process & Recovery` 시험 목록(`README.md:566-579`)에 `./tests/test_job_id_tracking.sh`를 등록한다.

## 정해진 동작

설계 문서 「정해진 동작」 04번을 따른다. 새 동작은 추가하지 않는다.

- 정상: 서비스별 작업 `id`를 `BG_JOB_IDS`에 담아 신규 포크와 재시작 복구 양쪽에서 채운다. 종료·상태 `UPDATE`와 `tracked_job_log_note`는 `job_id` 기준이며 수동 작업 제외(`NOT $MANUAL_RUNNING_JOB`)를 유지한다. 포크 직후 PID 기록이 실패하면 경고를 남기고, PID가 `NULL`이어도 종료 갱신이 되어 고착되지 않는다. 오래된 작업 자동 만료는 `BG_JOB_IDS[$JCNAME]`이 만료 대상 `JID`와 일치할 때만 추적 배열을 해제한다.
- 실패: `job_id`가 없거나 정수가 아니면 오류 로그를 남기고 DB 갱신만 생략하며 임의의 행은 갱신하지 않는다. `drain_bg_jobs`에서는 프로세스 종료와 추적 해제를 정상 수행해 프로세스가 시간대 밖에 남지 않게 한다.

## 시험이 부를 대상과 출력

- 대상은 `drain_bg_jobs`, `reap_bg_processes`, `tracked_job_log_note`와 실제 `bin/scheduler.sh` 실행이다. 격리 사본에서 실행하며 운영 DB는 쓰지 않는다.
- 새 시험 `tests/test_job_id_tracking.sh`는 `test_helper.sh`를 불러온 직후 `pin_resource_readings`를 호출해(`README.md:484-486`) 시나리오 5·6·7이 호스트 부하에 막히지 않게 한다.
- `drain_bg_jobs`와 `tracked_job_log_note`는 `source "$SCHEDULER" --no-run`으로 부른다. `--no-run`은 `bin/scheduler.sh:1090`의 로그 루트 초기화를 건너뛰므로, 로그 경로를 확인하는 단위 시험(시나리오 1·2·4)에서는 `resolve_job_log_root`를 호출하고 `$(job_log_path "$svc" "$jid")` 위치에 신뢰 로그 파일을 만든 뒤 검증한다.
- `reap_bg_processes`는 `bin/scheduler.sh:835`의 주 실행 블록 안에 정의돼 있어 `--no-run`으로는 로드되지 않는다. 시험에서는 `source "$SCHEDULER" --no-run` 뒤 `$SCHEDULER`에서 `reap_bg_processes() { ... }` 함수 본문을 직접 추출해 `eval`로 정의하고 `type reap_bg_processes >/dev/null 2>&1`로 로드 성공을 확인한 뒤 호출한다(`bin/scheduler.sh`의 함수 위치는 옮기지 않는다).
- 로그 머리말은 `[Error]`(비정상 `job_id`)와 `[Warning]`(PID 기록 실패)이다. 영문 문구는 기존 출력의 어투를 따른다(설계 문서 「구현자에게 맡긴 것」).

## 먼저 쓸 시험

`tests/test_job_id_tracking.sh`에 다음 7개 시나리오를 먼저 쓴다.  
구현 전(Red 단계)의 기대 결과는 다음과 같이 구분한다.

- 구현 전 실패: 1번(`id` 기준 갱신·`job_id=1`·동일 PID 타 행 보호·유휴 타임아웃 후 `BG_LAST_CPU` 해제·`STOPPED`/유휴 타임아웃 로그 경로 연동), 2번(`id` 기준 갱신·동일 PID 타 행 보호·비정상 `job_id` 오류 로그 및 미갱신·`BG_JOB_IDS` 해제·`drain_bg_jobs` 로그 경로 연동), 3번(비정상 `job_id` 오류 로그 및 미갱신·`BG_JOB_IDS` 해제), 4번의 정상 출력(`job_id=1`, `pid` `NULL`), 5번(PID 기록 실패 경고 및 `pid=NULL` 완료), 6번(재시작 복구 후 DB `pid` 변경/`NULL` 상태에서도 `job_id` 갱신), 7번 (a)(이전 `ORPHANED` 만료 중 새 작업 추적 유지 및 완료).
- 구현 전 통과(회귀 보호): 4번의 빈 출력 경우(시험의 `pid` 값이 `job_id` 값과 겹치지 않게 설정), 7번 (b)(만료 대상 일치 시 해제 — 기존 구현도 서비스명 기준으로 해제하므로 구현 전 통과하며, 일치 조건 도입 후 해제 누락 회귀를 방지한다), 수동 작업(`MANUAL_RUNNING`) 및 이미 종료된 행 보호.

1. `reap_bg_processes`의 `id` 기준 갱신
   - 입력: `job_id=1`을 포함해 `EXITED`(종료 코드 `0`·`1`·`124`), `ZOMBIE`, `STOPPED`, 유휴 타임아웃, `process_state` 변경을 각각 실행한다. DB에는 같은 PID를 가진 다른 `RUNNING` 행, `MANUAL_RUNNING` 수동 작업 행, 이미 종료된 행을 함께 둔다.
   - 기대: `BG_JOB_IDS[$svc]`에 해당하는 `job_id` 행만 갱신한다. 같은 PID의 다른 `RUNNING` 행, `MANUAL_RUNNING` 행, 이미 종료된 행은 바뀌지 않는다. 유휴 타임아웃 뒤에는 `BG_LAST_CPU`를 포함한 5개 추적 배열이 모두 해제된다.
   - `ZOMBIE` 재현: 시험 셸의 직접 자식은 bash가 회수해 `/proc`에서 `Z`로 보이지 않는다(`bin/monitor.sh:299-309`). 추출한 `reap_bg_processes` 단위 시험에서 종료된 자식 PID에 대해 `get_process_state`가 `ZOMBIE`를 반환하도록 재정의해 종료 코드 `0`·비`0`·`124`를 결정론적으로 검증한다.
   - 수동·이미 종료된 행 보호: 다른 `job_id`에 두는 것에 더해, `BG_JOB_IDS[$svc]`에 `MANUAL_RUNNING` 행의 `id`와 이미 `COMPLETED`인 행의 `id`를 직접 넣어 호출해도 해당 행이 덮어쓰이지 않음을 확인한다.
   - `tracked_job_log_note` 연동: `resolve_job_log_root` 호출 뒤 `STOPPED`와 유휴 타임아웃 각각에서 DB `pid`가 `NULL`(또는 다른 값)인 `RUNNING` 작업의 신뢰 로그 파일을 두고, 로그 출력에 `Job log: <경로>`가 포함됨을 확인해 호출부 `bin/scheduler.sh:1313`, `:1350`이 실제로 `$JID`를 넘김을 검증한다.
2. `drain_bg_jobs`의 `id` 기준 갱신과 비정상 `job_id`
   - 정상: `BG_JOB_IDS[$svc]`에 해당하는 행만 갱신하고, 같은 PID의 다른 `RUNNING` 행과 `MANUAL_RUNNING` 행은 유지한다.
   - 수동·이미 종료된 행 보호: 다른 `job_id`에 두는 것에 더해, `BG_JOB_IDS[$svc]`에 `MANUAL_RUNNING` 행의 `id`와 이미 `COMPLETED`인 행의 `id`를 직접 넣어 호출해도 해당 행이 덮어쓰이지 않음을 확인한다.
   - `tracked_job_log_note` 연동: `resolve_job_log_root` 호출 뒤 DB `pid`가 `NULL`(또는 다른 값)인 `RUNNING` 작업의 신뢰 로그 파일을 두고, 로그 출력에 `Job log: <경로>`가 포함됨을 확인해 호출부 `bin/scheduler.sh:550`이 실제로 `$JID`를 넘김을 검증한다.
   - 실패 입력: `BG_JOB_IDS` 누락, 비정수(`abc`), `0`, 범위 초과(`MAX_ID+1`)를 각각 시험한다. 같은 루프에 정상 `job_id`를 가진 두 번째 서비스도 함께 둔다.
   - 실패 기대: `[Error]` 로그가 남고 DB는 갱신되지 않으며 같은 PID의 다른 `RUNNING` 행도 그대로다. 프로세스는 정상 종료하고 5개 추적 배열이 해제되며, 뒤따르는 정상 서비스는 정상 종료·갱신되고 함수 반환값은 `0`이다.
   - glob 회귀: 작업 디렉터리에 `{BG_PIDS,BG_JOB_IDS,BG_PREV_STATE,BG_LAST_CPU,BG_IDLE_SINCE}s` 파일을 둔 상태에서 `drain_bg_jobs`를 호출한다.
     - 전제: `BG_JOB_IDS[$svc]`가 호출 전에 실제로 채워져 있는 입력(정상 `job_id` 또는 비정수 `job_id`)을 서비스 하나만 등록해 사용한다. 누락 입력에서는 원래 `0`이라 회귀를 잡지 못한다.  
       서비스 이름에는 `s`가 포함된 값(예: `svc-ok`)을 사용한다. 그래야 따옴표 없는 `BG_JOB_IDS[$svc]`가 와일드카드 문자 집합으로 작업 디렉터리의 `BG_JOB_IDSs` 파일과 일치한다.
     - 단언: 호출 전 `${#BG_JOB_IDS[@]}`가 `1`임을 먼저 확인하고, `drain_bg_jobs` 호출 뒤 `0`임을 직접 단언해 `unset` 따옴표 누락 회귀를 검출한다.
3. `reap_bg_processes`의 비정상 `job_id`
   - 입력: `BG_JOB_IDS` 누락과 비정수(`abc`) 각각에서 상태 변경(비종료 상태 전환)과 종료(`EXITED`, `STOPPED`, 유휴 타임아웃)를 만든다. DB에는 같은 PID를 가진 다른 `RUNNING` 행을 둔다.
   - 기대 (a) 비종료 상태 변경(`RUNNING` → `SLEEPING` 등): `[Error]` 로그를 출력하고 DB `process_state`는 갱신하지 않는다. `BG_PREV_STATE`는 갱신하며, 프로세스는 종료하지 않고 추적 배열을 유지한다.
   - 기대 (b) 종료 분기(`EXITED`·`STOPPED`·유휴 타임아웃): `[Error]` 로그를 출력하고 DB는 갱신하지 않는다(같은 PID의 다른 `RUNNING` 행 보호). 프로세스를 회수·종료하고 5개 추적 배열을 해제한다.
   - glob 회귀: 작업 디렉터리에 `{BG_PIDS,BG_JOB_IDS,BG_PREV_STATE,BG_LAST_CPU,BG_IDLE_SINCE}s` 파일을 둔 상태에서 `reap_bg_processes`를 호출한다(종료 분기).
     - 전제: `BG_JOB_IDS[$svc]`가 호출 전에 실제로 채워져 있는 입력(`abc` 등 비정수)을 서비스 하나만 등록해 사용한다. 누락 입력에서는 원래 `0`이라 회귀를 잡지 못한다.  
       서비스 이름에는 `s`가 포함된 값(예: `svc-ok`)을 사용한다. 그래야 따옴표 없는 `BG_JOB_IDS[$svc]`가 와일드카드 문자 집합으로 작업 디렉터리의 `BG_JOB_IDSs` 파일과 일치한다.
     - 단언: 호출 전 `${#BG_JOB_IDS[@]}`가 `1`임을 먼저 확인하고, 종료 분기 호출 뒤 `0`임을 직접 단언해 `unset` 따옴표 누락 회귀를 검출한다.
4. `tracked_job_log_note`의 `job_id` 기준 조회
   - 준비: `resolve_job_log_root`를 호출하고 `$(job_log_path "$svc" "$jid")` 위치에 신뢰 로그 파일을 만든 뒤 검증한다.
   - 정상: `job_id=1`의 신뢰 로그 경로를 출력하고, DB의 `pid`가 `NULL`인 `RUNNING` 행도 `job_id`로 신뢰 로그 경로를 출력한다.
   - 빈 출력(종료 코드 0): 서비스명 불일치, `MANUAL_RUNNING` 행, 이미 종료된 행, 비정상 `job_id`(빈 값·`0`·`abc`).
5. 포크 직후 PID 기록 실패(`pid=NULL` 고착 방지)
   - 입력: 실제 `bin/scheduler.sh` 실행에서 `jobs` 테이블의 `BEFORE UPDATE OF pid` 트리거(예: `NEW.pid IS NOT NULL`일 때 `RAISE(ABORT, ...)` 발생)로 포크 직후 PID 기록만 실패시킨다.
   - 경고 단언: `[Warning]`만 확인하지 않는다(감시 도구 누락 경고 `bin/monitor.sh:54`와 겹칠 수 있다). 포크 직후 PID 기록 실패를 특정하는 경고 문구, 즉 `[Warning]`과 해당 PID·작업 식별자(`job_id`)·기록 실패 문구를 단언한다.
   - 기대: 로그에 위 경고가 남고, DB의 `pid`가 `NULL`인 상태에서도 작업이 끝나면 `COMPLETED`로 갱신되어 고착되지 않는다.
6. 재시작 복구 시 `BG_JOB_IDS` 채우기
   - 입력: 살아 있는 작업(`pid`·`pid_starttime` 일치)을 가진 DB로 실제 `bin/scheduler.sh`를 기동해 재시작 복구를 수행한다. 복구 로그(`bin/scheduler.sh:1426`) 직후가 아니라, 기동 복구의 일괄 `ORPHANED` 전환(`bin/scheduler.sh:1440-1444`)이 끝난 뒤 첫 생존 기록(`heartbeat`, `bin/scheduler.sh:1478`)이 찍힌 시점에 복구 행이 `RUNNING`임을 확인한다.  
     확인한 다음 DB에서 복구된 행의 `pid`를 `NULL`(또는 다른 값)로 바꾸고 같은 `pid`를 가진 다른 `RUNNING` 행을 둔 뒤 `SIGTERM`으로 종료시킨다.
   - 기대: 복구된 `job_id` 행만 종료 상태로 갱신되고, 같은 `pid`를 가진 다른 `RUNNING` 행은 바뀌지 않는다.  
     `SIGTERM` 종료 뒤 복구된 행은 `status='ORPHANED'`뿐 아니라 종료 사유(`message='Scheduler shutdown'`)까지 단언한다.
7. 오래된 작업 자동 만료의 `BG_JOB_IDS[$JCNAME]` 일치 검사
   - (a) 같은 서비스의 오래된 `ORPHANED` 행(`JID_OLD`)과 현재 실행 중인 새 작업(`JID_NEW`)을 함께 둔다. `JID_OLD`가 만료(`TIMEOUT`)되어도 `JID_NEW`의 추적이 지워지지 않고, `JID_NEW`가 끝나면 정상 `COMPLETED`로 갱신된다.
     - 삽입 시점: 오래된 `ORPHANED` 행(`JID_OLD`, `pid=NULL`, `start_time` 예: `-700 seconds`)은 `JID_NEW`가 이미 `RUNNING` 상태가 된 **뒤**에 삽입한다. `JOB_TIMEOUT_SEC`는 `JID_NEW` 실행 시간보다 충분히 길게(예: `300`) 설정해 `JID_NEW` 실행 중에 `JID_OLD`만 만료되게 한다.
     - 작업 지속 시간: 기본 fixture(시험용 고정 입력)는 2초 뒤 끝나고 첫 재점검은 기본 10초 뒤(`SHORT_INTERVAL=10`)이므로, 서비스가 마커 파일 생성을 기다린 뒤 종료하는 전용 `JOB_EXECUTABLE`을 사용한다.
     - 순서: `JID_NEW`가 `RUNNING`이 된 뒤 `JID_OLD`를 삽입하고, `JID_OLD`가 `TIMEOUT`으로 만료된 것을 확인한 뒤에 마커 파일을 만들어 `JID_NEW`가 `COMPLETED`로 끝남을 검증한다.
   - (b) 실제 `bin/scheduler.sh`를 `--sequence` 인자로 기동한다(`tests/test_sequence_mode.sh:31` 방식). `MODE_SEQUENCE=true` 환경변수는 `bin/scheduler.sh:837-840`에서 무조건 `false`로 초기화되므로 쓰지 않는다.
     - 서비스와 실행 파일: `svc-stale`의 `priority`를 `svc-next`보다 높게(예: `10` 대 `1`) 둔다(정렬 기준 `bin/scheduler.sh:1641`). 전용 `JOB_EXECUTABLE`을 사용해 `svc-stale`은 오래 대기(예: `sleep 60`)하고 `svc-next`는 즉시 종료 코드 `0`으로 끝나게 한다.
     - 준비: `JOB_TIMEOUT_SEC`는 충분히 크게(예: `300`) 둔다.
     - 수정 시점: `svc-stale`의 실행 중 작업 `JID_1`의 `pid`가 기록된 뒤(`pid IS NOT NULL`, `bin/scheduler.sh:1803` 완료 후) `start_time`을 과거(예: `-700 seconds`)로 돌려 만료시키고, `pid_starttime`을 `NULL`로 바꿔 만료 시 프로세스 종료를 건너뛰게 한다(`bin/scheduler.sh:1518-1519`).  
       두 변경은 두 문장으로 나누지 않고 단일 `UPDATE` 문으로 함께 수행한다. 두 갱신 사이에 만료 분기(`bin/scheduler.sh:1511-1517`)가 `svc-stale`을 종료하는 경합을 막기 위해서다.
     - 원리: `svc-stale` 프로세스가 살아 있어 `reap_bg_processes`가 회수할 수 없으므로, 만료 분기의 일치 해제(`BG_JOB_IDS[svc-stale] == JID_1`)가 실제로 동작해야만 `svc-stale` 프로세스가 살아 있는 동안 두 번째 서비스(`svc-next`)가 시작해 `COMPLETED`에 도달한다.
     - 단언: `JID_1`이 `status='TIMEOUT'`, `message='Stale auto-expired'`가 되고 `svc-stale` 프로세스가 살아 있는 상태에서, `svc-next`가 만료 이후에 시작해 `COMPLETED`에 도달한다. 만료 이후 시작은 `svc-next` 행의 `id > JID_1`, `start_time >= JID_1.end_time`, 만료 뒤 순차 차단 로그 없음으로 확인한다.
     - 참고: 실제 스케줄러에서 `--sequence`는 `BG_PIDS` 해제 여부를 직접 관찰한다(`bin/scheduler.sh:1693`). 같은 `if [ "${BG_JOB_IDS[$JCNAME]:-}" = "$JID" ]` 블록의 나머지 4개 배열 해제는 구현 뒤 독립 검토에서 변경분으로 함께 확인한다.
     - 정리: 시험 종료 시 살아 있는 `svc-stale` 프로세스를 정리한다.

## 검증

작업표 04번의 검증 항목:

- 서비스별 작업 `id` 연관 배열 `BG_JOB_IDS`를 추가해 신규 포크와 재시작 복구 양쪽에서 채움
- `reap_bg_processes`·`drain_bg_jobs`의 종료·상태 `UPDATE` 조건을 `WHERE id=<job_id> AND status='RUNNING'`으로 바꾸고 수동 작업 제외 유지
- `tracked_job_log_note`도 `job_id` 기준으로 조회
- 포크 직후 PID 기록이 실패하면 경고를 로그에 남기고, PID가 `NULL`이어도 종료 갱신이 되어 고착되지 않음
- 오래된 작업 자동 만료는 `BG_JOB_IDS[$JCNAME]`이 만료 대상 `JID`와 일치할 때만 추적 배열을 해제해 실행 중인 새 작업의 추적을 지우지 않음
- `job_id`가 없거나 정수가 아니면 오류 로그를 남기고 DB 갱신만 생략. 이때 `drain_bg_jobs`는 프로세스 종료와 추적 해제를 정상 수행해 프로세스가 시간대 밖에 남지 않음
- `tests/test_window_end_drain.sh` 준비부에 `BG_JOB_IDS`를 추가하고 기존 단언 유지
- `pid=` 대체 경로를 두지 않고 임의의 행을 갱신하지 않음(잘못된 식별자와 다른 작업 행을 이용한 대표 시험 및 구현 뒤 독립 검토의 변경분 확인)
- `tests/test_service_bad_input.sh:314`의 glob 회귀 시험 목록에 `BG_JOB_IDS`를 추가해 `unset` 따옴표 누락 회귀를 검증
- 해당 시험과 `bash tests/run_all.sh` 통과

실행 명령은 `bash tests/test_job_id_tracking.sh`, `bash tests/test_window_end_drain.sh`, `bash tests/test_pid_reuse_defense.sh`, `bash tests/test_service_bad_input.sh`, `bash tests/test_service_deactivated_mid_cycle.sh`, `bash tests/run_all.sh`다.  
시험은 샌드박스 밖에서 실행한다.  
샌드박스 안에서는 `/tmp` 소유자 검사에 걸려 스크립트가 시작을 거부한다.

## 제약과 하지 않을 것

- Bash 스크립트와 SQLite3(WAL, 미리 쓰기 로그) 구성을 유지하고 SQLite 데이터베이스 스키마는 바꾸지 않는다(설계 문서 「제약」).
- `bin/scheduler.sh:1436-1450`의 `RECOVERED_PIDS` 일괄 `ORPHANED` 전환 조건과 `bin/scheduler.sh:1501-1505`의 `valid_job` 실패 분기는 바꾸지 않는다.
- DB 기록 실패의 메모리 보류와 복구는 05번 작업의 영역이므로 구현하지 않는다.
- `pid=` 대체 경로를 두지 않는다.
- `README.md:35`는 작업표 04번 범위 밖이며 정상 동작의 복구 신원 설명이 유지되므로 수정하지 않는다.
- 기존 2026-12-18 설계의 제외 항목인 작업 정리 병렬화, 실패 알림·종료 훅, 지속적 통합(CI) 도입, `23:59` 시험 방식 일괄 변경은 계속 하지 않는다.
