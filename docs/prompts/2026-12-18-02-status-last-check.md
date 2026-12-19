# 02 상태 조회의 마지막 점검 시각

- 작업표: [02번](../tasks/2026-12-18-service-improvements-task.md)
- 설계: [서비스 개선 설계](../designs/2026-12-18-service-improvements-design.md)의 「정해진 동작」 5번, 「검토한 선택지와 고른 이유」 5번, 「제약」, 「구현자에게 맡긴 것」
- 작업 폴더: `~/workspace/worktree/batch-gate/service-improvements`
- 브랜치: `fix/service-improvements`
- 기준 커밋: `7d29087`
- 선행 작업: 01번

## 변경 목록

- 작업표 02번의 범위는 `bin/scheduler.sh:804-928`, `README.md:317-332`, 관련 시험 파일, 새 시험 파일을 만들면 `tests/run_all.sh` 목록 등록이다. 앞 작업 이후 현재 위치는 `--status` 처리 `bin/scheduler.sh:813-943`, 설명서의 “Check the Status” 절 `README.md:317-335`다.
- `README.md`의 해당 절에 마지막 점검 시각 줄과 기록이 없을 때의 표시를 적는다.
- 새 시험 파일 `tests/test_status_last_check.sh`를 만들고 `tests/run_all.sh:11`의 `TESTS` 목록에 `status_last_check`를 등록한다. 새 줄 때문에 `bash tests/run_all.sh`에서 실패하는 기존 `--status` 시험이 있으면 실패한 것만 새 출력에 맞게 고친다.
- 점검 반복마다 `heartbeat`(생존 신호) 표에 시각을 쓰는 곳은 `bin/scheduler.sh:1422`이며 바꾸지 않는다. `--status`가 데이터베이스 이전 전에 실행될 수 있다는 주석은 `bin/scheduler.sh:195`다. 표 정의 `sql/init_db.sql:51-54`, `bin/migrate_db.sh:119-120`은 바꾸지 않는다.
- `bin/scheduler.sh`와 `tests/`에서 `--status` 출력의 줄 구성을 설명하는 주석을 `grep`으로 검색했다. 새 줄 때문에 틀리게 되는 주석은 없었다.

## 정해진 동작

설계 문서 「정해진 동작」 5번을 따른다.

- 정상: `--status`에 마지막 점검 시각 한 줄을 추가해 시간대 안팎 모두 보여 준다. 기록이 없으면 없다고 표시한다. 생존·중단 판정 문구는 넣지 않는다.
- 실패 조건: `heartbeat` 표가 없는 데이터베이스에서도 `--status`가 실패하지 않아야 한다. `--status`는 스케줄러가 데이터베이스를 이전하기 전에도 실행될 수 있다(`bin/scheduler.sh:195`).
- 마지막 점검 시각만 표시하는 이유는 점검 사이 대기 시간이 가변적이기 때문이다(설계 문서 「검토한 선택지와 고른 이유」 5번).

## 시험이 부를 대상과 출력

이 절의 명령과 출력 형식은 상위 에이전트가 정했다.

- 명령은 `bin/scheduler.sh --status`다. `tests/test_status_outside_window.sh:6-8,139-148`처럼 `TZ`를 정시 단위로 옮겨 시간대 밖 12시대와 시간대 안 02시대를 만든다. 시험 자료 생성과 명령 호출에 같은 `TZ`를 쓴다.
- 기록이 있으면 `Last scheduler check: <last_pulse 값>` 한 줄을 출력한다. `<last_pulse 값>`은 `heartbeat` 표의 `id=1` 행에 저장된 값 그대로이며, 값 뒤에 다른 글자를 붙이지 않는다. 스케줄러가 쓰는 형식은 `YYYY-MM-DD HH:MM:SS` 현지 시각이다(`bin/scheduler.sh:1422`).
- 기록이 없으면 `Last scheduler check: none recorded` 한 줄을 출력한다. 표에 행이 없는 경우와 표가 없는 경우 모두 같다.
- 줄은 진행 요약 줄인 시간대 안의 `Window progress: ...` 또는 시간대 밖의 `Last window: ...` 바로 다음에 둔다(`bin/scheduler.sh:910-916`). 기존 줄은 바꾸지 않는다.
- 기록이 없거나 표가 없어도 종료 코드는 0이다. 그 밖의 조회 질의 실패는 기존대로 종료 코드 1이다(`bin/scheduler.sh:898`).
- 질의 작성 방식(표 유무 확인 방법, 기존 조회와 한 번에 읽을지 여부)과 함수 분리 여부는 구현자에게 맡긴다(설계 문서 「구현자에게 맡긴 것」).

## 먼저 쓸 시험

`tests/test_status_last_check.sh`에 다음 입력과 기대 결과를 먼저 쓴다. 시험 자료인 데이터베이스와 설정은 `tests/test_status_outside_window.sh:6-17,139-148`의 방식을 따른다. 운영 데이터베이스는 쓰지 않는다.

