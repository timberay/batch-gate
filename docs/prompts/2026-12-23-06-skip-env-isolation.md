# 06 스케줄러 경유 `db_query.sh`의 `.env` 재파싱 격리

- 작업표: [06번](../tasks/2026-12-22-reliability-diagnostics-task.md)
- 설계: [신뢰성·진단성 개선 설계](../designs/2026-12-22-reliability-diagnostics-design.md)의 「정해진 동작」 06번, 「제약」, 「구현자에게 맡긴 것」
- 작업 폴더: `~/workspace/worktree/batch-gate/reliability-diagnostics`
- 브랜치: `fix/reliability-diagnostics`
- 기준 커밋: `ab9673c`
- 선행 작업: 05번

## 변경 목록

아래 변수·함수 이름, 값 계약, 처리 순서, 시험 방식과 시험 파일 이름은 상위 에이전트와 `reasoner`가 정했다.  
줄 번호는 기준 커밋 `ab9673c` 기준이다.

DB는 데이터베이스, CLI는 명령줄 인터페이스다.  
"표식"은 `db_query.sh`에 `.env` 생략을 알리는 환경변수 `BATCH_GATE_SKIP_ENV`와, 이를 받아 만드는 비공개 셸 변수 `_BATCH_GATE_SKIP_ENV_INTERNAL`을 뜻한다.

### 1. 표식 해석 (`bin/db_query.sh:38-41`, `:60`)

- `source "$COMMON_SH"` 직전에 다음을 순서대로 수행한다.
  - `declare -r` 단독 선언은 `allexport`(`SHELLOPTS=allexport`, `set -a`) 환경에서 `-x`(내보내기) 속성이 붙으므로 다음 순서로 명시한다.

    ```bash
    unset -v _BATCH_GATE_SKIP_ENV_INTERNAL 2>/dev/null || true
    if [ "${BATCH_GATE_SKIP_ENV-}" = "1" ]; then
        _BATCH_GATE_SKIP_ENV_INTERNAL=1
        export -n _BATCH_GATE_SKIP_ENV_INTERNAL
        declare -r _BATCH_GATE_SKIP_ENV_INTERNAL
    fi
    ```

  - 첫 줄의 `unset -v`는 외부에서 같은 이름을 `export`해 넘겼더라도 `-x` 속성을 먼저 지운다.
- 값 계약: 정확히 `"1"`일 때만 `.env` 생략이 활성화된다. 미설정·빈 값·`0`·`false`·`yes`·`" 1 "`은 표식 없음으로 보아 기존 `.env` 신뢰 검사·파싱 경로를 탄다. 값이 다르다는 이유로 오류 거부를 하지는 않는다.
- 첫 번째 질의 인자 계약(`$1`, `:60`)은 그대로 유지한다.
- 파일명 비교(`BASH_SOURCE`)를 쓰지 않는다. 그래야 `tests/test_db_failure_recovery.sh:52-55`·`tests/test_status_window_progress.sh:78`처럼 격리 사본에서 `db_query.real.sh`·`db_query_real.sh`로 복사·호출해도 정상 동작한다.

### 2. 표식 검사와 `.env` 생략 (`bin/common.sh:137-220`, 주석 `:180`, `:266-270`)

- 비공개 속성 검사 도우미 `skip_env_active()`를 둔다. 판정식은 다음과 같다.

  ```bash
  [[ "${_BATCH_GATE_SKIP_ENV_INTERNAL-}" == "1" ]] && [[ "${_BATCH_GATE_SKIP_ENV_INTERNAL@a}" == *r* ]] && [[ "${_BATCH_GATE_SKIP_ENV_INTERNAL@a}" != *x* ]]
  ```

  - 외부 프로세스는 환경변수로 `-r`(읽기 전용)을 주입하거나 `-x`를 뺄 수 없다. 따라서 `bin/db_query.sh` 이외의 진입점(`bin/migrate_db.sh`·`bin/monitor.sh`·`bin/scheduler.sh`)에서는 `BATCH_GATE_SKIP_ENV=1`이나 `env _BATCH_GATE_SKIP_ENV_INTERNAL=1`을 넘겨도 `.env` 생략이 활성화되지 않는다.
