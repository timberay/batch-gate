# 03 디스크 측정 대상과 기준

- 작업표: [03번](../tasks/2026-12-18-service-improvements-task.md)
- 설계: [서비스 개선 설계](../designs/2026-12-18-service-improvements-design.md)의 「정해진 동작」 3번, 「검토한 선택지와 고른 이유」 3번, 「제약」, 「목표와 하지 않을 것」, 「구현자에게 맡긴 것」
- 작업 폴더: `~/workspace/worktree/batch-gate/service-improvements`
- 브랜치: `fix/service-improvements`
- 기준 커밋: `c6bf618`
- 선행 작업: 02번

## 변경 목록

- 작업표 03번의 범위는 `bin/monitor.sh:132-136`, `bin/monitor.sh:283-287`, `bin/monitor.sh:445-471`, `bin/common.sh:142-150`, `bin/common.sh:268-296`, `.env.example`, `README.md:412-434`, `tests/test_threshold_boundary.sh`, `tests/test_monitor.sh`, 새 시험 파일을 만들면 `tests/run_all.sh` 목록 등록이다.
- 현재 디스크 전체 조회는 `bin/monitor.sh:132`, 대체 경로는 `:134`, 경로 지정 조회는 `:136`이다. inode(아이노드) 전체 조회는 `bin/monitor.sh:283`, 대체 경로는 `:285`, 경로 지정 조회는 `:287`이다.
- 현재 `check_thresholds`는 `bin/monitor.sh:444-475`, 디스크 비교는 `:460`, 사유 끝에 공통 기준을 붙이는 곳은 `:473-474`다. 설정 허용 목록은 `bin/common.sh:142-150`, 설정값 검사는 `:271-296`이며 `*_THRESHOLD`는 최대 100이다.
- 현재 스케줄러가 공통 기준을 정하는 곳은 `bin/scheduler.sh:1484`의 `THRESHOLD=${RESOURCE_THRESHOLD:-70}`, 전달하는 곳은 `:1664`의 `check_thresholds` 호출이다. 이 두 곳은 바꾸지 않는다.
- `.env.example:36-37`의 `INODE_THRESHOLD` 옆에 디스크 기준을 추가한다. 현재 `README.md` 설정 표의 공통 기준은 `:429`, 전용 기준은 `:440-442` 부근이다.
- 주석과 문서의 관련 위치를 검색해 확인했다. 디스크 함수 위 `bin/monitor.sh:126-127`, inode 함수 위 `:276-277`, `check_thresholds` 위 `:440-443`을 변경된 동작에 맞게 확인하고 필요한 설명을 고친다. `.env.example:20-21`과 `README.md:429`의 `RESOURCE_THRESHOLD` 설명에는 `DISK_THRESHOLD`가 있을 때 디스크에 공통 기준이 적용되지 않는 점이 드러나게 한다. `.env.example:36-37`에 새 설정 설명을 보태고 `README.md:440-442` 부근의 설정 표에 새 항목과 기본 동작을 적는다.

## 정해진 동작

설계 문서 「정해진 동작」 3번을 따른다. 현재 디스크 사용률은 `df -hl` 출력에서 `/dev/`로 시작하는 마운트의 최댓값이고, inode 사용률은 `df -il`의 같은 방식이다(`bin/monitor.sh:132`, `:283`). 디스크는 공통 기준 `RESOURCE_THRESHOLD`(기본 70), inode는 전용 기준 `INODE_THRESHOLD`(기본 90)를 쓴다(`bin/monitor.sh:460`, `:469`, `bin/scheduler.sh:1484`).

**정상:**

- **소유자 결정:** 두 측정의 전체 조회에 `-x squashfs`를 붙여 squashfs(읽기 전용 이미지)를 제외한다. 대체 경로(`/` 조회)와 경로를 지정한 조회는 바꾸지 않는다(`bin/monitor.sh:132-136`, `:283-287`).
- **제안:** 디스크 전용 기준 `DISK_THRESHOLD`를 0~100 정수로 둔다. `DISK_THRESHOLD`가 없으면 `check_thresholds`에 전달된 공통 기준을 사용한다. 스케줄러는 기존처럼 `RESOURCE_THRESHOLD`를 공통 기준으로 전달한다. 기존 설치의 동작은 바뀌지 않는다. **소유자 결정:** `.env.example`에는 `DISK_THRESHOLD=90`을 적는다.
- 설정 허용 목록, 설정값 검사 목록(`*_THRESHOLD`는 최대 100), 비교, `.env.example`, `README.md`의 설정 표에 반영한다. 관련 시험은 `tests/test_threshold_boundary.sh`, `tests/test_monitor.sh`다.
- 차단 사유에는 디스크에 실제 적용한 기준을 표시한다. 지금은 사유 끝에 공통 기준만 붙는다(`bin/monitor.sh:473-474`). 공통 기준과 디스크 기준이 다른 경우를 시험한다.

