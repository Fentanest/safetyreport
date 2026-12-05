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

> 정본은 `~/projects/safetyreport/AGENTS.md`의 이 절이다. 각 레포 AGENTS.md의 같은 절은 사본이다. 고칠 때는 정본을 먼저 고친 뒤 사본을 모두 같은 글로 맞춘다(2026-10-31 사용자 결정). 작업자를 띄우는 곳은 **Paseo**다(2026-11-10 D138). 총괄은 Claude다(2026-11-21 D343). Sol·Astra는 6.2를 쓴다(D335)는 **2026-12-05 사용자 결정으로 바뀌었다: Codex가 맡던 Sol 역할은 OpenCode 유료 DeepSeek V4.1 Flash(`opencode-go/deepseek-v4.1-flash`), Astra 역할은 Gemini Neon(`gemini-4-neon-high`), Terra 역할(조사 대체)은 Gemini Hydrogen(`gemini-4-hydrogen-high`)이 맡는다.** Sol·Terra는 역할 이름으로 남긴다. 그때 이미 돌고 있던 Codex 세션은 그대로 둔다. **2026-12-05 사용자가 Codex를 해지했고, 결정 담당 Hermes는 Haiku 5.5로 바꿨다.** **2026-12-05 사용자 결정(D535): 계획 검토는 Neon(계획 검토 세션)과 Opus가 각각 따로 하고, Astra라는 이름은 쓰지 않는다.** **2026-11-28 사용자 결정(D437)으로 부총괄 Neon을 두었고, Claude 총괄이 없을 때의 대리(임시) 총괄도 Neon이다(D454, D338의 「대리 총괄 없음」을 대체).** 구현·수리는 총괄 → Neon → 구현자 순서로 맡기고, 검수는 지시한 Neon이 하며, 통합 직전에 총괄이 직접 감사한다(D446). 이 결정으로 D39의 대척점 모델 정식 검수(Sol·Sonnet)는 없어졌고 Sonnet은 표에서 뺐다. 조사 모델은 곧 없어지는 argon 대신 Hydrogen을 쓴다(D438). **2026-12-05 사용자 결정: 조사 담당은 Hydrogen 하나로 하고, Flash·Terra 대체 순서는 없앤다.** 어려운 작업은 Neon이 직접 고치고 별도 Opus가 검수하며(D440), 3회 규칙은 5회 규칙으로 바꿨다(D441). 시험 기기는 기기 전용 Neon이 맡는다(D442).

| 역할 | 에이전트 | `create_agent`의 `provider` | `modeId` | `thinkingOptionId` |
|---|---|---|---|---|
| 총괄·지휘·통합·최종 판정 | Claude | 사용자가 Paseo 앱에서 직접 띄운다 | | |
| **대리(임시) 총괄**: Claude 총괄이 없을 때(사용량 소진 등) 총괄 몫을 맡는다 | Neon(대리 총괄 세션) | `antigravity/gemini-4-neon-high` | `full-access` | (없음) |
| **부총괄**: 총괄에게 받은 일의 원인 찾기·코드 파악, 구현자 지시, 검수, 총괄 보고. 제품 코드는 어려운 작업일 때만 직접 고친다 | Neon | `antigravity/gemini-4-neon-high` | `full-access` | (없음) |
| **시험 기기 전용**: 받은 점검 항목대로 시험 기기를 조작해 시험하고 결과를 보고한다 | Neon(기기 전용 세션) | `antigravity/gemini-4-neon-high` | `full-access` | (없음) |
| **구현 1순위** | Muse | `opencode/opencode-go/muse-spark-1.3-contributor` | `build` | (기본) |
| 구현 병렬, 계약·데이터·보안·CI·통합 | Sol(DeepSeek) | `opencode/opencode-go/deepseek-v4.1-flash` | `build` | `high` |
| 구현: 사용자가 Hy4 Flash를 지정할 때 | Hy4 Flash | `opencode/opencode-go/hy4-flash` | `build` | `high` |
| **계획**: `!계획!`·`!계획만!` 요청 때와 큰 기능의 계획 기술검토·반박, 그리고 **5회 규칙에서 Neon 직접 수정·Opus 검수로도 안 풀릴 때의 해결**. 같은 계획을 Opus도 따로 검토한다 | Neon(계획 검토 세션) | `antigravity/gemini-4-neon-high` | `full-access` | (없음) |
| **웹 검색·조사·리서치** | Hydrogen | `antigravity/gemini-4-hydrogen-high` | `full-access` | (없음) |
| Claude 작업자: 디자인, Neon이 직접 고친 것의 검수, 기기 전용 Neon이 한도일 때의 기기 시험, 계획 검토(Neon 계획 검토 세션과 따로) | Opus | `claude/claude-opus-5-5` | `bypassPermissions` | (기본) |
| 자문(필요할 때만, "advisor 호출"): 검수·구현을 대신하지 않는다 | Fable | `claude/claude-fable-5-2` | `auto` | (기본) |

