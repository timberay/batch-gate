# 신뢰성·진단성 개선 설계

- 목적: 신뢰성과 진단성 개선 4건을 최소 변경으로 구현할 수 있도록 동작과 단계 순서를 정한다.
- 입력 조사 문서: `docs/research/2026-12-22-feature-recommendations-research.md`
- 기준 커밋: `526c956`
- 표기: **소유자 결정**은 소유자가 정한 사항이고, **제안**은 에이전트가 정한 사항이다.

## 목적과 이유

`--init` 강제 종료 시 주기 집계 누락, `--status`(상태 조회)의 자정 경계 날짜 어긋남과 실패·타임아웃 작업 로그 경로 미표시, 작업 종료 기록의 PID(프로세스 식별자) 조건 의존 및 DB(데이터베이스) 기록 실패 미처리, 실행 중 `.env` 편집이 자식 `db_query.sh`에 미치는 영향을 해결한다. 현재 상태와 근거는 입력 조사 문서와 아래 “정해진 동작”에 있다.

## 목표와 하지 않을 것

- **소유자 결정:** 입력 조사 문서(`docs/research/2026-12-22-feature-recommendations-research.md`)의 상위 4개 항목을 하나의 과제(설계 1건 + 작업표)로 포함한다.
- **소유자 결정:** 항목 4(실행 중 `.env` 편집 시 자식 `db_query.sh`의 `.env` 재파싱 격리)는 마지막 독립 작업으로 포함한다. 스크립트·DB·로그 경로의 `require_trusted` 신뢰 검사와 단독 CLI(명령줄 인터페이스) 실행 동작은 유지한다.
- **소유자 결정:** 요청을 이루는 최소 변경만 하며 SQLite 스키마는 변경하지 않는다. 기존 소유자 결정(`docs/designs/2026-12-18-service-improvements-design.md:16-17`)의 제외 항목인 작업 정리 병렬화, 실패 알림·종료 훅, CI(지속적 통합) 도입, `23:59` 시험 방식 일괄 변경은 계속 하지 않는다.
- **제안:** 다음 항목은 이번 과제에서 도입하지 않는다.
  - 웹 UI(사용자 인터페이스)·내장 HTTP API(응용 프로그램 인터페이스)
  - Slack/SMTP(간이 우편 전송 규약) 알림
  - DAG(방향성 비순환 그래프)·분산 처리
  - `SIGHUP`/`SIGUSR1` 신호 처리
  - `--check`, `--status --json`
  - `heartbeat`(생존 신호) 차단 사유 저장
  - DB 장애 중 스케줄러 재시작을 넘는 영속 보류 큐(동일 프로세스 안의 메모리 보류만 사용하며, 재시작 시 기존 규칙대로 `ORPHANED`로 처리한다).

## 제약

- Bash 스크립트와 SQLite3(WAL, 미리 쓰기 로그) 구성을 유지하고 DB 스키마를 바꾸지 않는다.
- 동작이 바뀌면 `README.md`의 해당 절을 함께 고친다.
- 시험 파일을 새로 만들면 `tests/run_all.sh`와 `README.md:463` 이하의 목록에 등록한다.

## 단계 순서와 단계 사이 진입 조건

**제안:** 위험과 변경 폭이 작은 항목부터 다음 순서로 진행한다.

1. `01` `--init` 주기 집계 누락 수정
2. `02` `--status` 자정 경계 단일 스냅샷
3. `03` `--status` 실패·타임아웃 작업 로그 경로 표시
4. `04` 작업 종료 기록의 ID(식별자) 기준화
5. `05` DB 기록 실패 메모리 보류 및 복구
6. `06` 스케줄러 경유 `db_query.sh`의 `.env` 재파싱 격리

**제안:** 앞 단계에서 추가하거나 수정한 시험과 `bash tests/run_all.sh` 전체가 통과한 뒤 다음 단계로 진입한다.

## 검토한 선택지와 고른 이유

### 1. `--init` 강제 종료 시 주기 집계 누락 수정

**제안:** 기존 단일 트랜잭션(`bin/scheduler.sh:1012-1020`) 안에서 집계 4열을 함께 갱신한다. `run_close`(`bin/scheduler.sh:465-485`)를 별도로 호출하면 트랜잭션이 둘로 갈라져 “한 줄 트랜잭션으로 전부 되돌림”(`bin/scheduler.sh:1010-1011`) 원자성이 깨진다.

