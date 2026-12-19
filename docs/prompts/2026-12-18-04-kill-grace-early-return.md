# 04 종료 유예 대기의 조기 반환

- 작업표: [04번](../tasks/2026-12-18-service-improvements-task.md)
- 설계: [서비스 개선 설계](../designs/2026-12-18-service-improvements-design.md)의 「정해진 동작」 4번, 「구현자에게 맡긴 것」
- 작업 폴더: `~/workspace/worktree/batch-gate/service-improvements`
- 브랜치: `fix/service-improvements`
- 기준 커밋: `487321a`
- 선행 작업: 03번 완료

## 변경 목록

- `bin/scheduler.sh:760-802`의 `kill_process_tree`를 아래 정해진 동작에 맞게 고친다. 함수 머리 주석(`:745`)과 유예 주석(`:785-787`)도 바뀐 동작에 맞게 고친다.
- `README.md:37`의 “then waits `KILL_GRACE_SEC` seconds (default 10) before sending `SIGKILL` to survivors”를 최대 대기 시간이고 모두 끝나면 바로 넘어간다는 내용으로 고친다. 영문으로 기존 어투를 따른다.
- `README.md:439` 설정 표의 `KILL_GRACE_SEC` 설명을 최대 대기 시간으로 고친다.
- `.env.example:28`의 `KILL_GRACE_SEC` 주석을 최대 대기 시간으로 고친다. `:31`의 값 `KILL_GRACE_SEC=10`은 그대로 둔다. 작업표의 범위에는 없지만 바뀌는 동작을 설명하는 기존 주석이다.
- `tests/test_kill_grace.sh`의 기존 다섯 경우 뒤, `print_test_summary` 앞에 아래 시험을 더하고 머리 주석(`:8`)을 맞춘다. 새 시험 파일은 만들지 않으므로 `tests/run_all.sh`는 고치지 않는다.

## 정해진 동작

현재 `kill_process_tree`의 인자는 `PID [EXPECTED_STARTTIME]`이다. 자손을 `get_descendant_pids`로 한 번 수집하고(`bin/scheduler.sh:772`), 자손 먼저 루트 나중 순서로 SIGTERM(종료 요청 신호)을 보낸 뒤(`:781-783`) `sleep "${KILL_GRACE_SEC:-10}"`으로 무조건 기다린다(`:788`). 그 뒤 `EXPECTED_STARTTIME`이 있으면 `verify_pid_identity`로 신원을 다시 확인하고 실패 시 경고와 함께 1을 반환하며(`:793-796`), 살아 있는 대상에 SIGKILL(강제 종료 신호)을 보낸다(`:799-801`).

- 순차 정리는 유지한다. `KILL_GRACE_SEC`를 최대 대기 시간으로 두고 대기 중 1초 간격으로 루트와 수집한 자손이 모두 끝났는지 확인한다. 모두 끝났으면 바로 0을 반환한다. 최악의 정리 시간은 지금과 같다.
- 좀비도 끝난 것으로 판정한다. 루트는 스케줄러의 자식이라 끝난 뒤 `wait` 전까지 좀비로 남는다. `get_process_state`는 `/proc/<PID>`가 없으면 `EXITED`, 상태가 `Z`면 `ZOMBIE`를 반환하며(`bin/monitor.sh:297-312`), 스케줄러는 이미 이 함수를 쓴다(`bin/scheduler.sh:351`, `:1213`, `:1343`). `ZOMBIE`와 `EXITED`를 모두 끝난 것으로 본다.
- `KILL_GRACE_SEC=0`의 즉시 강제 종료와 SIGKILL 전 신원 재확인을 유지한다. `KILL_GRACE_SEC`는 `validate_settings`에서 0 이상의 정수로 검사하며(`bin/common.sh:271-299`), 이 검사는 바꾸지 않는다.
- `drain_bg_jobs`는 `BG_PIDS`를 돌며 작업마다 `kill_process_tree "$PID"`를 호출한다(`bin/scheduler.sh:548-551`). 이 순차 정리는 바꾸지 않는다.
- 함수 이름과 인자는 바꾸지 않는다. 종료를 확인하는 방식과 함수 분리 여부는 구현자에게 맡긴다.

## 시험이 부를 대상과 출력

- 시험 대상은 `bin/scheduler.sh`의 `kill_process_tree`다. 일찍 끝난 루트에 시작 시각을 함께 전달하는 경우 반환값 0과 경과 시간을 확인한다. 함수 반환값을 사용하는 기존 호출부는 `bin/scheduler.sh:1468`의 `|| log "[Warning] Skipped kill ..."` 한 곳이다.
- 경과 시간은 기존 3번 경우처럼 `date +%s%N`으로 잰다. 자손이 있는 경우 호출 전에 `pgrep -P`로 자손 PID(프로세스 식별자)를 받아 두고 호출 뒤 프로세스 상태를 확인한다.
- 프로세스가 끝났는지는 `get_process_state`가 `EXITED` 또는 `ZOMBIE`를 돌려주는지로 확인한다.
- 기존 3번 경우(`tests/test_kill_grace.sh:57-78`)는 SIGTERM을 무시하는 대상에 `KILL_GRACE_SEC=2`를 주고 1900~5000ms(밀리초)를 확인한다. 이 경우를 그대로 둔다.

## 먼저 쓸 시험

`tests/test_kill_grace.sh`에 다음 경우를 추가한다. 구현 전에 한 번에 한 동작씩 실패하는 시험을 쓰고 실패 이유를 확인한 뒤 필요한 최소 구현을 한다.

