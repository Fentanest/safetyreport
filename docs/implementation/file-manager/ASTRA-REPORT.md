# Astra 구현 보고 — 파일 관리 (2026-10-25)

## 범위와 상태

기준 커밋 `7c6c4747`, `feat/file-manager` worktree에서 작업했다. 이전 실행의 4개 파일 변경을 먼저 diff로 확인해 보존하고 이어서 구현했다. 시작 baseline은 다시 실행하지 않았으며 검수자가 별도 깨끗한 worktree에서 만든 `*-reviewer.*`만 기준으로 사용한다.

앱 내부 원본 저장, 새 Standalone 파일 화면, SAF 채널, 문서 및 자동 시험을 구현했다. **실제 Flutter 위젯 렌더와 자동 시험**을 수행했다. 네이티브 기기 시험까지 완료했다는 뜻은 아니다.

- 구현상 미해결 BLOCKED: 없음.
- **BLOCKED — 기기 검증**: 작업서가 adb·에뮬레이터·실기기 조작 및 운영 API 호출을 금지하므로 실제 SAF 공급자·headless 엔진·기기 성능은 검수자가 확인해야 한다.
- 전체 APK 빌드/설치: **NOT_RUN**. 새 Kotlin 채널은 Android 36/Flutter embedding classpath로 독립 컴파일했고 이름 충돌 로직은 JVM에서 실행했다. 이것을 APK 빌드나 실제 SAF 실행 증거로 대신하지 않는다.
- commit/push/tag/릴리즈, 의존성·Manifest·Gradle·VERSION·DB 스키마·서버 계약 변경 없음. 메인 레포 및 운영 데이터 접근/변경 없음.

## 변경 파일과 근거

| 파일 | 변경 이유와 구현 |
|---|---|
| `lib/services/app_storage_paths.dart:18` | `rawDetailsDirectory()`를 application support 아래 `raw_details/`의 단일 경로로 추가. 공용 백업/엑셀 경로는 유지. |
| `lib/services/raw_detail.dart:136` | 기본 원본 쓰기 경로 교체, 실패한 `.tmp` 삭제 시도 후 원래 예외 전달, 공용 sanitize·UTF-8 pretty 인코더. |
| `lib/services/db_optimize.dart:832` | `ensureRawFile` 및 재수신 경로에서 내부 경로를 사용하고 경로/쓰기 실패를 로그로 격리. 시험용 `dir`/`rawFileDirForTest` 유지. |
| `lib/screens/raw_detail_view_screen.dart:24` | 기존 원본 보기와 파일 재생성이 같은 인코더를 사용. 기존 `StandaloneRawDetailSource.rewriteFile`은 이미 공용 writer를 호출하므로 새 경로를 자동 적용. |
| `lib/services/file_manager_service.dart:90` | 파일 목록·stat·검색·정렬을 isolate로 분리. DB 짝 파일 묶음, 시각 기반 백업 제목, 기타 하위 폴더, 날짜 묶음·공유 한도 및 64건 단위 DB 재생성. |
| `lib/screens/file_manager_screen.dart` | 홈 용량/분류/최근 파일·엑셀 카드, 폴더 검색/정렬/날짜 묶음, 지연 행 생성, 선택 해제/전체 선택/공유·내보내기·삭제, 파일 메뉴/신고 상세 연결, 진행·취소·빈 상태/오류. |
| `lib/services/file_export_service.dart:6` | SAF MethodChannel의 경로 인자·진행 콜백·결과·취소를 Dart에서 처리. |
| `android/app/src/main/kotlin/com/fentanest/mysafetyreport/FileExportChannel.kt` | 단일 문서/다중 폴더 picker, 별도 Thread의 64 KiB 스트림 복사, 충돌 시 새 이름, 취소/부분 실패/Activity 종료 처리. |
| `android/app/src/main/kotlin/com/fentanest/mysafetyreport/MainActivity.kt:460` | 새 채널 등록. `onActivityResult:428` 전달 및 Activity 종료 때 정리. 기존 DB 내보내기 채널/요청 코드는 보존. |
| `lib/navigation/app_routes.dart:54` | Standalone은 새 화면, Client는 기존 `FileBrowserScreen`. `openRawDetails:69`는 새 내부 원본 폴더 직행. 옛 네이티브 인덱스 5 진입은 그대로. |
| `test/services/file_manager_service_test.dart` | 경로·rename 실패 정리·분류/짝 파일/기타·제외 폴더·백업 제목·검색/정렬·공유 한도·재생성 바이트/누락만 생성/손상/취소. |
| `test/widgets/file_manager_screen_test.dart` | 홈·폴더·메뉴·삭제 문구·없는 신고·채널 인자·진행/취소·선택/뒤로·5만 건 지연 생성·360dp 및 글자 크기별 렌더/접근성. |
| `test/native/file_export_names_test.kt` | 이름 충돌·동일 파일명·DB와 짝 파일의 같은 이름 변경을 JVM에서 확인. |
| `docs/design/feature-matrix.csv` | FILE-01~03 Client 유지, FILE-04~08 새 Standalone 경로, FILE-09~12 승인된 기능 추가. |
| `docs/design/ui-renewal-spec.md` | §6에 새 화면 적용과 이동/복사/사용자 폴더 제외 결정 기록. |
| `docs/architecture/{overview,android-runtime,data-contracts}.md` | 코드 대조 정정에 화면/채널/소유권 문제와 내부 원본 경로·DB 계약 보존 설명. 과거 기록과 현재 동작의 차이 명시. |
| `CHANGELOG.md`, `docs/releases/unreleased.md` | 실제 변경 이력, 사용자용 새 기능/오류 수정/앱 삭제 시 원본 소멸/예전 폴더 정리 안내. |
| `docs/implementation/file-manager/` | 본 보고서, 로그·종료 코드·Flutter 렌더·호스트 Kotlin 재현 스크립트. 작업서 자체와 기존 baseline 산출물은 수정하지 않았다. |