### 2. `--status` 실패·타임아웃 작업 로그 경로 표시

**제안:** 기존 6열 표와 총계 줄(`Total Services: ...`)을 유지하고 출력 맨 아래(`Total Services` 바닥줄 뒤) 별도 구역에 경로를 표시한다. 표에 열을 추가하거나 `Message` 칸에 경로를 덧붙이면 기존 출력 정규식·줄 수 시험(`tests/test_status_last_check.sh:55`, `:69-76`, `tests/test_status_outside_window.sh:68`)의 계약이 깨진다.

### 3. 작업 종료 기록의 DB 실패 복구

**제안:** 살아 있는 프로세스 추적(`BG_PIDS` 등)과 분리된 메모리 보류 구조에 종료 결과를 보존하고 다음 점검 주기에서 재기록한다. 그 자리에서 N회 즉시 재시도하는 방식은 `db_query.sh:58`의 10초 대기를 넘는 일시 장애에 취약하며 스케줄러 루프를 오래 막는다. 또한 `tests/test_window_end_drain.sh:36-49`, `:99-109` 준비부에 `BG_JOB_IDS`를 추가해 `pid=` 대체 경로 없이 구조를 단순하게 유지한다.

### 4. 스케줄러 경유 `db_query.sh`의 `.env` 재파싱 격리

**소유자 결정 + 제안:** 스케줄러가 `validate_settings`를 통과한 뒤 `DB_QUERY`를 래퍼 함수로 감싸 `export` 없이 호출 단위 인라인 환경변수 표식(예: `BATCH_GATE_SKIP_ENV=1`)만 붙여 `db_query.sh`를 실행한다. **제안:** `DB_PATH`는 이미 `bin/common.sh:202`에서 `export`되므로 래퍼는 정의 시점의 옛 `DB_PATH`를 캡처·고정하지 않고 호출 시점의 현재 `$DB_PATH` 값을 그대로 사용한다(`--no-run` 후 `DB_PATH`를 바꾸는 기존 시험들과 호환 유지, `tests/test_window_end_drain.sh:96` 등). 표식은 `db_query.sh`만 해석하고 `migrate_db.sh` 등 다른 진입 스크립트는 무시하며, 작업 프로세스(`JOB_EXECUTABLE`)에는 상속하지 않는다. 첫 번째 질의 인자 계약을 유지한다. `bin/common.sh:139`의 스크립트 신뢰 검사와 `.env` 신뢰 검사를 분리해 표식이 있을 때 `.env` 검사·파싱만 생략하고 스크립트·DB·부속 파일·로그 경로의 `require_trusted` 검사는 매번 수행한다. 표식은 호출자 인증용 보안 경계가 아니라 호출자 자신의 선택이다. 같은 계정은 이미 환경변수로 `.env`보다 우선할 수 있다(`bin/common.sh:186-188`).

## 정해진 동작

### 01. `--init` 강제 종료 시 주기 집계 누락 수정

현재 `bin/scheduler.sh:996-1031`(단일 트랜잭션은 `:1012-1020`)은 실행 중 작업을 `ORPHANED`로 바꾸고 `runs`의 `status='ABORTED'`, `ended_at`만 갱신한다. 집계 4열(`completed_count`, `failed_count`, `timeout_count`, `orphaned_count`)은 갱신하지 않는다. `--status` 머리줄(`bin/scheduler.sh:842-845`, `:926-928`)은 종료된 주기의 저장 집계 열(기본 0)을 읽는다. 기존 시험 `tests/test_status_partial_aborted.sh:187-204`는 집계를 직접 삽입해 이 경로를 가린다.

**정상 — 제안:**

- 구현 전에 격리 사본에서 `--init` → `--status` 오표시를 먼저 재현한다.
- `bin/scheduler.sh:1012-1020`의 기존 단일 트랜잭션 안에서 고아 작업 전환 직후 `run_close`(`bin/scheduler.sh:476-483`)와 동일한 4개 집계 열을 함께 갱신한다. `run_close`를 별도로 호출해 트랜잭션을 쪼개지 않는다.
- 기존 변경 건수 조회와 전체 취소 동작을 유지한다.
- 실제 `--init` → `--status` 머리줄 집계를 검증하는 시험을 추가한다.

**실패 — 제안:** 트랜잭션이 실패하면 기존과 같이 전체를 롤백하고 종료 코드 1로 끝난다.

### 02. `--status` 자정 경계 단일 스냅샷

