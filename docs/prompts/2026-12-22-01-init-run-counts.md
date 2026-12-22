# 01 --init 강제 종료 시 주기 집계 누락 수정

- 작업표: [01번](../tasks/2026-12-22-reliability-diagnostics-task.md)
- 설계: [신뢰성·진단성 개선 설계](../designs/2026-12-22-reliability-diagnostics-design.md)의 「정해진 동작」 01번, 「검토한 선택지와 고른 이유」 1번, 「제약」, 「구현자에게 맡긴 것」
- 작업 폴더: `~/workspace/worktree/batch-gate/reliability-diagnostics`
- 브랜치: `fix/reliability-diagnostics`
- 기준 커밋: `f2d11cd`
- 선행 작업: 없음

## 변경 목록

- `bin/scheduler.sh:1012-1020`의 `--init` 단일 트랜잭션 안에 있는 `UPDATE runs` 문(`:1019`)에 `run_close`(`bin/scheduler.sh:476-483`)와 동일한 집계 4열(`completed_count`, `failed_count`, `timeout_count`, `orphaned_count`) 갱신을 추가한다. `SELECT changes();`(`:1018`)는 `UPDATE jobs` 직후 위치를 그대로 유지해 `RUNNING_JOBS` 반환 건수가 바뀌지 않게 한다. `run_close`를 별도로 호출해 트랜잭션을 쪼개지 않는다.
- `bin/scheduler.sh:992-995`, `:1005-1011`의 `--init` 설명 주석을 점검하고, 집계 갱신 동작과 어긋나지 않게 필요하면 보완한다.
- 새 시험 파일 `tests/test_init_run_counts.sh`를 만들고 `tests/run_all.sh:11-86`의 `TESTS` 배열에 `init_run_counts`를 알파벳순으로 등록하며 `README.md:483-569`의 시험 목록에도 등록한다.
- 참조·회귀 확인 시험은 `tests/test_init_semantics.sh`, `tests/test_init_with_in_flight.sh`, `tests/test_purge_with_in_flight.sh:220-228`(트리거 주입 롤백 참조), `tests/test_status_partial_aborted.sh:187-212`다. 마지막 파일은 집계를 직접 삽입하는 경로를 참조하며 기존 단언을 유지한다.

## 정해진 동작

설계 문서 「정해진 동작」 01번을 따른다. 새 동작은 추가하지 않는다.

- 정상: 구현 전에 격리 사본에서 `--init` → `--status` 오표시를 먼저 재현한다(새 시험을 구현 전에 실행해 실패하는 것으로 확인한다). `bin/scheduler.sh:1012-1020`의 기존 단일 트랜잭션 안에서 고아 작업 전환 직후 `run_close`(`:476-483`)와 동일한 집계 4열을 함께 갱신한다. `run_close`를 별도로 호출해 트랜잭션을 쪼개지 않는다. 기존 변경 건수 조회(`RUNNING_JOBS`)와 전체 취소 동작을 유지한다. 실제 `--init` → `--status` 머리줄(`:842-845`, `:926-928`) 집계를 검증하는 시험을 추가한다.
- 실패: 트랜잭션이 실패하면 기존과 같이 전체를 롤백하고 종료 코드 1로 끝난다.

## 시험이 부를 대상과 출력

이 절의 명령과 출력 형식은 상위 에이전트가 정했다.

- 명령은 `bin/scheduler.sh --init`과 `bin/scheduler.sh --status`다. 격리 사본에서 실행하며 운영 데이터베이스는 쓰지 않는다. `tests/test_status_outside_window.sh:7-8`·`tests/test_status_partial_aborted.sh:21-22`처럼 `TZ`로 시각대를 고정해 시험 자료 생성과 명령 호출에 같은 `TZ`를 쓴다.
- `--status` 머리줄 형식은 기존 그대로 `Run #<id> [ABORTED, trigger=auto] ... | <done>/<total> done (C=<c> F=<f> T=<t> O=<o>)`다(`bin/scheduler.sh:842-845`, `:926-928`).

## 먼저 쓸 시험

`tests/test_init_run_counts.sh`에 다음 4개 시나리오를 먼저 쓴다. 시나리오는 모든 동작과 1:1로 대응한다. 1·2번 시나리오는 구현 전에 실패(오표시 재현)하고, 3·4번 시나리오는 기존 동작 유지·회귀 보호이므로 구현 전에도 통과한다.