## 구현 판단과 기능 보존

- **공용 원본 폴더**: `file_manager_service.dart:172`에서 문서 루트의 `raw_details` 이름을 stat/하위 탐색 전에 제외한다. Documents 또는 Download 중 기존 `exportsRoot()`가 고른 경로에 동일하게 적용한다. 이전 사본의 읽기·이동·삭제/마이그레이션은 없다.
- **다른 파일은 보존하여 표시**: `.db`와 실제 존재하는 `-wal/-shm/-journal`을 하나의 논리 항목으로 세고 용량은 합산한다. 짝의 본 파일이 없으면 기타에 남긴다. 숨김 이름·알 수 없는 확장자·빈 하위 폴더도 기타에 보이며 하위 파일과 DB 짝 파일 이름도 전체 검색에 포함한다. 접근 실패는 오류 안내에 표시한다.
- **원본 생성 내용**: DB BLOB의 zlib/SHA를 확인한 뒤 `writeRawDetailFile`의 동일 sanitize·들여쓰기 2칸 UTF-8 인코더를 호출한다. 기존 파일은 건너뛴다. 진행·취소는 파일 경계에서 확인하고 디코딩은 isolate로 넘긴다. 손상/쓰기 실패를 성공으로 세지 않는다. 신고 DB에는 쓰지 않는다.
- **DB 저장 우선**: 기존 `sync_engine.dart:1434` 이후 파일 쓰기 try/catch는 그대로이며 개인 DB 저장 뒤 실행된다. 경로 플러그인 실패도 이 catch로 들어간다. `DbOptimize`도 경로 획득을 try 안으로 옮겨 파일 오류가 DB 처리로 전파되지 않는다.
- **엑셀 FILE-07**: 기존 `_exportExcel`의 실제 코드는 별도 옵션 대화상자가 아니라 `ReportProvider.excludeWithdraw`를 전달한다. 이를 그대로 유지했다(`file_manager_screen.dart:437`). 기존 저장 루트, 5개 시트, 권한 요청, 진행/취소, 저장됨/실패 문구 의미도 보존한다. 새 옵션을 추측해 만들지 않았다.
- **이 신고 열기**: `file_manager_screen.dart:271` → `LocalDbService.getReport(ID)` → 기존 `showReportDetailSheet`. `local_db_service.dart:3041`의 조회 조건이 실제 `ID = ?`임을 확인했다. 원본 파일 삭제와 신고 레코드 삭제는 완전히 별개다.
- **내보내기**: 공용 폴더에 직접 쓰는 새 코드는 없다. 단일 파일은 CREATE_DOCUMENT, 짝 파일을 포함한 여러 파일은 OPEN_DOCUMENT_TREE다. `planFileExportNames`는 DB 이름 충돌 시 짝 파일도 같은 새 basename으로 계획한다. 복사·이동·새 사용자 폴더 UI는 만들지 않았다.
- **기존 Client**: `FileBrowserScreen` 파일과 Client 기능은 변경하지 않았다. 기존 테스트도 삭제/조건 완화하지 않고 전체 회귀 시험에 포함했다.