현재 `bin/scheduler.sh:851`은 시각을 별도 `date`로 읽고, 날짜는 `:855`의 `current_window_start_dt`(`bin/scheduler.sh:132-134`) 또는 `:882`의 `last_window_start_dt`(`bin/scheduler.sh:141-144`)에서 별도 `date`로 읽으므로 자정 경계에서 하루 어긋날 수 있다.

**정상 — 제안:**

- `bin/scheduler.sh:1502`와 같은 방식으로 `date '+%F %H:%M'`을 한 번 호출해 날짜·시각 스냅샷을 확보한다.
- 확보한 날짜를 이미 날짜 인자를 받는 두 시간대 계산 함수의 넷째 인자로 전달한다(`bin/scheduler.sh:133`, `:142`).
- `PATH` 앞단에 호출마다 `23:59`에서 다음 날 `00:00`으로 바뀌는 가짜 `date` 스텁을 두고, 단일 스냅샷 적용 후 동일한 날짜·시각으로 일관되게 계산되는 시험을 추가한다.

**실패:** 조회 질의가 실패하면 기존과 같이 종료 코드 1로 끝난다.

### 03. `--status` 실패·타임아웃 작업 로그 경로 표시

현재 조회(`bin/scheduler.sh:831-913`) 열에 작업 `id`가 없고 출력(`bin/scheduler.sh:944-953`)은 기존 6열 표다. `JOB_LOG_ROOT`는 `--status` 조기 종료(`bin/scheduler.sh:963`) 뒤인 `bin/scheduler.sh:1056-1065`에서 DB 경로의 SHA-256(암호화 해시) 값으로 계산된다. 로그 경로 도우미는 `job_log_path`(`bin/scheduler.sh:631-633`)와 `job_log_note`(`bin/scheduler.sh:636-644`)다. 관련 설명은 `README.md:298-307`, `:317-343`에 있다.

**정상 — 제안:**

- `JOB_LOG_ROOT` 계산을 함수로 분리해 `--status`에서도 사용한다.
- 조회 쿼리에 `j.id`를 마지막 `message` 열 바로 앞에 추가한다. 마지막 칸이 `|`를 흡수하므로 열 순서를 유지한다(`bin/scheduler.sh:946`).
- 기존 6열 표와 총계 줄(`Total Services: ...`)은 변경하지 않는다(`tests/test_status_last_check.sh:55`, `:69-76`, `tests/test_status_outside_window.sh:68` 호환 유지).
- 표를 닫는 구분선(`bin/scheduler.sh:954`)과 `Total Services` 바닥줄(`bin/scheduler.sh:956-962`) 뒤, 출력 맨 아래의 별도 구역에 `FAILED`·`TIMEOUT` 상태 작업 중 로그 파일이 실제로 존재하고 신뢰 검사를 통과한 항목만 경로를 출력한다(`job_log_note` `bin/scheduler.sh:636-644` 규칙 재사용).
- 표시 대상이 하나도 없으면 구역 머리줄도 출력하지 않는다.
- `README.md:317-343`을 갱신하고 해당 시험을 추가한다.

**실패 — 제안:** `JOB_LOG_ROOT` 계산이나 개별 로그 파일의 존재·신뢰 검사에 실패해도 `--status` 전체는 실패하지 않으며 해당 줄 또는 구역만 생략한다.

### 04. 작업 종료 기록의 ID 기준화

현재 추적 배열은 `BG_PIDS`, `BG_PREV_STATE`, `BG_LAST_CPU`, `BG_IDLE_SINCE` 4개(`bin/scheduler.sh:1198-1201`)이며 작업 `id`는 추적하지 않는다. 포크 직후 PID 기록(`bin/scheduler.sh:1768`)의 반환값은 검사하지 않는다. `reap_bg_processes`(`bin/scheduler.sh:1223-1335`)와 `drain_bg_jobs`(`bin/scheduler.sh:533-561`)의 종료·상태 `UPDATE`는 모두 `pid=$PID` 조건이다. `tracked_job_log_note`(`bin/scheduler.sh:646-653`, 호출 `:550`, `:1278`, `:1315`)도 `j.pid`로 작업을 조회한다. 재시작 복구(`bin/scheduler.sh:1380-1415`)에서도 추적 배열을 채우며 `:1392`에서 `JID`가 확보되어 있다. `tests/test_window_end_drain.sh:36-49`, `:99-109`는 추적 배열을 직접 구성한다.

**정상 — 제안:**

