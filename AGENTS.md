# AGENTS.md — safetyreport-mobile 공통 진입점

모든 에이전트(Claude/Opus, Gemini/agy, 기타)가 먼저 읽는 짧은 문서다. 상세는 링크를 따라 필요한 것만 읽는다.

## 이 앱
- "나만의 안전신문고" Android 앱. 안전신문고에 **이미 접수한 신고를 조회·관리**한다. 신고 접수 기능은 없다.
- Flutter(UI, Provider, sqflite) + Kotlin(백그라운드 서비스 3개, MethodChannel `com.fentanest.mysafetyreport/permissions`).
- 실행 모드는 **Standalone**(안전신문고 API 직접 호출 + 로컬 SQLite) 하나다. **2026-10-24 모바일 일원화**로 Client 모드(`AppMode.server`,
  PC 앱 `~/projects/safetyreport-pc`에 연결)는 진입을 막았다. 코드는 남아 있고 기존 Client 사용자는 첫 실행에 Standalone으로 전환한다.
  PC 앱은 더 배포하지 않는다. 계획: [docs/plans/2026-10-24-mobile-unification-plan.md](docs/plans/2026-10-24-mobile-unification-plan.md).
- GitHub(2026-10-25 개편): 이 레포는 비공개 `Fentanest/safetyreport`(예전 이름 safetyreport-mobile), PC 앱은 비공개 `Fentanest/safetyreport-pc`.
  공개 레포 `Fentanest/safetyreport-mobile`은 사용 안내(README)와 이슈(버그 제보·기능 요청 양식) 전용이다 — 앱의 도움·문의 링크가 여기로 간다.
  배포는 Google Play 하나다(GitHub APK 배포 중단).
- 공식 안전신문고 조회: 목록은 포털 API(`www`), 상세는 공식 앱용 API(`m.safetyreport.go.kr`) 우선 — [official-app-read-api.md](docs/architecture/official-app-read-api.md).

## 반드시 지킬 것
[PROJECT_RULES.md](PROJECT_RULES.md) — 제품 불변조건, 권한, 기능 보존, 정본 우선순위, 완료 기준.

## 문서 지도
| 필요할 때 | 문서 |
|---|---|
| 구조·화면·흐름 | [docs/architecture/overview.md](docs/architecture/overview.md) |
| Kotlin·권한·FGS·알림·빌드/서명 | [docs/architecture/android-runtime.md](docs/architecture/android-runtime.md) |
| 서버 계약·SQLite·인증·집계 함정 | [docs/architecture/data-contracts.md](docs/architecture/data-contracts.md) |
| 공식 앱용 API·요청 식별정보 | [official-app-read-api.md](docs/architecture/official-app-read-api.md) · [official-app-request-identity-and-session.md](docs/architecture/official-app-request-identity-and-session.md) |
| 로컬 셀프호스트 운영 접속 설정(`.env.supabase.local`) | [docs/architecture/community-account.md](docs/architecture/community-account.md) |
| 원래 CLAUDE.md 원문과 이관 대응표 | [docs/architecture/README.md](docs/architecture/README.md) |
| UI 리뉴얼 설계 정본 | [docs/design/ui-renewal-spec.md](docs/design/ui-renewal-spec.md) |
| 기능 보존표 / 에셋 목록 | [docs/design/feature-matrix.csv](docs/design/feature-matrix.csv) · [docs/design/asset-manifest.csv](docs/design/asset-manifest.csv) |
| 통계 지표 정의 | [docs/design/statistics-spec.md](docs/design/statistics-spec.md) |
| 테스트 계획/베이스라인 | [docs/testing/ui-test-plan.md](docs/testing/ui-test-plan.md) |
| 에이전트 위임 절차(Paseo 에이전트 실행·완료 감시·agy 호출·권한·검증) | [docs/agent-dispatch-runbook.md](docs/agent-dispatch-runbook.md) |
| 검수 기록 | [docs/reviews/](docs/reviews/) |
| 백로그(아직 안 한 일) / 계획 | [docs/plans/backlog.md](docs/plans/backlog.md) · [docs/plans/](docs/plans/) |

