# 03 --status 실패·타임아웃 작업 로그 경로 표시

- 작업표: [03번](../tasks/2026-12-22-reliability-diagnostics-task.md)
- 설계: [신뢰성·진단성 개선 설계](../designs/2026-12-22-reliability-diagnostics-design.md)의 「검토한 선택지와 고른 이유」 2번, 「정해진 동작」 03번, 「제약」, 「구현자에게 맡긴 것」
- 작업 폴더: `~/workspace/worktree/batch-gate/reliability-diagnostics`
- 브랜치: `fix/reliability-diagnostics`
- 기준 커밋: `e4c977e`
- 선행 작업: 02번

## 변경 목록

아래 함수 분리, 질의·파싱, 출력 형식, 시험 파일 이름은 상위 에이전트가 정했다.  
줄 번호는 기준 커밋 `e4c977e` 기준이다.

### 1. 함수 분리 (`bin/scheduler.sh`)

- `resolve_job_log_root()` 함수를 `job_log_path`(`bin/scheduler.sh:631-633`) 앞에 정의한다.
  - 기존 `bin/scheduler.sh:1060-1072`의 동작을 그대로 옮긴다. `DB_PATH`는 `realpath -m -- "$DB_PATH" && printf '.'`로 정규화하고, 경로 말미의 개행은 기존과 같이 `${CANONICAL_DB_PATH%$'\n.'}`로 보존한다.
  - 정규화한 경로의 `sha256sum` 해시로 `JOB_LOG_ROOT="$LOG_DIR/jobs/${DB_LOG_KEY%% *}"`를 계산한다.
  - 종료 코드: `realpath -m -- "$DB_PATH" && printf '.'`가 실패하면 `1`, `sha256sum`이 실패하면 `2`, 성공하면 `JOB_LOG_ROOT`를 설정하고 `0`이다.
- `--status` 시작부(`bin/scheduler.sh:826` 블록)에서는 `JOB_LOG_ROOT=""; resolve_job_log_root 2>/dev/null || JOB_LOG_ROOT=""`로 호출한다. 실패해도 `--status`의 표준출력과 종료 코드에 영향을 주지 않고 하단 로그 구역만 생략한다.
- 기존 계산 위치(`bin/scheduler.sh:1060-1072`)는 `resolve_job_log_root`를 호출한다. 바로 앞의 `validate_job_executable || exit 1`(`bin/scheduler.sh:1058`)은 건드리지 않는다.  
  종료 코드 `1`·`2`에는 기존과 같은 `log "[Error] ..."` 메시지를 남기고 `exit 1`한다.
  - `1`: `[Error] Failed to resolve database path for job logs: '$DB_PATH'.`
  - `2`: `[Error] Failed to compute job log directory for database '$DB_PATH'.`
- 신뢰 경로 검증 도우미 `trusted_job_log_path "$service" "$job_id"`를 분리한다. 다음 조건을 모두 통과하면 로그 경로를 출력하고 `0`, 아니면 `1`을 반환한다.
  - `[ -n "${JOB_LOG_ROOT:-}" ]`
  - `validate_name "$1" 2>/dev/null`
  - `valid_id "$2"`
  - `[ -f "$FILE" ]`
  - `require_trusted "$FILE" 2>/dev/null`
- `job_log_note`(`bin/scheduler.sh:636-644`)와 `--status`가 모두 `trusted_job_log_path`를 재사용한다. `job_log_note`의 기존 출력(` Job log: <path>`)과 반환값(로그가 없어도 `0`)은 그대로 유지한다.
- `tracked_job_log_note`(`bin/scheduler.sh:646-653`)는 수정하지 않는다(04번 작업의 영역).

### 2. 질의와 행 파싱 (`bin/scheduler.sh:891-954`)