- `load_env`(`:137-193`)는 `:139`의 신뢰 검사를 분리한다.
  - 스크립트 5개 신뢰 검사(`require_trusted "$PROJECT_ROOT"/bin/{common,monitor,db_query,migrate_db,scheduler}.sh || return 1`)는 표식 유무와 무관하게 **항상** 수행한다.
  - `skip_env_active`가 참이면 `.env`의 `require_trusted`와 `.env` 읽기·파싱만 생략하고 `return 0`한다.
  - `skip_env_active`가 거짓이면 기존대로 `require_trusted "$env_file"`과 `.env` 파싱·환경변수 우선 적용을 수행한다.
- `resolve_paths`(`:196-217`)는 두 경로로 분리한다.
  - `skip_env_active`가 참일 때:
    - 기본값(`data/scheduler.db`, `logs`)을 추측하지 않고, 상대경로에 `$PROJECT_ROOT`를 붙이지 않으며, `JOB_EXECUTABLE` 정규화도 하지 않는다.
    - `DB_PATH`와 `LOG_DIR` 각각이 비어 있지 않고 절대경로(`/*`)인지만 먼저 검사한다. 하나라도 어긋나면 `[Error]` 메시지를 stderr(표준 오류)에 출력하고 즉시 `return 1`로 거부한다. `db_query.sh`는 종료 코드 `1`로 끝나며 파일을 만들거나 바꾸지 않는다.
    - 경로 검사를 통과하면 바로, 매번 `require_trusted "$DB_PATH" "$DB_PATH"-{wal,shm,journal} "$LOG_DIR/" || return 1`을 수행한다.
  - `skip_env_active`가 거짓일 때: 기존 정규화·`export`·`require_trusted` 동작을 그대로 유지한다.
- 주석을 갱신한다.
  - `bin/common.sh:180`: 자식 스크립트 중 `.env`를 다시 읽는 경우를 기준으로 반영한다.
  - `bin/common.sh:266-270`: `scheduler.sh` 경유 `db_query.sh`는 `.env` 재파싱을 생략하고, 단독 `db_query.sh`는 여전히 읽는다는 점을 반영한다.

### 3. 래퍼 함수 (`bin/scheduler.sh:73-84`)

`$DB_QUERY` 호출의 참조 위치는 `:1084`, `:1180`, `:1229`, `:1254`, `:1353`, `:1595` 등이다. 함께 확인할 위치는 작업 프로세스 실행 `:882`, `--no-run` 검사 `:984`, 기동 마이그레이션 `:1381`이다.

- `source "$COMMON_SH"` 전(`:73` 부근)에 `unset -v BATCH_GATE_SKIP_ENV _BATCH_GATE_SKIP_ENV_INTERNAL`을 둔다. 외부 호출자가 `BATCH_GATE_SKIP_ENV=1 ./bin/scheduler.sh`로 실행해도 `scheduler.sh` 자신은 `.env`를 읽는다. 기동 마이그레이션(`bin/migrate_db.sh`, `:1381`)과 작업 프로세스(`JOB_EXECUTABLE`, `:882`)에는 표식이 상속되지 않는다.
- `validate_settings` 통과 및 `monitor.sh` 소싱(불러오기) 뒤의 `:83` 자리에서 기존 `DB_QUERY="$PROJECT_ROOT/bin/db_query.sh"`를 다음으로 교체한다.

  ```bash
  DB_QUERY_BIN="$PROJECT_ROOT/bin/db_query.sh"
  run_db_query() {
      BATCH_GATE_SKIP_ENV=1 "$DB_QUERY_BIN" "$@"
  }
  DB_QUERY=run_db_query
  ```

- `BATCH_GATE_SKIP_ENV`는 `export`하지 않고 `run_db_query` 호출 단위 인라인 환경변수로만 전달한다.
- `DB_PATH`와 `LOG_DIR`은 함수 정의 시점에 고정하지 않고 호출 시점의 현재 환경변수 값을 그대로 쓴다. `--no-run` 뒤 `DB_PATH`를 바꾸는 `tests/test_window_end_drain.sh:99` 등과 호환된다.
- `"$DB_QUERY"`를 호출하는 모든 실행 방식(상주 주 루프·`--service`·`--status`·`--init`·`--purge-all`·`--no-run`)에 일괄 적용한다.
- `bin/migrate_db.sh` 호출(`:1381`)은 표식 없이 실행한다. 기동 마이그레이션은 `.env`를 계속 읽고 검사한다.

