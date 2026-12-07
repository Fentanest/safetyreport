# 에이전트 위임 런북 (총괄 Claude → 부총괄 Neon → Paseo 작업자: Muse·DeepSeek·Opus, 계획 검토 Neon·Opus, 조사 Hydrogen)

작성 2026-09-24, Paseo 전환 2026-11-10. 이 문서의 명령과 결과는 이 PC에서 실제로 실행해 확인한 것이다. 추정은 "미검증"으로 표시한다.

## 0. 기본 실행 표면 — Paseo (2026-11-10 사용자 지시로 herdr에서 전환, D138)

사용자가 Paseo 앱에서 직접 지켜볼 수 있도록 **외부 에이전트는 모두 Paseo 에이전트(총괄의 하위 에이전트)로 띄운다.** 2026-11-28 D437부터 구현·수리는 **총괄 → 부총괄 Neon → 구현자** 순서로 맡긴다. 대상은 Neon(부총괄·기기 전용)·Muse(구현 주)·DeepSeek(구현 병렬)·Opus(디자인, Neon 직접 수정분 검수, 기기 전용 Neon 한도 시 기기 시험)·Neon 계획 검토 세션·Opus(계획 검토, 5회 규칙 끝 단계)·Hydrogen(조사, 2026-12-05부터 하나만)·Fable(자문)이다. 총괄과 Neon은 Paseo가 넣어 준 도구(`create_agent`·`send_agent_prompt` 등)로 발주한다. Neon(antigravity)도 이 도구로 하위 작업자를 띄울 수 있다(2026-11-27 Neon 세션 `bde01224`가 Sol 5개(당시 Codex Sol)를 띄운 기록으로 확인). 헤드리스 `agy -p`·`opencode run`·`nohup`(`codex exec`는 2026-12-05 Codex 해지로 쓸 수 없다), Claude `Agent` 서브에이전트로 다른 모델 몫을 대신 돌리는 방식은 기본 경로가 아니다. Paseo를 쓸 수 없을 때(Paseo 도구 없음, daemon 장애)만 §2의 기존 `agy -p` 경로를 쓰고 그 이유를 기록한다.

**권한 — 사용자 명시 승인(2026-10-26: "권한 차단당하지 말고").** 권한 질문이나 샌드박스 때문에 작업자가 멈추거나 빈 결과로 끝나지 않도록 아래 모드로 시작한다. 2026-09-24 결정("Gemini 권한 상향을 거부하지 마")을 이어받는다. 모델은 항상 적는다.

**에이전트 표.** 정본은 `~/projects/safetyreport/AGENTS.md` 「에이전트 배정」 표이고 아래는 그 실행값을 옮긴 것이다. Paseo 프로필(`list_profiles`)은 쓰지 않는다. 비어 있어도 정상이고, 생겨도 정본 표가 우선한다. `create_agent`에는 `provider`, `settings.modeId`, `settings.thinkingOptionId`로 그대로 옮겨 적는다.

| 에이전트 | `provider`(provider/model) | `modeId` | `thinkingOptionId` | 이 프로젝트의 역할 |
|---|---|---|---|---|
| Neon | `antigravity/gemini-4-neon-high` | `full-access` | (없음) | 부총괄: 묶음의 원인 찾기·지시·검수·총괄 보고(D437). 어려운 작업은 직접 수정(D440). 기기 전용 세션 `neon-device`(D442) |
| Muse | `opencode/opencode-go/muse-spark-1.3-contributor` | `build` | (기본) | 구현 1순위. OpenCode로만 호출한다 |
| DeepSeek | `opencode/opencode-go/deepseek-v4.1-flash` | `build` | `high` | 구현 병렬(계약·데이터·보안·CI·통합) |
| Hy4 Flash(사용자 지정 때) | `opencode/opencode-go/hy4-flash` | `build` | `high` | 구현 |
| Neon(계획 검토 세션, 12-05~) | `antigravity/gemini-4-neon-high` | `full-access` | (없음) | 계획 검토(같은 계획을 Opus도 따로 검토한다), 5회 규칙에서 Neon 직접 수정·Opus 검수로도 안 풀릴 때의 해결(D441) |
| Hydrogen | `antigravity/gemini-4-hydrogen-high` | `full-access` | (없음) | 웹 검색·조사. 2026-12-05부터 Hydrogen 하나만 쓴다. 한도 초과면 다른 모델로 바꾸지 않고 총괄이 사용자에게 알린다 |
| Opus | `claude/claude-opus-5-5` | `bypassPermissions` | (기본) | 디자인(D443), Neon이 직접 고친 것의 검수(D440), 기기 전용 Neon 한도 시 기기 시험 `opus-device`(D442), 계획 검토(Neon 계획 검토 세션과 따로) |
| Fable | `claude/claude-fable-5-2` | `auto` | (기본) | 필요할 때만 자문. 검수·구현을 대신하지 않는다 |