- 서비스별 작업 `id` 연관 배열 `BG_JOB_IDS`를 추가해 신규 포크(`bin/scheduler.sh:1765`)와 재시작 복구(`bin/scheduler.sh:1392`) 양쪽에서 채운다.
- `reap_bg_processes`·`drain_bg_jobs`의 각 종료·상태 `UPDATE` 조건을 `WHERE id=<job_id> AND status='RUNNING'`으로 바꾸며 수동 작업 제외를 유지한다.
- `tracked_job_log_note`(`bin/scheduler.sh:646-653`, 호출 `:550`, `:1278`, `:1315`)도 `j.pid` 대신 `job_id` 기준으로 조회한다.
- `bin/scheduler.sh:1768`의 포크 직후 PID 기록이 실패하면 경고를 로그에 남긴다. 종료 갱신이 `id` 기준이므로 PID가 NULL이어도 고착되지 않는다.
- `tests/test_window_end_drain.sh:36-49`, `:99-109`의 시험 준비부에 `BG_JOB_IDS`를 추가하고 기존 단언을 유지한다. `pid=` 대체 경로는 두지 않는다.
- **제안:** 오래된 작업 자동 만료(`bin/scheduler.sh:1445-1490`)는 이전 주기의 `ORPHANED` 행도 만료시키므로, 추적 배열(`BG_PIDS`·`BG_JOB_IDS` 등, `:1487-1490`)을 해제할 때는 서비스 이름만 보지 않고 `BG_JOB_IDS[$JCNAME]`이 만료 대상 `JID`와 일치할 때만 해제한다(실행 중인 새 작업의 추적이 잘못 지워져 고착되는 것을 방지).

**실패 — 제안:** `job_id`가 없거나 정수가 아닌 비정상 상태에서는 오류 로그를 남기고 DB 갱신만 생략한다. 임의의 행은 갱신하지 않는다. `drain_bg_jobs`에서는 프로세스 종료와 추적 해제를 정상 수행해 프로세스가 시간대 밖에 남지 않게 한다.

### 05. DB 기록 실패 메모리 보류 및 복구

현재 `reap_bg_processes`(`bin/scheduler.sh:1237-1286`, `:1315-1322`)와 `drain_bg_jobs`(`bin/scheduler.sh:552-556`)는 DB `UPDATE` 반환값을 검사하지 않고 추적을 해제한다. `run_close`(`bin/scheduler.sh:465-485`)는 실패 시 1을 반환하지만 호출부(`bin/scheduler.sh:517`, `:1216`, `:1520`, `:1637`)는 반환값을 무시하고 `CURRENT_RUN_ID`를 비운다.

**정상 — 제안:**

