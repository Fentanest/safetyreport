# UI 리뉴얼 설계 정본 (ui-renewal-spec)

상태: **시범 구현 반영(2026-09-24)** — D-01~D-04 사용자 결정 완료, 시범 범위(테마·신고 카드·대시보드·상단 탭·통계 요약) 구현. 작성 2026-09-24, base `c64be69a`.
기능 기준은 [feature-matrix.csv](feature-matrix.csv), 통계 의미는 [statistics-spec.md](statistics-spec.md), 에셋은 [asset-manifest.csv](asset-manifest.csv).
이 문서는 **보이는 모습**만 정한다. 데이터 흐름·콜백·필터·내비게이션은 바꾸지 않는다(`PROJECT_RULES.md` §1).

## 1. 시각 정본
- 정본 이미지: `reference/mobile dark.png`(REF-11, 다크), `reference/mobile white.png`(REF-12, 화이트 대응안). 사용자가 선택한 짙은 네이비·블루 컨셉.
- 보조 참고: `design tokens.png`(토큰), `UI COMPONENT KIT.png`(컴포넌트 형태), `badge.png`(배지 형태), `board.png`(빈/오류 상태), `guide.png`(차트 스타일).
- 보조 이미지가 정본과 충돌하면 정본 두 장이 우선이고, 기능은 코드가 우선이다. 아래 "결정 필요"로 넘긴다.
- 모바일과 PC는 색·글꼴·상태색 규칙을 공유하되 레이아웃은 별개다. PC 구성(사이드바·표·페이지네이션)은 이 앱에 넣지 않는다.

## 2. 색 토큰 (확정 — 구현: `lib/theme/sr_colors.dart`, `lib/theme/app_theme.dart`)

`ThemeData` + `ThemeExtension<SrColors>` 한 곳에서 정의한다. 화면 코드는 `context.sr` / `Theme.of(context).colorScheme` 을 읽고 색을 직접 쓰지 않는다(잔여 하드코딩은 화면 그룹별로 순차 교체).

| 역할 | 라이트 | 다크 (B안 "딥 다크", 2026-09-25 — [dark-palette.md](dark-palette.md)) |
|---|---|---|
| background | `#F8FAFC` | `#0B0B0C` |
| surface (카드·시트·하단 내비) | `#FFFFFF` | `#131314` |
| surfaceAlt | `#F1F5F9` | `#1B1B1C` |
| surfaceContainerHigh (표면 3) | `#E9EEF5` | `#232324` |
| border | `#E2E8F0` | `#2D2D2F` |
| textPrimary / Secondary / Disabled | `#0F172A` / `#64748B` / `#94A3B8` | `#F3F3F4` / `#9EA0A4` / `#6B6D72` |
| brand (차트·장식, `SrColors.brand`) | `#0D6EFD` | `#2563EB` |
| **ColorScheme.primary** (글자·아이콘) | **`#0B5ED7`** — 토큰 `#0D6EFD` 는 흰 글자 대비 4.50:1 경계라 한 단계 어둡게(5.84:1) | **`#60A5FA`** + onPrimary `#0B0B0C` (바탕 위 7.7:1, 표면 위 7.3:1) |
| 채움(FilledButton·선택 탭, 흰 글자) | `#0B5ED7` (5.84:1) | `#2563EB` (`AppTheme.darkPrimaryFill`, 흰 글자 5.17:1) |
| 모드 식별 (D-03) | Client `#0D6EFD` / Standalone `#16A34A` | Client `#60A5FA` / Standalone `#4ADE80` |