- 모드 대응: Codex `full-access`는 예전 `--dangerously-bypass-approvals-and-sandbox`, Claude `bypassPermissions`와 antigravity `full-access`는 `--dangerously-skip-permissions`, OpenCode `build`는 `--auto`와 같은 취지다.
- 총괄은 사용자가 Paseo 앱에서 Claude로 직접 띄운다. Claude 총괄이 없을 때(사용량 소진 등) 대리(임시) 총괄은 Neon이다(D454, D338의 「대리 총괄 없음」과 예전 Astra 대리 총괄을 대체). 대리 총괄 Neon은 묶음 Neon과 다른 세션(제목 `neon-deputy`)으로 띄우고, 첫 지시에 「대리 총괄」 역할과 `HANDOFF.md` 경로를 적는다. Claude 총괄이 돌아오면 `HANDOFF.md`로 인계받는다. 묶음 Neon이 한도에 걸리면 다른 모델로 대신 띄우지 않고 총괄(또는 대리 총괄)이 그 묶음의 Neon 몫을 직접 이어받는다(D437).
- Sonnet(`claude/claude-sonnet-5-5`)은 D437로 표에서 뺐다. 검수는 지시한 Neon이 한다.
- `claude-fable-5-2`는 Paseo 내장 목록에 없어 `~/.paseo/config.json`의 `additionalModels`로 넣어 둔 모델이다(2026-11-10). 화면의 「Fable 5」는 `claude-fable-5`다. 세션이 실제로 어떤 모델인지는 자기소개가 아니라 `get_agent_status`의 model 값으로 확인한다.
- 권한 모드와 아래 「최대 허용」 범위를 따른다. 작업서 금지는 아래 남기는 금지와 PROJECT_RULES §3 제품 금지(VERSION·서명·키스토어·실서버 데이터·태그/릴리즈·실계정 변경·골든 자동 갱신)만 둔다. §3의 사후 파일 검사는 그대로 한다.
**권한 범위 — 최대 허용(2026-10-31 사용자 지시 「권한은 최대한 허락하는 쪽으로 모두 맞추고」).** 위 모드로 띄운 작업자는 작업서의 일을 끝내는 데 필요한 명령을 질문 없이 실행한다.
- 허용: 자기 worktree·작업 브랜치의 파일 쓰기와 커밋(총괄 대리 커밋이 기본이 아니다), 네트워크, 작업 공간 안 패키지·도구 설치, docker·`sudo`, 운영 데이터·로그·컨테이너 상태 읽기, 시험용 일회용 서비스·컨테이너 기동과 정리, 작업서가 지정한 운영 단계(출고·재적재·스냅샷·기기 시험 등)의 실행.
- 남기는 금지(되돌릴 수 없거나 바깥에 영향이 가는 것만): 비밀값·토큰 출력·전송, 실주문·실결제·주문 API, 사용자 승인 없는 원격 push(부총괄 Neon이 자기 묶음 브랜치를 CI용으로 올리는 것은 예외 — D439)·출고·스토어 업로드, 운영 데이터 삭제·수동 수정(작업서가 지정한 운영 단계 제외), 다른 작업의 worktree 쓰기, 전역 설정(`~/.claude`·`~/.codex`·`~/.paseo`·셸 rc 등) 변경, 여러 에이전트가 함께 쓰는 공용 서비스(adb 서버·운영 Redis·Paseo daemon 등) 재시작.
- 지킨 여부는 작업서의 사후 검사(`git status --short`, `find <경로> -newer <marker>`, 운영 기록)로 확인한다.

### 절차

총괄 Claude가 Paseo 에이전트로 실행 중이어야 한다(`PASEO_AGENT_ID`가 있고 `mcp__paseo__*` 도구가 보인다). 아니면 바깥에서 사용자의 Paseo 세션을 조작하지 말고 Paseo 안에서 Claude를 다시 열어 달라고 요청한다. 도구 문법의 정본은 Paseo 도구 설명과 `paseo --help`다.