1. 혼합 상태의 열린 주기에서 `--init` → `--status` 오표시 재현 및 정상 집계 검증
   - 입력: 활성 서비스 5개, 열린 주기(`status='RUNNING'`)에 `COMPLETED` 1건·`FAILED` 1건·`TIMEOUT` 1건·`ORPHANED` 1건·`RUNNING` 1건(총 5건)을 넣고 `--init`을 실행한다. 이 열린 주기의 `runs.total_services=5`, `triggered_by='auto'`로 둔다. 대상 주기가 아닌 다른 종료 주기(`status='COMPLETED'`, `run_id`가 다름)는 `--status` 머리줄(`ORDER BY id DESC LIMIT 1`)이 대상 주기를 표시하도록 대상 열린 주기보다 먼저 삽입(더 작은 `id`)한다. 다른 종료 주기의 작업 1건과 수동 작업(`run_id IS NULL`) 1건은 집계 대상 상태(`COMPLETED`)로 넣고, `UPDATE jobs` 범위 확인용 수동 `RUNNING` 작업 1건도 함께 넣는다.
   - 기대: 종료 코드 0. 로그에 `1 jobs in run #<id> were still RUNNING in the DB. Marked them ORPHANED.`와 `Run #<id> marked ABORTED.`가 포함된다. 데이터베이스의 `runs` 행은 `status='ABORTED'`, `completed_count=1`, `failed_count=1`, `timeout_count=1`, `orphaned_count=2`다. 직후 `--status` 출력 머리줄에 `5/5 done (C=1 F=1 T=1 O=2)`가 포함된다. 구현 전에는 `0/5 done (C=0 F=0 T=0 O=0)`로 실패해야 한다. `--init` 뒤 대상 주기 집계에 다른 종료 주기의 작업과 수동 작업이 합산되지 않고, 기존 종료 주기 행과 수동 작업 행이 모두 변하지 않았는지 확인한다(`WHERE run_id=$OPEN_RUN` 누락 회귀 차단).
2. 실행 중(`RUNNING`) 작업이 0건인 열린 주기
   - 입력: 활성 서비스 3개, `COMPLETED` 2건·`FAILED` 1건인 열린 주기(`runs.total_services=3`, `triggered_by='auto'`)에서 `--init`을 실행한다.
   - 기대: 종료 코드 0. `were still RUNNING` 경고가 없다(기존 변경 건수 조회 0 유지). 데이터베이스의 `runs` 집계는 `completed_count=2`, `failed_count=1`, `timeout_count=0`, `orphaned_count=0`이다. `--status` 머리줄에 `3/3 done (C=2 F=1 T=0 O=0)`가 포함된다. 구현 전에는 `0/3 done (C=0 F=0 T=0 O=0)`로 실패해야 한다.
3. 열린 주기가 없는 상태
   - 입력: 열린 주기 없이 `--init`을 실행한다.
   - 기대: 종료 코드 0, `No in-flight run to abort.` 출력, 기존 종료 주기의 상태·집계는 바뀌지 않는다.
4. 트랜잭션 실패 시 전체 롤백 및 종료 코드 1(단일 트랜잭션 원자성·`run_close` 별도 호출 금지의 대표 검증)
   - 입력: `BEFORE UPDATE ON runs` 트리거(`RAISE(ABORT, 'inject_fail')`)로 `UPDATE runs` 실패를 유발한 채, 실행 중(`RUNNING`) 작업이 있는 열린 주기에 `--init`을 실행한다.
   - 기대: 종료 코드 1. `jobs`의 `RUNNING` 행은 `ORPHANED`로 바뀌지 않고 `RUNNING` 그대로 롤백된다. `runs`도 `status='RUNNING'`과 집계 0을 그대로 유지한다.

시험하지 않을 동작은 없다. `run_close` 별도 호출 금지는 위 4번 대표 시험과 구현 뒤 독립 검토의 변경분 확인으로 검증한다.

## 검증

작업표 01번의 검증 항목:

- 구현 전에 격리 사본에서 `--init` → `--status` 오표시를 먼저 재현
- 기존 단일 트랜잭션 안에서 고아 작업 전환 직후 `run_close`와 같은 집계 4열(`completed_count`, `failed_count`, `timeout_count`, `orphaned_count`)을 함께 갱신
- 실제 `--init` → `--status` 머리줄 집계를 확인하는 시험 추가
- 기존 변경 건수 조회와 전체 취소 동작 유지
- 트랜잭션이 실패하면 전체를 롤백하고 종료 코드 1
- `run_close`를 별도로 호출해 트랜잭션을 쪼개지 않음(구현 뒤 독립 검토의 변경분 확인)
- 해당 시험과 `bash tests/run_all.sh` 통과

실행 명령은 `bash tests/test_init_run_counts.sh`, `bash tests/test_init_semantics.sh`, `bash tests/test_init_with_in_flight.sh`, `bash tests/run_all.sh`다. 시험은 샌드박스 밖에서 실행한다. 샌드박스 안에서는 `/tmp` 소유자 검사에 걸려 스크립트가 시작을 거부한다.

## 제약과 하지 않을 것

- SQLite 데이터베이스 스키마는 바꾸지 않는다(설계 문서 「제약」).
- `run_close` 함수 본문과 다른 작업(02~06번)의 영역은 수정하지 않는다.
- 기존 `tests/test_status_partial_aborted.sh`의 단언은 바꾸지 않는다.
- 기존 2026-12-18 설계의 제외 항목인 작업 정리 병렬화, 실패 알림·종료 훅, 지속적 통합(CI) 도입, `23:59` 시험 방식 일괄 변경은 계속 하지 않는다.