- 앱바는 시안처럼 배경색(파란 앱바 폐지), 상단 탭은 알약형(`SrTabBar`).
- D-01 결정 전 참고로 잰 다크 시안 픽셀(`#011128`~`#081C35`, 네이비)은 채택하지 않았다.
- **코드 대조 정정 (2026-10-04, SQ-U28):** 이 표의 다크 열은 처음(2026-09-24) D-01 "슬레이트" 값(`#0B1220`·`#111827`·`#1F2937`·`#334155`,
  글자 `#F8FAFC`/`#CBD5E1`, onPrimary `#0B1220` 6.98:1)으로 적혀 있었다. 2026-09-25 사용자 결정으로 다크는 B안 "딥 다크"로 바뀌었고
  코드(`lib/theme/sr_colors.dart` `SrColors.dark`, `lib/theme/app_theme.dart`)와 [dark-palette.md](dark-palette.md)·`contracts/dark-palette.json` 은
  이미 새 값이다. 표와 대비 수치를 코드 기준으로 고쳤다. 웹과 모바일은 같은 다크 값을 쓴다(`test/theme/dark_palette_contract_test.dart`).

### 상태·처분 색 (D-02: 선택지 c — 모바일 먼저 변경, 서버 웹은 별도 추종)
`lib/server_palette.dart` 값을 토큰 보드 상태색으로 바꿨다. 서버 웹이 따라오기 전까지 **웹과 모바일 배지 색이 다르다**.

| 상태 | 이전(서버 웹 공통) | 현재 모바일 기준색 |
|---|---|---|
| 보완요청 | `#FD7E14` | `#F97316` |
| 처리중 | `#6C757D` | `#3B82F6` |
| 답변완료 | `#0DCAF0` | `#06B6D4` |
| 수용 | `#198754` | `#22C55E` |
| 일부수용 | `#FFC107` | `#F59E0B` |
| 불수용/기타 | `#DC3545` | `#EF4444` |
| 취하 | `#6C757D` | `#94A3B8` |
| 과태료 | `#E83E8C` | `#EC4899` |
| 경고/범칙금 | `#6C757D` | `#8B5CF6` |
| 미확인(기본) | `Colors.grey` | `#6B7280` |

**중요:** 시안처럼 기준색 채움 + 흰 글자로 그리면 10개 중 8개가 WCAG AA 미달(2.15~3.76:1)이다. 그래서 배지·상태 카드는
`StatusTone`(틴트 배경 + 기준색에서 명도만 옮긴 글자, 4.5:1 이상 자동 보정)으로 그린다. 보장은 `test/theme/theme_contrast_test.dart`.
도넛 조각 안 흰 % 글자도 같은 이유로 없애고 범례에 비율을 표시한다.

### 의미색·분류색 토큰 (2026-10-04, SQ-U23)
화면 코드의 `Colors.green/orange/amber/indigo/…` 직접 사용과 `StatusTone` 이중 호출을 `SrColors` 토큰 + `context.tone(SrTone.x)` 로 바꿨다.
`test/theme/design_token_scan_test.dart` 가 `lib/theme/` 밖의 Material 원색·`Color(0x…)`(고정 팔레트·`sr-allow` 표시 제외)를 막는다.

| 토큰 | 라이트 | 다크 | 대비(글자 / 바탕·카드) |
|---|---|---|---|
| success | `#15803D` | `#4ADE80` | 라이트 카드 5.0 · 바탕 4.8 / 다크 카드 10.7 · 바탕 11.3 |
| warning | `#B45309` | `#FBBF24` | 라이트 5.0 · 4.8 / 다크 11.1 · 11.8 |
| info | `#0369A1` | `#38BDF8` | 라이트 5.9 · 5.7 / 다크 8.7 · 9.2 |
| successFill / warningFill / dangerFill (흰 글자 채움, 두 테마 같음) | `#15803D` / `#B45309` / `#B91C1C` | 같음 | 흰 글자 5.0 / 5.0 / 6.5 |
| 분류: 교통 / 주정차 / 기타 | brand `#0D6EFD` / `#F59E0B` / `#22C55E` | brand `#2563EB` / 같음 | 글자는 StatusTone 보정(4.5 이상) |