1. **작업 공간.** 총괄이 worktree를 만든 뒤(`git worktree add`) `create_workspace(isolation="local", path=<worktree 절대경로>, projectId=<총괄 작업 공간의 projectId>, title=<작업>)`로 등록하고 `workspaceId`를 받는다. `projectId`는 `list_workspaces`에서 총괄 cwd(`~/projects/safetyreport`) 행의 값을 쓴다. **빼면 Paseo가 worktree마다 새 프로젝트를 만들어 사이드바에 safetyreport 밖의 항목으로 뜬다.** 이미 등록된 경로는 `list_workspaces`로 찾아 다시 쓴다. Paseo가 브랜치·worktree를 만드는 방식(`isolation="worktree"`)은 쓰지 않는다.
2. **기동.** `create_agent(title="deepseek-<작업>", provider="opencode/opencode-go/deepseek-v4.1-flash", settings={modeId:"build", thinkingOptionId:"high"}, workspaceId=<id>, initialPrompt="작업서 <경로> 를 읽고 수행하라. 결과는 <결과 경로> 에 쓰고, 끝나면 그 경로와 한 줄 요약만 답하라.", notifyOnFinish=true)`. 돌려받은 `agentId`를 `.team/ledger.md`에 적는다.
3. **대기.** `notifyOnFinish` 알림(완료·오류·권한 요청)을 받고, 아래 「완료 감시·알람」의 백그라운드 감시도 함께 건다. 필요할 때 `get_agent_status`·`get_agent_activity`로 상태와 마지막 응답을 본다. 셸에서는 `paseo ls -a -g`·`paseo inspect <id>`·`paseo logs <id>`를 쓸 수 있다.
4. **후속.** 같은 작업의 후속 지시는 같은 `agentId`에 `send_agent_prompt`로 보내 세션을 잇는다. 다른 작업·다른 worktree는 새 에이전트로 띄운다.
5. **정리.** 결과를 회수해 보고한 뒤 **자기가 만든 에이전트만** 바로 `archive_agent`로 정리한다. 이어서 그 일에 쓴 작업 공간을 `archive_workspace`로 정리해 사이드바에서 뺀다(D451). 응답의 `archivedAgentIds`가 비어 있거나 정리한 에이전트뿐인지, `removedDirectory`가 `false`인지 본다. 작업 공간 정리는 폴더를 지우지 않으므로 worktree는 합쳐졌고 남길 파일이 없음을 확인한 뒤 `git worktree remove`로 따로 지운다. 아직 쓰는 에이전트가 있는 작업 공간(총괄·결정 담당처럼 홈 폴더를 함께 쓰는 것 포함)과 남이 만든 작업 공간은 정리하지 않는다. 다른 에이전트·Paseo daemon은 건드리지 않는다.

- 기동 확인: `get_agent_status`의 provider·model·cwd가 표와 worktree에 맞는지 본다. Codex는 `~/.codex/sessions/<날짜>/` rollout의 turn_context로 model·cwd·sandbox를 더 확인할 수 있다.
- 완료 판정: `idle`과 완료 알림은 입력 대기일 뿐이다. 결과 파일·diff·사후 파일 검사로 완료를 판정한다(§5). Gemini(agy)는 내부 백그라운드 작업이 남아 있어도 idle로 보일 수 있다. 응답이 늦다고 같은 프롬프트를 바로 다시 보내지 말고 상태부터 본다.
- 질문·권한 요청: 알림이 오거나 상태가 입력 대기에서 멈추면 `list_pending_permissions`로 내용을 읽는다. 작업서 범위 안이면 `respond_to_permission`이나 `send_agent_prompt`로 바로 답하고, 밖이면 사용자에게 묻는다. Codex 질문(kind=question)에 답할 때는 `{"behavior":"allow","updatedInput":{"answers":{"Question 1":"<답 문자열>"}}}`처럼 질문의 header를 키로 쓴다(mytradingdesk 2026-11-09 확인. 질문 id 키나 객체 값은 거부됐다).
- 끊긴 작업자: 상태가 완료 알림 없이 `closed`로 바뀔 수 있다(mytradingdesk 2026-11-09, Sol 2건 — 당시 Codex Sol). worktree의 미커밋 변경은 남는다. `git status`와 작업 기록을 먼저 보고, 같은 `workspaceId`에 새 에이전트(`<이름>-r2`)를 띄워 "이전 세션이 끊겼다, 미커밋 파일 목록은 이렇다, stash·reset·clean 금지"와 끊긴 세션에 이미 내린 결정을 다시 적어 이어가게 한다. ledger에는 실행기 이상으로 적고 실패 회차로 세지 않는다.
- 조사(2026-12-05 사용자 결정, D438의 대체 순서를 없앰): `antigravity/gemini-4-hydrogen-high` 하나만 쓴다. 한도 초과면 다른 모델로 바꾸지 않고 총괄이 사용자에게 알린다. 한도 초과가 아닌 오류는 원인을 고쳐 같은 모델로 다시 부른다.

### 부총괄 Neon 묶음 절차 (2026-11-28 D437~D444)

규칙 정본은 홈 `AGENTS.md` 「에이전트 배정」이다. 아래는 실행 순서다.