## 문서 원칙
- 작업/버그/세션 이력은 `CHANGELOG.md`에만 기록한다. 실제로 한 변경만 적는다.
- 구조 변경·설계 의도·운영 주의점은 `docs/architecture/`에 적는다. 루트 문서에 상세를 복사하지 않는다.
- 문서와 코드가 다르면 코드를 근거로 삼고, 차이를 해당 문서의 "코드 대조 정정"에 남긴다.

## 기본 명령
```sh
flutter analyze            # 2026-09-24: error 0 / warning 2(기존 setup_screen) / info 36 → 종료코드 1 (시작 baseline: info 73)
                           # 심각도 집계: flutter analyze | awk -F' • ' '/ • /{print $1}' | sort | uniq -c
flutter test               # 2026-09-24: 121 passed (골든은 `golden` 태그, 폰트 없는 환경에서 자동 skip)
```
빌드/릴리즈 스크립트(`build_android_release.sh`, `.github/workflows/build-apk.yml`(alpha 수동),
`.github/workflows/production.yml`(정식 릴리즈 — 빌드·Play production 업로드·main 커밋·태그·GitHub Release))는
배포 경로다. 승인 없이 실행하지 않는다.

## 에이전트 배정 (safetyreport 계열 정본의 사본)

> 정본은 `~/projects/safetyreport/AGENTS.md`의 이 절이다. 각 레포 AGENTS.md의 같은 절은 사본이다. 고칠 때는 정본을 먼저 고친 뒤 사본을 모두 같은 글로 맞춘다(2026-10-31 사용자 결정). 검수자 배정·계획·3회 규칙은 2026-11-02 사용자 결정(D39)이다. 작업자를 띄우는 곳은 2026-11-10 사용자 결정(D138)으로 Herdr World에서 **Paseo**로 바꿨다. 2026-11-20~21에 Hermes를 총괄로 두었다가 2026-11-21 사용자 지시로 Claude 총괄로 되돌렸다. 대리 총괄(Astra) 규정은 2026-11-21 사용자 결정(D338)으로 없앴고, Sol·Astra는 2026-11-20 사용자 결정(D335)으로 6.2를 쓴다.

| 역할 | 에이전트 | `create_agent`의 `provider` | `modeId` | `thinkingOptionId` |
|---|---|---|---|---|
| 총괄·지휘·최종 판정 | Claude | 사용자가 Paseo 앱에서 직접 띄운다 | | |
| **구현 1순위** | Muse | `opencode/opencode-go/muse-spark-1.3-contributor` | `build` | (기본) |
| 구현 병렬, 계약·데이터·보안·CI·통합 | Sol | `codex/gpt-6.2-sol` | `full-access` | `high` |
| **계획**: `!계획!`·`!계획만!` 요청 때의 계획 기술검토·반박, 그리고 **같은 오류를 3회 고쳐도 안 될 때의 해결** | Astra | `codex/gpt-6.2-astra` | `full-access` | `high` |
| **검수 (기본)**: 고정 커밋 정식 검수. Muse 구현과 Sonnet 구현을 검수한다 | Sol | `codex/gpt-6.2-sol` | `full-access` | `high` |
| **검수**: Sol이 구현한 것을 검수한다(대척점 모델) | Sonnet | `claude/claude-sonnet-5-5` | `bypassPermissions` | (기본) |
| **웹 검색·조사·리서치** | Gemini | `antigravity/gemini-4-argon-high` | `full-access` | (없음) |
| 조사: Gemini argon이 한도에 걸렸을 때 | Gemini | `antigravity/gemini-3.8-flash-high` | `full-access` | (없음) |
| 조사 대체: **Gemini 두 모델이 모두 한도에 걸렸을 때만** | Terra | `codex/gpt-6.1-terra` | `full-access` | `high` |
| Claude 작업자(총괄이 따로 맡길 때만): 구현·기기 시험·디자인 | Opus | `claude/claude-opus-5-5` | `bypassPermissions` | (기본) |
| 자문(필요할 때만, "advisor 호출"): 검수·구현을 대신하지 않는다 | Fable | `claude/claude-fable-5-2` | `auto` | (기본) |

