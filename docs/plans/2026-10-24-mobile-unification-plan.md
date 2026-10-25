# 계획 — 모바일 일원화 (스타팅 화면·진입 흐름·Client 사용자 전환·앱용 API)

작성 2026-10-24, Opus. 상태: **계획만 확정, 착수 지시 전 구현 금지.**
관련: 앱용 API 작업서 [2026-10-24-native-read-workorder.md](2026-10-24-native-read-workorder.md).

## 0. 사용자 결정 (2026-10-24)

- PC 앱(`~/projects/safetyreport`)은 더 이상 배포하지 않는다. 모바일로 일원화한다.
- 모드 선택 화면(Client/Standalone)을 없앤다. 새 설치는 스타팅 화면 → 바로 로그인 화면.
- 로그인 화면 아래에 Demo 링크를 둬서 앱 심사가 가능하게 한다.
- 이미 로그인한 사용자는 스타팅 화면 → 대시보드.
- 스타팅 화면은 **A안(테마형)** 으로 한다.
- 기존 Client 사용자는 업데이트 후 첫 실행에 전환 안내를 띄운다(3절).
- 앱용 원본에서만 빠지는 필드(취하 사유 등)를 포털에서 따로 받지 않는다(포털 429 부담).

이 결정은 `PROJECT_RULES.md` §1(두 실행 모드·크롤링/동기화 라벨)과 `AGENTS.md`의 앱 설명을 바꾼다. 착수할 때 두 문서를 먼저 고친다.

## 1. 스타팅 화면 (A안)

시안: 실제 Flutter 렌더(412dp) — [A안 라이트](2026-10-24-mobile-unification/splash-A-light.png), [A안 다크](2026-10-24-mobile-unification/splash-A-dark.png),
[A/B 비교](2026-10-24-mobile-unification/splash-options.png). 렌더용 프로토타입 코드는 [splash_prototype.dart.txt](2026-10-24-mobile-unification/splash_prototype.dart.txt)
(시험 하네스용 임시 코드 — 착수 때 `lib/` 정식 위젯으로 다시 쓴다).

- 배경: 테마 배경(`#F8FAFC` / `#0B0B0C`) + 아이콘 뒤 브랜드색 방사형 그라데이션(라이트 12%, 다크 22%).
- 가운데: 앱 아이콘 112dp(모서리 28) → "나만의 **안전신문고**"(30, w700, 뒤 단어 `colorScheme.primary`)
  → "내가 접수한 신고의 처리 결과를 한눈에"(15, textSecondary). 조회 앱임을 드러내고 신고 접수 앱처럼 보이지 않게 한다.
- 아래: 알약형 진행 막대(132dp) + 상태 문구("불러오는 중…"), 맨 아래 "안전신문고 비공식 앱"(12, textDisabled).
- 기존 `StartupLoadingScreen`(lib/main.dart)을 대체한다. **DB 최적화 진행 표시**("DB 최적화 중입니다…"와 최근 기록 3줄)는 상태 문구 자리에서 그대로 보인다.
  진행률을 모르는 동안은 막대를 불확정(indeterminate)으로 그린다.
- 최소 표시 시간을 두지 않는다(초기화가 끝나면 바로 다음 화면). 깜빡임만 막도록 페이드 전환.
- Android 시스템 시작 화면: 지금 `launch_background`가 라이트·다크 모두 흰색이다. 테마 배경색으로 바꿔 다크에서 흰 번쩍임을 없앤다
  (`res/drawable*/launch_background.xml`, `values-night`; Android 12+ `windowSplashScreenBackground`). 이 Android 리소스 수정은 이 작업의 담당자 1명만 한다.
- `assets/branding/app_icon.png`를 pubspec 에셋에 등록한다(지금은 런처 아이콘 생성 원본으로만 쓰이고 앱 에셋이 아님).
- 검증: 라이트/다크 × 360·412dp × 글꼴 1/1.3/2배 렌더, 대비(4.5:1), 최적화 중 상태, 접근성 라벨.

## 2. 진입 흐름

