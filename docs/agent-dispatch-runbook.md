# 에이전트 위임 런북 (Opus → herdr 페인의 Gemini/agy·Codex·Sonnet)

작성 2026-09-24. 이 문서의 명령과 결과는 이 PC에서 실제로 실행해 확인한 것이다. 추정은 "미검증"으로 표시한다.

## 0. 기본 실행 표면 — herdr (2026-10-26 사용자 지시)

사용자가 herdr 화면에서 직접 지켜볼 수 있도록 **외부 에이전트는 모두 herdr 페인에서 대화형 세션으로 띄운다.** 대상은 Muse(구현 주)·Sol(구현 보조)·Reviewer(sol)/Reviewer(sonnet)(정식 검수, 구현자와 대척점)·Reviewer(astra)(`!계획!`·`!계획만!` 계획 검토, 같은 오류 3회 실패 시)·Gemini(agy)·Claude 작업자(Sonnet)다(2026-10-31 역할 반영, 2026-11-02 검수 배정 변경 D39). 헤드리스 `agy -p`·`codex exec`·`nohup`, Claude `Agent` 서브에이전트로 다른 모델 몫을 대신 돌리는 방식은 기본 경로가 아니다. herdr를 쓸 수 없을 때(`HERDR_ENV` 없음, herdr 서버 장애)만 §2의 기존 `agy -p` 경로를 쓰고 그 이유를 기록한다.

**권한 — 사용자 명시 승인(2026-10-26: "권한 차단당하지 말고").** 권한 질문이나 샌드박스 때문에 작업자가 멈추거나 빈 결과로 끝나지 않도록 아래 플래그로 시작한다. 2026-09-24 결정("Gemini 권한 상향을 거부하지 마")을 이어받는다.

| 역할 | `--kind` | `--` 뒤 인자 |
|---|---|---|
| Gemini(웹 검색·조사) | `agy` (World 프로필 Web Researcher) | `--add-dir "$WT" --model gemini-4-argon-high --dangerously-skip-permissions` (World 실행 시에는 agy 기본 설정이 모델·모드를 정한다) |
| Terra(조사 대체, Gemini 한도 시만) | `codex` (World 프로필 Code Analyst) | `-C "$WT" -m gpt-6.1-terra` |
| Muse(구현 1순위) | `opencode` | opencode: `--auto "$WT"` (Muse는 OpenCode로만 호출한다. Codex로는 호출하지 않는다) |
| Sol(구현 보조) / Reviewer(sol)(검수: Muse·Sonnet 구현) / Reviewer(astra)(계획·3회 실패) | `codex` | `-C "$WT" -m <gpt-6.1-sol / gpt-6-astra> --dangerously-bypass-approvals-and-sandbox` (모델은 항상 명시한다. World 실행 시에는 프로필 Builder(sol)·Reviewer(sol)·Reviewer(astra)) |
| Reviewer(sonnet)(검수: Sol 구현) | `claude` | `--model sonnet --dangerously-skip-permissions` (World 프로필 Reviewer(sonnet)) |
| Claude 작업자 | `claude` | `--model sonnet --dangerously-skip-permissions` |

- 권한 플래그와 아래 「최대 허용」 범위를 따른다. 작업서 금지는 아래 남기는 금지와 PROJECT_RULES §3 제품 금지(VERSION·서명·키스토어·실서버 데이터·main 직접 push·태그/릴리즈·실계정 변경·골든 자동 갱신)만 둔다. §3의 사후 파일 검사는 그대로 한다.
**권한 범위 — 최대 허용(2026-10-31 사용자 지시 「권한은 최대한 허락하는 쪽으로 모두 맞추고」).** 위 플래그로 띄운 작업자는 작업서의 일을 끝내는 데 필요한 명령을 질문 없이 실행한다.
- 허용: 자기 worktree·작업 브랜치의 파일 쓰기와 커밋(총괄 대리 커밋이 기본이 아니다), 네트워크, 작업 공간 안 패키지·도구 설치, docker·`sudo`, 운영 데이터·로그·컨테이너 상태 읽기, 시험용 일회용 서비스·컨테이너 기동과 정리, 작업서가 지정한 운영 단계(출고·재적재·스냅샷·기기 시험 등)의 실행.
- 남기는 금지(되돌릴 수 없거나 바깥에 영향이 가는 것만): 비밀값·토큰 출력·전송, 실주문·실결제·주문 API, 사용자 승인 없는 원격 push·출고·스토어 업로드, 운영 데이터 삭제·수동 수정(작업서가 지정한 운영 단계 제외), 다른 작업의 worktree 쓰기, 전역 설정(`~/.claude`·`~/.codex`·셸 rc 등) 변경, 여러 에이전트가 함께 쓰는 공용 서비스(adb 서버·운영 Redis 등) 재시작.
- 지킨 여부는 작업서의 사후 검사(`git status --short`, `find <경로> -newer <marker>`, 운영 기록)로 확인한다.

