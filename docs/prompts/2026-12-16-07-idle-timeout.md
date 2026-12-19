# 07 정상 작업의 유휴 상태 오판 방지

[작업표 07번](../tasks/2026-12-16-operational-improvements-task.md)을 따른다.

## 변경 위치

- `bin/scheduler.sh` 시작부의 `JOB_IDLE_TIMEOUT`(유휴 종료 제한) 기본값과 `.env.example`, `README.md`의 기본값을 `0`으로 맞춘다. 명시적 양수 설정은 기존 프로세스 트리의 연산 시간 검사에 그대로 적용한다. `JOB_TIMEOUT_SEC`(절대 실행 시간 제한) 처리도 유지한다.

## 검증

- `tests/test_default_idle_timeout.sh`에서 기존 격리 환경과 시험 도구를 사용한다. `JOB_IDLE_TIMEOUT` 환경 변수를 제거하고 설정 파일 없이 실제 스케줄러를 시작한다. 정상 작업 명령이 전달받은 기본값 `0`을 기록한 후 잠시 조용히 대기하게 하고, 스케줄러가 해당 자동 작업을 `COMPLETED`(성공)로 기록하는지 확인한다. 유효 기본값을 실제 자식의 환경에서 확인하면 이전 기본값 `300`으로 돌아가는 경우를 검출할 수 있어 가속 시계나 5분 대기를 추가하지 않는다.
- 기본값 시험을 `tests/run_all.sh`에 등록한다. 명시적 양수에서의 `TIMEOUT`(유휴 시간 초과)은 `tests/test_idle_timeout.sh`로, 절대 제한의 종료 코드 `124`와 기록 상태 `TIMEOUT`은 `tests/test_job_executable.sh`로 검증한다.
- 구현 단계에서는 변경한 셸 파일의 `bash -n`만 실행한다. 실제 실행은 독립 검토 뒤 `cx-test`(시험 세션)의 격리 환경에서 한다.