- `SIGTERM`/`SIGINT` 트랩(`bin/scheduler.sh:1203-1220`)은 즉시 종료하지 않고 `STOP_REQUESTED=1` 플래그만 설정한다. `cleanup_and_exit`는 루프 첫머리, `reap_bg_processes` 직후, `wait_for_next_check` 대기 전후의 안전한 지점에서만 한 번 수행한다. 작업 기동부터 `BG_PIDS`·`BG_JOB_IDS` 등록까지는 종료 지점을 두지 않는다.
- **제안:** `wait_for_next_check`(`bin/scheduler.sh:1340-1361`)는 `STOP_REQUESTED=1`이 설정되면 남은 대기를 이어 가지 않고 바로 반환해 `README.md:204-205` 권장 설정(`KillMode=mixed`, `TimeoutStopSec=120`)을 준수한다. 포그라운드 장기 `sleep`(기본 `CHECK_INTERVAL=300`초)은 허용하지 않으며, 명시적 간격 대기(`bin/scheduler.sh:1558`, `:1641`의 `CHECK_INTERVAL` 기본 300초 포함)도 짧은 조각 대기로 분할하거나 백그라운드 `sleep` + `wait`로 즉시 중단되게 구현한다. 기본 간격(300초) 대기 중 `SIGTERM`을 보내 짧은 시간 안에 종료되는 시험을 추가한다.
- 종료 회수 전이는 `wait`(신호로 중단된 대기는 재개하며 지원 Bash 버전을 확인한다) → 결과·시각 확보 → 메모리 보류 등록 → 살아 있는 프로세스 추적(`BG_PIDS` 등) 해제 → DB 기록 → 성공 시 보류 해제 순서로 고정한다. 별도 메모리 보류 구조(예: `BG_PENDING_UPDATES`)에 `job_id`·상태·사유·종료 시각·허용되는 원래 상태(예: `expected_status`)를 보관해 재대기·재종료·PID 재사용 오살을 방지한다.
- 오래된 작업 자동 만료(`bin/scheduler.sh:1445-1490`)에서 `kill_process_tree`로 종료한 뒤 DB `TIMEOUT` 갱신이 실패한 경우뿐 아니라, 신원 검사 실패나 `pid_starttime` 부재로 프로세스 종료를 건너뛴 뒤 `TIMEOUT` 갱신이 실패한 경우, 그리고 유효한 작업 `id`(`JID`)는 있지만 잘못된 서비스명·PID 등으로 `valid_job` 검증이 실패해 프로세스 종료를 건너뛴 뒤 `TIMEOUT` 갱신이 실패한 분기도 빠짐없이 원래 상태(`expected_status`)와 함께 같은 메모리 보류 구조(`BG_PENDING_UPDATES`)에 보관한다.
- **제안:** 오래된 작업 자동 만료(`bin/scheduler.sh:1445-1490`)는 `RUNNING`뿐 아니라 `ORPHANED` 행도 `TIMEOUT`으로 전환하므로, 메모리 보류 구조(`BG_PENDING_UPDATES`)에 허용되는 원래 상태(예: `expected_status` = `RUNNING` 또는 `ORPHANED`)를 함께 보관한다. 재기록 `UPDATE`는 `WHERE id=<job_id> AND status='<expected_status>'` 조건을 사용해 `ORPHANED` 만료 재시도와 실제 상태 충돌을 정확히 구분한다.
- 보류 중인 작업은 오래된 작업 자동 만료(`bin/scheduler.sh:1445-1490`)에서 제외한다.
- 매 점검 주기 첫머리에 보류 항목을 재기록한다. 성공하거나 0행 갱신 후 이미 동일 상태로 기록된 것을 확인한 항목만 보류에서 제거한다. 충돌 상태면 경고 로그를 남긴 뒤 해제한다.
- 보류 항목이 남아 있는 동안 주기 종료(`run_close`)를 유예한다.
- **제안:** 주 루프의 `run_close` 호출이 실패한 경우뿐 아니라 보류 작업(`BG_PENDING_UPDATES`) 때문에 호출 자체를 유예하는 시점에도 `CURRENT_RUN_ID`를 재사용하지 않고 전용 한 쌍(예: `PENDING_CLOSE_RUN_ID`·`PENDING_CLOSE_STATUS`)에 주기 식별자와 최초 결정한 종료 상태(`COMPLETED` 또는 `PARTIAL`)를 즉시 보존한다. 매 반복에서 `BG_PENDING_UPDATES`를 먼저 해소한 뒤 보류된 `run_close`를 재시도하며, 성공하기 전에는 시간대 재판정·새 주기 생성·신규 작업 시작을 유예해 서로 다른 시간대의 작업과 집계가 섞이지 않게 한다. 최초 결정한 종료 상태가 우선하며 종료 신호가 와도 덮어쓰지 않는다.
- 기동 복구 `run_recover_stale`(`bin/scheduler.sh:510-519`, `:1420-1424`)은 목록 조회나 `run_close ABORTED`가 하나라도 실패하면 0이 아닌 값을 반환한다. 주 루프는 단일 플래그(예: `STALE_RECOVERY_PENDING=1`)만 두고 반복 첫머리에서 `run_recover_stale` 전체를 다시 호출한다. 별도 다중 보류 배열은 두지 않으며 `:1422`의 `CURRENT_RUN_ID=""` 초기화와 충돌하지 않는다. 모두 닫힐 때까지 시간대 판정·새 주기 생성·신규 작업 시작을 유예한다.

**실패 — 제안:**

- 실행 중에는 재시도 횟수로 포기하지 않는다.
- 종료 신호 처리(`bin/scheduler.sh:1213-1216`)에서 `drain_bg_jobs`는 생존 작업 정리와 보류 작업 마지막 재기록을 시도한다(보류 항목은 `kill_process_tree` 없이 마지막 재기록만 시도한다). 보류 작업의 마지막 재기록이 실패하면 `run_close`를 호출하지 않고 오류 로그를 남긴 뒤 종료 코드 1로 끝낸다.
- 보류 작업이 모두 해소된 뒤 보류 중인 `PENDING_CLOSE_RUN_ID`가 있으면 보존한 상태로 닫고, 없으면 `OPEN_RUN=$(run_current_id)`으로 열린 주기를 조회해 `ABORTED`로 닫는다. `run_current_id` 조회나 `run_close`가 실패하면 오류 로그를 남기고 종료 코드 1로 끝낸다. 정상 종료 시 기존 종료 코드 0을 유지한다(`tests/test_sigterm_mid_window.sh:216-217`).
- 스케줄러가 강제 종료되거나 재시작되면 메모리 보류는 소실되며 기존 재시작 복구 규칙대로 `ORPHANED`로 처리한다.