**실패:** 값이 잘못되면 다른 설정과 같이 시작을 거부한다(`bin/common.sh:268-296`).

## 시험이 부를 대상과 출력

이 절의 시험 대상과 출력 형식은 상위 에이전트가 정했다.

- 함수는 `bin/monitor.sh`의 `get_disk_usage`, `get_inode_usage`, `check_thresholds`다. 기존 시험은 `tests/test_monitor.sh:45,168`에서 앞의 두 함수를 명령 치환으로 부르고, `:67-68,189`에서 `check_thresholds`를 인자와 함께 부른다. `tests/test_threshold_boundary.sh:10-12,18-26`은 `monitor.sh`를 불러온 뒤 측정값 배열과 마지막 공통 기준 인자로 호출한다.
- 임시 폴더에 가짜 `df` 스크립트를 만들고 `PATH` 앞에 둔다. 인자에 `-x squashfs`가 있으면 `/dev/sda1` 40%만, 없으면 `/dev/loop0`(squashfs) 100%도 함께 출력한다. 인자 없는 `get_disk_usage`와 `get_inode_usage`는 각각 40을 돌려준다. 가짜 `df`가 받은 인자를 파일에 기록해 전체 조회에는 `-x squashfs`가 있고, 대체 경로(`/` 조회)와 경로 지정 조회에는 없음을 확인한다.
- `DISK_THRESHOLD`가 없으면 디스크를 `check_thresholds`의 마지막 인자인 공통 기준과 비교하고 기존 출력과 사유 문구를 유지한다. 예: `Disk 80% (Limit: 70)`.
- `DISK_THRESHOLD`가 있으면 디스크를 그 값과 기존처럼 `-gt`로 비교하므로 기준과 같으면 통과한다. 디스크가 넘었을 때 사유 항목은 `Disk <값>% (Disk Limit: <DISK_THRESHOLD>)`이며 사유 끝의 `(Limit: <공통 기준>)`은 유지한다. 공통 기준 70, `DISK_THRESHOLD=90`, 디스크 95, CPU(중앙 처리 장치) 80이면 `LAST_BYPASS_REASON`은 `CPU 80%,Disk 95% (Disk Limit: 90) (Limit: 70)`이다. 기존 항목 순서와 구분자는 `bin/monitor.sh:458-474`에 따라 쉼표이고 쉼표 뒤 공백은 없다.
- 설정값은 0~100 정수다. `101`, `-1`, `abc`, `090`은 다른 `*_THRESHOLD`와 같은 방식으로 시작을 거부한다. `tests/test_input_validation.sh:114-127,135-138`의 `check_setting`과 `expect_setting`이 `validate_settings`의 결과와 거부 메시지를 확인하므로 같은 방식으로 시험한다.
- `.env`에 `DISK_THRESHOLD=90`을 적으면 읽힌다. 기존 허용 목록 시험은 `tests/test_input_validation.sh:65-97`의 `load_env_file`로 알려진 값과 알 수 없는 값을 확인한다. 같은 방식으로 새 설정이 읽히는지 확인한다.
- 함수 분리 여부, 변수 이름과 나머지 출력 문구의 표현은 구현자에게 맡긴다(설계 문서 「구현자에게 맡긴 것」).

## 먼저 쓸 시험

아래 입력과 기대 결과를 구현 전에 쓴다. 기존 `tests/test_threshold_boundary.sh`, `tests/test_monitor.sh`, 설정 검사 시험에 더할지 새 시험 파일을 만들지는 시험 작성자에게 맡긴다. 새 파일을 만들면 `tests/run_all.sh:11`의 `TESTS` 목록에 등록한다.

- 가짜 `df`가 `/dev/sda1` 40%와 squashfs인 `/dev/loop0` 100%를 구분해 출력한다 → 인자 없는 디스크·inode 전체 조회가 각각 40을 돌려주고 각 전체 조회 인자에 `-x squashfs`가 있다.
- 전체 조회 결과가 비어 대체 경로로 간다 → 디스크와 inode 각각의 `/` 조회 인자에 `-x squashfs`가 없다. 경로를 지정해 각각 조회한다 → 지정 경로 조회 인자에 `-x squashfs`가 없다.
- `DISK_THRESHOLD` 없음, 공통 기준 70 → 디스크 70은 통과, 71은 차단하고 사유는 `Disk 71% (Limit: 70)`이다.
- `DISK_THRESHOLD=90`, 공통 기준 70 → 디스크 80과 90은 통과, 91은 차단하고 사유에 `Disk 91% (Disk Limit: 90)`와 끝의 `(Limit: 70)`이 있다.
- `DISK_THRESHOLD=50`, 공통 기준 70, 디스크 60 → 차단한다.
- `DISK_THRESHOLD=90`, 공통 기준 70, CPU 80 → 차단한다. 공통 기준 70, 디스크 95, CPU 80 → 사유가 `CPU 80%,Disk 95% (Disk Limit: 90) (Limit: 70)`이다.
- `DISK_THRESHOLD`에 `101`, `-1`, `abc`, `090` → 시작 거부. `0`, `100`, `90` → 설정값 검사 통과.
- `.env`에 `DISK_THRESHOLD=90` → 허용 목록을 통해 값 90이 읽힌다.