- `QUERY`(`bin/scheduler.sh:891-910`)의 `SELECT` 목록에서 마지막 `replace(replace(j.message, char(10), ' '), char(13), ' ')` 바로 앞에 `j.id`를 추가한다.
- 행 읽기(`bin/scheduler.sh:946`)를 `while IFS='|' read -r _ _ name status proc_state start duration reason job_id msg; do`로 바꾼다. `msg`는 마지막 칸으로 남아 `|` 문자를 계속 흡수한다.

### 3. 출력 구역 (`bin/scheduler.sh:954-963`)

- 기존 6열 표, 닫는 구분선(`bin/scheduler.sh:954`), 시간대 밖 `Total Services: ...` 바닥줄(`bin/scheduler.sh:956-962`)은 한 글자도 바꾸지 않는다.
- 표를 닫는 구분선 뒤(시간대 밖이면 `Total Services: ...` 바닥줄 뒤)에, 표의 행 순서를 그대로 따라 `status`가 `FAILED` 또는 `TIMEOUT`이고 `trusted_job_log_path "$name" "$job_id"`를 통과한 항목만 모은다.
- 모은 항목이 1건 이상일 때만 별도 구역을 빈 줄 없이 이어 출력한다.
  - 구역 머리줄: `Failed/timeout job logs:`
  - 항목 줄: `  <name> (<status>, job #<job_id>): <path>`
  - 항목 줄의 형식 구분자로는 `|`를 쓰지 않는다. 앞에 공백 2칸을 들여 쓰고 `<path>` 앞을 `:`로 구분한다. 기존 시험의 `awk -F ' *[|] *' '/^svc-/'` 정규식과 충돌하지 않게 하기 위해서다.
  - `<path>` 값 자체는 바꾸지 않는다. `LOG_DIR`에 특수 문자가 있어도 그대로 출력한다.
- 모은 항목이 0건이면 구역 머리줄도 출력하지 않는다.

### 4. 시험 등록과 문서

- 새 시험 파일 `tests/test_status_job_logs.sh`를 만들고 실행 권한을 `755`로 둔다.
- `tests/run_all.sh:11-88`의 `TESTS` 배열에 `status_job_logs`를 알파벳순(`smoke_e2e`와 `status_last_check` 사이)으로 등록한다.
- `README.md`의 `# Command Options` 시험 목록(`README.md:529-542`)에 `./tests/test_status_job_logs.sh`를 등록한다.
- `README.md:317-345`(작업표 원문의 `README.md:317-343`과 일치하는 절)의 `Check the Status (--status)` 절을 바뀐 동작과 일치하도록 갱신한다. 필요하면 `README.md:298-307`의 `Read Job Output` 절도 갱신한다.
- 회귀 확인 시험은 `tests/test_status_last_check.sh`, `tests/test_status_outside_window.sh`, `tests/test_status_window_progress.sh`, `tests/test_status_partial_aborted.sh`, `tests/test_job_logs.sh`다.

## 정해진 동작

설계 문서 「정해진 동작」 03번을 따른다. 새 동작은 추가하지 않는다.

- 정상: `JOB_LOG_ROOT` 계산을 함수로 분리해 `--status`에서도 사용한다. 조회 질의의 마지막 `message` 열 바로 앞에 `j.id`를 추가한다. 기존 6열 표와 총계 줄(`Total Services: ...`)은 바꾸지 않는다. 출력 맨 아래의 별도 구역에 `FAILED`·`TIMEOUT` 작업 중 로그 파일이 실제로 존재하고 신뢰 검사를 통과한 항목만 경로를 출력한다. 표시 대상이 하나도 없으면 구역 머리줄도 출력하지 않는다.
- 실패: `JOB_LOG_ROOT` 계산이나 개별 로그 파일의 존재·신뢰 검사에 실패해도 `--status` 전체는 실패하지 않으며 해당 줄 또는 구역만 생략한다. 조회 질의 실패 시 기존 종료 코드 1은 유지한다.

## 시험이 부를 대상과 출력

