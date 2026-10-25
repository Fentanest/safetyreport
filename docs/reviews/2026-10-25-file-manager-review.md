# 검수 기록 — 새 파일 화면·원본 JSON 앱 내부 저장 (2026-10-25)

검수: Claude(Opus). 구현: Astra(Codex gpt-6-astra, Fast). 작업서 `docs/tasks/2026-10-25-file-manager-task.md`, 구현 보고 `docs/implementation/file-manager/ASTRA-REPORT.md`.
branch `feat/file-manager`(기준 `7c6c4747`), 커밋 전 작업 트리.

## 1. 자동 검사 (검수자가 직접 실행)
| 항목 | 기준(7c6c4747, 깨끗한 worktree) | 1차 구현 |
|---|---|---|
| `flutter analyze` | 0건 | 0건 |
| `flutter test` | 2,949 통과 / 50 건너뜀 | 2,961 통과 / 50 건너뜀 |
| `flutter build apk --debug`(Kotlin 포함) | — | 성공 (Astra 보고에서 NOT_RUN 이던 항목) |

## 2. 코드 검토
- `encodeRawDetailFile` 이 sanitize 를 한 번 더 거친다. `_sanitizeEnvelope`·`sanitizeNative` 는 멱등이고 키 순서를 지키므로 파일 바이트는 예전과 같다 → 수용.
- `writeRawDetailFile` rename 실패 시 `.tmp` 삭제 후 원래 예외 → 수용.
- `DbOptimize.ensureRawFile`: 경로 얻기까지 try 안 → 파일 오류가 DB 처리로 번지지 않음 → 수용.
- 공용 `raw_details` 는 루트 목록에서 제외(어차피 다른 설치본 파일은 OS 가 숨김) → 수용.
- Kotlin `FileExportChannel`: SAF 만 사용, 64 KiB 스트림 복사(작업 스레드), 이름 충돌 시 새 이름, 실패·취소 때 만든 문서 삭제 → 수용.
  `MainActivity` 는 `configChanges` 에 screenSize·smallestScreenSize·screenLayout 이 있어 폴드 접기/펴기로 Activity 가 다시 만들어지지 않는다(대기 중 결과 유실 위험 낮음).
- 개선 필요: `rebuildRawFiles` 가 파일마다 `Isolate.run` 을 띄운다(5만 건이면 isolate 5만 번). 페이지(64건) 단위로 묶을 것.

## 3. 기기 검수 (Android 15 에뮬레이터, 검수용 진입점 + 가짜 데이터)
검수용 진입점은 `.agent-runs/review/fm_dev_main.dart`(레포 밖·gitignore). 실제 Kotlin 채널·실제 파일 시스템·실제 시스템 선택 창을 썼다.

| 확인 | 결과 |
|---|---|
| 원본 JSON 기본 경로 | `/data/user/0/com.fentanest.mysafetyreport/files/raw_details` 에 40개 생성 — PASS |
| 이전 설치본·다른 주인 파일(공용 `raw_details/99999002.json`, 예전 백업들) | 화면에 안 보이고, 삭제·내보내기 뒤에도 그대로 — PASS |
| 홈 분류·개수·용량·꼬리표·안내 문구, 기타 폴더 | PASS |
| DB 백업 제목 변환·짝 파일(`-wal`) 묶음 표시 | PASS |
| 여러 개 내보내기(폴더 선택 창 → Documents) | 3개 생성, 원본과 md5 같음 — PASS |
| 같은 폴더로 다시 내보내기 | `68123400 (1).json` 처럼 새 이름, 덮어쓰기 없음 — PASS |
| 파일 1개 내보내기(저장 창) | 생성, md5 같음 — PASS |
| 진행 표시 N/M·취소 버튼, 결과 안내 "2개 내보냈습니다" | PASS |
| 백업 파일 열기(다른 앱으로 열기 선택 창) | PASS |
| 삭제 확인 창 문구·삭제 결과(40 → 38) | PASS |
| 다크 모드, 글자 1.3배 | 잘림·겹침 없음 — PASS |
| 백그라운드 엔진에서 원본 쓰기 | NOT_RUN(코드 근거만 — 보고서의 등록 경로 확인) |
| 저장된 원본으로 파일 만들기(실제 DB) | NOT_RUN(검수용 DB 비어 있음; 단위 시험이 바이트 동일·없는 것만·취소를 확인) |
| Google Drive 등 다른 저장소 | NOT_RUN(에뮬레이터에 계정 없음) |