### 절차

총괄 Claude가 herdr 페인 안에서 실행 중이어야 한다(`test "$HERDR_ENV" = 1`). 아니면 사용자의 herdr 세션을 바깥에서 조작하지 말고 herdr 안에서 Claude를 다시 열어 달라고 요청한다.

```sh
WT=/절대/경로/safetyreport-mobile-gemini-<task>; NAME=gemini-<task>   # 이름: [a-z][a-z0-9_-]{0,31}
herdr pane layout --pane "$HERDR_PANE_ID"            # 넓으면 right, 좁거나 길면 down
P=$(herdr pane split --current --direction right --cwd "$WT" --no-focus | jq -r .result.pane.pane_id)
herdr agent start "$NAME" --kind agy --pane "$P" --timeout 60000 -- \
  --add-dir "$WT" --model gemini-4-argon-high --dangerously-skip-permissions
herdr agent prompt "$NAME" "작업서 $WT/<경로>/TASK.md 를 읽고 수행하라. 결과는 $WT/<경로>/ 에 쓰고 끝나면 결과 파일 경로와 한 줄 요약만 답하라." --wait --timeout 120000
herdr agent wait "$NAME" --timeout 3600000          # 긴 작업은 Bash run_in_background로 걸어 완료 알림을 받는다
herdr agent read "$NAME" --source recent-unwrapped --lines 200
```

- 배치는 현재 탭의 형제 페인, `--no-focus`. 동시 작업자가 3개를 넘으면 `herdr tab create --label <묶음> --cwd "$WT" --no-focus`.
- `idle`/`done`은 입력 대기일 뿐이다. 결과 파일·diff·사후 파일 검사로 완료를 판정한다(§5). agy는 내부 백그라운드 작업이 남아 있어도 idle로 보일 수 있다.
- `timeout`·`agent_prompt_stalled`면 같은 프롬프트를 다시 보내기 전에 `agent get`/`agent read`로 상태를 본다. `blocked`는 화면을 읽고, 작업서 범위 안이면 `agent send-keys`로 답하고 밖이면 사용자에게 묻는다.
- 같은 작업의 후속은 같은 이름으로 `agent prompt`한다. 결과를 회수해 보고한 뒤 자기가 만든 페인만 `herdr pane close`로 닫는다(사용자가 보는 중이면 남긴다).

### 완료 감시·알람 — 필수 (2026-11-02 사용자 지시)

하위 에이전트를 **발주·재발주·재개(멈춘 작업자에 다시 지시)할 때마다 그 자리에서 완료 감시를 건다.** 발주만 하고 감시 없이 넘어가지 않는다. 감시는 Bash `run_in_background`로 돌려 종료 알림(알람)을 받는다. `sleep` 뒤 한 번 보는 방식은 감시가 아니다.

감시는 아래 다섯 가지 중 하나라도 생기면 즉시 끝나서 총괄에게 알린다.

| 사건 | 확인 방법 |
|---|---|
| 보고 파일 생성·갱신 | `find <status·reviews 경로> -newer "$MARK" -type f` |
| 질문·승인 대기 | `herdr agent get <이름>`의 `agent_status`가 `blocked` |
| 작동 중이던 작업자가 멈춤 | 감시 시작 때 `working`이던 작업자가 `idle`/`done`으로 바뀜 |
| 한도·용량 오류 | `herdr agent read <이름> --source visible` 끝 부분에 `usage limit`·`limit reached`·`hit your`·`at capacity`. 단 같은 화면에 `Working (`·`esc to interrupt`가 있으면 옛 문구로 보고 넘긴다 |
| 장시간 무변화 | 작업서에 적은 예상 시간을 넘김. 감시 반복 상한으로 강제 종료해 화면을 본다 |

```sh
MARK=<마지막으로 처리한 보고 파일과 같은 시각의 표시 파일>; A="<감시할 에이전트 이름들>"
W=""; for p in $A; do herdr agent get $p | grep -q '"agent_status":"working"' && W="$W $p"; done
for i in $(seq 1 2880); do
  n=$(find status reviews -newer "$MARK" -type f); [ -n "$n" ] && { sleep 30; echo "changed:"; echo "$n"; exit 0; }
  for p in $A; do
    herdr agent get $p | grep -q '"agent_status":"blocked"' && { echo "BLOCKED $p"; exit 0; }
    v=$(herdr agent read $p --source visible | tail -12)
    echo "$v" | grep -q 'Working (\|esc to interrupt' && continue
    echo "$v" | grep -qi 'usage limit\|limit reached\|hit your\|at capacity' && { echo "LIMIT $p"; exit 0; }
  done
  for p in $W; do herdr agent get $p | grep -q '"agent_status":"working"' || { echo "STOPPED $p"; exit 0; }; done
  sleep 20
done
```