## 백그라운드 path_provider 근거

현재 잠금 버전은 `path_provider_android 2.3.1`, `jni_flutter 1.0.1`, `workmanager_android 0.10.9`다. Java `PathProviderPlugin` 등록을 찾는 것만으로 판정하지 않았다. 이 버전은 Dart/JNI 경로다.

1. `NotificationWork.kt:126`: `FlutterEngine(applicationContext)` 생성.
2. Flutter 3.47.5 `FlutterEngine(Context)`의 기본 constructor가 자동 등록 인자를 true로 전달하고 `GeneratedPluginRegister.registerGeneratedPlugins`로 이어짐을 로컬 embedding JAR의 bytecode로 확인했다. 근거: `evidence/flutter-engine-bytecode.txt:9`, `:18`, `:398`.
3. 생성된 `android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java:49,54`: JNI 및 JNI Flutter 플러그인 등록. 생성 파일은 변경하지 않았다.
4. `.dart_tool/flutter_build/dart_plugin_registrant.dart:70`: Android의 `PathProviderAndroid.registerWith()` 등록. 생성 파일은 변경하지 않았다.
5. pub 캐시 `jni_flutter-1.0.1/android/src/main/java/com/github/dart_lang/jni_flutter/JniFlutterPlugin.java:39`: `onAttachedToEngine`에서 `binding.getApplicationContext()`를 저장한다. Activity 연결과 별개다.
6. pub 캐시 `path_provider_android-2.3.1/lib/src/path_provider_android_real.dart:14,29`: `androidApplicationContext`의 `filesDir`로 application support 경로를 얻는다.
7. pub 캐시 `workmanager_android-0.10.9/android/src/main/kotlin/dev/fluttercommunity/workmanager/BackgroundWorker.kt:132`: 동일한 기본 FlutterEngine 생성. 앱의 `lib/services/background_login_check.dart:34`에서 Dart registrant 초기화도 수행한다.

따라서 **코드상 headless 경로가 연결됨**을 확인했다. 실제 엔진에서 파일이 생성되는지는 **NOT_RUN**, 검수자 기기 확인 항목이다. 플러그인/경로 실패 시 DB 저장을 막지 않는 경계는 위와 같다.

## 실행 증거

Flutter는 전부 `~/development/flutter-3.47.5/bin/flutter`를 사용했다. 버전: Flutter 3.47.5 / Dart 3.13.4 (`evidence/flutter-version.txt`).