증거: `docs/reviews/evidence/2026-10-25-file-manager/device-light.png`, `device-dark-font13.png`.

## 4. 승인 시안과 다른 점 (2차 수정 요청)
1. 폴더 화면: 파일마다 카드가 따로 떨어져 있다. 시안은 날짜 묶음마다 카드 하나 + 행 사이 들여쓴 구분선.
2. 정렬 버튼이 검색칸 아래 줄에 따로 있다. 시안은 검색칸(채움 `surfaceAlt`) 옆에 같은 높이의 정렬 버튼.
3. 홈 요약 카드: 개수가 용량 바로 옆 회색. 시안은 오른쪽 정렬·primary 굵게.
4. 원본 JSON 안내 상자에 정보 아이콘이 없다.
5. 행의 ⋮ 아이콘이 primary 색. 시안은 보조 글자색.
6. 내보내기가 성공하면 선택 모드를 풀지 않는다 — 성공 뒤 선택 해제가 자연스럽다.

## 5. 2차 수정 확인
| 항목 | 결과 |
|---|---|
| `flutter analyze` | 0건 |
| `flutter test` | 2,972 통과 / 50 건너뜀 (기준보다 23개 많음, 실패 없음) |
| `flutter build apk --debug` | 성공 |
| 4절 1~5 (날짜별 카드 하나·구분선, 검색칸 옆 정렬, 개수 오른쪽 primary, 안내 아이콘, ⋮ 보조색) | 기기 화면에서 확인 — PASS (`device-round2.png`) |
| 4절 6 (내보내기 성공 뒤 선택 해제) | "2개 내보냈습니다" 뒤 선택 모드 해제 — PASS |
| 2절 원본 다시 만들기 | 페이지(64건)당 isolate 한 번으로 바뀜, 결과 처리 규칙 같음(코드 확인) — PASS |

## 6. 시험용 실기기 (Redmi K20 Pro, Android 11, 본인 계정 읽기 시험 — 2026-10-25 사용자 지시 "50건 정도만")
빌드: `flutter build apk --debug` + 커뮤니티 공개 설정 2개(`build_android_common.sh` 의 `prepare_community_public_config`, 값은 출력하지 않음). 기존 2.2.0 개발판 위에 업데이트 설치(데이터 유지).
커뮤니티 업로드는 "새 동의문 동의 필요" 상태로 멈춰 있어 이번 시험은 공식 사이트 읽기만 했다.

| 확인 | 결과 |
|---|---|
| 전체 재동기화 시작 → 상세 약 72건에서 중지(첫 중지 탭이 진행 막대 등장으로 빗나가 50건을 조금 넘김) | 중지 후 "대기 중" — PASS |
| 동기화가 쓴 원본 위치 | 앱 내부 `files/raw_details` 72개, `.tmp` 0개, 로그의 "원본 파일 쓰기 실패" 0줄 — PASS |
| 예전 공용 `Documents/mysafetyreport/raw_details` | 3,164개 그대로, 설치 뒤 바뀐 파일 0개 — PASS |
| 새 파일 화면(설정 > 데이터 관리 > 파일 관리) | 원본 72개·1.0 MB 표시. 문서 폴더의 예전 백업·순위 파일은 이전 설치본 소유라 OS 가 숨김(안내 문구대로) |
| 저장된 원본으로 파일 만들기(실제 DB 3,164건) | 54초에 3,164개, 진행·취소 표시 — PASS |
| 만든 파일 = 동기화가 쓴 파일(같은 DB 원본) | 동기화가 쓴 3개를 지우고 다시 만들어 md5 3/3 같음 — PASS |
| 참고: 예전 공용 사본과 비교 | 82개만 같음. 원인은 15:41 DB 가져오기(`before_import.1792910511335.bak`)로 DB 원본이 공용 사본(14:17~15:16 작성)과 달라진 것. 기능 결함 아님 |
| 백그라운드 엔진의 원본 쓰기 | NOT_RUN |

## 7. 판정
기능·데이터 안전성·시안 일치 모두 수용. 남은 NOT_RUN: 백그라운드 엔진의 원본 쓰기, 실제 DB 로 원본 다시 만들기, Google Drive 내보내기 —
시험용 실기기(본인 계정 읽기 시험 허용 범위)에서 확인할 항목이다.