### 띄우는 규칙
- 모든 작업자는 **Paseo 에이전트로 띄워 사용자가 Paseo 앱에서 직접 볼 수 있게 한다.** 위 표의 값을 `provider`·`settings.modeId`·`settings.thinkingOptionId`에 그대로 옮겨 적는다. 모델은 항상 적는다. 화면 없이 돌리는 방식(`agy -p`·`opencode run`·`nohup`. `codex exec`는 2026-12-05 Codex 해지로 쓸 수 없다)이나 Claude `Agent` 서브에이전트로 다른 모델 몫을 대신 돌리는 방식은 Paseo를 쓸 수 없을 때만 쓰고 이유를 기록한다. 안에서 따로 하위 작업자를 돌리는 `gemini-pro-orchestrator-*` 모델은 그 작업자가 Paseo에 보이지 않으므로 쓰지 않는다
- **누가 누구를 띄우나:** 총괄은 묶음 Neon, 기기 전용 Neon, 계획 검토(Neon 계획 검토 세션·Opus), 조사(Hydrogen), Fable, 그리고 아래 「작은 일」의 구현자를 띄운다. 묶음 Neon은 자기 묶음의 구현자(Muse·Sol), 자기가 직접 고친 것을 검수할 Opus, 그 묶음에 필요한 조사(Hydrogen)를 띄운다. 디자인은 Opus가 맡고(D443), 총괄이 발주서에 적었을 때 묶음 Neon이 띄운다
- **Paseo 프로필은 쓰지 않는다. 이 표가 유일한 기준이다.** 프로필은 이 PC의 모든 프로젝트가 같이 쓰기 때문에 한 프로젝트의 역할이 다른 프로젝트에 섞인다. `list_profiles`가 비어 있어도 정상이고, 생겨도 이 표가 우선한다. 에이전트 이름(Neon·Muse·Sol·Hydrogen·Opus·Fable)은 위 표의 모델을 가리킨다
- **작업 공간:** 총괄이 묶음마다 브랜치와 worktree를 하나씩 만들고 `create_workspace(isolation="local", path=<worktree 절대경로>, projectId=<총괄 작업 공간의 projectId>)`로 등록한 뒤 그 `workspaceId`로 Neon을 띄운다. Neon은 묶음 브랜치에서 구현자마다 worktree를 따로 만들어 같은 `projectId`로 등록하고, 구현자의 결과를 묶음 브랜치에 합친다. `projectId`를 빼면 Paseo 사이드바에 safetyreport 밖의 새 프로젝트로 뜬다. Paseo가 브랜치·worktree를 만드는 방식(`isolation="worktree"`)은 쓰지 않는다
- Muse는 **OpenCode로만** 호출한다. Codex에 Muse 모델 이름을 넘기는 방식은 쓰지 않는다
- **조사(2026-12-05 사용자 결정, D438의 대체 순서를 없앰):** 조사는 `antigravity/gemini-4-hydrogen-high` 하나만 쓴다. 한도 초과가 로그·화면으로 확인되면 다른 모델로 바꾸지 않고 총괄이 사용자에게 알린다. 한도 초과가 아닌 오류(인증·권한·도구)는 원인을 고쳐 같은 모델로 다시 부른다
- **Neon이 한도에 걸리면(D437):** 다른 모델로 Neon을 대신 띄우지 않는다. 총괄이 그 묶음의 Neon 몫(지시·검수·보고 정리)을 직접 이어받는다. 이미 일하는 구현자는 그대로 두고, 총괄이 그 구현자에게 직접 지시한다. 기기 전용 Neon이 한도에 걸리면 Opus 전용 세션(`opus-device`)이 같은 일을 맡는다(D442). Neon이 다시 쓸 수 있게 되면, 총괄이 대신하던 Neon 몫(검수·계획 검토 포함)을 Neon에게 넘긴다(D534).
- **대리(임시) 총괄(D454):** Claude 총괄이 없을 때(사용량 소진 등)는 Neon이 대리 총괄을 맡는다. 사용자가 띄우거나, 총괄이 사용량이 다하기 전에 `HANDOFF.md`를 고쳐 쓰고 띄운다. 대리 총괄 Neon은 묶음 Neon과 다른 세션으로 띄워, 자기가 검수한 묶음을 자기가 감사하지 않게 한다. 대리 총괄은 이 절의 총괄 몫(묶기·발주·감독·통합 직전 감사·통합·`ledger.md`·`HANDOFF.md` 갱신)을 하고, 사용자 결정은 지금처럼 결정 담당 세션을 거친다. Claude 총괄이 돌아오면 `HANDOFF.md` 맨 위 현황으로 인계하고 물러난다
- **정리:** 각자 **자기가 띄운 에이전트만** `archive_agent`로 정리한다. Neon은 묶음을 보고하기 전에 자기가 띄운 작업자와 그 worktree를 정리한다. 총괄은 통합한 뒤 Neon과 묶음 worktree를 정리한다. **작업 공간도 정리해 사이드바에서 뺀다(D451):** 에이전트를 archive한 뒤 그 일에 쓴 작업 공간을 `archive_workspace`로 정리한다. 작업 공간 정리는 폴더를 지우지 않으므로(2026-11-28 실측: `removedDirectory:false`, 미추적 파일 보존) worktree 폴더는 합쳐졌고 남길 파일이 없음을 확인한 뒤 `git worktree remove`로 따로 지운다. 작업 공간을 정리하면 그 안의 에이전트도 함께 정리되므로, 아직 쓰는 에이전트가 있는 작업 공간은 정리하지 않는다. 특히 총괄·결정 담당처럼 홈 폴더를 함께 쓰는 작업 공간은 정리하지 않는다. 자기가 만든 작업 공간만 정리한다. Neon은 자기가 띄운 작업자의 작업 공간을, 총괄은 통합한 뒤 묶음 작업 공간을 정리한다. 같은 일의 후속 지시는 같은 에이전트에 `send_agent_prompt`로 보낸다. 다른 에이전트·작업 공간·Paseo daemon은 건드리지 않는다
- **OpenCode 추론 단계(2026-12-05 사용자 결정·실측):** DeepSeek V4.1 Flash와 Hy4 Flash는 `thinkingOptionId`를 `high`로 띄운다. 그 모델이 지원하는 값만 쓴다(DeepSeek V4.1 Flash: low·high·max, Hy4 Flash: none·high). 없는 값(예: medium·xhigh)을 넣으면 만들 때는 통과하고 첫 실행에서 `Variant unavailable` 오류로 멈춘다. 띄운 직후 `get_agent_status`로 error가 아닌지 확인한다
- 모델이 없거나, 권한이 막히거나, 한도에 걸린 경우는 서로 다른 사건으로 기록한다. 위 Neon 한도 규칙 말고는 다른 모델로 조용히 바꾸지 않는다
- 자세한 절차(발주, Neon 묶음 절차, 질문·권한 요청에 답하기, 끊긴 작업자 이어가기, 완료 감시)는 모바일 레포 `~/projects/safetyreport/safetyreport/docs/agent-dispatch-runbook.md` §0을 따른다