### 띄우는 규칙
- 모든 작업자는 **Paseo 에이전트(총괄의 하위 에이전트)로 띄워 사용자가 Paseo 앱에서 직접 볼 수 있게 한다.** 총괄이 Paseo 도구 `create_agent`로 띄우고, 위 표의 값을 `provider`·`settings.modeId`·`settings.thinkingOptionId`에 그대로 옮겨 적는다. 모델은 항상 적는다. 화면 없이 돌리는 방식(`codex exec`·`agy -p`·`opencode run`·`nohup`)이나 Claude `Agent` 서브에이전트로 다른 모델 몫을 대신 돌리는 방식은 Paseo를 쓸 수 없을 때만 쓰고 이유를 기록한다
- **Paseo 프로필은 쓰지 않는다. 이 표가 유일한 기준이다.** 프로필은 이 PC의 모든 프로젝트가 같이 쓰기 때문에 한 프로젝트의 역할이 다른 프로젝트에 섞인다. `list_profiles`가 비어 있어도 정상이고, 생겨도 이 표가 우선한다. 에이전트 이름(Muse·Sol·Sonnet·Astra·Gemini·Terra·Opus·Fable)은 모든 프로젝트에서 같은 모델을 가리키고, 역할만 프로젝트마다 다르다
- 작업 공간: 총괄이 worktree를 만든 뒤 `create_workspace(isolation="local", path=<worktree 절대경로>, projectId=<총괄 작업 공간의 projectId>)`로 등록하고 그 `workspaceId`를 `create_agent`에 넘긴다. `projectId`를 빼면 Paseo 사이드바에 safetyreport 밖의 새 프로젝트로 뜬다. 브랜치와 worktree는 총괄이 만든다. Paseo가 만들게 하지 않는다(`isolation="worktree"`를 쓰지 않는다)
- Muse는 **OpenCode로만** 호출한다. Codex에 Muse 모델 이름을 넘기는 방식은 쓰지 않는다
- **Gemini 호출 순서(2026-11-10 사용자 결정):** `gemini-4-argon-high`를 먼저 부른다. 한도 초과가 로그·화면으로 확인되면 `gemini-3.8-flash-high`로 같은 일을 다시 맡긴다. 그것도 한도 초과면 Terra에게 맡긴다. 한도 초과가 아닌 오류(인증·권한·도구)는 원인을 고쳐 같은 모델로 다시 부른다
- 결과를 회수해 보고하면 **자기가 만든 에이전트만** 바로 `archive_agent`로 정리한다. 같은 일의 후속 지시는 같은 에이전트에 `send_agent_prompt`로 보낸다. 다른 에이전트·작업 공간·Paseo daemon은 건드리지 않는다
- 모델이 없거나, 권한이 막히거나, 한도에 걸린 경우는 서로 다른 사건으로 기록한다. 위 Gemini 순서 말고는 다른 모델로 조용히 바꾸지 않는다
- 자세한 절차(발주, 질문·권한 요청에 답하기, 끊긴 작업자 이어가기, 완료 감시)는 모바일 레포 `~/projects/safetyreport/safetyreport/docs/agent-dispatch-runbook.md` §0을 따른다