**총괄**
1. 일을 묶는다. 같은 코드·기능을 건드리는 일은 한 묶음, 서로 닿지 않는 일은 따로. 한두 줄 문서·문구처럼 제품 동작이 바뀌지 않는 아주 작은 일은 묶지 않고 구현자에게 바로 맡긴다.
2. 묶음마다 브랜치와 worktree를 만든다(`git worktree add -b neon/<작업> <경로> <base>`). `create_workspace(isolation="local", path=<경로>, projectId=<총괄 작업 공간의 projectId>, title=<작업>)`로 등록한다.
3. 발주서를 쓴다: 할 일, base SHA, 맡는 파일·기능, 그 묶음이 쓸 공용 자원(공용 파일·시험 기기·206 접근), 보고서 경로(`status/neon-<작업>.md`), 원인 수리 원칙, 임시 파일 삭제, artifact 1일 보관. 큰 기능이나 `!계획!` 요청이면 "지시안을 먼저 보고하고 계획 검토(Neon 계획 검토 세션·Opus)를 기다린다"를 적는다.
4. `create_agent(title="neon-<작업>", provider="antigravity/gemini-4-neon-high", settings={modeId:"full-access"}, workspaceId=<id>, initialPrompt="발주서 <경로> 를 읽고 수행하라…", notifyOnFinish=true)`. `agentId`를 `.team/ledger.md`에 적고 감시를 건다.
5. 감시 대상에는 Neon과, Neon이 보고서에 적은 하위 작업자 agentId를 모두 넣는다. 바로잡을 일(Neon이 못 하는 일, 다른 SHA의 CI, 표와 다른 모델, 덮는 수리)이 보이면 Neon에게 지시한다. Neon이 끊기거나 멈췄을 때만 구현자에게 직접 지시하고 Neon에게도 알린다.
6. Neon 보고를 받으면 통합하기 바로 전에 직접 감사한다(D446): 검수 결과가 있는지, 레포마다 같은 SHA의 CI가 통과했는지(D447) 확인하고, 실제 diff를 읽어 원인 설명이 코드와 맞는지, 바뀐 파일이 맡긴 범위 안인지, 덮거나 우회한 수리가 없는지 본다. 문제가 있으면 통합하지 않고 Neon에게 되돌려 보낸다. 통과하면 묶음 브랜치를 통합하고 Neon을 archive한 뒤 묶음 작업 공간을 `archive_workspace`로 정리하고(D451) 묶음 worktree를 지운 다음 ledger에 적는다.

**Neon**
1. 수리면 원인을 코드·로그·실측에서 찾고(파일:줄), 기능이면 고칠 곳의 코드를 파악한다.
2. 구현자마다 묶음 브랜치에서 worktree를 만들고(`git worktree add -b neon/<작업>-<구현자> <경로> neon/<작업>`) 같은 `projectId`로 등록한다. Muse를 먼저, 독립된 일은 DeepSeek을 병렬로 띄운다. 띄울 때마다 `notifyOnFinish=true`로 하고 agentId를 바로 보고서에 적는다.
3. 구현자 보고를 받으면 고정 커밋에서 검수한다(지시대로인지, 원인 설명이 실측과 맞는지, 수리를 빼면 실패하는 시험이 있는지, 변경 범위, 우회·덮기). 통과한 것을 묶음 브랜치에 합친다.
4. 어려운 작업은 Neon이 직접 고칠 수 있다. 이유를 보고서에 적고, `opus-review-<작업>`(`claude/claude-opus-5-5`, `bypassPermissions`)을 고정 커밋·별도 worktree에서 띄워 검수받는다.
5. 같은 오류를 구현자가 5회 고쳐도 안 되면 Neon이 한 번 직접 고치고 Opus가 검수한다. 그래도 안 되면 멈추고 총괄에게 보고한다. 총괄이 계획 검토(Neon 계획 검토 세션과 Opus)에 넘긴다.
6. 기기 시험이 필요하면 `neon-device`에게 빌드와 SHA, 설치 방법, 점검할 부분, 통과 기준을 보낸다.
7. 묶음 브랜치를 CI용으로 원격에 올리고(D439), CI를 직접 실행한다(D447). CI는 push만으로는 돌지 않는다. 모바일 `gh workflow run verify.yml --ref <묶음 브랜치>`, map `gh workflow run product-check.yml --ref <묶음 브랜치>`, auth `gh workflow run check.yml --ref <묶음 브랜치>`. 모바일 verify는 234의 한 Actions job에서 두 검사 묶음을 병렬로 실행한다. 기존 `-f distributed_verify=true` 호출도 같은 경로를 쓴다. 검사 워크플로가 없는 레포(ops-console 등)는 고정 커밋에서 `npm ci && npm test` 같은 그 레포의 시험 명령을 돌린다. 여러 레포를 건드렸으면 레포마다 돌린다. 결과는 그 실행의 커밋 SHA가 올린 SHA와 같은지 먼저 보고, 레포별 실행 번호와 SHA를 보고서에 적는다. 통과한 CI가 없는 SHA는 통합을 요청하지 않는다.
8. 하위 작업자를 archive하고 그 작업 공간을 `archive_workspace`로 정리한 뒤(D451), worktree와 임시 파일을 지우고 보고서를 마무리해 총괄에게 알린다.

**기기 전용 Neon(`neon-device`)**
- 총괄이 띄운다. 시험 기기는 이 세션만 조작한다. 받은 요청을 순서대로 시험하고 결과(화면·로그·통과 여부)를 요청한 Neon과 총괄에게 보고한다. 한도에 걸리면 총괄이 `opus-device`(Opus)를 띄워 같은 일을 맡긴다.