```
앱 시작 → 스타팅 화면(초기화·DB 최적화)
  ├ 데모 상태                   → 대시보드(지금과 같음)
  ├ 로그인되어 있음(Standalone) → 대시보드(필수 버전·게이트·권한 등 기존 순서 유지)
  ├ 기존 Client 설정이 남아 있음 → 3절 전환 안내
  └ 설정 없음                   → 로그인 화면
로그인 화면(안전신문고 ID/PW/휴대폰) — 아래에 "Demo 보기" 링크
  → 카카오 동의(커뮤니티 게이트) → 공통 권한 → 대시보드
```

- 모드 선택 단계(`SetupScreen._Step.selectMode`, `_ModeCard`)와 Client 서버 설정 단계(`_buildServerConfig`)를 진입 흐름에서 뺀다.
  로그인 화면은 기존 Standalone 설정 단계(`_buildStandaloneConfig`)를 바탕으로 하고 로고·레이아웃을 스타팅 화면과 맞춘다.
- Demo: 기존 `_enterDemo`(합성 데이터 `seedPlayReviewDemo`)와 심사용 데모 로그인 판정(`isPlayReviewDemoLogin`)을 그대로 쓴다. 링크만 로그인 화면 아래로 옮긴다.
- 지금 순서(모드 선택 → 동의 → 권한 → 로그인)는 로그인 → 동의 → 권한으로 바뀐다. 게이트가 모드를 읽는 부분(`_initialModeChoice`)을 Standalone 고정으로 정리한다.
- 계정 불일치 복구(`accountRecovery`)·필수 버전 잠금·보안 저장소 복구 화면은 지금처럼 유지한다.
- 설정 화면의 "Client 모드로 전환" 진입점도 없앤다. Client 전용 화면(크롤링 등)은 진입이 없어진다. 코드 삭제 범위는 착수 때 따로 정한다(5절).

## 3. 기존 Client 사용자 전환 (업데이트 후 첫 실행)

조건: 저장된 모드가 Client(`AppMode.server`)이고 설정이 남아 있음. 데모 제외.

**안내 대화상자** (닫기 불가, 버튼 2개):
> PC 버전의 서비스 종료로 Standalone 모드로 전환이 필요합니다.
> [확인]을 누르면 PC 버전에 접속해 DB를 내려받아 변환합니다. PC 앱에 접속할 수 있는 상태인지 확인한 뒤 진행해 주세요.
>
> [나중에 하기]  [확인]

**확인**
1. 저장된 Client 접속 정보(주소·API 키)로 PC 앱 연결을 확인한다(기존 서버 버전 확인 경로).
2. 연결되면 DB를 내려받는다 — 기존 `ApiService.downloadDbToFile`(진행 크기·취소·유휴 30초 시간 초과) + 진행 대화상자 재사용.
3. 받은 파일의 형식을 확인하고(`settings_screen`의 DB 복원과 같은 판별) 모바일 형식으로 변환해 탑재한다 — `LocalDbService.importFromServerDb`.
4. Client 설정을 지우고 로그인 화면으로 간다.
5. 실패(연결 불가·다운로드 실패·취소·형식 오류): 원인 문구 + [다시 시도] [나중에 하기]. 받은 임시 파일은 지운다. 실패로 기존 데이터나 설정을 바꾸지 않는다.

**나중에 하기**
> PC 버전에서 DB를 백업한 뒤, 앱의 설정 > 데이터 관리 > DB 복원을 이용해 주세요.
>
> [확인]

→ Client 설정을 지우고 Standalone 로그인 화면으로 간다. 설정의 **DB 복원**은 이미 PC(서버) DB를 standalone 형식으로 변환한다(`settings_screen.dart` 약 794~881행) — 문구만 "PC 버전 DB"로 맞춘다.

**2026-10-24 사용자 결정 (아래 제안 채택)**
- 탑재 시점: 다운로드·형식 검증·변환은 [확인] 직후에 끝내고, 실제 탑재는 로그인 직후 기존 `PendingDbImportAction` 경로로 한다.
- 나중에 하기: 첫 로그인 뒤 "PC DB를 복원할 예정이면 동기화 전에 복원하세요" 안내를 한 번 띄운다.
- Client 전용 코드: 이번에는 진입만 막고 코드는 지우지 않는다.