- 명령은 `bin/scheduler.sh --status`다. 실제 실패 작업 연동에는 `bin/scheduler.sh --service`를 사용한다. 격리 사본에서 실행하며 운영 DB(데이터베이스)는 쓰지 않는다.
- 로그 파일 경로 규칙은 `LOG_DIR/jobs/<sha256>/<service>/job_<id>.log`다. `<sha256>`은 정규화한 DB 절대 경로의 SHA-256(암호화 해시) 값이다. `tests/test_job_logs.sh`의 `job_log_root_for` 함수가 같은 계산을 한다.
- 표시 대상이 있을 때 기존 출력 뒤에 빈 줄 없이 이어 출력하는 형식은 다음과 같다.

```text
Failed/timeout job logs:
  <name> (<status>, job #<job_id>): <path>
```

## 먼저 쓸 시험

`tests/test_status_job_logs.sh`에 다음 5개 시나리오를 먼저 쓴다.  
구현 전(Red 단계)의 기대 결과는 다음과 같이 구분한다.

- 구현 전 실패: 1번, 2번, 3b 혼합, 4번의 스텁 미적용 대조, 5번. 구역 출력이 아직 없기 때문이다.
- 구현 전 통과: 3a, 3b 단독, 4번의 스텁 적용 격리. 기존 동작 유지·회귀 보호를 확인한다.

1. 시간대 안, 상태 혼합과 `|`가 포함된 메시지
   - 입력: 다음 서비스를 두고 `--status`를 실행한다.
     - `FAILED`: 실제 신뢰 로그 파일 있음, 메시지에 `|` 포함
     - `TIMEOUT`: 실제 신뢰 로그 파일 있음
     - `COMPLETED`: 로그 파일 있음
     - `ORPHANED`: 로그 파일 있음
     - `FAILED`: 로그 파일 없음
     - `RUNNING`: 실제 신뢰 로그 파일 있음(`bin/scheduler.sh:728-734`가 실행 전에 로그 파일을 생성한다)
   - 기대:
     - 종료 코드 0. 기존 6열 표와 `|`가 포함된 메시지가 그대로 출력된다.
     - 표를 닫는 구분선 뒤에 `Failed/timeout job logs:` 머리줄과, 로그 파일이 있는 `FAILED`·`TIMEOUT` 2건만 표 순서대로 `  <name> (<status>, job #<id>): <path>` 형식으로 출력된다.
     - `COMPLETED`, `ORPHANED`, `RUNNING`, 로그 없는 `FAILED`는 구역에 나오지 않는다.
2. 시간대 밖, `Total Services` 바닥줄 뒤 위치
   - 입력: 시간대 밖에서 신뢰 로그 파일이 있는 `FAILED` 작업을 두고 `--status`를 실행한다.
   - 기대: `Total Services: ...` 바닥줄이 그대로 유지되고, 그 **뒤**에 `Failed/timeout job logs:`와 항목 줄이 출력된다.
3. 표시 대상 0건 및 개별 신뢰 검사 실패
   - 3a. `COMPLETED`·미실행(`WAITING`/`NOT RUN`) 및 로그 파일이 없는 `FAILED`·`TIMEOUT`만 있을 때 `--status`는 종료 코드 0이고 구역 머리줄이 출력되지 않는다.
   - 3b. `FAILED` 로그 파일이 심볼릭 링크이거나 그룹·타인 쓰기 권한(`chmod go+w`) 등으로 `require_trusted`에 실패할 때:
     - 유일한 `FAILED` 항목이면 `--status`는 종료 코드 0을 유지하고 구역 머리줄까지 생략한다.
     - 다른 정상 신뢰 로그 파일이 있는 `FAILED`/`TIMEOUT` 항목과 함께 있으면 `--status`는 종료 코드 0을 유지하고 신뢰 검사에 실패한 줄만 생략하며 정상 항목은 출력한다. 정상 항목이 출력되었는지 확인하는 긍정 단언은 필수다.