6. **일찍 끝나는 루트:** `sleep 30 &`로 만든 자식에 `KILL_GRACE_SEC=5 kill_process_tree "$PID" "$STARTTIME"`을 호출한다. 반환값은 0이고 경과 시간은 3000ms 미만이다. 구현 전에는 약 5000ms가 걸려 실패한다.
7. **루트와 자손이 모두 일찍 끝남:** `bash -c 'sleep 30 & wait' &`처럼 자손 하나를 둔 루트에 `KILL_GRACE_SEC=5 kill_process_tree "$PID"`를 호출한다. 호출 전에 `pgrep -P`로 자손 PID를 받아 둔다. 경과 시간은 3000ms 미만이고 호출 직후 `get_process_state "$자손PID"`가 `EXITED` 또는 `ZOMBIE`다. 구현 전에는 실패한다.
8. **루트는 끝나고 자손은 SIGTERM을 무시함:** 자손이 `trap '' TERM` 뒤 `sleep 30`을 하는 루트에 `KILL_GRACE_SEC=2 kill_process_tree "$PID"`를 호출한다. 경과 시간은 1900ms 이상 5000ms 이하이고 호출 뒤 기존 경우처럼 `sleep 0.5`를 두고 `get_process_state "$자손PID"`가 `EXITED` 또는 `ZOMBIE`인지 확인한다. SIGKILL로 정리되는지 확인해 루트만 보고 일찍 반환하는 구현을 막는다. 유지되는 동작이므로 구현 전에도 통과한다.
9. **`KILL_GRACE_SEC=0`:** SIGTERM을 무시하는 대상에 `KILL_GRACE_SEC=0 kill_process_tree "$PID"`를 호출한다. 경과 시간은 1000ms 미만이고 호출 뒤 기존 경우처럼 `sleep 0.5`를 두고 `get_process_state "$PID"`가 `EXITED` 또는 `ZOMBIE`인지 확인한다. 유지되는 동작이므로 구현 전에도 통과한다.

10. **좀비로 남는 대상:** 회수하지 않는 부모를 둔다. `bash -c 'sleep 30 & echo $! > "$1"; exec sleep 60' _ "$PIDFILE" &`처럼 자식을 하나 만들고 그 PID를 파일에 적은 뒤 자신은 `exec sleep 60`으로 바뀌는 프로세스를 띄운다. `exec`로 바뀐 `sleep`은 자식을 회수하지 않으므로 파일에 적힌 PID의 프로세스는 끝난 뒤 좀비로 남는다. 함수를 호출하기 전에 배경으로 띄운 직후의 `$!`로 얻은 부모 PID의 `/proc/<부모 PID>/comm` 내용이 `sleep`이 될 때까지 짧게 되풀이해 확인한다. 제한 시간 안에 바뀌지 않으면 이 경우를 실패로 센다. 파일에서 읽은 PID에 `KILL_GRACE_SEC=5 kill_process_tree "$PID"`를 인자 하나로 호출한다. 걸린 시간은 3000ms 미만이고 호출 뒤 `get_process_state "$PID"`가 `ZOMBIE`인지 확인한다. 구현 전에는 약 5000ms가 걸려 실패한다. 시험 끝에 `exec sleep 60`으로 바뀐 프로세스를 `kill -KILL`하고 `wait`한다.

시험하지 않는 동작과 이유:

- SIGKILL 전 신원 재확인 유지: 유예 중 PID가 다른 프로세스로 재사용되는 상황을 시험에서 만들 수 없다. 독립 검토에서 확인 코드(`bin/scheduler.sh:793-796`)가 남아 있는지 본다.
- `drain_bg_jobs`의 순차 정리 유지: 이번에 바꾸지 않는 코드다. 독립 검토에서 변경분에 그 함수가 없는지 본다. 기존 `tests/test_window_end_drain.sh`, `tests/test_sigterm_cleanup.sh`는 전체 시험에서 실행한다.
- `README.md`와 `.env.example`의 문구: 실행되지 않는 문서이므로 시험하지 않고 검증 절에서 읽어서 확인한다.

## 검증

- `bash tests/test_kill_grace.sh`의 종료 코드 0을 확인한다. 기존 다섯 경우도 포함한다.
- `bash tests/test_window_end_drain.sh`, `bash tests/test_sigterm_cleanup.sh`, `bash tests/test_sigterm_mid_window.sh` 각각의 종료 코드 0을 확인한다.
- `bash tests/run_all.sh`의 종료 코드 0을 확인한다. 작업표 머리말에 따라 `tests/test_smoke_e2e.sh`는 18:00~06:00 사이 실행 시, `tests/test_idle_timeout.sh`는 실행 중 23:59를 지날 때 실패하는 예외가 있다. 시각대를 낮 12시로 옮기거나 다시 실행해 통과를 확인한다.
- `bash -n bin/scheduler.sh`와 `git diff --check` 각각의 종료 코드 0을 확인한다. 이 저장소에는 설정된 정적 검사 도구가 없다.
- `README.md`의 두 곳과 `.env.example`의 주석을 읽어 최대 대기 시간이라는 동작과 일치하는지 확인한다.
- `git diff --stat 487321a`에 `bin/scheduler.sh`, `README.md`, `.env.example`, `tests/test_kill_grace.sh` 외의 파일이 없는지 확인한다.

## 제약과 하지 않을 것

- 정리를 병렬화하지 않는다. `drain_bg_jobs`와 다른 호출부는 고치지 않는다.
- `KILL_GRACE_SEC`의 기본값, 검사 규칙, `.env.example`의 값은 바꾸지 않는다.
- 새 설정, 새 출력 문구, 새 로그를 더하지 않는다.
- 기존 시험 다섯 경우의 단언은 바꾸지 않는다.