**첫 묶음에서 확인한 것(2026-11-28)**
- Neon이 하위 작업자를 띄우고 완료를 받는다: `neon-case61-offer-notrun`(`367b5365`)이 Muse를 띄운 뒤 직접 건 `paseo-watch.sh`로 완료를 받아 검수로 넘어갔다. 같은 묶음에서 Neon이 묶음 브랜치를 올리고 `verify.yml`을 직접 실행했다(`46109896942`).
- `gemini-4-hydrogen-high`는 조사에서 정상으로 뜬다(worklazytools 2026-11-28).
- **Gemini 쿼터 확인(2026-11-29 사용자 지시)**: Neon·Hydrogen·Flash 세션이 「Individual quota reached … Resets in …」로 멈추면 그 문구만 믿고 며칠 못 쓴다고 판단하지 않는다. 먼저 `cd /tmp && agy -p "/usage"`로 실제 남은 양을 본다(모델을 부르지 않아 쿼터를 쓰지 않는다). 출력은 `Gemini Models  Five Hour Limit Remaining  <남은 %>  <재충전 UTC 시각>`과 `Gemini Models  Weekly Limit Remaining  <남은 %>  <재충전 UTC 시각>` 두 줄이다. **5시간 한도와 주간 한도를 나눠** 기록한다.
  - 둘 다 남아 있는데 세션만 쿼터 오류를 내면, 그 세션이 잘못된 쿼터 오류에 갇힌 것이다(2026-11-29 실측: `/usage` 5시간 88%·주간 21% 남음, 새 `agy -p` 호출은 정상인데 Paseo 세션 세 개가 「Resets in 102h」). 그 세션을 `archive_agent`로 정리하고 같은 모델로 새 세션을 띄워 보고서 경로로 인계한다. 다른 모델로 바꾸지 않는다.
  - 실제로 0%면 그 한도의 재충전 시각까지 기다린다. 5시간 한도면 몇 시간, 주간 한도면 그 날짜다. 기다리는 동안은 D437(총괄이 Neon 몫)·D442(기기는 Opus)대로 한다.
  - 주간 잔량이 적으면(예: 30% 아래) Neon을 여럿 띄우기 전에 출시·급한 묶음부터 쓴다.
- 아직 확인하지 않은 것: 묶음 Neon이 `neon-device`에게 `send_agent_prompt`로 직접 요청을 보내는지.

### 완료 감시·알람 — 필수 (2026-11-02 사용자 지시)

하위 에이전트를 **발주·재발주·재개(멈춘 작업자에 다시 지시)할 때마다 그 자리에서 완료 알림을 켜고(`notifyOnFinish=true`) 백그라운드 감시도 함께 건다.** 발주만 하고 감시 없이 넘어가지 않는다. Paseo 알림은 완료·오류·권한 요청을 알려 주지만, 알림 없이 `closed`로 끊긴 사례가 있고 보고 파일만 쓰고 계속 도는 작업자도 있어 알림 하나에만 기대지 않는다. 감시는 Bash `run_in_background`로 돌려 종료 알림(알람)을 받는다. `sleep` 뒤 한 번 보는 방식은 감시가 아니다.

감시 스크립트는 `~/projects/safetyreport/.team/tools/paseo-watch.sh`다. 아래 가운데 하나라도 생기면 사유 한 줄을 찍고 끝난다.

| 사건 | 출력 | 확인 방법 | 시험 |
|---|---|---|---|
| 보고 파일 생성·갱신 | `FILES:` | `find status reviews -maxdepth 1 -newer "$MARK" -type f` | 2026-11-10 확인 |
| 질문·권한 요청 대기 | `PERMISSION <id>` | `paseo permit ls --json`에 감시 대상 id가 있음 | 실제 대기 건으로는 미검증 |
| 끊김·오류·사라짐 | `CLOSED`·`ERROR`·`GONE <id>` | `paseo ls -a -g --json`의 상태 | `CLOSED`·`GONE`은 2026-11-10 실제 상태로 확인. `ERROR`도 2026-11-10 실제 사건으로 확인(Sol이 Codex 사용 한도에 걸리자 상태가 `error`가 되고 감시가 `ERROR`로 끝남) |
| 작동 중이던 작업자가 멈춤 | `STOPPED <id>` | 감시 중 `running`이던 대상이 `idle`로 두 번 연속 | 2026-11-10 실제 Sol 검수 에이전트로 확인 |
| 감시를 걸 때 이미 멈춰 있음 | `IDLE <id>` | 이번 감시에서 일하는 것을 본 적 없이 `idle`인데 `=idle` 표시가 없음. 첫 상태 조회가 실패했다가 살아난 뒤에도 같게 판정한다 | 2026-11-10 실제 idle 에이전트로 확인. 조회 실패 뒤 복구는 모의 `paseo`로만 확인 |
| 상태 조회가 계속 실패 | `SNAPFAIL` | `paseo ls`가 6회 연속 실패 | 모의 `paseo`로만 확인 |
| 한도·용량 오류 | `ERROR <id>`(주 경로) 또는 `LIMIT? <id>` | Codex 사용 한도는 상태 `error`로 나타나 위 `ERROR`로 잡힌다. 그때 `paseo logs <id> --tail 6`에 `You’ve hit your usage limit … try again at <시각>`이 보인다. `LIMIT?`는 상태가 `idle`인데 최근 기록에 `usage limit`·`limit reached`·`hit your`·`at capacity`·`rate limit`·`quota`가 있을 때다 | `ERROR` 경로는 2026-11-10 실제 한도 사건으로 확인. `idle` 상태의 `LIMIT?` 경로와 Claude·Gemini·OpenCode의 한도 화면은 **미검증** |
| 장시간 무변화 | `TIMEOUT` | 반복 상한(`MAXLOOP`, 기본 540회 × 20초 = 3시간)을 넘김 | 2026-11-10 확인 |

