# Play Developer API vs 웹 Play Console 경계 (이슈 160)

이 저장소의 Play 자동화는 **Google Play Developer API v3** 만 쓴다. API 가 할 수 없는 일은 웹 Play Console에서
사람이 한다. 아래 표가 그 경계다. 워크플로: `.github/workflows/play-track.yml`(트랙 상태 확인·이동),
`.github/workflows/build-apk.yml`(alpha/internal 테스트 트랙 업로드), `.github/workflows/production.yml`(정식 출시).

## API 가 하는 일 (자동)

| 할 일 | 워크플로 / 도구 | 비고 |
|---|---|---|
| 트랙 목록, 출시 상태·`userFraction`·출시 수명주기, 번들, `generatedApks` 인증서 조회 | `play-track.yml` `mode=inspect` (`tool/play_track_helper.py`) | `version_code` 없이 실행. 끝나면 edit 를 DELETE |
| 이미 올라간 빌드를 트랙에 배정(검증만 / 반영) | `play-track.yml` `mode=validate`/`commit` | `version_code` 는 명시적 양의 정수. production commit 은 `confirm_production=true` 필요 |
| 트랙 비우기 | `play-track.yml` `mode=clear` | `production` 은 항상 거부 |
| 테스트 트랙 업로드(alpha/internal) | `build-apk.yml` (`r0adkll/upload-google-play`, `recover_staging_internal.py`) | alpha→internal 승격은 206 SSH 허용 목록 검사 통과 필요 |
| production 업로드·검토 제출·출시 노트 | `production.yml` (`r0adkll/upload-google-play`) | `send_for_review` 로 제출/보류 선택 |

## 웹 Play Console 에서만 하는 일 (사람)

| 할 일 | 왜 API 로 안 되나 |
|---|---|
| 게시 관리(관리형 게시) ON/OFF | Play Console 계정 설정에만 있음 |
| 「변경사항 게시」 버튼(게시 관리가 켜져 있을 때) | API 는 초안(edit)만 반영하고 게시는 콘솔에서 한다 |
| 심사 진행 상태·거절/보류 사유 상세 확인 | API 는 수명주기 상태(`RELEASE_LIFECYCLE_STATE_*`)까지만 제공 |
| 앱 콘텐츠·스토어 등록정보·정책 위반 대응 | Console 전용 화면 |
| 테스터 목록·피드백 채널 관리 | Console 전용 화면 |

## 운영 명령 예시

```sh
# 1) 지금 트랙 상태(모든 트랙, userFraction, 수명주기, 인증서)
gh workflow run play-track.yml --ref main -f mode=inspect

# 2) 이미 올라간 330 을 alpha 에 배정하기 전에 Play 쪽 오류만 확인(반영 안 함)
gh workflow run play-track.yml --ref main -f mode=validate -f version_code=330 -f to_track=alpha

# 3) 330 을 internal 트랙으로 이동(production/alpha 는 그대로인지 확인)
gh workflow run play-track.yml --ref main -f mode=commit -f version_code=330 -f to_track=internal

# 4) internal 트랙 비우기 (production 은 거부)
gh workflow run play-track.yml --ref main -f mode=clear -f to_track=internal

# 5) production 반영은 명시 확인이 필요하다(실수 방지)
gh workflow run play-track.yml --ref main -f mode=commit -f version_code=330 -f to_track=production -f confirm_production=true
```

`mode=commit` 은 기본이 자동 검토 전송 모드(`automatic_commit=true`, `?changesNotSentForReview` 생략)다.
Console 에 거절·보류된 변경이 있어 수동 모드가 필요할 때만 `automatic_commit=false` 로 실행한다.

API 로 트랙을 바꾼 뒤에도 게시 관리가 켜져 있으면 웹 Play Console에서 「변경사항 게시」를 눌러야 심사가 시작된다.
심사가 거절되면 API 는 상태만 알려 주므로 사유는 콘솔에서 확인한다.