### 작업 규칙
- **계획 게이트:** 계획을 확정하고 기술 검토(반박·보완)를 받은 뒤에 구현·배포를 시작한다. 사용자가 `!계획!` 또는 `!계획만!`이라고 하거나 큰 기능이면, Neon이 쓴 지시안을 총괄이 계획 검토(Neon 계획 검토 세션과 Opus가 각각)에 넘겨 검토받은 뒤 구현을 시작한다
- **구현·수리는 Neon을 거친다(D437):** 총괄은 같은 코드·기능을 건드리는 일들을 한 묶음으로 묶어 Neon 하나에게 맡긴다. 서로 닿지 않는 일은 묶음마다 Neon을 따로 띄운다. 총괄은 발주서에 그 묶음이 맡는 파일·기능과, 함께 쓰는 자원 가운데 그 묶음이 쓸 것(`main.dart`·테마·Provider·`pubspec.yaml`·Manifest·Gradle 같은 공용 파일, 시험 기기, 206 접근)을 적는다. 적히지 않은 것이 필요하면 Neon은 쓰지 않고 총괄에게 요청한다. 같은 파일을 두 묶음이 동시에 고치지 않는다. 206 운영 변경·출고·스토어 업로드는 지금처럼 사용자 승인이 있어야 한다
- **작은 일은 총괄이 바로 맡긴다(D437):** 한두 줄 문서·문구 수정처럼 제품 동작이 바뀌지 않는 아주 작은 일은 총괄이 구현자에게 바로 맡기고, 그 일의 지시·검수를 총괄이 한다
- **Neon이 하는 일:** 수리면 원인을 코드·로그·실측에서 직접 찾아(파일:줄) 구현자에게 수리를 지시한다. 기능이면 고칠 곳의 코드를 파악한 뒤 지시한다. 제품 코드는 구현자가 고친다. **어려운 작업이면 Neon이 직접 고칠 수 있다(D440).** 그때는 어려운 이유를 보고서에 적고, Neon이 띄운 별도 Opus 세션이 고정 커밋·별도 worktree에서 그 수정을 검수한다(검수 항목은 아래 Neon 검수와 같다). 총괄은 보고를 보고 그 판단을 바꿀 수 있다. 구현자는 Muse에게 먼저 배정하고, 서로 독립된 일은 Sol이 병렬로 맡는다. 같은 파일을 동시에 고치지 않는다(별도 worktree, 소유자 기록)
- **시험 기기(D442):** 시험 기기(S20·K20·Fold·iPhone 등)는 총괄이 띄운 기기 전용 Neon 세션 하나가 맡고, 다른 세션은 기기를 직접 조작하지 않는다. 묶음 Neon은 기기 시험이 필요하면 시험할 빌드와 SHA, 설치 방법, 점검할 부분과 통과 기준을 적어 기기 전용 Neon에게 보낸다. 기기 전용 Neon은 받은 순서대로 시험하고 결과(화면·로그·통과 여부)를 요청한 Neon과 총괄에게 보고한다. 기기 연결·조작 규칙은 홈 `~/projects/safetyreport/CLAUDE.md` 「시험 기기」 절과 모바일 레포 런북을 따른다
- **작업서:** Neon이든 총괄이든 구현자에게 주는 작업서에는 원인 수리 원칙, 임시 파일 삭제, artifact 1일 보관, 보고할 경로를 적는다. Muse 작업서에는 모바일 레포 `docs/agent-dispatch-runbook.md` §4 "Muse 작업서"의 공통 문단을 붙이고(2026-11-16 사용자 결정), 작업서 하나에 덩어리 하나를 넣고, 지킬 규칙은 문장으로 풀어 적는다. 여러 규칙이 맞물리는 설계·안전 경로는 Muse에게 주지 않는다
- **검수는 지시한 Neon이 한다(D437, D39의 대척점 검수를 대체):** 구현자는 끝나면 지시한 Neon에게 보고한다. Neon은 고정 커밋에서 직접 검수한다. 지시대로 됐는지, 원인 설명이 실제 응답·로그·실측과 맞는지, 수리를 빼면 실패하는 시험이 있는지, 바뀐 파일이 맡긴 범위 안인지, 우회·덮기가 없는지를 본다. 구현자의 종료 메시지나 빈 출력만으로 완료 처리하지 않는다. 지적을 고친 뒤 다시 확인하는 것도 Neon이 한다
- **전체 사전 검사는 CI에서 한 번(2026-11-24 사용자 결정 D409):** 구현자는 올리기 전에 분석, 바뀐 범위의 시험, 바뀐 범위와 닿는 몇 초짜리 빠른 검사(저장 설정 목록·계약 검사 등)만 돌린다. 전체 사전 검사(모바일은 `tool/verify_refactoring.sh` 13단계, 약 70분)는 저장소에 올린 뒤 CI(`verify.yml`)가 한 번 돌린다. 같은 커밋에서 전체 검사를 따로 되풀이하지 않는다. CI가 떨어지면 원인을 고친다
- **CI용 push(D439):** Neon은 자기 묶음 브랜치를 CI용으로 원격에 올릴 수 있다. main·dev·태그·릴리즈 브랜치와 강제 덮어쓰기는 여기에 들지 않는다. CI 결과를 볼 때는 그 실행의 커밋 SHA가 자기가 올린 SHA와 같은지 먼저 확인한다
- **합치기 전에 CI를 직접 돌린다(D447):** safetyreport 레포의 CI는 push만으로는 돌지 않는다(모바일 `verify.yml`, map `product-check.yml`, auth `check.yml`은 PR·수동 실행 전용). Neon은 총괄에게 통합을 요청하기 전에 묶음 브랜치에서 그 레포의 검사 워크플로를 직접 실행한다(`gh workflow run <워크플로> --ref <묶음 브랜치>`, 모바일은 `distributed_verify=true`). 검사 워크플로가 없는 레포(ops-console 등)는 고정 커밋에서 그 레포의 시험 명령을 돌린다. 여러 레포를 건드린 묶음은 레포마다 돌린다. 보고서에는 레포별 실행 번호와 SHA를 적고, 총괄은 감사에서 그 SHA가 통합할 SHA와 같은지 확인한다. 통과한 CI가 없는 SHA는 통합하지 않는다
- **Neon 보고:** 묶음이 모두 끝나면 Neon은 총괄에게 보고서로 알린다. 보고서에는 한 일, 원인(파일:줄)과 수리, 검수 결과, CI 실행 번호와 그 SHA, 띄운 작업자의 agentId, 실패 회차, 지운 것과 남긴 것(사유), 남은 일을 적는다
- **통합 직전 총괄 감사(D446):** 총괄은 묶음 브랜치·worktree를 통합하고 세션을 정리하기 바로 전에 직접 감사한다. 보고서의 검수 결과와 같은 SHA의 CI 통과를 확인하고, 실제 diff를 읽어 원인 설명이 코드와 맞는지, 바뀐 파일이 맡긴 범위 안인지, 덮거나 우회한 수리가 없는지 본다. 문제가 있으면 통합하지 않고 Neon에게 되돌려 보낸다. 감사를 통과한 뒤에 통합하고 세션을 정리한다
- **총괄의 감독:** 총괄은 Neon과 그 아래 작업자를 지켜보다가 바로잡는다. 바로잡을 때는 이런 경우다: Neon이 직접 하지 못하는 일(시험 기기, Mac mini, 권한, 공용 자원)이 있을 때, 다른 커밋의 CI를 보고 있을 때, 표와 다른 모델을 쓸 때, 덮는 수리를 받아들일 때. 지시는 Neon에게 한다. Neon이 끊기거나 멈췄을 때만 구현자에게 직접 지시하고, 그 내용을 Neon에게도 알린다
- 에이전트 제목은 `<에이전트>-<작업>`으로 단다(예: `neon-<작업>`, `neon-device`, `muse-<작업>`, `sol-<작업>`, `opus-review-<작업>`, `opus-design-<작업>`, `hydrogen-<작업>`, `neon-plan-<작업>`, `opus-plan-<작업>`)
- **5회 규칙(D441, 이전 3회 규칙을 대체):** 같은 오류(같은 검수 지적·같은 실패 유형)를 구현자가 5회 고쳐도 해결되지 않으면 어려운 작업으로 보고 Neon이 한 번 직접 고친다. 그 수정은 별도 Opus 세션이 검수한다. 그래도 해결되지 않으면 Neon은 멈추고 총괄에게 보고하고, 총괄은 Neon의 원인 판단과 기록을 붙여 계획 검토(Neon 계획 검토 세션과 Opus)에게 원인·설계를 다시 보게 한다. 회차는 Neon이 세어 보고에 적고 총괄이 ledger에 옮긴다. 작업자가 일하다 끊긴 것(Paseo 상태 `closed`)은 실행기 이상이지 실패 회차가 아니다
- 조사(Hydrogen) 결론은 조사를 맡긴 쪽(총괄 또는 Neon)이 코드·이미지·시험으로 다시 확인한 뒤에 받아들인다
- **임시 파일은 쓰고 나면 지운다(2026-11-17 사용자 지시):** 이 PC의 `/tmp`는 램디스크가 아니라 디스크다. 남겨 두면 그대로 디스크를 채운다(2026-11-17 `/tmp` 1.45TB). 총괄·Neon·구현자·조사자 모두 `/tmp`와 작업 공간에 만든 임시 작업트리·빌드 산출물·시험용 폴더·컨테이너·볼륨을 **그 일이 끝나면 바로 지운다.** 보고에는 지운 것과 일부러 남긴 것(사유)을 적는다. 남이 만든 것과 쓰는 중인 것은 지우지 않는다. 총괄과 Neon은 결과를 회수할 때 남은 것이 없는지 확인하고, 모든 작업서에 이 규칙을 적는다
- **GitHub Actions artifact 보관 1일(2026-11-02 사용자 지시, 모든 safetyreport 레포):** 별도 브랜치·개별 빌드·수동 실행 워크플로를 포함해 `actions/upload-artifact`는 항상 `retention-days: 1`로 둔다. artifact 용량은 계정의 모든 레포가 함께 쓴다. 워크플로를 새로 만들거나 고칠 때도 같다
- **하위 에이전트 완료 감시·알람 필수(2026-11-02 사용자 지시):** 작업자를 발주·재발주·재개할 때마다 그 자리에서 완료 알림(`notifyOnFinish`)을 켠다. Neon도 자기가 띄운 작업자에 켠다. 총괄은 백그라운드 감시를 함께 걸고, 감시 대상에 Neon과 그 아래 작업자를 모두 넣는다. 감시는 보고 파일 생성·갱신, 질문·권한 요청 대기, 작동 중이던 작업자의 멈춤(`idle`·`closed`·`error`), 한도·용량 오류, 예상 시간 초과를 모두 잡는다. 알림을 처리하면 곧바로 감시를 다시 걸고, 감시 기준 시각(MARK)은 실제로 처리를 마친 보고까지만 올린다. 자세한 명령은 모바일 레포 `docs/agent-dispatch-runbook.md` "완료 감시·알람" 절
- 모델 문자열이 바뀌면 이 표와 사본, 모바일 레포·map 레포의 `docs/agent-dispatch-runbook.md`를 함께 고친다. Paseo 모델 목록에 없는 모델을 써야 하면 사용자에게 요청한다(`~/.paseo/config.json`은 전역 설정이라 작업자가 고치지 않는다)