### 작업 규칙
- **계획 게이트:** 계획을 확정하고 기술 검토(반박·보완)를 받은 뒤에 구현·배포를 시작한다. 사용자가 `!계획!` 또는 `!계획만!`이라고 하면 그 계획 작업의 Codex 세션은 **Astra**를 쓴다
- 구현은 Muse에게 먼저 배정하고, 서로 독립된 일은 Sol이 병렬로 맡는다. 같은 파일을 동시에 고치지 않는다(별도 worktree, 소유자 기록)
- **Muse 작업서(2026-11-16 사용자 결정):** Muse에게 주는 작업서에는 모바일 레포 `docs/agent-dispatch-runbook.md` §4 "Muse 작업서"의 공통 문단을 붙인다. 작업서 하나에 덩어리 하나를 넣고, 지킬 규칙은 문장으로 풀어 적는다. 여러 규칙이 맞물리는 설계·안전 경로는 Muse에게 주지 않는다
- **검수자 배정(구현자와 대척점 모델):** 검수는 고정 커밋 + 별도 검수 worktree에서 한다. 모델의 종료 메시지나 빈 출력만으로 완료 처리하지 않는다. 같은 모델이라도 구현과 검수는 별도 에이전트다
  - Muse(OpenCode)가 구현 → **Sol** 검수
  - Sol이 구현 → **Sonnet** 검수
  - Sonnet이 구현 → **Sol** 검수
  - 그 밖(Opus·Terra 등)이 구현 → 기본 **Sol** 검수. 구현자와 같은 모델이면 Sonnet 검수
- **재검수는 제품 동작 결함을 고쳤을 때만(2026-11-24 사용자 결정 D409):** 검수자는 지적마다 "제품 동작 결함"(틀린 결과·자료 손상·보안·무결성 보장 약화)인지 "시험·문서·문구"인지 구분해 적는다. 제품 동작 결함을 고친 경우에만 같은 검수자에게 재검수를 맡긴다. 시험 부족·문서·문구 지적만 남았으면 구현자가 고치고, 총괄이 고친 차이(지적한 시험이 추가됐는지, 제품 코드가 바뀌지 않았는지)를 직접 확인한 뒤 다음 단계로 간다. 이때 재검수는 돌리지 않는다. 고치는 과정에서 제품 코드가 바뀌면 재검수 대상이다. 첫 정식 검수는 지금처럼 반드시 한다
- **전체 사전 검사는 CI에서 한 번(2026-11-24 사용자 결정 D409):** 구현자는 올리기 전에 분석, 바뀐 범위의 시험, 바뀐 범위와 닿는 몇 초짜리 빠른 검사(저장 설정 목록·계약 검사 등)만 돌린다. 전체 사전 검사(모바일은 `tool/verify_refactoring.sh` 13단계, 약 70분)는 저장소에 올린 뒤 CI(`verify.yml`)가 한 번 돌린다. 구현자·검수자가 같은 커밋에서 전체 검사를 따로 되풀이하지 않는다. CI가 떨어지면 원인을 고친다
- 에이전트 제목은 `<에이전트>-<작업>`으로 단다(예: `muse-<작업>`, `sol-review-<작업>`, `sonnet-review-<작업>`, `astra-plan-<작업>`). 구현 세션과 검수 세션을 제목으로 구분한다
- **3회 규칙:** 같은 오류(같은 검수 지적·같은 실패 유형)를 3회 고쳐도 해결되지 않으면 **Astra**를 불러 원인·설계를 다시 본다. 회차는 총괄이 ledger에 센다. 작업자가 일하다 끊긴 것(Paseo 상태 `closed`)은 실행기 이상이지 실패 회차가 아니다
- 조사(Gemini, 한도 시 3.8 Flash, 그다음 Terra) 결론은 총괄이 코드·이미지·시험으로 다시 확인한 뒤에 받아들인다
- **임시 파일은 쓰고 나면 지운다(2026-11-17 사용자 지시):** 이 PC의 `/tmp`는 램디스크가 아니라 디스크다. 남겨 두면 그대로 디스크를 채운다(2026-11-17 `/tmp` 1.45TB). 총괄·구현자·검수자·조사자 모두 `/tmp`와 작업 공간에 만든 임시 작업트리·빌드 산출물·시험용 폴더·컨테이너·볼륨을 **그 일이 끝나면 바로 지운다.** 보고에는 지운 것과 일부러 남긴 것(사유)을 적는다. 남이 만든 것과 쓰는 중인 것은 지우지 않는다. 총괄은 결과를 회수할 때 남은 것이 없는지 확인하고, 모든 작업서에 이 규칙을 적는다
- **GitHub Actions artifact 보관 1일(2026-11-02 사용자 지시, 모든 safetyreport 레포):** 별도 브랜치·개별 빌드·수동 실행 워크플로를 포함해 `actions/upload-artifact`는 항상 `retention-days: 1`로 둔다. artifact 용량은 계정의 모든 레포가 함께 쓴다. 워크플로를 새로 만들거나 고칠 때도 같다
- **하위 에이전트 완료 감시·알람 필수(2026-11-02 사용자 지시):** 총괄은 작업자를 발주·재발주·재개할 때마다 그 자리에서 완료 알림을 켜고(`notifyOnFinish`) 백그라운드 감시도 함께 건다. 감시는 보고 파일 생성·갱신, 질문·권한 요청 대기, 작동 중이던 작업자의 멈춤(`idle`·`closed`·`error`), 한도·용량 오류, 예상 시간 초과를 모두 잡는다. 알림을 처리하면 곧바로 감시를 다시 걸고, 감시 기준 시각(MARK)은 실제로 처리를 마친 보고까지만 올린다. 자세한 명령은 모바일 레포 `docs/agent-dispatch-runbook.md` "완료 감시·알람" 절
- 모델 문자열이 바뀌면 이 표와 사본, 모바일 레포·map 레포의 `docs/agent-dispatch-runbook.md`를 함께 고친다. Paseo 모델 목록에 없는 모델을 써야 하면 사용자에게 요청한다(`~/.paseo/config.json`은 전역 설정이라 작업자가 고치지 않는다)