| 시험 | 명령/근거 | 종료 코드·결과 |
|---|---|---|
| baseline analyze (검수자 실행) | 깨끗한 `7c6c4747` worktree에서 지정 Flutter의 `analyze`; `baseline-analyze-reviewer.log/.exit` | 0, No issues found |
| baseline test (검수자 실행) | 같은 worktree에서 지정 Flutter의 `test --reporter expanded`; `baseline-test-reviewer.log/.exit` | 0, 2,949 passed / 50 skipped |
| 최종 analyze | 지정 Flutter `analyze --no-pub`; `final-analyze.log/.exit` | 0, No issues found (error/warning/info 모두 0) |
| 최종 전체 test | 지정 Flutter `test --no-pub --reporter expanded`; `final-verification.log/.exit` | 0, 2,961 passed / 50 skipped (2분 52초) |
| 새 기능 + 실제 렌더 | `FILE_MANAGER_SHOTS=1 FLUTTER_ROOT=~/development/flutter-3.47.5` + 지정 Flutter `test --no-pub --reporter expanded test/services/file_manager_service_test.dart test/widgets/file_manager_screen_test.dart`; `targeted-test.log/.exit` | 0, 12 passed |
| Kotlin 채널 컴파일 + JVM 회귀 | `python3 docs/implementation/file-manager/evidence/run-native-check.py`; `kotlin-compile.log/.exit`, `kotlin-test.log/.exit` | 0 / 0, 이름 충돌·동일 이름·DB 짝 파일 PASS |
| diff 공백 검사 | `git diff --check` | 0 |

baseline 대비 analyze 지적 0건을 유지했고, 전체 통과 시험은 12개 증가했으며 건너뜀 50개는 같다. 기존 실패를 없애기 위해 시험 삭제/골든 갱신을 하지 않았다. 중단된 이전 실행의 baseline 로그는 비교 기준으로 사용하지 않았다.

추가 전체 검증 한 실행이 assertion 실패 기록 없이 실행 세션 종료 코드 143으로 중단됐다(원인 미확인). `final-verification-interrupted.log/.exit`에 보존했으며 PASS로 세지 않았다. 최종 전체 결과는 같은 최종 코드로 다시 실행한 `final-verification.log/.exit`이다.

## 실제 Flutter 렌더와 접근성

- 호스트 widget test, 360×800 logical px, DPR 1, 라이트/다크 × 글자 1.0/1.3/2.0.
- 시스템 기본 글꼴 대신 호스트의 Noto Sans CJK Regular와 Flutter MaterialIcons를 시험에서 로드했다. 앱 테마/운영 폰트 설정은 바꾸지 않았다. AppBar 글꼴도 시험 내 Roboto alias를 지정해 Ahem 대체 글자가 나오지 않게 했다.
- `evidence/home_{light,dark}_{1.0,1.3,2.0}.png`, `folder_…`, `selection_…`, `sheet_…` 총 24개. 시안 재출력이 아니라 새 프로덕션 위젯을 fixture로 렌더했다. 바텀시트는 Navigator overlay를 포함해 캡처했다.
- 모든 행을 한꺼번에 생성하지 않으며 5만 건 fixture에서 생성된 ListTile 수가 20개 미만임을 단언했다. 호스트의 fixture 적재+첫 위젯 렌더 296ms(`targeted-test.log`)는 실제 파일 stat/폰 성능 수치가 아니다.
- 긴 파일명, 홈/폴더/선택/시트, 작은 폭·큰 글자에서 framework exception/overflow 없음. Android 48dp tap target 및 labeled target guideline을 홈·폴더·선택·시트에 적용했다.
- 키보드·OS 시스템 바·실제 provider picker·공유 대상 앱·회전/프로세스 종료의 네이티브 동작은 이 위젯 시험에 포함되지 않는다.

## 검수자 확인 필요