**(참고) 결정 전 검토 내용**
- 변환·탑재 시점: 사용자 지시는 "받아서 변환·탑재 후 로그인 화면". 기존 Client→Standalone 경로는 **로그인 직후에 적용**한다(`PendingDbImportAction`) —
  로그인한 안전신문고 계정과 DB의 계정이 같은지 확인하고(`prepareStandaloneAccount`), 동기화가 시작되기 전에 넣기 위해서다.
  제안: 다운로드·형식 검증·변환은 [확인] 직후 끝내 두고(실패를 바로 알림), **실제 탑재는 로그인 직후** 기존 경로로 한다. 사용자 확인 필요.
- 나중에 하기를 고른 사용자가 로그인 후 바로 첫 전체 동기화를 하면 공식 사이트 요청이 많아진다(429). 나중에 DB 복원하면 그 결과로 대체된다.
  첫 로그인 뒤 "PC DB를 복원할 예정이면 동기화 전에 복원하세요" 안내를 한 번 띄울지 결정.
- 안내를 다시 볼 수 없게 할지: [나중에 하기] 이후에는 다시 띄우지 않는다(설정 DB 복원으로 대체). 전환 완료/연기 상태를 저장해 반복 표시를 막는다.

**검증**: Client 설정 상태에서 업데이트 시나리오 — 확인 성공, PC 꺼짐, 다운로드 중 취소, 형식 오류, 나중에 하기 → DB 복원. 
PC→모바일 변환은 PROJECT_RULES "DB 교환·변환 무결성" 대상이다: 변환 전후 모든 열 값 비교(NULL/빈 문자열, 한글, 줄바꿈, 날짜, 중복군·sync_meta) 시험을 유지·보강한다.
PC 앱을 더 배포하지 않으므로 **모바일→PC 방향은 새로 보장하지 않는다**(기존 코드 유지 여부는 5절).

## 4. 앱용 API 전환 (확정 사항 요약 — 상세는 작업서)

- 상세는 앱용 API 우선, 목록은 포털 유지. 포털 상세는 앱용으로 자료를 얻을 수 없을 때만 보충으로 쓰고, **앱용 호출 실패는 포털로 돌리지 않는다**(재시도 뒤 일시 오류로 동기화 중단, 2026-10-25 사용자 결정).
- 처리기관코드: `insttSub3` 이름 검색(정확한 전체명 유일 일치), 못 찾으면 그 건만 포털. 기관명별 검색 캐시.
- 보완: 진행 중 + 답변 없음 + 미완료만 포털. 첨부 확장자로 거절하지 않음(`.mkv` 등).
- 지도: 앱이 주는 다음·카카오 원래 URL을 쓴다(`http://map2.daum.net` 포함). 포털 저장 사본은 쓰지 않는다.
- 쿠키(2026-10-24 사용자 지시): **앱용 API로 받은 것·앱용 주소(`m.safetyreport.go.kr`)로 가는 요청은 모두 앱용 쿠키**, **포털(`www.safetyreport.go.kr`)로 갈 때만 포털 쿠키**.
  주정차 사진 촬영 시각 조회(`photo_capture_time.dart` `fetchCaptureTime` — 지금은 쿠키 없는 일반 HTTP), 첨부·사진 보기, 상세 조회 모두 해당한다.
  다음·카카오 지도 등 안전신문고가 아닌 주소에는 쿠키를 보내지 않는다.
- 상세 조회 간격: 2026-10-24 앱용 API 요청 간격을 1초로 늘렸다가, **2026-10-25 실기기 시험에서 상세가 느려 0.5초로 되돌렸다**(사용자 결정). **포털 상세 간격(기본 3초·학습)은 그대로**.
- 포털 원본 처리(파싱·재파싱·백업)는 유지한다 — 사용자 DB와 map 레포에 포털 원본이 있다.
- map 레포로는 앱용 형식 그대로 올리고, 파서 레포(`Fentanest/safetyreport-community-parser`, 로컬 `~/projects/safetyreport-community-parser`)가 `source_api`로 구분한다.
- 착수 시 맨 앞 단계: 이송·다중 답변·진행 중 보완·사후처리 결과·재신고 정보를 계정에서 골라 포털과 비교.

## 4-1. 신고 상세의 지도 (2026-10-24 사용자 결정)

- 다음·카카오 지도 URL은 정적 **이미지**다. 지금처럼 **이미지로 둔다** — 신고 상세의 '첨부 사진' 맨 앞 이미지 + '다른 앱으로 열기' 버튼
  (`report_detail_sheet.dart` 약 242·453행). 상호작용 지도는 넣지 않는다.
