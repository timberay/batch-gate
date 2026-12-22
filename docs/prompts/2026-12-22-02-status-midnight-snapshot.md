# 02 --status 자정 경계 단일 스냅샷

- 작업표: [02번](../tasks/2026-12-22-reliability-diagnostics-task.md)
- 설계: [신뢰성·진단성 개선 설계](../designs/2026-12-22-reliability-diagnostics-design.md)의 「정해진 동작」 02번, 「제약」, 「구현자에게 맡긴 것」
- 작업 폴더: `~/workspace/worktree/batch-gate/reliability-diagnostics`
- 브랜치: `fix/reliability-diagnostics`
- 기준 커밋: `6b84109`
- 선행 작업: 01번

## 변경 목록

- `bin/scheduler.sh:851`의 `CURRENT_TIME=$(date +%H:%M)`을 주 루프와 같은 `read -r CURRENT_DAY CURRENT_TIME <<< "$(date '+%F %H:%M')"` 한 번 호출로 바꾼다. 주 루프의 해당 줄은 01번 작업이 반영된 기준 커밋 `6b84109`에서 `bin/scheduler.sh:1509`이고, 설계 문서의 기준 커밋 `526c956`에서는 `:1502`다.
- `bin/scheduler.sh:855`의 `current_window_start_dt` 호출과 `bin/scheduler.sh:882`의 `last_window_start_dt` 호출에 넷째 인자로 `"$CURRENT_DAY"`를 전달한다. 두 함수(`bin/scheduler.sh:132-147`)는 이미 넷째 인자 `DAY`를 받으므로 본문은 바꾸지 않는다.
- 주석·문서 점검: `bin/scheduler.sh`와 `tests/`에는 `--status`의 `date` 분리 호출을 설명하는 주석이 없으며, `README.md` 본문의 동작 설명도 바뀌지 않는다.
- 새 시험 파일 `tests/test_status_midnight_snapshot.sh`를 만들고 `tests/run_all.sh:11-87`의 `TESTS` 배열에 `status_midnight_snapshot`을 알파벳순(`status_last_check`와 `status_output` 사이)으로 등록하며 `README.md:483-570`의 시험 목록에도 등록한다.
- 회귀 확인 시험은 `tests/test_status_outside_window.sh`, `tests/test_status_window_progress.sh`, `tests/test_status_last_check.sh`다.

## 정해진 동작

설계 문서 「정해진 동작」 02번을 따른다. 새 동작은 추가하지 않는다.

- 정상: `date '+%F %H:%M'`을 한 번 호출해 날짜·시각 스냅샷을 확보하고, 확보한 날짜를 이미 날짜 인자를 받는 두 시간대 계산 함수(`current_window_start_dt`, `last_window_start_dt`)의 넷째 인자로 전달한다. `PATH` 앞단에 호출마다 `23:59`에서 다음 날 `00:00`으로 바뀌는 가짜 `date` 스텁(시험용 대체 명령)을 두고, 단일 스냅샷 적용 후 동일한 날짜·시각으로 일관되게 계산되는 시험을 추가한다.
- 실패: 조회 질의가 실패하면 기존과 같이 종료 코드 1로 끝난다.

## 시험이 부를 대상과 출력

이 절의 명령과 출력 형식은 상위 에이전트가 정했다.

- 명령은 `bin/scheduler.sh --status`다. 격리 사본에서 실행하며 운영 DB(데이터베이스)는 쓰지 않는다.
- 가짜 `date` 스텁 규칙은 다음과 같다.
  - `PATH` 앞단의 임시 디렉터리에 실행 가능한 `date` 스크립트를 둔다.
  - `-d` 등 날짜 계산 옵션이 포함되거나 현재 날짜·시각 조회 형식(`+%H:%M`, `+%F`, `+%F %H:%M`)이 아닌 호출(예: `date -u -d "$DAY -1 day" +%F`, `log`의 타임스탬프)은 실제 시스템 `date` 바이너리(`/usr/bin/date` 또는 사전에 `command -v date`로 확보한 경로)로 그대로 전달(`exec`)한다.
  - 현재 날짜·시각 조회 형식(`+%H:%M`, `+%F`, `+%F %H:%M`)만 카운터 파일로 호출 횟수를 센다. 1번째 호출에는 `2026-12-22` / `23:59`를, 2번째 이후 호출에는 다음 날 `2026-12-23` / `00:00`을 반환한다. 3번 시나리오에서는 1번째 호출에 `2026-12-23` / `00:00`을 반환한다.
  - 각 시나리오를 시작할 때 카운터 파일을 초기화하고, 가짜 `date` 스텁을 `PATH` 앞단에 두는 범위는 해당 `--status` 명령 호출로 한정해 시나리오 간 카운터 공유와 시험 스크립트 자체의 `date` 호출 오염을 방지한다.
- 출력에서 확인할 줄은 기존 형식 그대로다(`bin/scheduler.sh:932`).
  - 시간대 안: `Window progress: <done>/<total> succeeded (since <YYYY-MM-DD HH:MM:SS>)`
  - 시간대 밖: `Last window: <done>/<total> succeeded (since <YYYY-MM-DD HH:MM:SS>)`