- 틴트 칩·박스는 `context.tone(SrTone.success|warning|info|danger|primary|neutral)` 또는 `context.toneOf(기준색)` 로 그린다(라이트 틴트 위에서는 StatusTone 이 글자를 조금 더 어둡게 옮긴다).
- 분류색은 통계 화면 규칙(교통 파랑 / 주정차 주황 / 기타 초록)으로 통일했다 — 별점 탭 분류 칩의 예전 teal/deepPurple 은 버렸다.
- SnackBar 는 `showSrSnack(context, 문구, kind: info|success|warning|error)` 한 곳에서 그린다. 정보형은 테마 기본(inverseSurface),
  나머지는 위 채움 + 흰 글자(다크에서 채움 위에 어두운 기본 글자가 오르던 문제 해소). 오류 문구(실패·오류·못했…)는 error 로 맞췄다.
- 고정색 예외: 상태·처분 팔레트(`lib/server_palette.dart`), 지도 마커·클러스터(지도 타일은 늘 밝음), 동영상·사진 뷰어 검정 바탕, 로그 창(`SrColors.logPanel`).

## 3. 타이포그래피 (D-04 결정: 기기 기본 글꼴)
- 폰트 에셋을 추가하지 않는다(`fontFamily` 미지정). 시안의 Noto Sans KR/Pretendard 충돌은 이 결정으로 해소.
- 참고: 서버 웹 `web/templates/base.html:23` 은 `Noto Sans KR` 을 지정한다(`guide.png` 의 "기존 서비스와 동일한 Pretendard" 는 사실과 다름).
- 골든 테스트만 호스트 Noto Sans CJK 를 로드해 렌더한다(`test/support/ui_harness.dart`).
- 스케일은 토큰 보드 값을 기준으로 한다: Display 32/48, H1 24/36, H2 20/32, H3 18/28, Body1 16/24, Body2 14/20, Caption 12/16.
- **최소 글자 12 (2026-10-04, SQ-U19):** 배지·칩·메타 정보·하단 내비 라벨·`StatusBadge` 기본값까지 12(`SrFontSize.caption`)로 올렸다.
  10·10.5·11·11.5 리터럴은 없다. 예외는 차트 축 눈금 11(`SrFontSize.chartAxis`, `stats_overview_section.dart`) 하나.
  `ThemeData.textTheme` 의 `bodySmall`·`labelSmall` 도 12. 스캔 테스트가 12 미만 리터럴을 막는다.

## 4. 형태·간격
- 간격 8px 계열(4, 8, 12, 16, 24, 32, 48, 64). Radius sm 4 / md 8 / lg 12 / xl 16 / 2xl 24.
- **반경 상수화 (2026-10-04, SQ-U23):** `SrRadius.sm/md/lg/xl/xxl/pill`(4/8/12/16/24/999). 단계 밖 값은 가까운 단계로 옮겼다:
  3→4, 6→8, 10·14→12(카드·입력칸·버튼과 같게), 18→16, 작은 칩의 20→알약(999, 모양 같음).
  바텀시트 위 모서리 `AppTheme.sheetRadius` 20 은 단계 밖이라 **24(2xl)** 로 바꿨다. 입력칸 테두리도 10→12.
  예외: 차트 막대 끝(2·3px)과 범례 견본(2px)은 막대 폭에 묶인 표식이라 `sr-allow` 주석으로 남겼다.
- 그림자·글로우는 카드 강조에만 쓰고 **대량 목록·차트에는 blur/glow를 쓰지 않는다**(스크롤 성능). profile 빌드로 확인한다.

## 5. 컴포넌트 (Flutter 위젯으로 구현, 이미지 사용 금지)