- 확인할 것: 카카오 URL 경로(`/map2/map/imageservice`)에는 확장자가 없다. '다른 앱으로 열기'(캐시에 받은 뒤 `OpenFilex.open`)가
  파일 종류를 못 알아 열기에 실패하지 않도록 **받은 응답의 이미지 형식(Content-Type·파일 시그니처)에 맞춰 확장자를 붙인다**(사용자 결정). 쿠키는 보내지 않는다.

## 4-2. 진행 방식 (2026-10-24 사용자 결정)

- 구현: Opus 직접, 결과는 Codex 교차 검토.
- 이미 포털로 받아 둔 신고를 앱용으로 다시 받으면 **앱용 원본으로 덮어쓴다**(포털 전용 필드는 원본에서 사라짐을 수용).
- 출시: 커밋된 429 대응 + 앱용 API + 스타팅·로그인·Client 전환을 **한 번에** 다음 버전으로 낸다.
- 순서: map 레포 **파서를 먼저 배포**해 앱용 원본(`source_api`)을 구분하게 한 뒤 모바일을 출시한다.
- (Opus 기본값) 기관명 검색 캐시는 신고 DB 표가 아니라 앱 내부 별도 저장소에 둔다 — 백업·교환 DB 스키마를 바꾸지 않기 위해서.
  검색으로 채운 기관코드는 앱용 원본의 `compatibility`에 출처(`agency_code_source: instt_search`)를 남긴다.

## 4-3. GitHub 레포 개편 (2026-10-24 사용자 지시)

목표: PC 레포는 `safetyreport-pc`(비공개), 이 모바일 레포는 `safetyreport`(비공개), 새 공개 레포 `safetyreport-mobile`은 이슈 접수용(엔드유저 README).

현재(확인): `Fentanest/safetyreport` 공개·이슈 5건·릴리스 v3.6.2, `Fentanest/safetyreport-mobile` 공개·이슈 19건(사용자 제보 포함)·포크 1·릴리스 v2.5.2.

이름을 바꿀 때 영향 받는 곳(코드 대조):
- 설치된 앱의 **버그 제보·기능 제안** 버튼: `github.com/Fentanest/safetyreport-mobile/issues/new?template=bug_report.yml…`(`support_links.dart`).
  새 공개 레포에 `.github/ISSUE_TEMPLATE/`(bug_report·feature_request·question·delete-shared-reports·config)가 없으면 양식이 깨진다.
- 필수 업데이트 잠금의 대체 링크 `…/safetyreport-mobile/releases/latest`(`update_requirement.dart`) — 새 레포에 릴리스가 없으면 빈 페이지.
- README의 이미지(`mysafetyreport-mobile.png`, `example(-dark).png`, `docs/images/readme/*.png`) — README만 올리면 이미지가 깨진다.
- 기존 이슈 19건(+PC 5건): 레포를 비공개로 바꾸면 제보한 사용자가 자기 이슈를 볼 수 없다. 이슈 이전은 공개→공개 레포 사이에서 해야 한다.
- 비공개 레포의 GitHub Actions는 무료 분량(월 분)을 쓴다. `production.yml`이 만드는 GitHub Release와 변경 비교 링크도 비공개가 된다.
- 다른 레포의 링크: map 레포 이슈 양식 설정·community-auth 문서는 `safetyreport-mobile`을 가리킨다(새 공개 레포로 연결되므로 의도와 맞음).
  PC 업데이터(`core/utils/updater.py`)는 `Fentanest/safetyreport` 릴리스를 조회한다 — 개명 뒤에는 비공개 모바일 레포를 가리켜 조회가 실패한다(PC는 배포 중단이라 영향 작음).
- 파서 레포의 PC 사본 검사 `scripts/vendor_parser.py --fetch`(와 그것을 쓰는 CI)는 **공개 PC 레포**의 고정 커밋을 받아 바이트 비교한다.
  PC 레포를 비공개로 바꾸면 이 검사가 깨진다 → 개편 전에 `--offline` 검사만 쓰도록 바꾸거나 인증된 받기로 고친다(2026-10-25 확인).
- 로컬: 이 세션과 Claude·Codex 설정은 `~/projects/safetyreport-mobile` 경로에 묶여 있다(메모리 경로, Codex trusted 경로, worktree).
  로컬 폴더 개명은 작업 세션 밖에서 마지막에 한다.