### 팀 정본(`~/projects/safetyreport/.team/`) 갱신 규칙
- **누가:** `ledger.md`·`HANDOFF.md`는 총괄(Claude). `decisions.md`(사용자 결정 기록)와 결정 요약(`reports/decisions-digest-*.md`)은 **결정 담당 세션**(Hermes, Sol 6.2 — Paseo 제목 `hermes-sol-decisions`)이 고친다(2026-11-21 사용자 결정 D345·D349)
- **언제 (그때마다 즉시):** 총괄은 발주, 회수, 검수 판정, 출고가 생기면 `ledger.md`를 바로 고친다. 발주 기록에는 Paseo `agentId`를 적는다
- **사용자 결정:** 총괄은 사용자 결정이 필요한 질문을 결정 담당에게 보내고, 결정 담당이 사용자에게 묻는다. 사용자의 답(결정 담당 세션에 직접 말한 결정 포함)은 결정 담당이 `decisions.md`에 원문과 번호로 적고 총괄에게 `[결정 D번호]`로 알린다. 총괄은 지난 결정을 기억으로 쓰지 않고 결정 담당에게 조회한다(컨텍스트 압축 뒤에도 같다)
- **인계·세션 종료·재시작 전:** `HANDOFF.md` 맨 위의 현황을 지금 상태로 바꿔 쓴다
- 구현·검수·조사 담당자는 `.team`을 직접 고치지 않는다. 보고서(자기 `status/<이름>.md`, 검수 결과 파일, 보고 메시지)로만 알린다
- 이 갱신은 총괄과 결정 담당이 규정을 지켜서 하는 것이고, 시스템이 자동으로 해 주지 않는다. 사용량이 갑자기 끊기면 마지막 갱신이 빠질 수 있으므로, 재시작하기 전에 사용자가 "팀 정본 갱신해"라고 말하면 그 자리에서 갱신한다