4. `JOB_LOG_ROOT` 계산 실패 격리
   - 준비: 먼저 실제 도구로 경로를 계산해 신뢰 로그 파일이 있는 `FAILED` 작업을 만든다.
   - 스텁 미적용 대조: 스텁(시험용 대체 명령) 없이 `--status`를 실행해 `Failed/timeout job logs:` 구역이 표시됨을 확인한다.
   - 스텁 적용 격리: `PATH` 앞단에 스텁을 두고 다음 두 경우를 **각각** 검증한다. 스텁은 `--status` 호출 한 줄에만 적용해 다른 명령에 새지 않게 한다.
     - 종료 코드 1로 실패하는 `realpath` 스텁
     - 종료 코드 1로 실패하는 `sha256sum` 스텁
   - 스텁 적용 시 기대(두 경우 모두): 종료 코드 0. 기존 표와 요약이 유지되고 `Failed/timeout job logs:` 구역만 생략된다. 오류 메시지는 표준출력에 섞이지 않는다.
5. 실제 `--service` 실패 작업 연동
   - 입력: `--service`로 실제로 실패하는(`exit 7` 등) 작업을 실행해 실제 경로 규칙(`LOG_DIR/jobs/<sha256>/<service>/job_<id>.log`)의 로그 파일을 만든 뒤 `--status`를 실행한다.
   - 전제: `--service` 대상 서비스는 `is_active=1`이어야 `--status` 표에 나타난다.
   - 기대: 해당 실제 로그 경로가 `Failed/timeout job logs:` 아래에 표시된다.

## 검증

작업표 03번의 검증 항목:

- `JOB_LOG_ROOT` 계산을 함수로 분리해 `--status`에서도 사용
- 조회 쿼리의 마지막 `message` 열 바로 앞에 `j.id`를 추가하고, `message`에 `|`가 있어도 마지막 칸이 흡수하는 열 순서를 유지
- 출력 맨 아래(표를 닫는 구분선 뒤, 시간대 밖에서는 `Total Services` 바닥줄 뒤)의 별도 구역에 `FAILED`·`TIMEOUT` 작업 중 로그 파일이 실제로 존재하고 신뢰 검사를 통과한 항목만 경로를 출력(`job_log_note` 규칙 재사용)
- 표시 대상이 하나도 없으면 구역 머리줄도 출력하지 않음
- `JOB_LOG_ROOT` 계산이나 개별 로그 파일의 존재·신뢰 검사에 실패해도 `--status` 전체는 실패하지 않고 해당 줄 또는 구역만 생략
- `README.md:317-345`(작업표 원문의 `README.md:317-343`과 일치)가 바뀐 동작과 일치
- 기존 6열 표와 총계 줄(`Total Services: ...`)은 변경하지 않음(기존 출력 정규식·줄 수 시험 통과, 구현 뒤 독립 검토의 변경분 확인)
- 해당 시험과 `bash tests/run_all.sh` 통과

실행 명령은 `bash tests/test_status_job_logs.sh`, `bash tests/test_status_last_check.sh`, `bash tests/test_status_outside_window.sh`, `bash tests/test_status_window_progress.sh`, `bash tests/test_status_partial_aborted.sh`, `bash tests/test_job_logs.sh`, `bash tests/run_all.sh`다.  
시험은 샌드박스 밖에서 실행한다.  
샌드박스 안에서는 `/tmp` 소유자 검사에 걸려 스크립트가 시작을 거부한다.

## 제약과 하지 않을 것

- Bash 스크립트와 SQLite3(WAL, 미리 쓰기 로그) 구성을 유지하고 SQLite 데이터베이스 스키마는 바꾸지 않는다(설계 문서 「제약」).
- `tracked_job_log_note`와 다른 작업(04~06번)의 영역은 수정하지 않는다.
- 표에 열을 추가하거나 `Message` 칸에 경로를 덧붙이지 않는다(설계 문서 「검토한 선택지와 고른 이유」 2번).
- 기존 2026-12-18 설계의 제외 항목인 작업 정리 병렬화, 실패 알림·종료 훅, 지속적 통합(CI) 도입, `23:59` 시험 방식 일괄 변경은 계속 하지 않는다.