- **알림을 받으면 처리하고 곧바로 감시를 다시 건다.** 감시가 없는 시간을 만들지 않는다. 처리 중인 작업자가 아닌 다른 작업자도 계속 감시 대상에 넣는다.
- **`MARK`는 실제로 처리를 마친 보고 파일 가운데 가장 새것의 시각으로 둔다.** 알림에 나온 파일을 하나라도 처리하지 않았으면 MARK를 올리지 않는다. 더 새 파일 시각으로 올리면 그 앞에 들어온 미처리 보고를 건너뛴다. 2026-11-02에 이렇게 놓친 보고 2건 때문에 약 2시간이 멈췄다.
- `working` 표시만 믿지 않는다. 모델 오류로 멈춘 Codex도 `working`으로 보일 수 있으므로 화면 문구를 같이 본다(위 한도·용량 행).
- 처리할 때마다 `.team/ledger.md`에 받은 사건, 판정, 다음 발주를 바로 적는다.

### agy가 시작 직후 꺼지거나 빈 결과로 끝날 때
- `-p`를 쓰지 않는다. 인쇄 모드는 한 턴 뒤 끝나고 권한 질문을 자동 거부해 빈 출력이 된다(§2 표 참고).
- `--dangerously-skip-permissions`와 `--add-dir "$WT"`를 반드시 준다. `--sandbox`(셸 전부 실패, §3)와 `--mode plan`(막지도 못함)은 쓰지 않는다.
- `agent start`가 `agent_not_ready`·타임아웃으로 끝나거나 페인이 셸 프롬프트로 돌아오면 `herdr pane read "$P" --source recent-unwrapped --lines 200`으로 원인(인증·한도·모델 ID·신뢰 질문)을 확인한다. 고칠 수 있는 원인을 고친 뒤 같은 인자로 한 번만 다시 시작한다.
- 대용량 미추적 파일이 있는 폴더를 `--add-dir`로 주면 agy 메모리가 크게 늘 수 있다(WorklazyTools 2026-10-13 OOM). 전용 worktree만 주고, 필요하면 페인 셸을 `systemd-run --user --scope --collect -p MemoryMax=8G -p MemorySwapMax=0 bash`로 바꾼 뒤 agy를 시작한다(herdr 인식 여부 미검증).

## 1. agy 기본 정보

| 항목 | 값 |
|---|---|
| 실행 파일 | `~/.local/bin/agy`, 버전 **1.2.9** (`agy --version`) |
| 인증 | 기존 Google OAuth (`~/.gemini/oauth_creds.json`). 구 `gemini` CLI 없음, API 키 경로 사용 안 함 |
| 고정 모델 | **`gemini-4-argon-high`** (`agy models` 목록의 Pro 최상위 effort). 다른 후보: `gemini-4-argon-high` 등. 변경 시 이 표를 고친다 |
| 설정 파일 | 전역 `~/.gemini/antigravity-cli/settings.json` 만 존재. **프로젝트 단위 settings 파일은 공식 문서에 없음** |
| 프로젝트 컨텍스트 | 워크스페이스 루트 `GEMINI.md`/`AGENTS.md`, 규칙 `.agents/rules/*.md`, 스킬 `.agents/skills/`, MCP `.agents/mcp_config.json` |

## 2. 호출 문법 (검증됨) — herdr를 못 쓸 때의 대체 경로

기본은 §0 herdr 대화형이다. 아래 인쇄 모드를 쓸 때도 셸이 필요하면 `--dangerously-skip-permissions`를 붙인다.

```sh
cd <worker-worktree>
agy --sandbox --add-dir <worker-worktree> --model gemini-4-argon-high \
    --print-timeout 25m --output-format json -p "<작업서 본문>" > out.json 2> err.txt
```
- `-p` 뒤에는 **바로 프롬프트**가 와야 한다. `-p --mode plan "..."` 처럼 쓰면 `--mode` 를 프롬프트로 먹고 종료코드 2로 실패한다(실측).
- `--add-dir` 를 주지 않으면 cwd 가 워크스페이스로 잡히지 않는다. 이때 쓰기 도구는 `~/.gemini/antigravity-cli/scratch/` 에 파일을 만든다(실측).
- `--output-format json` 결과: `status`, `response`, `duration_seconds`, `usage` → `response` 만 저장해 검토한다.
- 슬래시 명령 일부는 쿼터 없이 답한다: `agy --add-dir . -p "/skills"`, `-p "/permissions"`, `-p "/config"`.