```sh
MARK=<마지막으로 처리한 보고 파일과 같은 시각의 표시 파일>
~/projects/safetyreport/.team/tools/paseo-watch.sh "$MARK" <agentId>[=idle] [<agentId>[=idle] ...]   # Bash run_in_background 로 건다
```

- **감시 대상에는 아직 정리(archive)하지 않은 자기 작업자를 모두 넣는다.** 총괄은 Neon과, Neon 보고서에 적힌 하위 작업자도 넣는다. 감시는 사건 하나에 끝나므로, 한 작업자의 알림을 처리하는 사이에 다른 작업자가 멈출 수 있다. 그래서 다시 걸 때 이미 `idle`인 대상이 있으면 감시가 바로 `IDLE <id>`로 알린다. 그 대상의 결과·질문을 확인한 뒤, 일부러 기다리게 둔 대상만 `<agentId>=idle`로 표시해 다시 건다. 확인하지 않은 대상에 `=idle`을 붙이지 않는다. `=idle` 대상도 끊김·오류·사라짐과 다시 일한 뒤의 멈춤은 그대로 잡는다.

- **알림을 받으면 처리하고 곧바로 감시를 다시 건다.** 감시가 없는 시간을 만들지 않는다. 처리 중인 작업자가 아닌 다른 작업자도 계속 감시 대상에 넣는다.
- **`MARK`는 실제로 처리를 마친 보고 파일 가운데 가장 새것의 시각으로 둔다.** 알림에 나온 파일을 하나라도 처리하지 않았으면 MARK를 올리지 않는다. 더 새 파일 시각으로 올리면 그 앞에 들어온 미처리 보고를 건너뛴다. 2026-11-02에 이렇게 놓친 보고 2건 때문에 약 2시간이 멈췄다.
- `running` 표시만 믿지 않는다. 모델 오류로 멈춘 작업자도 `running`으로 보일 수 있으므로, 예상 시간을 넘기면 `get_agent_activity`로 마지막 활동 시각을 본다.
- 감시가 잡는다고 사용자에게 말하기 전에, 그 사건의 실제 출력으로 감시가 울리는지 먼저 시험한다(위 표의 「시험」 칸). 미검증 칸을 근거로 "바로 알림이 온다"고 약속하지 않는다.
- 처리할 때마다 `.team/ledger.md`에 받은 사건, 판정, 다음 발주를 바로 적는다.

### Gemini(agy)가 시작 직후 꺼지거나 빈 결과로 끝날 때
- `get_agent_activity`와 agy 로그로 원인(인증·한도·모델 ID·신뢰 질문)을 확인한다. 고칠 수 있는 원인을 고친 뒤 같은 값으로 한 번만 다시 띄운다. 한도 초과면 위 호출 순서대로 넘긴다.
- Paseo를 못 써서 §2 인쇄 모드(`-p`)를 쓸 때는 `--dangerously-skip-permissions`와 `--add-dir "$WT"`를 반드시 준다. 인쇄 모드는 권한 질문을 자동 거부해 빈 출력이 된다(§2 표 참고). `--sandbox`(셸 전부 실패, §3)와 `--mode plan`(막지도 못함)은 쓰지 않는다.
- 대용량 미추적 파일이 있는 폴더를 작업 공간으로 주면 agy 메모리가 크게 늘 수 있다(WorklazyTools 2026-10-13 OOM: agy가 미추적 파일마다 diff를 만든다). Paseo `create_agent`로는 메모리 상한을 씌울 수 없다. 전용 worktree라는 이유만으로 안전하다고 보지 않고, **띄우기 전에 작업 공간으로 줄 폴더의 미추적 파일을 확인한다.**
  ```sh
  git -C "$WT" status --porcelain --untracked-files=all | grep -c '^??'                                   # 미추적 파일 수
  (cd "$WT" && git ls-files --others --exclude-standard -z | du -ch --files0-from=- | tail -1)          # 미추적 용량. 반드시 대상 폴더 안에서 센다
  ```
  용량 명령은 대상 폴더로 들어가서 실행해야 한다(밖에서 돌리면 경로를 못 찾아 `0 total`이 나온다). 오류 문구가 보이면 0으로 읽지 않는다. 빌드 산출물·DB 백업·기기 자료처럼 큰 미추적 자료가 있으면 지우거나 다른 곳으로 옮기거나 `.git/info/exclude`에 넣은 뒤 띄운다. 조사에 필요 없는 폴더는 주지 않는다. 일하는 중 메모리가 급히 늘면(`free -g`, `ps -o rss,cmd -C agy`) 자기가 띄운 그 Gemini 에이전트만 멈추고(`archive_agent`), 입력을 줄여 다시 띄운다.

## 1. agy 기본 정보