### 4. 바꾸지 않는 스크립트

`bin/migrate_db.sh`와 `bin/monitor.sh`는 바꾸지 않는다. 두 스크립트는 표식과 외부에서 내보낸 내부 변수를 모두 무시한다.

### 5. 문서와 기존 시험

- `README.md:426-429`(「Changing the Rules」 절)에 다음을 반영한다.
  - 스케줄러 실행 중 `.env`를 편집해 문법·권한 오류가 생겨도, 이미 실행 중인 스케줄러와 수동 `--service` 실행의 DB 질의는 영향받지 않는다. 새 `.env`는 다음 시작부터 적용된다.
  - 외부 단독 호출자가 `BATCH_GATE_SKIP_ENV=1`을 지정하면 호출자 선택으로 `.env`를 생략한다. 이때 절대경로 `DB_PATH`·`LOG_DIR`과 신뢰 검사는 필수다. 이 내용은 간결하게 적는다.
- `tests/test_input_validation.sh:172`의 주석이 바뀐 맥락(단독 `db_query.sh` 기준)에 맞는지 확인하고 필요하면 갱신한다. 기존 단언(`:173-176`)은 그대로 둔다.
- 다음 기존 시험은 회귀 없이 통과해야 한다.
  - `tests/test_status_window_progress.sh`
  - `tests/test_status_job_logs.sh`
  - `tests/test_window_end_drain.sh`
  - `tests/test_input_validation.sh`
  - `tests/test_path_trust.sh`
  - `tests/test_db_failure_recovery.sh`
  - `tests/test_cli_options.sh`
  - `tests/test_manual_run_recovery.sh`
  - `tests/test_service_option.sh`
  - `tests/test_init_semantics.sh`
  - `tests/test_purge_with_in_flight.sh`

### 6. 새 시험 등록

- 새 시험 파일 `tests/test_skip_env_isolation.sh`를 만들고 실행 권한을 `755`로 둔다.
- `tests/run_all.sh:76-77`의 `sigterm_mid_window`와 `smoke_e2e` 사이에 `skip_env_isolation`을 등록한다.
- `README.md:585-589`의 `# Code Quality` 목록에 `./tests/test_skip_env_isolation.sh`를 등록한다. 위치는 목록 끝(`:589`) 뒤, 코드 블록 닫는 줄(`:590`) 앞이다.

## 정해진 동작

설계 문서 「정해진 동작」 06번을 따른다. 새 동작은 추가하지 않는다.

- 정상: 스케줄러를 거친 `db_query.sh` 호출은 `.env` 신뢰 검사와 파싱만 생략한다. 스크립트·DB·부속 파일·로그 경로의 `require_trusted` 검사는 매번 수행한다. 표식 없이 실행하는 단독 `db_query.sh`·`migrate_db.sh`와 스케줄러 기동 마이그레이션은 기존대로 `.env`를 읽고 검사한다. 작업 프로세스에는 표식을 상속하지 않는다.
- 외부 지정: 외부 단독 호출자가 `bin/db_query.sh`에 `BATCH_GATE_SKIP_ENV=1`을 지정하면 `.env`를 읽지 않는다. 표식은 호출자 인증용 보안 경계가 아니라 호출자 자신의 선택이다.
- 실패: 표식이 활성화된 상태에서 `DB_PATH`나 `LOG_DIR`이 비어 있거나, 절대경로가 아니거나, `require_trusted` 검사에 실패하면 종료 코드 `1`로 즉시 거부한다. 기본 경로를 추측하거나 검사 없이 통과시키지 않는다.

## 시험이 부를 대상과 출력