순서(이름 충돌·이슈 이전 제약 때문에 고정):
1. `safetyreport` → `safetyreport-pc` 개명, 비공개 전환. 로컬 `~/projects/safetyreport` → `safetyreport-pc`, origin URL 갱신.
2. `safetyreport-mobile` → `safetyreport` 개명(**아직 공개 유지**). origin URL 갱신.
3. 새 공개 레포 `safetyreport-mobile` 생성: 엔드유저 README + README 이미지 + `.github/ISSUE_TEMPLATE/` (+ LICENSE).
4. 기존 이슈(모바일·PC 모두)를 새 공개 레포로 이전.
5. `safetyreport`(모바일) 비공개 전환.
6. 코드·문서의 레포 링크 갱신(`production.yml` 변경 비교 링크, README 링크 등), 로컬 폴더 개명은 세션 밖에서.

**2026-10-24 사용자 결정**
- 새 공개 레포 내용: 엔드유저 README + README가 쓰는 이미지 + `.github/ISSUE_TEMPLATE/` 전체 + LICENSE.
  README는 출시 시점의 앱(모드 선택 없음·Standalone 단일·Client 사용자 전환 안내)에 맞게 고쳐서 올린다(Client/Standalone 비교표·Client 설정 설명 정리, "함께 쓰는 프로젝트"의 PC 레포 링크 제거).
- 기존 이슈: **모바일 19건과 PC 5건 모두** 새 공개 레포로 이전(비공개 전환 전, 공개→공개). 이슈 번호는 새로 매겨진다.
- 릴리스: 출시 때 새 공개 레포에도 릴리스 노트(설치 파일 없음)를 게시한다. `production.yml`에 다른 레포 쓰기 권한 토큰(시크릿)이 필요하다 — 사용자가 만들어 등록해야 한다.
- 실행 시점: **다음 버전 출시 때 함께**. 그때까지 레포는 지금 상태(공개)로 둔다.

## 4-4. 앱용 API 요청 식별정보를 공식 앱과 같게 (2026-10-24 사용자 결정)

근거 문서: [official-app-request-identity-and-session.md](../architecture/official-app-request-identity-and-session.md)(정적 분석). **신고 업로드 경로(11.1절: Play Integrity·preflight·업로드 토큰)는 제외** — 우리는 업로드하지 않는다.
자동 로그인(`commCd`)·OTP·푸시 등록·SSO(11.2~11.5절)도 우리 앱이 쓰지 않으므로 이식하지 않는다.

대상: `m.safetyreport.go.kr` 앱용 API(로그인·목록·상세·차량·보완·연장이력·기관 검색)와 앱용 첨부 GET. 포털(`www`) 요청은 지금 방식 그대로.

| 항목 | 지금 | 바꿀 값(공식 앱 기준) |
|---|---|---|
| `User-Agent` | `MySafetyReport/official-read` | `TECH_REAL`(일반 JSON API 경로) |
| JSON `head` | `callback_request_data_flag: n`만 | `app_version: 3.2.8`, `app_name: 안전신문고`, `appid: kr.go.safepeople`(라이선스 파일 `mcore.mobile.lic`의 `application_id`), `screen_id`, `system_version: <SDK_INT 문자열>`, `system_name: Android`, `device_id: UNKNOWN`, `device_md: <Build.MODEL>`, `callback_request_data_flag: n`, `action: defensiveCode`, `service_id: smartOffice` |
| 쿠키 | `JSESSIONID`·`WMONID`만 저장·전송, 속성 미보존 | 앱용 주소에서 받은 쿠키를 공식 앱의 쿠키 저장소처럼 모두 저장·전송(만료·삭제 처리 포함). 앱용 쿠키는 앱용 주소에만, 포털 쿠키는 포털에만 |
| 회원 토큰 | `body.accessToken` | 같음. 공식 `JwtManager`처럼 대상 API에만 붙이고, 만료는 JWT `exp` 30초 여유로 판단 |
| `jwtClientVersion` | 조회에 붙임 | 공식 대상 목록(`mySingoList`·`mySingoDetail`·`selectVhclSafeReport`·`selectMySafeReportSplmnt`·`getExtensionHistory` 등)에만 `jwt-attach-d8a-v3` |
| `capabilityClientVersion` | 로그인·조회 모두 | 공식 `CapabilityManager` 대상에만. **로그인에는 붙이지 않음** |
| 그 밖의 HTTP 헤더 | `Accept`, `Content-Type`, `Referer` | 공식 일반 경로의 `setRequestHttpHeader()` 분기와 맞춘다(구현 때 소스 재확인) |