| 항목 | 값 |
|---|---|
| 실행 파일 | `~/.local/bin/agy`, 버전 **1.2.9** (`agy --version`) |
| 인증 | 기존 Google OAuth (`~/.gemini/oauth_creds.json`). 구 `gemini` CLI 없음, API 키 경로 사용 안 함 |
| 고정 모델 | 부총괄 **`gemini-4-neon-high`**, 조사 **`gemini-4-hydrogen-high`**(2026-11-28 D437·D438. argon은 곧 없어지는 모델이라 쓰지 않는다). 변경 시 이 표를 고친다 |
| 설정 파일 | 전역 `~/.gemini/antigravity-cli/settings.json` 만 존재. **프로젝트 단위 settings 파일은 공식 문서에 없음** |
| 프로젝트 컨텍스트 | 워크스페이스 루트 `GEMINI.md`/`AGENTS.md`, 규칙 `.agents/rules/*.md`, 스킬 `.agents/skills/`, MCP `.agents/mcp_config.json` |

## 2. 호출 문법 (검증됨) — Paseo를 못 쓸 때의 대체 경로

기본은 §0 Paseo 에이전트다. 아래 인쇄 모드는 Paseo를 쓸 수 없을 때만 쓴다. `--dangerously-skip-permissions`를 반드시 붙이고 `--sandbox`는 붙이지 않는다(§0·§3: sandbox를 켜면 셸 명령이 전부 실패한다).

```sh
cd <worker-worktree>
agy --add-dir <worker-worktree> --model gemini-4-hydrogen-high --dangerously-skip-permissions \
    --print-timeout 25m --output-format json -p "<작업서 본문>" > out.json 2> err.txt
```
- 예전 예제는 `--sandbox`를 붙인 읽기 전용 구성이었다. 셸이 필요 없는 순수 조사에서만 §3의 읽기 전용 구성으로 따로 쓴다.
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
  agy --add-dir $PWD --model gemini-4-hydrogen-high --dangerously-skip-permissions --print-timeout 35m --output-format json -p "<작업서>" > out.json 2> err.txt   # Paseo 불가 시. 기본은 §0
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

### Muse 작업서 (2026-11-16 사용자 결정)
총괄이 작업서를 쓸 때:
- 작업서 하나에 덩어리 하나를 넣는다. 지켜야 할 규칙은 "문서 몇 절"로 가리키지 않고 문장으로 풀어 적는다. 끝 조건은 3~5줄로 적는다.
- 여러 규칙이 맞물리는 설계·안전 경로는 Muse에게 주지 않는다.

모든 Muse 작업서에 아래 문단을 붙인다(시험을 늘리라는 요구가 아니다 — 보고하는 방식과 멈추는 기준이다).
1. 검사 명령은 작업서에 적힌 것을 그대로 쓴다. 다른 방법으로 돌렸으면 그 사실을 보고에 적는다.
2. 실패는 사실만 적는다. 실패한 시험은 이름과 오류 첫 줄을 적는다. 원인을 확인하지 못했으면 "원인 미확정"이라고 쓴다. 환경·부하·기존 실패라고 판단하려면 같은 명령을 시작 커밋에서 돌린 결과를 함께 적는다.
3. 규칙이 부딪히거나 작업서와 코드가 다르면 고르지 말고 멈춰서 묻는다.
4. 남기는 것이 있으면 완료가 아니다. 고치지 않고 두는 부분·손대지 못한 부분은 "남긴 것"에 사유와 함께 적는다. 미루는 판단은 총괄이 한다.
5. 시험은 필요한 만큼만. 바꾼 동작을 지키는 시험이 하나는 있어야 하고, 그 시험은 제품이 실제로 부르는 경로를 거친다. 기존 시험의 기대값을 바꿨으면 무엇을 왜 바꿨는지 한 줄씩 적는다.
6. 돌려 놓은 명령은 끝까지 직접 확인하고, 커밋과 보고 마지막 줄까지 쓴 뒤에 멈춘다.
7. 작업서의 소유 파일 밖을 고쳐야 하면 먼저 알린다.

## 5. 완료 판정
- exit code 0 만으로 완료로 보지 않는다. `status`, 응답의 "실행 증거", 권한 거부 문구, 사후 파일 검사, diff 범위를 함께 본다.
- 구현자의 실행 수치는 참고만 한다. 검수하는 쪽(Neon, Neon 직접 수정분은 Opus)이 작업서의 검사 명령을 직접 한 번 돌린다(2026-11-16, D437·D440).
- 조사(Hydrogen 등) 결론은 조사를 맡긴 쪽(총괄 또는 Neon)이 코드/이미지/테스트로 재확인한 뒤 수용·반박하고 `docs/reviews/` 에 남긴다.
- 동시성: 같은 파일·디바이스·실행 앱을 두 에이전트가 동시에 만지지 않는다. `main.dart`/테마/Provider/pubspec/Manifest/Gradle 은 작업서에 담당자 1명.

### Android 시험 빌드의 검사 결과 재사용