1. **실제 SAF**: 단일 저장의 이름/위치 변경·picker 닫기, 여러 파일 폴더 선택, Google Drive 등 provider, 중복 이름과 DB/짝 파일 이름 일치. 실제 파일의 원본/내보낸 바이트를 비교한다.
2. **부분 실패·취소**: 수십 MB DB와 다수 JSON의 N/M 진행, 복사 중 취소·저장 공간 부족·권한 거부·provider 연결 끊김. 이미 성공한 파일은 남고 원본은 보존되는지 확인한다. 실패 출력 문서 삭제가 provider에서 거절되면 불완전 문서가 남을 수 있다.
3. **생명주기**: picker에서 앱 복귀, Activity 재생성·앱 종료 중 복사. 종료 때 취소하는 구현이며 프로세스 재시작 뒤 자동 재개 기능은 없다.
4. **백그라운드 엔진**: WorkManager/알림 처리 엔진에서 내부 raw JSON 생성, 플러그인/저장 공간 실패 때 DB 저장 유지와 로그. 운영 API 시험은 이번 작업에서 수행하지 않았다.
5. **실제 저장소·성능**: 기존 설치본의 공용 raw 폴더를 건드리지 않는지, 기기에서 5만 파일 최초 읽기·검색·정렬·스크롤·재생성 취소 응답성. 다른 앱/이전 설치본의 파일이 OS 때문에 보이지 않는 경우의 안내.
6. **실제 화면**: 승인 시안 대비 색·간격·폰트, 폴드 기기의 폭/회전·키보드·시스템 바·TalkBack, 360dp 및 글자 2배에서 메뉴·버튼 접근성.
7. **기존 연결**: 실제 신고가 있는 원본의 신고 상세 열기, OpenFilex/공유 대체, 엑셀 저장·취하 제외·취소, 설정 DB 복원에서 SAF로 내보낸 백업과 짝 파일 복원.

## 2차 수정

검수 기록 `docs/reviews/2026-10-25-file-manager-review.md`의 4절 6건 및 2절 성능 개선 1건을 반영했다. 승인 시안의 `shots/a_home_light.png`, `b_folder_light.png`, `c_select_light.png`, 시안 코드와 검수자 `device-light.png`를 직접 대조했다. 이번 변경 범위는 다음 4개 Dart 파일, `CHANGELOG.md`, 본 보고서와 2차 실행 증거다. 1차 변경과 기존 시험은 보존했다.

| 요청 | 반영·근거 |
|---|---|
| 날짜별 한 카드 | `lib/screens/file_manager_screen.dart:913`의 `SliverList.builder` 유지. 시작/끝 행만 `SrRadius.xl` 모서리·상하 테두리를 그리며 중간 행은 좌우 테두리와 68dp 들여쓴 1dp 구분선으로 연결한다(`_groupRow:1066`). 이름/크기 정렬도 전체 목록을 한 카드로 연결하며 선택 배경은 카드 안으로 clip한다. |
| 검색·정렬 한 줄 | `_searchAndSort:961`: `surfaceAlt` 채움·무테두리. 두 컨트롤은 같은 높이, 기본 48dp(작업서의 최소 터치 영역 충족), 글자 2배는 61dp. 1.3/2.0 배율과 좁은 폭에서 정렬은 방향 아이콘으로 줄이고 현재 기준·방향을 tooltip/접근성 설명으로 제공한다. 검색 아이콘도 생략해 안내 문구 공간을 확보한다. |
| 홈 개수 강조 | `OverflowBar:713`: 오른쪽 정렬, `colorScheme.primary`, w700. 용량과 개수가 한 줄에 안 들어갈 때는 개수가 다음 줄 오른쪽으로 내려간다. |
| 정보 아이콘 | 원본 안내 왼쪽 `info_outline_rounded:880`, 정보색 적용. |
| 행 메뉴색 | `Icons.more_vert:1149`를 `textSecondary`로 지정. |
| 성공 후 선택 해제 | `_export:386`: exported > 0, failed == 0, cancelled != true에서만 선택 집합과 선택 모드를 함께 해제한다. picker 닫기/null·0건·일부/전체 실패·예외·일부 내보낸 뒤 취소는 선택 유지. |
| 페이지 단위 isolate | `lib/services/file_manager_service.dart:289,313`: 64건 DB 페이지를 한 번의 `Isolate.run`으로 압축 해제·SHA 검증·JSON 파싱. 행별 오류를 분리하고 기존 파일은 손상된 DB 원본이어도 건너뛴다. 쓰기는 공용 `writeRawDetailFile`을 계속 사용하며 파일마다 취소·진행을 확인한다. 페이지 읽기 중 취소도 쓰기 전에 종료한다. |