## 3. 권한 — 실제로 막히는 것과 안 막히는 것 (실측)

| 설정 | 파일 쓰기 도구 | 셸 명령 | 비고 |
|---|---|---|---|
| 전역 settings (현재) | `write_file(*)` 허용 | `command(*)` 허용 | 다른 프로젝트와 공유 설정 → 이 작업에서 수정하지 않음 |
| `--mode plan` | **막지 못함** — 요청대로 파일 생성 | **막지 못함** — `touch` 성공 | 프로브 2026-09-24 01:02. 생성물은 즉시 삭제 |
| `--sandbox` | 막지 못함 | 모든 명령 실패: `connecting to sandbox server: ... connection reset by peer` | Ubuntu 24.04 비특권 user namespace 제한 추정(미검증). 결과적으로 셸 차단(fail-closed) |
| 읽기 전용 worktree(`chmod -R a-w`) + `--add-dir` | 워크스페이스 쓰기 `permission denied` | (sandbox 시) 실패 | OS 수준 차단. 워크스페이스 밖 쓰기는 사후 검사로 잡는다 |

### 표준 구성 (2026-09-24 사용자 결정: "Gemini 권한 상향을 거부하지 마")
- **기본 = 상향 구성**: 작업별 전용 **쓰기 가능** detached worktree + `--add-dir <worktree>` + **`--sandbox` 없음**(셸 허용) + JSON stdout 반환.
  ```sh
  git worktree add --detach ../safetyreport-mobile-gemini-<task> <base-sha>
  cd ../safetyreport-mobile-gemini-<task>
  agy --add-dir $PWD --model gemini-4-argon-high --dangerously-skip-permissions --print-timeout 35m --output-format json -p "<작업서>" > out.json 2> err.txt   # herdr 불가 시. 기본은 §0
  ```
- 안전장치(설정 강제가 아니라 작업서 + 사후 검증): 작업서 금지 목록(메인 레포 직접 쓰기, 원격 push, 전역 설정, 운영 API 쓰기 — 자기 작업 브랜치 커밋·작업 공간 안 설치·작업서가 지정한 에뮬레이터/시험 기기 adb·작업서가 지정한 pubspec 의존성 변경은 허용, 2026-10-31),
  실행 후 `find <main-repo> ~/.gemini/antigravity-cli/scratch -newer <marker> -type f -not -path '*/.git/*'`, 메인 레포 `git status --short`, worktree `git status --short`/diff 검토.
- 읽기 전용 구성(`chmod -R a-w` worktree + `--sandbox`)은 순수 조사 작업에서만 선택적으로 쓴다.
- 경과: 첫 상향 시도는 Claude Code 자동 모드 분류기가 "Create Unsafe Agents"로 거부 → 사용자 명시 승인 후 재시도에서 실행됨(작업 C2).
- 더 강한 강제가 필요하면: agy 전역 settings `deny` 규칙(`deny > ask > allow`, 다른 프로젝트에도 적용) 또는 sandbox 복구.

### 구현 위임에서 확인된 문제와 운영 규칙 (2026-09-24 G1·G2)
- Gemini 는 담당 파일 밖을 고쳤다(주로 `dart format` 전체 실행으로 models/services/다른 담당 파일 재작성). 작업서에
  **"dart format 등 파일 일괄 재작성 금지, 담당 파일만 format"** 을 명시하고, Opus 는 결과에서 **담당 파일만** 가져온다.
- 완료 보고에 실제로 하지 않은 변경을 적은 사례가 있었다(지도 화면). 반영 전 `git diff --stat` 과 파일별 before/after 로 확인한다.
- 동작 보존 검증: 담당 파일마다 문자열 리터럴 집합과 콜백/내비/필터 호출 수를 base 와 비교(`docs/reviews/…` R1·G1·G2 기록 참조).
- 다크 모드 대비 결함(밝아진 톤 위 흰 글자 등)은 Gemini 가 스스로 잡지 못했다 → 실렌더 스크린샷 검수를 Opus 가 따로 한다.