1. 구현 커밋을 승인된 원격 브랜치에 push한다. 같은 SHA로 검수를 시작하면서 `verify.yml`을 수동 실행한다. `staging-internal`용이면 `staging_contracts=true`를 지정하고, `alpha`와 `preview-internal`용이면 기본값 `false`를 쓴다.
2. 검수와 검사 13단계가 모두 통과하면 `build-apk.yml`을 수동 실행하고 `profile`과 `verified_run_id`에 검사 실행 번호를 지정한다. 검사 조건과 빌드 프로필이 일치해야 한다. `production.yml`에도 같은 재사용 규칙을 적용한다. 빌드 커밋은 검사 커밋과 같거나, 검사 커밋의 후손이고 두 트리 사이의 변경이 `docs/releases/unreleased.md`의 일반 파일 본문 수정에만 한정돼야 한다. 13단계 결과 파일은 검사 커밋에 묶여 1일 보관된다. 만료되면 빌드 커밋에서 검사를 다시 실행한다.
3. 검사 실행을 재사용하지 않는 빌드는 `verified_run_id`를 비워 두면 된다. 기존 staging AAB를 다시 올릴 때는 `reuse_run_id`를 사용한다. 두 실행 번호를 한 번에 지정하면 실패한다.
4. 재사용 검증만 시험할 때는 빌드할 SHA에서 `build-apk.yml`의 `profile`, `verified_run_id`와 `verify_reuse_only=true`를 지정한다. 검증 작업만 실행하며 검사 SHA와 빌드 SHA를 로그에 남긴다.

## 6. 설치·연결한 도구 기록

| 도구 | 출처 / 버전 | 설치 위치·범위 | 권한 | 검증 |
|---|---|---|---|---|
| Flutter 공식 Claude 플러그인 `dart-flutter@dart-flutter` (**2026-11-13부터 꺼 둠** — Dart MCP 서버가 띄우는 분석 서버가 메모리 부족을 일으킴. 다시 켜지 않는다) | github `flutter/agent-plugins`, 1.0.5, marketplace commit `e89522a8` (2026-09-17) | `~/.claude/plugins/cache/dart-flutter/...`, **scope local**(`.claude/settings.local.json`, 전역 gitignore 대상) | 스킬 25개 + manifest 의 `dart-mcp-server` (`dart mcp-server`) | 설치·enabled 확인. `claude plugin details` 는 MCP 0개로 표시(manifest 에는 있음) → **이 세션에서 스킬/MCP 로드 NOT_RUN, 새 세션에서 확인 필요** |
| Dart 공식 skills | 위 플러그인에 포함(`dart-*` 14개 + primary-constructors) | 동일 | — | 별도 `npx skills add dart-lang/skills` 는 하지 않음(중복) |
| Dart MCP (agy) | Dart SDK 3.11.4 내장 `dart mcp-server` | 프로젝트 `.agents/mcp_config.json` (`"dart": {"command":"dart","args":["mcp-server"]}`) | agy 에서 MCP 도구는 기본 Ask → headless 에서는 soft-deny | agy 가 25개 도구 노출 확인(서버 기동·핸드셰이크 PASS). **실제 도구 호출 NOT_RUN** |
| 프로젝트 스킬 3종 (`sr-flutter-visual-qa`, `sr-statistics-semantics`, `sr-ui-contract-audit`) | 핸드오프 패키지 초안, sha256 은 패키지 manifest 와 동일 | 원문 `.agents/skills/<name>/SKILL.md`, Claude 용 `.claude/skills/<name>` → 심볼릭 링크 | 절차 문서, 권한 부여 없음 | agy `-p "/skills"`(`--add-dir`) 에서 3종 인식 PASS. **Claude 인식은 새 세션에서 확인 필요** |
| Android cmdline-tools | 23.0 (`commandlinetools-linux-16111833_latest.zip`, repository2-3.xml 의 SHA-1 `e025545c…5f60` 일치) | `~/Android/Sdk/cmdline-tools/latest` | 사용자 요청으로 설치(2026-09-24) | `sdkmanager --version` → 1.0.16406183, `avdmanager list avd` 동작, `flutter doctor` 의 cmdline-tools 누락 해소. 라이선스는 사용자 수락 후 실행했으나 새 sdkmanager 가 `--licenses` 불필요 응답 → doctor 는 unknown 유지 |
| 테스트 AVD `sr_uitest_api35` | avdmanager 로 생성, pixel_6, API 35 playstore x86_64 | `~/.android/avd/sr_uitest_api35.avd` | 테스트 전용, serial `emulator-5580` 고정 | headless 부팅·설정 앱 렌더 PASS |
| Android CLI (`android`) | cmdline-tools 23.0 동봉 1.0.16406183 | 같은 `bin/` (PATH 밖) | — | `--version` 확인. skills/init 는 실행 안 함 |
| Patrol | 미설치 | — | — | 호환 표: patrol_cli 4.7.0+ / patrol 4.9.0+, Flutter ≥ 3.32 (문서 조회 결과). 도입 시 android/ 네이티브 설정 필요 → 승인 후 |

Compose 전제의 Android 스킬(edge-to-edge 등)은 이 Flutter 앱에 실행하지 않는다. 테스트 driver extension 을 production entrypoint(`lib/main.dart`)에 넣지 않는다.