- `device_id`: 공식 앱은 `TelephonyManager.getImei()`를 시도하고, 권한이 없거나 막히면 `UNKNOWN`을 보낸다(`xb/b.java` 약 1684~1704행).
  공식 앱은 targetSdk 35라 **Android 10 이상에서는 IMEI를 읽을 수 없어 실제로 `UNKNOWN`** 을 보낸다(Android 9 이하에서 전화 권한을 허용한 경우만 IMEI).
  우리 앱은 전화 권한을 쓰지 않으므로 **항상 `UNKNOWN`을 보낸다**(Android 10 이상 공식 앱과 같은 값, 2026-10-25 사용자 확정). 어린이용 설정 분기(ANDROID_ID 기반 UUID)는 공식 리소스에서 켜져 있지 않다.
- `screen_id`: 호출 화면마다 다른 정수다. 구현 때 각 API를 부르는 공식 화면의 값을 소스에서 확인해 맞춘다.
- `app_version`·`appid`·`app_name`은 한 곳(상수)에 두고, 공식 앱이 업데이트되면 그 값만 바꾼다.
- 요청 간격(앱용 1초)·429 대기·재로그인 규칙은 4절 그대로. 요청마다 식별값을 바꾸는 회전은 하지 않는다.
- 레포 규칙 문구 정정: `official-app-read-api.md` "제품 전환 시 지켜야 할 경계" 5번을 이 결정에 맞게 고쳤다(2026-10-24). PROJECT_RULES에는 해당 문구가 없다.
- 검증: 요청 생성 단위 시험(head·헤더·쿠키·토큰·표식이 API별로 위 표와 같은지), 실기기에서 로그인·상세 조회 동작 확인.

## 4-5. 함께 처리할 것 (Opus 기본값)

- 기존 미커밋 앱용 API 구현(Codex 작성)을 먼저 검토하고 이 계획의 결정(기관 이름 검색, 보완 축소, 지도 URL 허용, 확장자 미거절, 1초 간격, 쿠키, 식별정보)으로 고친다.
- 런처 바로가기 `quick_crawl`(Client용)은 동기화 화면으로 보낸다(`quick_sync`와 같게). Kotlin 쪽 바로가기 정의는 그대로 둔다.
- Client 사용자를 전환할 때 Client 전용 백그라운드 동작(PC 서버 WebSocket·크롤링 상태 폴링·관련 알림)이 남지 않게 멈추고, 저장된 PC 접속 정보·API 키는 전환이 끝나면 지운다.
- 앱 안의 문구에서 "Client"·"PC 서버"를 안내하는 곳(설정 연결 방식 카드, 버그 제보 양식의 모드 값, README)은 Standalone 단일 기준으로 정리한다.
  버그 제보 양식의 `mode` 보기는 새 공개 레포의 양식과 맞춘다.
- 출시 노트(`docs/releases/unreleased.md`)·Play 설명·스크린샷 갱신은 출시 준비 때(배포 승인 필요).
- 앞단 비교 단계(4절 마지막 항목)에 주정차 사진 촬영 시각을 앱용 쿠키로 읽을 수 있는지 확인을 넣는다.
- 작업서 [2026-10-24-native-read-workorder.md](2026-10-24-native-read-workorder.md)는 Codex 발주용이었다. 구현은 이 계획을 따르고, 작업서와 다르면 이 계획이 우선이다.

- (2026-10-25 사용자 결정) 실기기 시험 계정: `.env`의 본인 계정으로 **읽기만** 한다(로그인·동기화·상세 조회). 별점 제출·신고 변경·SMS는 하지 않는다.
  PROJECT_RULES §3 "운영 로그인/별점 API로 테스트 금지"에 이 예외를 적는다.
- (2026-10-25 사용자 결정) 알림 탭 하위 탭 '크롤링 현황' → **'동기화 현황'**. PROJECT_RULES §1의 불변 항목 문구도 고친다. 앱 안 다른 '크롤링' 표기도 함께 정리한다.

