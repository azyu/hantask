# HanTask

사용자별 단일 LaunchAgent 아래에서 장기 실행 프로세스·cron 예약 실행·로그인 실행을 GUI와 CLI로 관리하는 독립 macOS 프로젝트입니다.

## v0.2 구성

- `HanTaskCore`: 작업 모델(`keep-alive`, `cron`, `on-login`), 놓친 예약 정책(`skip`, `run-once`), cron 파서, 명령 토크나이저, LaunchAgent plist XML 생성기, macOS 내장 `SQLite3` 저장소(자동 컬럼 마이그레이션 포함), Unix domain socket IPC, `JobManager`
- `hantaskd`: 단일 상주 데몬 (자식 프로세스 수명주기, 중복 실행 방지, 실패 시 지수 백오프 재시작, cron/절전 복구 루프, 로그 파일 리다이렉션)
- `hantask`: `swift-argument-parser` 기반 CLI (`ping`, `list`, `add`, `start`, `stop`, `enable`, `disable`, `remove`, `history`, `logs`, `agent-plist`, `daemon-stop`)
- `HanTaskApp`: SwiftUI 메뉴바 GUI (`MenuBarExtra`, 작업 추가 폼, 로그/이력 창 — GUI를 종료해도 `hantaskd`와 실행 중인 작업 유지)
- `scripts/bundle-app.sh`: `dist/HanTask.app` 번들 생성 스크립트 (`/Applications` 복사나 `launchd` 등록은 수행하지 않음)

## 격리 실행 (`HANTASK_HOME`)

기본 데이터 경로는 `~/Library/Application Support/HanTask`이며, 개발 및 테스트 중에는 `HANTASK_HOME` 환경 변수(또는 `--home` 옵션)로 완전히 격리할 수 있습니다.

```bash
swift build && swift test

# 터미널 1: 격리된 데몬 실행
HANTASK_HOME=/tmp/hantask-dev .build/debug/hantaskd

# 터미널 2: 작업 등록·제어·실시간 로그·plist 생성 확인
HANTASK_HOME=/tmp/hantask-dev .build/debug/hantask add heartbeat --keep-alive -- /bin/sh -c 'while true; do date; sleep 2; done'
HANTASK_HOME=/tmp/hantask-dev .build/debug/hantask add backup-demo --cron "0 3 * * *" --missed run-once --cwd /tmp --env DEMO=1 -- /bin/echo ok
HANTASK_HOME=/tmp/hantask-dev .build/debug/hantask add login-init --on-login -- /bin/echo ready
HANTASK_HOME=/tmp/hantask-dev .build/debug/hantask list
HANTASK_HOME=/tmp/hantask-dev .build/debug/hantask disable heartbeat
HANTASK_HOME=/tmp/hantask-dev .build/debug/hantask enable heartbeat
HANTASK_HOME=/tmp/hantask-dev .build/debug/hantask logs heartbeat -f
HANTASK_HOME=/tmp/hantask-dev .build/debug/hantask agent-plist --include-home | plutil -lint -
HANTASK_HOME=/tmp/hantask-dev .build/debug/hantask daemon-stop

# 메뉴바 앱 번들 빌드 (등록하지 않음)
./scripts/bundle-app.sh
```
