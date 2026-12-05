# 출시 작업 체크리스트

릴리스 노트(`v<version>.md`)와 별개로, 정식 출시·내부 트랙 승격 때 확인할 항목을 적는다.
절차의 상세는 `docs/architecture/android-runtime.md`의 「출시 전 206 기기 확인 허용 목록 절차」를 따른다.

## 1. 출시 전 (사용자 승인 필요)

- [ ] 이번 versionCode(Play 최대+1)와 내부 트랙 후보(RC) 코드를 확인했다.
- [ ] 206에서 **로드된** 허용 목록을 읽었다.
      `ssh … 'docker exec supabase-edge-functions printenv PLAY_INTEGRITY_VERSION_CODES'`
- [ ] 두 코드가 목록에 있다. 없으면 사용자 승인 뒤 206 `.env.functions`를 백업하고
      `PLAY_INTEGRITY_VERSION_CODES`만 갱신한 뒤 `docker compose up -d --force-recreate functions`로 다시 올렸다.
      **다음 여유 구간(예: 316~330)까지 미리 넣는다.**
- [ ] 다시 읽어 로드된 값을 확인했고, 출시 기록에 목록과 시각을 남겼다(비밀값 제외).
- [ ] `production.yml`(또는 `build-apk.yml` `alpha_to_internal=true`) 입력
      `integrity_loaded_version_codes`에 그 출력을 붙여넣었다. 비워 두면 CI가 업로드 전에 실패한다.

## 2. 출시 뒤

- [ ] 출시 당일·다음 날·7일 뒤에 지도 레포 `reports/206-install/observe.sql`을 읽기 전용으로 실행했다.
- [ ] `community_v3_attestation_attempts`의 `code`·`reason_code` 집계에서 `build_not_allowed`가 0인지 확인했다.
      새로 보이면 경보를 기다리지 말고 즉시 206 로드 목록을 확인한다.
- [ ] 출시 기록(`.team/release/<version>/README.md`)에 결과를 남겼다.