## 먼저 쓸 시험

`tests/test_status_midnight_snapshot.sh`에 다음 4개 시나리오를 먼저 쓴다. 1·2번 시나리오는 구현 전에 실패하고, 3·4번 시나리오는 기존 동작 유지·회귀 보호이므로 구현 전에도 통과한다.

1. 자정 경계(`23:59` → 다음 날 `00:00`)의 시간대 안 조회(`START_TIME=18:00 END_TIME=06:00`)
   - 입력: 활성 서비스 1개(`svc-a`)와 `start_time='2026-12-22 20:00:00'`인 `COMPLETED` 작업 1건. 가짜 `date` 스텁(1번째 조회 `2026-12-22`/`23:59`, 2번째 이후 `2026-12-23`/`00:00`)을 `PATH` 앞단에 두고 `--status`를 실행한다.
   - 기대: 종료 코드 0. 출력에 `Window progress: 1/1 succeeded (since 2026-12-22 18:00:00)`가 포함되고, 스텁의 현재 시각·날짜 조회 호출 횟수가 정확히 1회다. 구현 전에는 2번째 호출에서 `2026-12-23`을 받아 `since 2026-12-23 18:00:00`·`0/1`로 실패해야 한다.
2. 자정 경계(`23:59` → 다음 날 `00:00`)의 시간대 밖 조회(`START_TIME=09:00 END_TIME=17:00`)
   - 입력: 활성 서비스 1개(`svc-a`)와 `start_time='2026-12-22 10:00:00'`인 `COMPLETED` 작업 1건. 위와 같은 가짜 `date` 스텁을 `PATH` 앞단에 두고 `--status`를 실행한다.
   - 기대: 종료 코드 0. 출력에 `Last window: 1/1 succeeded (since 2026-12-22 09:00:00)`가 포함되고, 스텁의 현재 시각·날짜 조회 호출 횟수가 정확히 1회다. 구현 전에는 2번째 호출에서 `2026-12-23`을 받아 `since 2026-12-23 09:00:00`·`0/1`로 실패해야 한다.
3. 자정 직후(`00:00`)의 자정 넘김 시간대 안 조회(`START_TIME=18:00 END_TIME=06:00`, 기존 동작과 `date -u -d` 그대로 전달 확인)
   - 입력: 활성 서비스 1개(`svc-a`)와 `start_time='2026-12-22 20:00:00'`인 `COMPLETED` 작업 1건. 가짜 `date` 스텁이 1번째 조회에 `2026-12-23` / `00:00`을 반환하도록 두고 `--status`를 실행한다.
   - 기대: 종료 코드 0. `current_window_start_dt`가 전날 시작 시각으로 계산해 출력에 `Window progress: 1/1 succeeded (since 2026-12-22 18:00:00)`가 포함된다.
4. 조회 질의 실패 시 종료 코드 1(실패 동작 회귀 보호, `tests/test_status_outside_window.sh:154-163` 참고)
   - 입력: `DROP TABLE services;`로 조회 질의가 실패하게 만든 DB에서 `--status`를 실행한다.
   - 기대: 종료 코드 1. 출력에 `services` 테이블 부재로 인한 조회 질의 오류(`no such table: services`)가 포함됨을 확인한다(설정 오류·신뢰 검사 실패로 질의 전에 종료하는 거짓 통과 차단).

시험하지 않을 동작은 없다.

## 검증

작업표 02번의 검증 항목:

- `date '+%F %H:%M'`을 한 번 호출해 날짜·시각 스냅샷을 확보
- 확보한 날짜를 두 시간대 계산 함수(`current_window_start_dt`, `last_window_start_dt`)의 넷째 인자로 전달
- 호출마다 `23:59`에서 다음 날 `00:00`으로 바뀌는 가짜 `date` 스텁에서 동일한 날짜·시각으로 일관되게 계산되는 시험 추가
- 조회 질의가 실패하면 종료 코드 1
- 해당 시험과 `bash tests/run_all.sh` 통과

실행 명령은 `bash tests/test_status_midnight_snapshot.sh`, `bash tests/test_status_outside_window.sh`, `bash tests/test_status_window_progress.sh`, `bash tests/run_all.sh`다. 시험은 샌드박스 밖에서 실행한다. 샌드박스 안에서는 `/tmp` 소유자 검사에 걸려 스크립트가 시작을 거부한다.

## 제약과 하지 않을 것

- SQLite 데이터베이스 스키마는 바꾸지 않는다(설계 문서 「제약」).
- `current_window_start_dt`·`last_window_start_dt` 함수 본문과 다른 작업(03~06번)의 영역은 수정하지 않는다.
- 기존 2026-12-18 설계의 제외 항목인 작업 정리 병렬화, 실패 알림·종료 훅, 지속적 통합(CI) 도입, `23:59` 시험 방식 일괄 변경은 계속 하지 않는다.