- 시간대 밖 12시대에서 `heartbeat`에 `id=1`, `last_pulse='2026-12-18 23:10:05'`를 넣는다 → 줄 전체가 정확히 `Last scheduler check: 2026-12-18 23:10:05`인 줄이 한 줄이고 `Last window:` 줄 바로 다음이며 종료 코드 0.
- 시간대 안 02시대에서 같은 기록을 넣는다 → 같은 줄이 한 줄이고 `Window progress:` 줄 바로 다음이며 종료 코드 0.
- 오래된 기록 `last_pulse='2026-01-01 00:00:00'`을 넣는다 → 줄 전체가 `Last scheduler check: 2026-01-01 00:00:00`이며 값 뒤에 다른 글자가 없다. 같은 시험 자료에서 기록만 `2026-12-18 23:10:05`로 바꿔 조회한 출력과 비교하면 `Last scheduler check:` 줄 하나만 다르며, 기록이 오래됐다는 이유로 다른 줄이 추가되거나 바뀌지 않는다. 시간대 밖에서 주기 기록(`runs`)이 없고 활성 서비스가 N개인 시험 자료로 조회한 출력은 기존 N+8줄에 `Last scheduler check:` 한 줄을 더해 정확히 N+9줄이다. 시간대 안에서도 주기 기록(`runs`)이 없고 활성 서비스가 N개인 시험 자료로 조회한 출력은 기존 N+7줄에 `Last scheduler check:` 한 줄을 더해 정확히 N+8줄이며, 기록만 바꾼 두 출력은 `Last scheduler check:` 줄 하나만 다르다.
- `heartbeat` 표에 행이 없는 상태로 시간대 밖과 안에서 각각 조회한다 → `Last scheduler check: none recorded` 한 줄이 시간대 밖에서는 `Last window:` 줄 바로 다음, 시간대 안에서는 `Window progress:` 줄 바로 다음이며 종료 코드 0.
- `DROP TABLE heartbeat`로 표를 지운 데이터베이스를 시간대 밖과 안에서 각각 조회한다 → `Last scheduler check: none recorded` 한 줄이 시간대 밖에서는 `Last window:` 줄 바로 다음, 시간대 안에서는 `Window progress:` 줄 바로 다음이며 종료 코드 0, 서비스 표와 진행 요약 줄이 그대로 출력된다.
- 위 경우들에서 기존 `Window progress:` 또는 `Last window:` 줄과 표 머리줄 `Service Name`이 그대로 있는지 확인한다.
- 그 밖의 조회 질의를 실패시킨다 → 기존대로 종료 코드 1이다(`tests/test_status_outside_window.sh:154-160`).

시험하지 않을 동작은 없다. `README.md` 설명은 출력 동작 시험과 별도로 읽어 확인한다.

## 검증

작업표 02번의 검증 항목:

- `README.md:317-332`의 "Check the Status" 절에 마지막 점검 시각 줄과 기록이 없을 때의 표시가 적혀 있음
- 시간대 안팎의 `--status`에 마지막 점검 시각을 표시하고 기록이 없으면 없다고 표시
- 생존·중단 판정 문구를 넣지 않음
- `heartbeat` 표가 없는 데이터베이스에서도 `--status`가 실패하지 않음
- 해당 시험과 `bash tests/run_all.sh` 통과

실행 명령은 `bash tests/test_status_last_check.sh`와 `bash tests/run_all.sh`다. 시험은 샌드박스 밖에서 실행한다. 샌드박스 안에서는 `/tmp` 소유자 검사에 걸려 스크립트가 시작을 거부한다. 작업표 머리말의 예외에 따라 `tests/test_smoke_e2e.sh`는 18:00~06:00 사이 실행 시, `tests/test_idle_timeout.sh`는 실행 중 23:59를 지날 때 실패하며, 시각대를 낮 12시로 옮기거나 다시 실행해 통과를 확인한다.

## 제약과 하지 않을 것

- Bash 스크립트와 SQLite 구성을 유지하고 기존 명령과 옵션을 유지한다. 데이터베이스 스키마는 바꾸지 않는다(설계 문서 「제약」).
- 요청을 이루는 최소 변경만 한다. 요청에 없는 모드·절차·검사·일반화를 덧붙이지 않는다. 2번 재시작 후 이어받은 작업의 결과 기록은 제외한다(설계 문서 「목표와 하지 않을 것」).
- 설계 문서 「목표와 하지 않을 것」에 따라 지정된 여섯 시험 외의 시간대 지정 방식, `00:00`~`00:00`의 24시간 해석, `END_TIME`을 `START_TIME` + 12시간으로 계산하는 방식은 바꾸지 않는다.
- 작업 정리의 병렬화, 스케줄러 생존·중단 자동 판정, 작업 쪽 종료 코드 별도 저장, 실패 알림 연동, 서비스 등록 전용 명령, 지속적 통합(CI) 도입, 네 스크립트에 중복된 `check_common_sh`와 종료 처리 `UPDATE` 구문 정리는 하지 않는다(설계 문서 「목표와 하지 않을 것」). 몇 분 이상 지났으면 중단으로 표시하는 등의 생존·중단 판정을 넣지 않는다.
- `heartbeat` 표의 구조와 시각을 쓰는 쪽(`bin/scheduler.sh:1422`)을 바꾸지 않는다. `--status`가 `heartbeat` 표를 만들거나 데이터베이스를 바꾸지 않는다.
- 작업 03~05의 디스크 기준, 종료 유예, `.env.example`은 건드리지 않는다(작업표 03~05번).