- 대상은 격리 사본의 `bin/db_query.sh`, `bin/scheduler.sh`, `bin/migrate_db.sh`, `bin/monitor.sh`와 `run_db_query` 함수다. 운영 DB는 쓰지 않는다.
- 새 시험 `tests/test_skip_env_isolation.sh`는 `test_helper.sh`를 불러온 직후 `pin_resource_readings`를 호출한다.
- 거부 시 출력은 stderr의 `[Error]` 머리말이다. 영문 문구는 기존 출력의 어투를 따른다(설계 문서 「구현자에게 맡긴 것」).

## 먼저 쓸 시험

`tests/test_skip_env_isolation.sh`에 다음 7개 시나리오를 먼저 쓴다.  
구현 전(Red 단계)의 기대 결과는 다음과 같이 구분한다.

- 구현 전 실패: 1번, 2번(깨진 `.env`가 실행 중인 DB 질의를 실패시킴), 3번(`run_db_query` 미정의), 4번(표식 `1`의 `.env` 생략 미구현), 6번(`BATCH_GATE_SKIP_ENV=1`로 기동하면 값이 `JOB_EXECUTABLE`에 그대로 상속됨), 7번 (a)·(b)(표식 활성 시의 엄격 경로 거부 미구현).
- 구현 전 통과(회귀 보호): 5번(다른 진입점은 지금도 `.env`를 검사함), 7번 (c)(기존 `require_trusted` 검사 유지).

1. 상주 주 루프 실행 중 `.env` 파손 격리
   - 입력: 스케줄러가 기동해 작업을 시작한 뒤 `.env`에 문법 오류(`BAD LINE`)와 권한 오류(`chmod 666`)를 차례로 주입한다.
   - 기대: 작업 완료(`COMPLETED`)와 주기 종료(`COMPLETED`)가 정상 기록된다.
2. 장시간 `--service` 수동 실행 중 `.env` 파손 격리
   - 입력: `--service` 작업 실행 중 `.env`에 문법 오류와 권한 오류(`chmod 666`)를 주입한다.
   - 기대: 종료 후 DB에 `status='COMPLETED'`와 `end_time IS NOT NULL`이 실제로 기록된다. 종료 코드만 보지 않고 DB 행을 독립적으로 조회해 단언한다.
3. 실행 방식별 표식 전달, `DB_PATH` 변경, 래퍼 호환
   - 입력: `--status`·`--init`·`--purge-all`, `--no-run` 뒤 `DB_PATH` 변경, `db_query.sh` 교체 래퍼(`db_query_real.sh`, `$1` 질의 계약).
   - 기대: 모든 모드에서 `run_db_query`가 `BATCH_GATE_SKIP_ENV=1`을 인라인으로 전달하고 호출 시점의 변경된 `DB_PATH`를 쓴다. `db_query.sh` 사본·교체(`$1` 계약)와 충돌하지 않는다.
4. 외부 단독 `db_query.sh`의 표식 동작과 값 계약
   - 입력: `.env`가 문법·권한 오류로 깨진 상태에서 절대경로이고 신뢰 가능한 `DB_PATH`·`LOG_DIR`로 단독 `bin/db_query.sh 'SELECT 1;'`을 호출한다.
   - 기대: `BATCH_GATE_SKIP_ENV=1`이면 종료 코드 `0`, 출력 `1`이다. 표식 미설정·빈 값·`0`·`false`·`yes`·`" 1 "`은 모두 기존 `.env` 검사를 타서 종료 코드 `1`로 실패한다.
   - 기대(정상 `.env`): 표식 미설정·빈 값·`0`·`false`·`yes`·`" 1 "`은 모두 종료 코드 `0`·출력 `1`로 통과함도 함께 단언한다. 값 자체를 오류로 거부하는 잘못된 구현을 걸러내기 위해서다.
   - 입력(`allexport`·외부 내부 변수 주입): 깨진 `.env`에서 `env SHELLOPTS=allexport BATCH_GATE_SKIP_ENV=1 ./bin/db_query.sh 'SELECT 1;'`과 `env _BATCH_GATE_SKIP_ENV_INTERNAL=1 BATCH_GATE_SKIP_ENV=1 ./bin/db_query.sh 'SELECT 1;'`을 호출한다.
   - 기대: 둘 다 종료 코드 `0`·출력 `1`로 성공한다(`unset -v` + `export -n` + `declare -r` 검증).
   - 기대(표식 없는 내부 변수): 깨진 `.env`에서 `env _BATCH_GATE_SKIP_ENV_INTERNAL=1 ./bin/db_query.sh 'SELECT 1;'`을 호출하면 종료 코드 `1`로 실패한다.