### 팀 정본(`~/projects/safetyreport/.team/`) 갱신 규칙
- **누가:** `ledger.md`·`HANDOFF.md`는 총괄(Claude). 총괄이 없을 때는 대리 총괄 Neon(D454). `decisions.md`(사용자 결정 기록)와 결정 요약(`reports/decisions-digest-*.md`)은 **결정 담당 세션**(Hermes, Haiku 5.5 `hermes/anthropic:claude-haiku-5-5` — Paseo 제목 `hermes-sol-decisions`, 2026-12-05 Codex 해지로 Sol 6.2에서 바꿈)이 고친다(2026-11-21 사용자 결정 D345·D349)
- **언제 (그때마다 즉시):** 총괄은 Neon 발주, Neon 보고 회수, 통합, 출고가 생기면 `ledger.md`를 바로 고친다. 발주 기록에는 Paseo `agentId`를 적고, Neon 아래 작업자의 `agentId`와 실패 회차는 Neon 보고서에서 옮겨 적는다
- **사용자 결정:** 총괄은 사용자 결정이 필요한 질문을 결정 담당에게 보내고, 결정 담당이 사용자에게 묻는다. 사용자의 답(결정 담당 세션에 직접 말한 결정 포함)은 결정 담당이 `decisions.md`에 원문과 번호로 적고 총괄에게 `[결정 D번호]`로 알린다. 총괄은 지난 결정을 기억으로 쓰지 않고 결정 담당에게 조회한다(컨텍스트 압축 뒤에도 같다). Neon도 지난 결정을 기억으로 쓰지 않고 결정 담당에게 직접 조회한다. 사용자에게 새로 물을 일은 총괄에게 올린다(D444)
- **인계·세션 종료·재시작 전:** `HANDOFF.md` 맨 위의 현황을 지금 상태로 바꿔 쓴다
- Neon·구현·조사 담당자는 `.team`을 직접 고치지 않는다. 보고서(자기 `status/<이름>.md`, 보고 메시지)로만 알린다
- 이 갱신은 총괄과 결정 담당이 규정을 지켜서 하는 것이고, 시스템이 자동으로 해 주지 않는다. 사용량이 갑자기 끊기면 마지막 갱신이 빠질 수 있으므로, 재시작하기 전에 사용자가 "팀 정본 갱신해"라고 말하면 그 자리에서 갱신한다