실제 장비의 squashfs 마운트에서 차단을 재현하는 시험은 하지 않는다. 조사한 장비의 `df`가 squashfs를 기본으로 숨겨 해당 조건에서 차단을 재현하지 않았기 때문이다(설계 문서 「검토한 선택지와 고른 이유」 3번). `README.md` 설정 표는 읽어서 확인한다. `.env.example`의 `DISK_THRESHOLD=90` 줄은 시험으로 만들지 않고 읽어서 확인한다. 시험 도우미가 격리된 사본에 `bin/`, `sql/`, `tests/`만 복사해 시험 안에서는 이 파일을 읽을 수 없기 때문이다(`tests/test_helper.sh:30-32`).

## 검증

작업표 03번의 검증 항목:

- 디스크와 inode(아이노드) 사용률의 전체 조회에서 `-x squashfs`로 squashfs(읽기 전용 이미지)를 제외하고 대체 경로(`/` 조회)와 경로를 지정한 조회는 유지
- `DISK_THRESHOLD`는 0~100 정수이며 없으면 `check_thresholds`에 전달된 공통 기준을 사용하고 스케줄러는 기존처럼 `RESOURCE_THRESHOLD`를 전달
- `.env.example`에 `DISK_THRESHOLD=90` 반영
- `README.md:412-434`의 설정 표에 `DISK_THRESHOLD`와 그 기본 동작(없으면 공통 기준)이 적혀 있음
- 차단 사유에 디스크에 실제 적용한 기준을 표시하고 공통 기준과 디스크 기준이 다른 경우를 시험
- 잘못된 설정값은 다른 설정과 같이 시작을 거부
- 해당 시험과 `bash tests/run_all.sh` 통과

실행 명령은 관련 시험의 `bash tests/test_threshold_boundary.sh`, `bash tests/test_monitor.sh`, `bash tests/test_input_validation.sh`, 새 시험 파일이 있으면 그 파일의 `bash` 명령과 `bash tests/run_all.sh`다. 시험은 샌드박스 밖에서 실행한다. 샌드박스 안에서는 `/tmp` 소유자 검사에 걸려 스크립트가 시작을 거부한다. 작업표 머리말의 예외에 따라 `tests/test_smoke_e2e.sh`는 18:00~06:00 사이 실행 시, `tests/test_idle_timeout.sh`는 실행 중 23:59를 지날 때 실패하며, 시각대를 낮 12시로 옮기거나 다시 실행해 통과를 확인한다.

## 제약과 하지 않을 것

- Bash 스크립트와 SQLite 구성을 유지하고 기존 명령과 옵션을 유지한다. 데이터베이스 스키마는 바꾸지 않는다. 동작이 바뀌면 `README.md`의 해당 설명을 함께 고치고, 새 시험 파일은 `tests/run_all.sh` 목록에 등록한다(설계 문서 「제약」).
- **소유자 결정:** 요청을 이루는 최소 변경만 한다. 요청에 없는 모드·절차·검사·일반화를 덧붙이지 않는다. 2번 재시작 후 이어받은 작업의 결과 기록은 제외한다(설계 문서 「목표와 하지 않을 것」).
- 설계 문서 「목표와 하지 않을 것」에 따라 지정된 여섯 시험 외의 시간대 지정 방식, `00:00`~`00:00`의 24시간 해석, `END_TIME`을 `START_TIME` + 12시간으로 계산하는 방식은 바꾸지 않는다.
- 작업 정리의 병렬화, 스케줄러 생존·중단 자동 판정, 작업 쪽 종료 코드 별도 저장, 실패 알림 연동, 서비스 등록 전용 명령, 지속적 통합(CI) 도입, 네 스크립트에 중복된 `check_common_sh`와 종료 처리 `UPDATE` 구문 정리는 하지 않는다(설계 문서 「목표와 하지 않을 것」).
- `/dev/loop*` 일괄 제외는 쓰기 가능한 루프 장치까지 빠지므로 쓰지 않는다(설계 문서 「검토한 선택지와 고른 이유」 3번). 대체 경로와 경로 지정 조회를 바꾸지 않는다.
- 스케줄러가 `check_thresholds`에 전달하는 값(`bin/scheduler.sh:1484`, `:1664`)을 바꾸지 않는다. `DISK_THRESHOLD`가 없는 기존 설치의 동작과 출력을 바꾸지 않는다.
- 작업 04·05의 종료 유예와 `.env.example`의 다른 설정 예시는 건드리지 않는다(작업표 04·05번).