5. 다른 진입점의 표식 무시와 기동 마이그레이션
   - 입력: 깨진 `.env`에서 `BATCH_GATE_SKIP_ENV=1` 또는 `env _BATCH_GATE_SKIP_ENV_INTERNAL=1`을 붙여 단독 `bin/migrate_db.sh`·`bin/monitor.sh`·`bin/scheduler.sh`를 호출한다. `bin/monitor.sh`는 실행 권한이 없으므로(`100644`, `tests/test_path_trust.sh:46` 참조) `bash bin/monitor.sh`로 호출한다.
   - 기대: 모두 `.env`를 검사해 종료 코드 `1`로 거부한다.
   - 기동 마이그레이션 검증: 처음부터 깨진 `.env`로 `scheduler.sh`를 띄우면 `:76`에서 멈춰 `:1381`에 도달하지 않는다. 따라서 격리 사본의 `bin/migrate_db.sh`를 신뢰 가능한 래퍼(`chmod 755`)로 교체하고(원본은 `bin/migrate_db.real.sh`) 다음을 검증한다.
     - 정상 `.env`로 `scheduler.sh`를 기동한다.
     - 래퍼가 `:1381`에서 호출될 때 환경에 `BATCH_GATE_SKIP_ENV`가 미설정임을 기록하고, 그 시점에 `.env`를 파손한 뒤 `migrate_db.real.sh`를 실행한다.
     - `migrate_db.real.sh`가 깨진 `.env`로 종료 코드 `1`을 반환하고 스케줄러 기동이 중단됨을 단언한다.
6. `BATCH_GATE_SKIP_ENV` 미내보내기와 `JOB_EXECUTABLE` 미상속
   - 입력: 정상 `.env`에서 스케줄러를 `BATCH_GATE_SKIP_ENV=1` 환경으로 기동하고, 자동 실행과 수동(`--service`) 실행을 모두 수행한다.
   - 기대: `scheduler.sh` 내부에서 `BATCH_GATE_SKIP_ENV`가 `export`되지 않고, `JOB_EXECUTABLE` 환경에 `BATCH_GATE_SKIP_ENV`가 설정되지 않는다. `env` 기록 파일로 확인한다.
   - 입력·기대(두 변수 동시 지정): `BATCH_GATE_SKIP_ENV=1 _BATCH_GATE_SKIP_ENV_INTERNAL=1` 환경으로 기동했을 때도 두 변수 모두 `scheduler.sh` 내부에서 `export`되지 않고 `JOB_EXECUTABLE` 환경에 설정되지 않음을 함께 확인한다.
7. 표식 활성 시 엄격 거부
   - 입력: `BATCH_GATE_SKIP_ENV=1 ./bin/db_query.sh 'SELECT 1;'`
   - (a)·(b) 전제: 격리 사본의 기본 경로(`$PROJECT_ROOT/data/scheduler.db`와 `$PROJECT_ROOT/logs`)에 유효한 초기화된 DB와 디렉터리를 미리 만들어 둔 상태에서, 정상 `.env`(또는 `.env` 없음)로 실행한다. 그래야 구현 전에는 기본 경로 추측·상대경로 보정으로 성공(Red 실패)하고, 구현 후에는 미설정·빈 값·상대경로(`data/scheduler.db`, `logs`)가 종료 코드 `1`·`[Error]`·파일 무변경으로 거부됨이 검증된다.
   - (a) `DB_PATH`가 미설정·빈 값·상대경로(`data/scheduler.db`)이면 거부한다.
   - (b) `LOG_DIR`이 미설정·빈 값·상대경로(`logs`)이면 거부한다.
   - (c) 스크립트(`bin/db_query.sh` 등)의 `chmod go+w`, `DB_PATH` 심볼릭 링크 또는 `chmod go+w`, `-wal`/`-shm`/`-journal`의 `chmod go+w`, `LOG_DIR` 심볼릭 링크·`chmod go+w`·공유 디렉터리 자체 또는 공유 디렉터리 아래의 미생성·비공개(700)가 아닌 디렉터리이면 거부한다.
   - 기대: 모두 종료 코드 `1`, `[Error]` 출력, 파일 생성·변경 없음.