### 06. 스케줄러 경유 `db_query.sh`의 `.env` 재파싱 격리

**소유자 결정:** 이 단계를 과제 마지막 독립 작업으로 포함한다.

현재 `bin/db_query.sh:41`과 `bin/migrate_db.sh:42`는 `common.sh`를 불러올 때 `load_env`(`bin/common.sh:220`)를 실행하며 `validate_settings`는 호출하지 않는다. `bin/common.sh:186-191`은 비어 있지 않은 환경변수를 우선하지만 그전에 `.env` 신뢰 검사(`:139`, `:160`)와 파싱(`:166-168`)을 매번 수행하므로, 실행 중 `.env`에 문법·권한 오류가 생기면 스케줄러의 자식 DB 호출이 실패한다(`README.md:409-413`). `tests/test_status_window_progress.sh:78-94`는 `db_query.sh`의 첫 번째 질의 인자 계약을 사용한다.

**정상 — 소유자 결정 + 제안:**

- **제안:** `scheduler.sh`가 `validate_settings`를 통과한 뒤 `DB_QUERY`를 래퍼 함수로 감싸 `export` 없이 호출 단위 인라인 환경변수 표식(예: `BATCH_GATE_SKIP_ENV=1`)만 붙여 `db_query.sh`를 실행한다. `DB_PATH`는 이미 `bin/common.sh:202`에서 `export`되므로 래퍼는 정의 시점의 옛 `DB_PATH`를 캡처·고정하지 않고 호출 시점의 현재 `$DB_PATH` 값을 그대로 사용한다(`--no-run` 후 `DB_PATH`를 바꾸는 기존 시험들과 호환 유지, `tests/test_window_end_drain.sh:96` 등). `$DB_QUERY`를 호출하는 모든 실행 방식(상주 주 루프, `--service`, `--status`, `--init`, `--purge-all`)에 적용하며 작업 프로세스(`JOB_EXECUTABLE`)에는 표식을 상속하지 않는다. 장시간 `--service` 수동 실행 도중 `.env`가 깨져도 종료 결과 기록이 보호된다.
- **제안:** `db_query.sh`의 첫 번째 질의 인자 계약을 유지한다. `bin/common.sh:139`의 스크립트 신뢰 검사와 `.env` 신뢰 검사를 분리해 표식이 있을 때 `.env` 검사·파싱만 생략하고 스크립트·DB·부속 파일·로그 경로의 `require_trusted` 신뢰 검사는 매번 수행한다.
- **제안:** 표식은 `db_query.sh`만 해석하며 `migrate_db.sh` 등 다른 진입 스크립트는 무시한다. 표식 없이 실행하는 `db_query.sh`·`migrate_db.sh` 단독 CLI와 스케줄러 기동 시 마이그레이션(`bin/scheduler.sh:1192`)은 기존대로 `.env`를 읽고 검사한다.
- **제안:** 외부 단독 호출자가 표식을 직접 지정하면 `.env`를 읽지 않는다. 표식은 호출자 인증용 보안 경계가 아니라 호출자 자신의 선택이며, 같은 계정은 이미 환경변수로 `.env`보다 우선할 수 있다(`bin/common.sh:186-188`). `README.md:409-413`에 이 동작과 수동 실행을 포함한 보호 범위를 반영하고 외부 표식 주입 시험을 추가한다.

**실패 — 제안:** 표식이 있으면 `DB_PATH`나 `LOG_DIR`이 비어 있거나 절대경로가 아니거나 `require_trusted` 검사에 실패할 때 종료 코드 1로 즉시 거부한다. 기본 경로를 추측하거나 검사 없이 통과시키지 않는다.

## 구현자에게 맡긴 것

출력 문구의 정확한 영문 표현은 기존 출력의 어투를 따른다. 보류 구조의 구체적인 변수명, 질의·함수 분리 방식, 추가 시험의 파일 이름도 구현자에게 맡긴다.
