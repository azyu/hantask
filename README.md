# HanTask

macOS 메뉴바 앱과 CLI로 장기 실행 작업(`keep-alive`), cron 예약 작업(`cron`), 로그인 작업(`on-login`)을 관리합니다.

## 요구사항

macOS 14 이상 · Swift 6 도구 체인 · 외부 의존성은 `swift-argument-parser` 1개입니다.

## 구성 요소

- **`HanTaskCore`** — `JobManager`, `ProcessRunner`(`posix_spawn`, PGID 격리, 시그널 복원), `LogTailReader`, Unix 도메인 소켓 IPC를 제공합니다. 내장 `SQLite3`의 `daemon_meta`를 기준으로 놓친 예약을 처리합니다(`skip`, `run-once`). 로그를 회전합니다. 실행 이력 보존 건수에 상한을 둡니다. 데이터 디렉터리 권한은 `0o700`, DB와 잠금 파일 권한은 `0o600`입니다.
- **`hantaskd`** — `--home` 인자를 엄격히 검사합니다. `SingleInstanceLock`으로 중복 실행을 막습니다. 시작 시 고아 프로세스를 실행 기록과 대조합니다. IPC에 타임아웃과 동시성 제한을 적용합니다. 종료 시 작업을 병렬로 중지합니다.
- **`hantask`** — `ping`, `add`, `edit`, `start`, `stop`, `enable`, `disable`, `remove`, `list --json`, `history --json`, `daemon-stop`을 지원합니다. `logs -f`는 inode로 로그 교체를 감지합니다. `agent-plist`는 명시한 `--home`을 데몬 인자에 자동으로 반영합니다.
- **`HanTaskApp`** — SwiftUI 메뉴바 앱입니다. 작업 삭제 전 확인을 요청합니다. 데몬 시작, 작업 제어, 상세 조회 오류를 구분해 표시합니다. 상세 창이 보일 때만 상세 정보를 주기적으로 조회합니다. 작업 상태와 설정은 한국어로 통일해 표시합니다.
- **`scripts/bundle-app.sh`** — `debug`(기본값) 또는 `release`만 허용합니다. 스테이징 번들에서 `plutil -lint`와 ad-hoc 서명(`codesign`) 검증을 마친 뒤 디렉터리를 원자적으로 이동합니다. 교체 실패 시 기존 번들을 복원합니다. `/Applications` 복사와 `launchd` 등록은 수행하지 않습니다.

## 실행 방식

| 방식 | 시작 방법 | 데몬 수명 |
| --- | --- | --- |
| 개발·격리 실행 | `HANTASK_HOME=… hantaskd` 실행 후 같은 경로로 CLI 사용 | `hantask daemon-stop`으로 종료 |
| GUI 단독 실행 | `HanTask.app` 실행 시 오프라인이면 `hantaskd` 자동 시작 | GUI 종료 후에도 데몬과 작업 유지 |
| LaunchAgent 상시 실행 | `hantask agent-plist`로 생성 후 `launchctl bootstrap`으로 등록 | 로그인 시 시작, `launchctl bootout`으로 현재 세션에서 해제 |

기본 `KeepAlive`는 `{"SuccessfulExit": false}`입니다. 따라서 `hantask daemon-stop`으로 정상 종료하면 `launchd`가 즉시 재기동하지 않습니다.

### 개발·격리 실행

기본 데이터 경로는 `~/Library/Application Support/HanTask`입니다. `HANTASK_HOME` 또는 `--home`은 DB, 소켓, 로그, 잠금 파일을 격리합니다. 자식 프로세스는 기본적으로 데몬의 시스템 환경을 상속합니다.

```bash
# 터미널 1
swift build && swift test
HANTASK_HOME=/tmp/hantask-dev .build/debug/hantaskd

# 터미널 2
export HANTASK_HOME=/tmp/hantask-dev
.build/debug/hantask add heartbeat --keep-alive -- /bin/sh -c 'while true; do date; sleep 2; done'
.build/debug/hantask add backup-demo --cron "0 3 * * *" --missed run-once --cwd /tmp --env DEMO=1 -- /bin/echo ok
.build/debug/hantask add login-init --on-login -- /bin/echo ready
.build/debug/hantask edit backup-demo --cron "0 4 * * *"
.build/debug/hantask list --json
.build/debug/hantask history --json heartbeat
.build/debug/hantask disable heartbeat
.build/debug/hantask enable heartbeat
.build/debug/hantask logs heartbeat -f  # Ctrl+C로 추적 종료
.build/debug/hantask agent-plist --include-home | plutil -lint -
.build/debug/hantask daemon-stop
unset HANTASK_HOME
```

### GUI 단독 실행

```bash
./scripts/bundle-app.sh release
open dist/HanTask.app
```

### LaunchAgent 상시 실행

아래 예시는 빌드한 번들의 절대 경로를 사용합니다. 번들을 이동하면 plist를 다시 생성하세요. 환경 변수 `HANTASK_HOME`만 지정한 경우에는 `--include-home`을 추가해야 데몬 인자에 경로가 포함됩니다.

```bash
bin="$PWD/dist/HanTask.app/Contents/MacOS"
home_dir="$HOME/Library/Application Support/HanTask"
plist="$HOME/Library/LaunchAgents/io.github.azyu.HanTask.plist"
mkdir -p "$HOME/Library/LaunchAgents"
mkdir -p -m 700 "$home_dir" "$home_dir/logs"
"$bin/hantask" agent-plist --home "$home_dir" --daemon-path "$bin/hantaskd" > "$plist"
plutil -lint "$plist" && launchctl bootstrap gui/$(id -u) "$plist"

# 현재 세션에서 해제할 때
launchctl bootout gui/$(id -u) "$plist"
```