## 4. 작업서(task packet) 필수 항목
base SHA, 워크스페이스 경로(전용 worktree), 읽기/쓰기 허용 경로, 금지 사항(메인 레포 직접 쓰기, 원격 push, 전역 설정, 지정하지 않은 기기 조작, 운영 API 쓰기, 골든 자동 갱신 — 자기 작업 브랜치 커밋은 허용),
입력 파일/이미지 경로, 반환 형식, 증거 요구(파일:줄, 명령+종료코드, "실행 증거" 절), 타임아웃, 재시도 정책(원인 보정 후 1회, 이후 BLOCKED).
템플릿: 핸드오프 패키지 `templates/task-packet.example.json` 형식을 따른다.

## 5. 완료 판정
- exit code 0 만으로 완료로 보지 않는다. `status`, 응답의 "실행 증거", 권한 거부 문구, 사후 파일 검사, diff 범위를 함께 본다.
- Gemini 결론은 Opus 가 코드/이미지/테스트로 재확인한 뒤 수용·반박하고 `docs/reviews/` 에 남긴다.
- 동시성: 같은 파일·디바이스·실행 앱을 두 에이전트가 동시에 만지지 않는다. `main.dart`/테마/Provider/pubspec/Manifest/Gradle 은 작업서에 담당자 1명.

## 6. 설치·연결한 도구 기록

| 도구 | 출처 / 버전 | 설치 위치·범위 | 권한 | 검증 |
|---|---|---|---|---|
| Flutter 공식 Claude 플러그인 `dart-flutter@dart-flutter` | github `flutter/agent-plugins`, 1.0.5, marketplace commit `e89522a8` (2026-09-17) | `~/.claude/plugins/cache/dart-flutter/...`, **scope local**(`.claude/settings.local.json`, 전역 gitignore 대상) | 스킬 25개 + manifest 의 `dart-mcp-server` (`dart mcp-server`) | 설치·enabled 확인. `claude plugin details` 는 MCP 0개로 표시(manifest 에는 있음) → **이 세션에서 스킬/MCP 로드 NOT_RUN, 새 세션에서 확인 필요** |
| Dart 공식 skills | 위 플러그인에 포함(`dart-*` 14개 + primary-constructors) | 동일 | — | 별도 `npx skills add dart-lang/skills` 는 하지 않음(중복) |
| Dart MCP (agy) | Dart SDK 3.11.4 내장 `dart mcp-server` | 프로젝트 `.agents/mcp_config.json` (`"dart": {"command":"dart","args":["mcp-server"]}`) | agy 에서 MCP 도구는 기본 Ask → headless 에서는 soft-deny | agy 가 25개 도구 노출 확인(서버 기동·핸드셰이크 PASS). **실제 도구 호출 NOT_RUN** |
| 프로젝트 스킬 3종 (`sr-flutter-visual-qa`, `sr-statistics-semantics`, `sr-ui-contract-audit`) | 핸드오프 패키지 초안, sha256 은 패키지 manifest 와 동일 | 원문 `.agents/skills/<name>/SKILL.md`, Claude 용 `.claude/skills/<name>` → 심볼릭 링크 | 절차 문서, 권한 부여 없음 | agy `-p "/skills"`(`--add-dir`) 에서 3종 인식 PASS. **Claude 인식은 새 세션에서 확인 필요** |
| Android cmdline-tools | 23.0 (`commandlinetools-linux-16111833_latest.zip`, repository2-3.xml 의 SHA-1 `e025545c…5f60` 일치) | `~/Android/Sdk/cmdline-tools/latest` | 사용자 요청으로 설치(2026-09-24) | `sdkmanager --version` → 1.0.16406183, `avdmanager list avd` 동작, `flutter doctor` 의 cmdline-tools 누락 해소. 라이선스는 사용자 수락 후 실행했으나 새 sdkmanager 가 `--licenses` 불필요 응답 → doctor 는 unknown 유지 |
| 테스트 AVD `sr_uitest_api35` | avdmanager 로 생성, pixel_6, API 35 playstore x86_64 | `~/.android/avd/sr_uitest_api35.avd` | 테스트 전용, serial `emulator-5580` 고정 | headless 부팅·설정 앱 렌더 PASS |
| Android CLI (`android`) | cmdline-tools 23.0 동봉 1.0.16406183 | 같은 `bin/` (PATH 밖) | — | `--version` 확인. skills/init 는 실행 안 함 |
| Patrol | 미설치 | — | — | 호환 표: patrol_cli 4.7.0+ / patrol 4.9.0+, Flutter ≥ 3.32 (문서 조회 결과). 도입 시 android/ 네이티브 설정 필요 → 승인 후 |

Compose 전제의 Android 스킬(edge-to-edge 등)은 이 Flutter 앱에 실행하지 않는다. 테스트 driver extension 을 production entrypoint(`lib/main.dart`)에 넣지 않는다.