| 컴포넌트 | 현행 | 리뉴얼 방향 | 보존 조건 |
|---|---|---|---|
| 하단 내비 | `NavigationBar` 7개 → **5개(D-06)** | 화이트 시안 구성 | 라벨·순서(0~4)·알림 배지. 회전 동기화 아이콘은 대시보드 앱바로 이관 |
| 상단 탭 | `TabBar` 흰 글자(`Colors.white`) | 알약형 선택 칩(시안 "교통위반" 칩) | 탭 수·순서·스와이프, 회귀 테스트 목적(선택/미선택 구분) |
| 신고 카드 | `ReportListCard` | 제목/상태 배지/신고번호/날짜·장소/차량번호 칩 계층화 | 모든 표시 필드(CARD-01), 선택 표시, 탭/롱프레스. **긴 차량번호 overflow 수정 필요**(현행 버그) |
| 상태 배지 | 색 배경 칩 | 아이콘+라벨 pill(`badge.png` 형태) | 색 규칙은 D-02 결정 따름 |
| 요약 카드 | 7개 stat 카드 | 색면 카드(다크 정본 대시보드) | 카드 수·탭 동작(FilteredListScreen) |
| 선택 액션바 | `SelectionActionBar` | 하단 떠 있는 버튼 묶음 | 모드별 버튼(크롤링/동기화), 별점 fire-and-forget |
| 빈/오류/로딩 | 화면별 제각각 | `board.png` 형식 통일(아이콘+제목+설명+버튼) | 기존 문구의 의미, 모드별 오류 문구. "파일 업로드" 버튼 제외 |

## 6. 화면별 적용 범위
- 파일(2026-10-25): 승인된 `.agent-runs/file-manager-design/`의 홈·폴더·선택·파일 시트를 `FileManagerScreen`에 적용한다. 사용자 결정에 따라 선택 액션은 공유·내보내기·삭제 3개이며 이동·복사·새 사용자 폴더·대상 폴더 시안은 제외한다. 기존 앱 테마 토큰을 사용하며 검색·정렬·SAF·신고 상세 연결·원본 재생성을 제공한다. 실제 Flutter 위젯 렌더 및 검증 한계는 `docs/implementation/file-manager/ASTRA-REPORT.md`를 따른다.
- 시범(1차): 테마 계층 + 신고 카드 + 대시보드 요약 카드/처리 현황 + 통계 요약 일부, 라이트/다크 실렌더.
- 이후: 신고내역 → 신고관리(별점/감시/중복/수정) → 알림 → 파일 → 동기화/크롤링 → 설정/권한/로그인 → 지도(테마만).
- 진입 경로가 없는 `SearchScreen`, `WatchlistScreen`, `SunwiScreen` 래퍼는 리뉴얼 대상에서 뺀다(패널은 사용 중).

## 7. 시안에서 제외한 것 (feature-matrix UNS-*)
신고하기/신규 접수, 시스템 공지, 일반 파일 업로드, 신고 레코드 "선택 삭제", PC 사이드바·테이블·페이지네이션·전역 검색,
시안 수치(3,037·58.6일·+12% 등) 하드코딩, 중복차량을 네 번째 카테고리로 합산한 월별 차트, 날짜 근거 없는 월별 과태료 차트.

## 8. 결정 현황
| ID | 항목 | 상태 |
|---|---|---|
| D-01 | 다크 배경 | **결정: 슬레이트(토큰 보드, 2026-09-24) → B안 "딥 다크"로 대체(2026-09-25, [dark-palette.md](dark-palette.md))** — 구현 |
| D-02 | 상태·처분 색 | **결정: c (모바일 먼저, 웹은 별도)** — 구현, StatusTone 으로 AA 보정 |
| D-03 | 모드 식별 | **결정: primary 통합 + 별도 표시** — ModeBadge 구현(대시보드) |
| D-04 | 글꼴 | **결정: 기기 기본** — 구현 |
| D-05 | 로고·앱 아이콘 | **결정: 현행 유지** |
| D-06 | 하단 탭 | **결정: 5개**(대시보드·신고내역·신고관리·통계·알림). 동기화/크롤링 → 대시보드 상태 카드 + 앱바 버튼, 파일 → 설정 > 데이터 관리. 딥링크 5/6 은 화면을 연다 — 구현 |
| D-07 | 알림 화면 [알림｜크롤링] 분리 | **결정: 채택 안 함** |
| D-08 | 대시보드 히어로 배너 | **결정: 추가 안 함** |
| D-09 | 신고 카드 썸네일 | **결정: 넣지 않음** |
| — | 크롤링/동기화 로그 패널 | **결정: 라이트/다크 모두 어두운 터미널 배경 유지** |