### 시험과 렌더

- 수정한 시험: `test/widgets/file_manager_screen_test.dart`, `test/services/file_manager_service_test.dart`. 기존 시험을 삭제하지 않고 **11개 추가**했다.
- 위젯: 날짜/무날짜 카드 경계·구분선·선택 clip, 개수의 오른쪽 위치/색/굵기, 원본·문서 폴더 검색 문구 잘림 없음, 정렬 방향/접근성 설명, 내보내기 결과 7가지, 최근순·이름순 각각 5만 건 지연 생성(생성된 ListTile 20개 미만), Android 48dp 및 라벨 guideline.
- 단위: 130건을 64/64/2 페이지로 처리해 서로 다른 원본의 바이트를 전부 비교. 기존 파일 보존, zlib/SHA/타입/JSON 오류 및 쓰기 실패의 개별 집계, 페이지 마지막/첫 행 손상, 64번째 파일 및 페이지 읽기 중 취소를 확인했다. 기존 바이트 동일·중간 취소 시험도 유지했다.
- 렌더: `evidence/second-pass/{home,folder,selection,sheet}_{light,dark}_{1.0,1.3,2.0}.png` **24장**. 360×800dp, DPR 1, 실제 AppTheme, Noto Sans CJK를 Roboto 이름으로 로드, Flutter MaterialIcons, 가짜 파일만 사용했다. 24장을 시각 확인했고 큰 글자에서 필요한 줄바꿈과 스크롤을 허용하며 overflow·버튼 겹침 없이 접근성 검사를 통과했다. 기존 캡처/골든은 덮어쓰지 않았다.
- 초기 확인에서 홈 개수 위치 단언이 실패해 레이아웃을 수정했고, 정적 분석의 새 시험 중괄호 지적 1건도 수정했다. 실패 흔적은 `second-pass-widget.log/.exit`에 보존했다.

실행 도구는 `~/development/flutter-3.47.5/bin/flutter`(Flutter 3.47.5 / Dart 3.13.4), format은 고친 4개 Dart 파일에만 적용했다.

| 검증 | 명령·증거 | 결과 |
|---|---|---|
| 시작 비교 기준(검수자 1차 결과) | 검수 기록 §1 | analyze 0건, 전체 2,961 통과 / 50 건너뜀 |
| 변경 동작·캡처 | `FILE_MANAGER_SHOTS=1 FLUTTER_ROOT=~/development/flutter-3.47.5` + `flutter test --no-pub --reporter expanded test/services/file_manager_service_test.dart test/widgets/file_manager_screen_test.dart`; `second-pass-targeted.log/.exit` | 종료 0, 23 통과 |
| 최종 분석 | `flutter analyze --no-pub`; `second-pass-analyze.log/.exit` | 종료 0, No issues found (error/warning/info 모두 0) |
| 최종 전체 시험 | `flutter test --no-pub --reporter expanded`; `second-pass-final-test.log/.exit` | 종료 0, 2,972 통과 / 50 건너뜀, 2분 51초 |
| 공백 검사 | `git diff --check` | 종료 0 |

기기·운영 API·APK/배포 실행은 **NOT_RUN**(이번 작업 범위에서 금지). 실제 기기 5만 건 프레임 성능·네이티브 SAF 재검증 결과로 호스트 위젯 시험을 대신하지 않는다. 커밋·push·의존성·Manifest·Gradle 변경은 하지 않았다.