## 검증

작업표 06번의 검증 항목:

- `validate_settings` 통과 뒤 `DB_QUERY`를 래퍼 함수로 감싸 호출 단위 인라인 환경변수 표식(`BATCH_GATE_SKIP_ENV=1`)을 붙여 `db_query.sh` 실행
- 상주 주 루프·`--service`·`--status`·`--init`·`--purge-all` 모두에 적용
- 장시간 `--service` 수동 실행 도중 `.env`가 깨져도 종료 결과가 기록됨
- 래퍼는 호출 시점의 현재 `$DB_PATH`를 사용(`--no-run` 뒤 `DB_PATH`를 바꾸는 기존 시험 통과)
- 첫 번째 질의 인자 계약 유지
- 표식이 있으면 `.env` 검사·파싱만 생략하고 스크립트·DB·부속 파일·로그 경로의 `require_trusted` 검사는 매번 수행
- 표식 없는 `db_query.sh`·`migrate_db.sh` 단독 CLI와 스케줄러 기동 마이그레이션은 기존대로 `.env`를 읽고 검사
- 외부 단독 호출자가 표식을 지정하면 `.env`를 읽지 않으며, 이를 확인하는 외부 표식 주입 시험 추가
- 표식이 있을 때 `DB_PATH`나 `LOG_DIR`이 비어 있거나 절대경로가 아니거나 `require_trusted` 검사에 실패하면 종료 코드 `1`로 즉시 거부
- `README.md`에 표식 동작과 수동 실행을 포함한 보호 범위를 반영
- 표식을 `export`하지 않고 작업 프로세스(`JOB_EXECUTABLE`)에 상속하지 않으며, `migrate_db.sh` 등 다른 진입 스크립트는 표식을 무시하고, 기본 경로를 추측하지 않음(작업 프로세스 미상속 시험, 구현 뒤 독립 검토의 변경분 확인)
- 해당 시험과 `bash tests/run_all.sh` 통과

실행 명령은 `bash tests/test_skip_env_isolation.sh`, `bash tests/test_status_window_progress.sh`, `bash tests/test_status_job_logs.sh`, `bash tests/test_window_end_drain.sh`, `bash tests/test_input_validation.sh`, `bash tests/test_path_trust.sh`, `bash tests/test_db_failure_recovery.sh`, `bash tests/test_cli_options.sh`, `bash tests/test_manual_run_recovery.sh`, `bash tests/test_service_option.sh`, `bash tests/test_init_semantics.sh`, `bash tests/test_purge_with_in_flight.sh`, `bash tests/run_all.sh`다.  
시험은 샌드박스 밖에서 실행한다.  
샌드박스 안에서는 `/tmp` 소유자 검사에 걸려 스크립트가 시작을 거부한다.

## 제약과 하지 않을 것

- Bash 스크립트와 SQLite3(WAL, 미리 쓰기 로그) 구성을 유지하고 DB 스키마는 바꾸지 않는다(설계 문서 「제약」).
- `bin/migrate_db.sh`와 `bin/monitor.sh`는 바꾸지 않는다.
- 첫 번째 질의 인자 계약을 바꾸지 않는다.
- `BATCH_GATE_SKIP_ENV`를 `export`하지 않는다.
- 표식이 활성화된 경로에서 기본 `DB_PATH`·`LOG_DIR`을 추측하지 않는다.
- `README.md`는 「Changing the Rules」 절(`:426-429`)과 시험 목록(`:585-589`)만 갱신한다.
- 기존 2026-12-18 설계의 제외 항목인 작업 정리 병렬화, 실패 알림·종료 훅, 지속적 통합(CI) 도입, `23:59` 시험 방식 일괄 변경은 계속 하지 않는다.
