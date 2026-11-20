@AGENTS.md
@PROJECT_RULES.md

# 모바일 작업 안내

전체 총괄은 Paseo 안에서 실행하는 Hermes다. 총괄의 권한·발주·감시·검수·기록은 `~/projects/safetyreport/HERMES.md`, 작업자 모델과 모드는 `~/projects/safetyreport/AGENTS.md` 「에이전트 배정」을 따른다. 제품 불변조건과 수리 원칙은 이 레포의 `PROJECT_RULES.md`를 따른다.

## 추적 문서 원칙 (원문 유지)
- 작업/버그/세션 이력은 `CHANGELOG.md`에만 기록한다.
- 구조 변경, 설계 의도, 운영상 주의점은 `docs/architecture/`에 남긴다.

## 도구
- Flutter 공식 플러그인 `dart-flutter@dart-flutter` 1.0.5 — **2026-11-13부터 꺼 두었다(사용자 결정).** 이 플러그인의 Dart MCP 서버가 Claude 세션마다 분석 서버(`dart language-server`)를 띄우고, 그것이 10~17GB까지 커진 채 작업자가 끝난 뒤에도 남아 PC 메모리를 바닥냈다. 다시 켜지 않는다(`.claude/settings.local.json`의 `enabledPlugins`). 설치 기록은 `docs/agent-dispatch-runbook.md`.
- 프로젝트 전용 스킬 원문은 `.agents/skills/`, Claude용 연결은 `.claude/skills/`(심볼릭 링크).