## 4-6. 동기화 잠금 시간·안내 문구 (2026-10-25 사용자 지시, 2026-10-25 구현)

- 배경: 동기화가 시작되면 `personal_sync` 잠금(lease)을 10분으로 잡고 1분마다 연장한다(`lib/services/sync_operation_admission.dart` 약 116~141행).
  동기화 중 앱이 강제 종료되면 잠금이 풀리지 않아 최대 10분 동안 새 동기화가 "[안내] 다른 동기화 작업이 진행 중이라 시작하지 않았습니다.
  끝난 뒤 다시 시도해 주세요."(`crawl_screen.dart` 약 294행)로 거절된다. 2026-10-25 실기기 시험에서 재현.
- 할 일:
  1. 잠금 유효 시간을 **10분 → 5분**으로 줄인다(연장 주기 1분은 유지 — 5분 안에 다섯 번 연장 기회). 같은 lease 를 쓰는 다른 경로(대기열 처리 등)도 함께 확인한다.
  2. 거절 안내를 엔드유저에게 맞는 내용으로 바꾼다. 내부 사정(잠금·작업 소유권) 대신 무엇을 하면 되는지와 기다릴 시간을 알린다.
     예: 실제로 다른 동기화가 돌고 있으면 "다른 동기화가 진행 중입니다. 끝나면 다시 눌러 주세요.",
     이전 동기화가 비정상 종료돼 잠금만 남은 경우면 "이전 동기화가 정리되는 중입니다. 약 N분 뒤 다시 시도해 주세요."(남은 시간 표시).
     두 경우를 구분할 수 있는지(잠금 소유자의 마지막 연장 시각 등) 구현 때 확인하고, 구분할 수 없으면 남은 시간만 안내한다.
  3. 시험: 잠금 5분 만료, 비정상 종료 뒤 재시도 안내 문구, 실제 진행 중 동기화와의 구분.
- 구현 결과: `SyncOperationAdmission.leaseDuration`(5분)을 잡기·연장 모두에 쓴다. `personal_sync` 는 이 경로에서만 잡는다
  (다시 불러오기·개별 재조회·raw 백필의 개인 DB 쓰기도 `run`/`protectWrite` 를 거친다).
  구분: 이 앱 프로세스에 동기화 소유자가 있으면 "다른 동기화가 진행 중입니다. 끝나면 다시 눌러 주세요."
  그 밖(다른 isolate 의 동기화 또는 강제 종료 뒤 남은 잠금)은 둘 다 1분마다 연장/만료 대기 상태라 구분할 수 없어
  "다른 동기화가 진행 중이거나 이전 동기화를 정리하고 있습니다. 약 N분 뒤 다시 눌러 주세요."(남은 시간 분 단위 올림)로 안내한다.
  시험 `test/services/sync_lease_message_test.dart`(5분, 남은 시간, 만료 뒤 재획득, 문구에 내부 용어 없음). 실기기 강제 종료 재현 확인("약 4분 뒤", 만료 뒤 정상 시작).

## 5. 범위 밖 / 나중에 정할 것

- Client 전용 코드(서버 API 클라이언트·크롤링 화면·WS·Kotlin 서비스 일부)의 삭제 범위와 시점. **이번에는 진입만 막는다(사용자 결정).**
- PC 레포의 미커밋 앱용 API 변경 처리.
- 버전·릴리즈 노트·스토어 설명(심사 안내에 Demo 링크 위치) — 배포 승인 시.

## 6. 작업 순서 (착수 시)

1. PROJECT_RULES/AGENTS 갱신(모드 일원화, 크롤링→동기화 라벨, 실기기 시험 계정 예외, 앱용 식별정보 결정 반영).
2. 기존 미커밋 구현 검토 → 앱용 API 비교 보강(실기기·본인 계정) → 구현(4·4-4·4-5절) → 검증.
3. 스타팅 화면·로그인 화면·Demo 링크·진입 흐름.
4. Client 사용자 전환 안내·다운로드·변환·나중에 하기.
5. 파서 레포 `source_api` 구분(별도 레포, 별도 검증).
6. 전체 회귀·렌더 검수·CHANGELOG.
7. 출시 때: 파서 배포 → 4-3절 GitHub 레포 개편(1~6단계) → 모바일 출시. 로컬 폴더 개명은 세션 밖에서.
