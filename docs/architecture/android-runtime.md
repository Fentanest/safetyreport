## 코드 대조 정정: 알림 인식 출처 설정 (2026-11-12)

- 설정 > 권한의 `NotificationSourcesCard`를 두 플랫폼에 표시한다. Android에서는 권한이 없어도 선택은 저장하며 기존 권한 화면으로 연결하고, 복귀 시 권한 상태를 다시 확인한다.
- `notificationSourcesV1` 문자열(네이티브 `flutter.` 접두사)은 `1:kakao`가 기본이다. 첫 값은 공식 앱 0/1, 뒤 값은 `kakao`/`sms`/`none`이다. 단일 SharedPreferences 쓰기로 배타 전환을 저장하고, 서비스는 매 알림마다 같은 값을 읽는다. 저장 중에도 스위치를 활성 상태로 유지하고 최신 선택을 즉시 표시하며, 쓰기는 입력 순서대로 직렬 처리한다. 마지막 저장 실패 시 확인된 저장값으로 화면을 되돌리고 오류를 알린다. 잘못된 값은 기본값으로 덮지 않고 화면 오류/네이티브 복구 안내로 처리한다.
- iOS는 공식 앱·카카오톡 스위치를 꺼진 비활성 상태로 두고 문자만 조작한다. iOS 전용 bool `iosSmsRecognitionEnabledV1`은 기본 true이며 Android 문자열 설정과 독립이다. 지정 안내 문구를 문자 스위치 바로 아래에 항상 표시한다. 이 변경은 화면·설정 값까지만이며 단축어 자동화 연결은 S3의 별도 구현이다.
- 기존 테마 등 설치 환경 설정처럼 DB 밖의 기기 설정이다. DB 백업·복원은 신고 DB를 교체하므로 이 설정을 포함하거나 덮어쓰지 않는다. DB 스키마·교환 형식 변경 없음. Android 자동 백업도 기존 `allowBackup=false`를 유지한다.
- 공식 앱/카카오톡은 기존 신고번호 추출 조건을 유지한다. 문자는 `Telephony.Sms.getDefaultSmsPackage`로 **매번** 확인한 현재 기본 문자 앱만 읽는다. [Android 공식 문서](https://developer.android.com/reference/android/provider/Telephony.Sms#getDefaultSmsPackage(android.content.Context))에 따라 `SMS_DELIVER` queries만 추가하며 READ_SMS/RECEIVE_SMS 등 새 권한은 없다. 시스템이 null을 반환하면 어떤 문자 앱도 수락하지 않는다.
- 발신자 표시를 비교하기 전 지정한 Unicode Cf 서식 문자만 제거한다: U+061C, U+200B, U+200E/U+200F, U+202A~U+202E, U+2060, U+2066~U+2069, U+FEFF. 삼성의 U+2068/U+2069 방향 격리 표시를 제거한 뒤 **정확히** ‘안전신문고’인 경우를 기존 이름 계약으로 받아들인다. 번호·Person 이름·tel URI·구형 sender에도 같은 규칙이다. Cf 전체 삭제나 NFKC 변환은 하지 않는다. ZWJ/ZWNJ·soft hyphen·Mongolian shaping·수학 기호·emoji tag처럼 표시 의미가 달라질 수 있는 다른 Cf는 보존한다. 본문에서 이 서식 제거로 발신자를 찾지 않는다.
- 문자 판정은 `SmsNotification`이 맡고, 공식 앱/카카오톡은 `NotificationSources.reports`를 그대로 쓴다. `reports`에는 별도 문자 추출 분기가 없다. 문자 본문을 읽는 권한은 **그 본문의 발신자 단위**로 판단한다. 표시 이름/전화번호는 문자 앱이 제공하는 정보이며 발신 진위 자체를 보증하지 않는다.

| 근거와 본문 범위 | 판정 |
|---|---|
| 서식 제거 후 제목(EXTRA_TITLE)이 정확한 `안전신문고` 또는 표시 안의 `1600-7395`(+82·공백·하이픈 변형, 앞뒤 숫자 경계 유지) | 알림 단위 TEXT/BIG_TEXT/SUB_TEXT/SUMMARY_TEXT/TEXT_LINES 등만 읽을 수 있음 |
| Message 자신의 sender_person 이름/`tel:` URI 또는 구형 sender가 같은 조건을 만족 | **그 메시지**의 본문만 읽을 수 있음(현재·과거 동일) |
| 개인 제목인데 PEOPLE_LIST에 안전신문고 Person만 있음 | 개인 알림 본문 읽지 않음 |
| 개인 제목인데 안전신문고 Message가 섞임 | 개인 알림 본문은 읽지 않고, 확인된 Message의 번호만 추출 |
| 다른 발신자 또는 발신자 없는 Message | 그 메시지 본문 읽지 않음. 제목·다른 Message에서 신원을 빌리지 않음 |
| 다른 대화 제목, PEOPLE_LIST의 다른 Person, messagingUser/messagingStyleUser/selfDisplayName | 다른 단위의 인식을 거절하거나 본문 접근을 허용하는 근거로 쓰지 않음 |
| 이름과 번호가 같이 있음(`고객센터 1600-7395`, `안전신문고 (1600-7395)` 등) | v2.7.5처럼 숫자 경계를 지킨 번호 포함을 근거로 수락. 제목과 Message 발신자 이름에 같은 규칙 |

- 한 곳의 일치로 알림 전체를 수락하거나, 다른 곳의 불일치로 알림 전체를 거절하지 않는다. 현재 메시지와 과거 메시지에 각각 위 기준을 적용한다. 조건을 통과한 알림 단위 본문에서는 TITLE_BIG·CONVERSATION_TITLE·확장 칸도 기존 번호 추출기로 읽되, 이 칸 자체를 다른 본문의 발신자 근거로 쓰지 않는다. 예를 들어 제목 `안전신문고`·메시지 발신자 `1600-7395`·별도 대화 제목·본인 표시가 함께 있어도 양쪽의 안전신문고 본문은 읽는다.
- 꺼진 종류는 extras 읽기 전에 버린다. 확인된 본문에서만 기존 `NotificationReports.extract` 형식의 번호를 추출한다. private inbox에는 추출된 신고번호만 들어간다. 번호 없는 알림은 진단 후 종료하며 대체 조회·최근 목록·표식 예약을 만들지 않는다. 같은 번호의 개별/묶음 요약·반복 알림은 기존 2분 receipt와 미처리 항목 병합을 사용한다.
- 문자 발신자를 확인하기 전 판독 예외는 `parse_failed` 건수만 남기고 사용자 안내·복구 의무를 만들지 않는다(v2.7.5는 이런 경우에도 일반 실패 안내/복구 표시를 남겼다). 발신자 확인 뒤 판독·저장·예약 실패는 기존 복구/안내를 유지한다. 공식 앱·카카오톡의 오류 동작은 바꾸지 않는다.
- AOSP `redacted_notification_message`의 정확한 한국어/영어 문구를 **발신자 확인 뒤** 만난 경우 `redaction_marker`로 진단한다. 현재 본문에 표식이 있으면 과거 메시지의 번호를 대신 처리하지 않는다. 현재 칸에서 번호가 실제로 보이면 그 번호는 사용할 수 있다. 추측한 OEM 문구나 숨은 Ranking API/reflection을 사용하지 않는다. 발신자까지 가려진 경우는 본문을 검사하지 않으므로 가림 여부도 판단하지 않는다. Android 15의 [OTP 가림 계약](https://developer.android.com/about/versions/15/behavior-changes-all#otp-redaction)과 [AOSP 전달 코드](https://android.googlesource.com/platform/frameworks/base/+/refs/heads/main/services/core/java/com/android/server/notification/NotificationManagerService.java)는 동작 가능성을 설명하며 이 기기의 특정 문자 가림을 입증하지 않는다.
- 진단은 기존 `SR_U2` logcat 태그의 `event=sms_recognition` JSON과 기기 설정의 이유별 누적 건수(`smsRecognitionCount.<reason>`)다. 제목·본문·발신번호·신고번호·해시·패키지명은 넣지 않는다. 이유는 `accepted_number`(큐 저장/중복 receipt 확인), `accepted_normalized_sender`(서식 제거로 발신자 일치 후 큐 저장/receipt 확인), `no_report_number`, `redaction_marker`, `sender_other`, `sender_partial_name`, `disabled`, `demo`, `parse_failed`, `storage_failed`, `schedule_failed`다. 두 accepted 코드는 계정 확인·신고 조회 완료를 뜻하지 않는다. 이후 `notification_worker`/Dart `backgroundCheck` 진단으로 예약·계정 거절·재시도·완료를 구분한다.
- 확인된 발신자에 한해 `sender` 판정(`number`/`exact_name`), `present_fields`/`nonempty_fields` 비트, `sender_formatting_removed`, `redaction_marker`, `group_summary`를 기록한다. 비트 0~9는 TITLE, TITLE_BIG, CONVERSATION_TITLE, TEXT, BIG_TEXT, SUB_TEXT, SUMMARY_TEXT, TEXT_LINES, MESSAGES, HISTORIC_MESSAGES 순이다. 해당 본문의 발신자를 확인하지 못해 읽지 않은 칸은 nonempty에 표시하지 않는다. 개인 대화·종류 꺼짐은 이유별 건수만 남긴다. count는 설치 이후 누적값이며 시간당 증가량이 아니다.
- 설정에서 Android 문자 인식을 켠 경우 `smsRecognitionLastAt`(신고번호 추출·큐 저장/receipt 확인 시각)을 한 줄로 보인다. 기록이 없다는 표시와 조회 완료 시각은 구별한다. iOS 설정 계약은 그대로다.
- 큐는 계정 범위에 묶인 `ProcessingInboxStore` SQLite의 미완료 의무이며 날짜 만료가 없다. 2분은 **중복 수신 영수증**의 수명, 10분은 **처리 claim**의 수명이다. 둘 다 대기 항목을 지우지 않는다. 계정/신원/준비 상태 거절·실패·중지 때 Worker는 `Result.retry()`로 끝나고 엔진 종료 뒤 claim만 반환한다. 성공한 항목만 ACK한다. 예약은 기존 30초 지수 대기와 15분 복구 작업을 유지한다. 계정 확인의 7일 유예는 실행 허용 조건이며 큐 보관 기간이 아니다.


# 파일 쓰기 A단계 코드 대조 정정 (2026-11-07)

사용자 백업·엑셀·JSON·파일 저장은 [파일 쓰기 단일 모듈](file-storage.md)을 따른다. API 30+는 Documents 일반 파일 경로, API 29는 MediaStore, API 24~28은 제한된 저장 권한을 허용한 뒤 Documents에 쓴다. 실패 시 다운로드로 자동 전환하지 않고 사용자에게 다운로드/시스템 위치 선택/취소를 묻는다. 아래 과거 MediaStore와 저장 위치 설명보다 이 정정을 우선한다.

# Android 런타임·권한·FGS·빌드

> 이관 원본: 루트 `CLAUDE.md` (sha256 `32e8f475…9481`, 마지막 변경 커밋 `161b68dc`), 2026-09-24 분할.
> 본문은 원문을 **그대로** 옮겼다. 코드와 달라진 부분은 아래 "코드 대조 정정"에만 적고 원문은 고치지 않았다.
> 원본 전체 사본: [legacy-claude-reference.md](legacy-claude-reference.md) · 제목별 대응표: [README.md](README.md)

## 코드 대조 정정: DB 백업 저장 폴더 (2026-11-06)

- Android 10 이상 수동 DB 백업은 `Documents/mysafetyreport/`에 저장한다. staging은 `Documents/mysafetyreport-staging/`를 사용한다. Flutter에서 `AppStoragePaths.exportsDisplayLabel`을 전달하고 Kotlin은 Documents를 허용하는 `MediaStore.Files`의 `VOLUME_EXTERNAL_PRIMARY`에 새 항목을 만든다. 기본 저장소를 명시하여 `exportsRoot`의 저장소와 맞춘다([MediaStore 볼륨](https://developer.android.com/reference/android/provider/MediaStore#VOLUME_EXTERNAL_PRIMARY)). `Downloads` 컬렉션은 Documents 경로를 허용하지 않는다([Android MediaProvider 구현](https://android.googlesource.com/platform/packages/providers/MediaProvider/+/1de5478543444d53e5c6b5f682190f87fcfe2e64/src/com/android/providers/media/MediaProvider.java)).
- 임시 사본 준비·개인 DB 백업·공유 기록 사본·공용 폴더 저장 실패는 `SR_DB_EXPORT`의 단계와 고정 원인 코드로 기록한다. 예외 문장·SQL·경로·플랫폼 응답 원문은 기록하지 않으며, 원래 예외와 사용자 오류 안내는 유지한다. Android 저장 실패도 같은 태그에 고정 분류만 남긴다.
- Documents 항목 삽입이 null을 반환하거나 예외로 거절되면 `MediaStore.Downloads`의 `Download/mysafetyreport/`(staging은 `Download/mysafetyreport-staging/`)로 한 번 다시 시도한다. 복사·길이 확인·완료 처리 실패는 재시도하지 않고 이번 항목만 정리한다. 성공 안내와 알림에는 실제 provider가 돌려준 위치를 사용한다.
- 저장 중에는 pending으로 두고 복사·길이 확인 뒤 완료한다. 실패하면 이번에 만든 항목만 삭제한다. 실제 provider가 정한 이름·위치를 완료 안내에 사용한다. 기존 `downloads` 채널 필드는 MediaStore URI 여부로 유지하며 과거 Download 완료 알림도 계속 지원한다. Documents URI를 문서 URI로 바꾸지 못하면 다운로드 화면 대신 파일 선택기를 연다.
- Android 7~9는 기존 `ACTION_CREATE_DOCUMENT` 위치 선택·취소·복사 처리를 유지한다. 새 저장소 권한은 추가하지 않는다.
- 파일 관리 목록은 기존 exportsRoot의 모든 파일에 더해 Documents와 Download의 루트 `.db` 및 해당 짝 파일을 읽는다. 같은 경로는 한 번만 읽고, 이름이 같아도 다른 경로의 백업은 각각 표시한다. 추가 폴더의 `raw_details`·다른 하위 폴더는 읽지 않으며, 읽기용 폴더를 만들거나 기존 백업을 옮기거나 지우지 않는다. staging은 staging 폴더만 읽는다. 다른 내보내기의 기존 Documents→Download 대체 저장 동작은 유지한다.

## 코드 대조 정정: 동기화 FGS 정상 종료와 화면 상태 (2026-11-06, D134)

- 마지막 `releaseFgs`는 Dart의 `_fgsOwner`를 먼저 비운 뒤, 저장한 owner로 `stopSyncFgs`를 호출한다. 네이티브의 정상 `onDestroy`가 즉시 또는 다음 실행 중에 도착해도 실패로 처리하지 않는다. 참조가 없는 추가 release는 아무 작업도 하지 않는다.
- 현재 owner의 timeout·외부 destroy만 `_stopRequested`와 중단 안내를 남기며, owner를 비워 timeout 뒤 destroy의 중복 안내를 막는다. 늦은 시작 응답도 이 owner가 이미 끝났으면 FGS 활성 상태를 다시 켜지 않는다. 실행 중에는 취소를 유지하고, 다음 수동 동기화는 `_startOwned`, 다음 자동 처리는 `beginOperation`에서 이전 취소를 해제한다.
- 동기화 화면은 `runStateChanges`를 구독해 전체 동기화(`SyncEngine.isRunning`) 또는 개별 자동 처리(`StandaloneAutoSyncService.isRunning`)의 실행 상태를 표시한다. 별점 작업이 FGS를 함께 보유해도 수집이 끝나면 표시를 해제한다. 완료 뒤 도착한 로그·진행 이벤트 자체가 실행 표시를 켜지 않는다. 화면 종료 시 구독을 해제한다. 설정 화면을 위에 열어 둔 동안에도 상태 변경을 받는다.

## 코드 대조 정정: 파일 내보내기 SAF (2026-10-25)

`MainActivity`가 `FileExportChannel`을 소유하며 `com.fentanest.mysafetyreport/file_export`를 등록한다.
Dart `export`의 `paths: List<String>`은 단일 파일이면 `ACTION_CREATE_DOCUMENT`, 여러 파일이면 `ACTION_OPEN_DOCUMENT_TREE`를 연다.
폴더의 기존 이름을 조회하고 충돌 시 `(N)` 이름으로 `DocumentsContract.createDocument`를 호출한다. DB 백업이 이름을 바꾸면 짝 파일의 접미사도 같은 새 이름에 붙인다. 덮어쓰기나 원본 이동은 하지 않는다.
복사는 별도 Thread에서 64 KiB 버퍼 스트림으로 수행한다. `progress` 콜백 `{done,total}`은 최대 약 10회/초와 마지막 파일에서 보내며, 최종 `{exported,failed,cancelled,errors}`를 반환한다.
고르기 창 취소는 null이다. `cancel`은 원자 플래그를 세우고 다음 버퍼/파일 경계에서 멈춘다. 실패·취소 중인 출력 문서는 삭제를 시도하고 이미 완성된 파일은 남긴다. 공급자가 삭제를 거절하면 불완전 파일이 남을 수 있다.
Activity 종료 시 진행 작업을 취소한다. 프로세스 종료 후 작업 재개는 제공하지 않는다. Manifest·Gradle·의존성 변경은 없다.

원본 JSON 경로는 `AppStoragePaths.rawDetailsDirectory()`의 application support 아래다.
잠금 버전 `path_provider_android 2.3.1`은 JNI의 application context `filesDir`를 사용하여 Activity를 필요로 하지 않는다.
`NotificationWork`는 자동 플러그인 등록을 사용하는 `FlutterEngine(applicationContext)`를 만들고, 생성된 registrant는 JNI/JNI Flutter 플러그인을 등록한다.
Workmanager 엔진도 기본 자동 등록을 사용하고 Dart 진입점에서 `DartPluginRegistrant.ensureInitialized()`를 호출한다.
등록/경로 획득 실패는 파일 쓰기 catch에서 로그만 남기며 먼저 저장된 DB를 되돌리지 않는다. 실제 headless 쓰기는 기기 검수 대상이다.

## 코드 대조 정정 (2026-09-24, base `c64be69a`)

대용량 SQL/페이지·revision 캐시, protocol 3, 키보드 사유 입력 및 공유 DB 저장의 현재 구조는 [bounded-reads.md](bounded-reads.md)를 우선한다. Client의 추가 서버 계약은 [client-read-handoff.md](client-read-handoff.md), 실행 증거/한계는 [검증 기록](../reviews/2026-10-03-runtime-validation.md)을 따른다.

- 이 파일로 옮긴 절에서 코드와 충돌하는 기술은 이번 대조에서 발견되지 않았다. 다만 부팅 흐름(`overview.md`)의 `enableEdgeToEdge()` 표기는 구버전이다(`MainActivity.kt:46` 은 `WindowCompat.setDecorFitsSystemWindows`).
- 알림 채널/FGS/SharedPreferences 키 표는 이번 단계에서 Kotlin 코드와 줄 단위로 재대조하지 않았다 → **미검증**. UI 리뉴얼로 이 영역을 수정할 때 먼저 대조한다.

### 코드 대조 정정: 알림 기반 백그라운드 처리

아래 원문 2·3절의 «Client 즉시 POST / Standalone 앱 복귀 시 drain» 설명보다 이 절을 우선한다. 기존 Dart `backgroundTaskDispatcher`는 로그인 점검·커뮤니티 업로드 작업만 받았으며 알림 큐를 시작하지 않았다. 새 알림 Worker는 별도의 진입점과 엔진을 사용한다.

| 점검 항목 | 코드상 판정과 적용 경계 |
|---|---|
| 인증·동의 캐시 10분 만료 | 기존 `ClientGateGuard.isOpen`은 600초 뒤 false. 기존 NotificationService는 저장 전 return, WsService는 만료 후 메시지 수신·재접속 때 종료했다. 권한과 독립된 차단 조건이다. 현재 알림을 먼저 저장하고 `refreshGateHeadless(clientMode: true)`가 폰의 세션·동의를 재검증한다. 캐시 유효 기간을 늘리거나 인증을 생략하지 않는다. |
| 화면 꺼짐·Doze·앱 대기 버킷 | 기존 HTTP executor는 OS 작업 수명·wake lock·재시도가 없어 지연/실패 가능. 기기 로그 없이 실제 발생 원인은 확정할 수 없다. 현재 WorkManager 네트워크 제약 + Android 12 이상 expedited 요청, 할당량 소진 시 일반 작업으로 전환한다. 즉시 실행 시간은 보장하지 않는다. |
| FGS 시작 제한·Android 14 유형 | 기존 Client enqueue는 FGS를 시작하지 않아 FGS 시작 예외가 그 POST의 직접 원인은 아니다. WsService `specialUse`, SyncForegroundService `dataSync`와 해당 권한은 Manifest에 있다. 새 Worker는 별도 FGS를 시작하지 않는다(12 미만은 일반 작업). Standalone worker는 `backgroundWorker: true`로 Activity의 `startSyncFgs` 호출을 생략한다. |
| WS 단절/재연결 | 원래 POST와 WS는 독립이므로 WS 단절만으로 POST가 막히지는 않는다. 양쪽이 같은 만료 캐시에 막힐 수 있었다. 기존 WS가 살아 있으면 만료 시 Worker 갱신을 기다렸다 재연결한다(2026-10-17부터 연결 중 만료 3분 전에 미리 갱신 — 아래 '코드 대조 정정: Client 인증 확인 만료와 WebSocket 알림'). Worker가 Activity나 WS를 새로 띄워야 접수할 수 있는 구조는 아니다. 결과 WS를 못 받아도 요청 접수/재시도 알림과 서버 현황으로 확인한다. |
| 프로세스 종료·리스너만 재기동 | `NotificationService → ProcessingInboxStore → NotificationWork → 별도 FlutterEngine → main.notificationBackgroundMain`으로 연결한다. MainActivity 없는 엔진에 inbox·scope·캐시 저장·결과 알림 채널을 제공한다. WorkManager가 재시도 수명을 소유한다. `onStopped`/8분 watchdog에서 엔진을 종료한 후 claim을 반환하고 미완료 이벤트는 ACK하지 않는다. |
| Standalone 큐 | 기존에는 알림 수신 시 저장/탭 안내만 했다. 현재 Worker가 기존 계정/소유권·동의·초기화 게이트와 `personal_sync` lease를 거쳐 drain한다. 개별 fetch/증분 fallback을 재사용하며 성공 뒤에만 ACK한다. 6분 작업 경계와 OS 중단 시 남은 큐를 다음 작업이 처리한다. |
| 패키지·문구·그룹/업데이트 | 허용 패키지는 기존 `kr.go.safepeople`, `com.kakao.talk`만. title/text 외 bigText/textLines도 읽고 SPP 번호를 추출한다. 문구 자체에는 의존하지 않는다. 그룹과 자식이 가리키는 아직 claim하지 않은 동일 신고는 합친다. 실제 공식 앱의 패키지/번호 형식 변경 여부는 알림 원본·기기 관찰 없이는 미확인이다. 번호 없는 알림은 전체 수집으로 확대하지 않는다. |
| 중복·디바운스 | 기존 알림 수신 경로에 영구 디바운스 조건은 없었으며, `auto_enqueue_count`는 결과 표시용이었다. 현재 발신 패키지·신고번호·처리 종류·범위 fingerprint를 SQLite에서 2분만 중복 억제한다. 그룹 전체 본문·요약 건수·알림 게시 시각은 식별자로 쓰지 않는다. 2분이 지나 다시 도착한 알림은 처리 중이라도 새 이벤트로 보존한다. receipt 청소가 처리 큐를 삭제하지 않는다. |
| 재시도·실패 표시 | 한 번의 네트워크 오류를 버리지 않는다. 단발 작업은 30초 시작 지수 백오프, 별도 15분 주기 작업은 KEEP 종료 경합·작업 예약 전 프로세스 종료를 보완한다. OS 지연으로 실제 간격은 더 길 수 있다. 고정 알림으로 대기/재시도를 알리며 성공은 서버 **접수** 또는 로컬 큐 완료로 구분한다. |

Client 새 요청은 `/api/v1/crawl/notification`에 `report_number`, 고유 `request_id`를 보낸다. 같은 ID의 `accepted` 응답을 확인한 뒤에만 ACK한다. 404에서만 기존 `/crawl/enqueue`로 전환하고, 거절·응답 유실은 전환 근거로 삼지 않는다. 구경로 POST 전 미확정 표시를 저장하며 응답 유실·종료 시 pending과 함께 보존하고 자동 재전송하지 않는다. HTTP 200 확인 뒤에만 성공 표시와 ACK를 진행한다. **코드 대조 정정:** 이전 문서의 “404에서도 우회하지 않는다”는 현재 404 호환 경로와 달라 정정했다.

#### 처리 큐 격리와 복구 규칙

- Client 자동 재시도의 대상은 현재 scope의 미완료 `inbox.enqueue.native.notification.*`뿐이다. Worker의 시작/종료 판정과 native batch claim에 같은 조건을 적용한다. 구형 `native.<timestamp>…`·`native.legacy_*`는 SQLite와 기존 prefs에 보존하지만 재시도/200개 batch를 점유하지 않는다. Standalone의 정상 `inbox.queue.native.<timestamp>…` 작업은 계속 처리한다.
- 비멱등 구경로의 `crawl_legacy_enqueue_uncertain.<알림 키>`도 native 조회 **200건 제한 전**, `hasPending`, 같은 신고의 미처리 알림 합치기에서 제외한다. 각 판정 때 영속 prefs로 SQLite TEMP 제외 목록을 재구성하므로 프로세스 재시작에도 적용되고 원본 행·scope·미완료 상태·미확정 표시는 보존한다. HTTP 200 성공 영수증이 함께 남은 경우는 ACK 복구 대상으로 포함한다(SharedPreferences의 기존 직렬화/JSON 목록 모두 지원). 미확정 항목만 남으면 WorkManager는 성공 종료하며, 알림은 접수 확인 필요·자동 재전송 안 함·크롤링 현황 확인 후 필요 시 직접 요청을 안내한다. 안전하게 재시도할 다른 작업이 남은 경우에만 그 작업의 재시도를 안내한다. 별도 15분 복구 작업은 유지되지만 미확정 항목만으로 Flutter 엔진을 시작하지 않는다.
- `접수 확인 필요` 안내는 실행할 작업이 있던 Worker가 현재 scope의 미확정 **이벤트 키 집합**이 마지막 게시와 다를 때만 게시한다. 게시 성공 뒤 `NotificationWork` prefs의 scope별 receipt에 집합을 저장하므로 사용자가 알림을 지워도 같은 집합은 재게시하지 않는다. 건수가 같은 새 이벤트도 집합 변경으로 구분하며, 미확정 집합이 비면 해당 scope의 receipt를 지운다. 작업 없는 정기 실행은 새 집합도 게시·알림 완료 처리하지 않는다. 다른 계정·서버로 전환해도 원래 scope의 receipt는 유지하며, admission을 얻지 못했거나 처리 중 scope가 바뀐 Worker는 게시하지 않는다. 이 receipt는 안내 중복 방지용이며 서버 접수 성공·큐 ACK 또는 원본 삭제를 뜻하지 않는다.
- scope가 다른 행은 원래 `scope`, `event_key`, `value`, 미완료 상태를 그대로 보존한다. Dart에는 현재 scope claim만 내보내고 다른 scope의 prefs mirror만 정리한다. 이는 원본 삭제나 성공 ACK가 아니다. 소유권 미확인 단일 prefs 원본도 유지한다.
- 소유자가 확인된 이전 scope의 알림은 원래 계정·모드·서버 주소·API 키뿐 아니라 **설정 세대(`native_config_generation`)까지 동일한 scope**일 때만 기존 claim 경로에서 다시 처리할 수 있다. 앱에서 설정을 재저장하면 세대가 증가하므로 단순 재로그인/주소 복원으로 복구된다고 보장하지 않는다. 세대 값을 인위적으로 되돌려 격리를 해제해서는 안 된다. 현재 계정으로 scope를 덮어쓰는 자동 이관은 하지 않는다. `standaloneUsername`도 Standalone scope에 포함된다.
- 인증/설정 전 생성된 scope, `legacy-unverified`, 접수 여부 미확정 구형 Client 요청은 현재 계정 소유라고 추정하지 않는다. 현 버전에는 이를 재귀속하거나 삭제하는 UI/API가 없고, 자동 보존에는 만료 기간을 두지 않는다. 복구 담당자가 원래 계정/서버와 신고 소유권을 별도로 확인하고 해당 서버의 접수·처리 기록 또는 그 계정의 수동 동기화 결과로 미완료 의무가 없음을 검증하기 전에는 폐기할 수 없다. 검증 후에도 원본/접수 근거를 보관하고 사용자가 명시 승인한 별도 복구 절차에서만 정리한다. 재설치·앱 데이터 초기화는 복구 경로가 아니다.
- 그룹 요약 `[A] → [A, B]`와 자식 알림의 다른 본문은 동일 패키지의 A 식별자를 바꾸지 않는다. 공식 알림에 신고별 답변 revision ID가 없으므로 2분 안의 같은 패키지·같은 신고 알림은 하나로 합친다. 서로 다른 답변이 이 짧은 구간에 연달아 오면 별도 이벤트로 구분하지 못하는 한계가 있다. 2분 뒤 새 알림은 다시 처리하며 영구 중복 억제는 하지 않는다.

설정·계정 stamp는 엔진 시작 때 고정하고 채널 호출과 POST 전후 및 Standalone 쓰기 소유권 검사에서 재확인한다. 성공한 인증 캐시의 게시도 네이티브 stamp 확인과 같은 main-thread 구간에서 한다. 다른 계정/서버의 큐는 자동 이관하지 않는다. 결과 알림의 `nav_tab`, `nav_subtab`, `nav_event_type`, `nav_payload_json`을 유지한다.

실기기 확인: 두 모드 각각 앱을 설정한 뒤 화면을 11분 이상 꺼둔 상태에서 실제 답변 알림을 수신한다. Client는 PC 현황/로그에서 접수→대기 큐 크롤링 시작을 확인하고, Standalone은 화면을 열기 전에 처리 결과 알림이 오는지 확인한다. 연결을 잠시 끊었다 복구했을 때 대기가 유지되고 같은 알림 재전송이 중복 크롤을 만들지 않는지도 본다. 별도 시험 에뮬레이터에서는 `adb shell dumpsys deviceidle force-idle` 후 확인하고 `adb shell dumpsys deviceidle unforce`로 복구한다. 개인 운영 앱의 강제 종료·데이터 삭제로 시험하지 않는다.

OS 기준: [Doze와 App Standby](https://developer.android.com/training/monitoring-device-state/doze-standby), [백그라운드 FGS 시작 제한](https://developer.android.com/develop/background-work/services/fgs/restrictions-bg-start). 강제 종료된 앱·제조사 절전·알림 접근 해제·OS quota에서는 즉시 실행을 보장하지 않는다. 사용자 수신 사례의 실제 기기 재현은 별도 검증이 필요하다.

---

## Android 15 / Play Console wider-screen 메모

- `android/app/src/main/kotlin/com/fentanest/mysafetyreport/MainActivity.kt`
  - `WindowCompat.setDecorFitsSystemWindows(window, false)` 를 `super.onCreate()` 전에 호출해 edge-to-edge 인셋만 연다.
  - 그 이후에는 `WindowInsetsControllerCompat` 로 status/navigation icon appearance 만 조정한다.
  - Android 15+ 대응이라고 해서 `setStatusBarColor()`, `setNavigationBarColor()` 같은 직접 호출을 앱 코드에 다시 추가하지 않는다.
- `android/app/proguard-rules.pro`
  - release 에서는 `Window.setStatusBarColor()`, `setNavigationBarColor()`, `setNavigationBarDividerColor()` 호출을 R8 에서 제거한다.
  - Flutter embedding / 라이브러리 정적 참조 때문에 Play Console wider-screen 권장사항 2번이 재발하지 않도록 유지하는 규칙이다.
- `lib/main.dart`
  - 앱 시작 시 `SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge)` 를 적용한다.
  - `AppBarTheme.systemOverlayStyle` 는 아이콘 밝기 위주로만 주고 `statusBarColor` 는 실어 보내지 않는 쪽을 유지한다.
- 2026-05-20 release AAB 재점검 결과:
  - 앱 리소스/테마 쪽 `windowLayoutInDisplayCutoutMode` 문자열은 남지 않았다.
  - `enableEdgeToEdge()` 제거 후 AndroidX `EdgeToEdgeApi23/26/29` 경로의
    `setStatusBarColor`, `setNavigationBarColor` 참조는 release `classes.dex` 에서 빠졌다.
  - release R8 규칙까지 적용한 뒤에는 `setStatusBarColor`, `setNavigationBarColor`,
    `setNavigationBarDividerColor`, `SHORT_EDGES` 가 raw dex 문자열과 `dexdump` 기준 모두 매치되지 않았다.
  - Flutter engine enum 문자열로 `SystemUiMode.immersiveSticky` 는 남을 수 있지만,
    현재 Play Console 이 지목한 deprecated API / cutout 파라미터 목록에는 포함되지 않는다.
- 해석:
  - 앱 코드에서 줄일 수 있는 Android 15 edge-to-edge / wider-screen 대응은 먼저 정리한다.
  - 그 뒤에도 Play Console 권장조치 2번이 남으면, 먼저 실제 업로드 AAB 기준으로
    `dexdump` / raw strings / manifest 를 재점검하고 나서 upstream 이슈를 본다.
  - 특히 `FlutterFragmentActivity` 와 Flutter platform overlay bridge 가 release 산출물에 어떤 심볼을 남기는지
    AAB/APK 빌드 후 `dexdump` 로 확인하는 편이 빠르다.

### 2. 알림 감지 → 동기화 (모드 분기)

```
Kotlin NotificationService.onNotificationPosted(sbn)
  └─ if package = kr.go.safepeople | com.kakao.talk → SPP 신고번호 추출
       └─ sendEnqueue(reportNumber)
            ├─ Client  → POST /api/v1/crawl/enqueue + "📡 개별 크롤링 지시 중" 알림
            │           (서버가 처리 후 WS crawl_changes → WsService.showCrawlChangesNotif)
            └─ Standalone → handleStandaloneDetection
                              ├─ appendPendingReport (CSV 형식 큐)
                              └─ "📬 신규 신고 감지" heads-up 알림 (탭 시 nav_tab=6)
```

감지 알림 탭 → MainActivity.onNewIntent → handleNavIntent → 요청을 `pendingNav` 에 보관 → MethodChannel `navigateToTab` →  
Flutter `NativeCallRouter`(앱 루트, `main()` 에서 시작) → 메인 화면(`MainNavigationScreen.handleNativeNavigation`)이 붙어 있으면 전달, 없으면 최신 요청 하나를 보관했다가 붙을 때 한 번 전달 → 동기화 탭 이동 + (Standalone) `checkAutoSyncOnResume()` → `_drainAndRefresh()`.
- 2026-10-04(SQ-B05): Dart 가 루트 처리기를 건 뒤 `dartReady` 를 보내면 Kotlin 이 보관한 요청을 보낸다. 예전 500ms 지연 전송은 예비로 남았고, Dart 처리기가 없으면(`notImplemented`) 요청을 지우지 않는다. Dart 가 받았을 때(success/error)만 지운다.
- `syncFgsStopped` 는 화면과 무관하게 `NativeCallRouter` → `SyncEngine.onNativeFgsStopped` 로 간다(초기 재구성 중에도 전달).
- 2026-10-18 알림 탭·읽음 동기화:
  - **탭 전달:** `handleNavIntent` 는 탭 요청을 바로 보낸다(예비 500ms 전송은 유지). `onCreate` 가 `savedInstanceState != null` 이거나 `FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY` 이면 nav·DB 내보내기 extras 를 실행하지 않고 지운다. 최근 앱 복원·재생성에서 예전 알림 탭이 다시 실행되지 않게 하려는 것이다.
  - **복귀 처리:** Dart 는 payload 가 있는 탭 요청을 받으면 5초 동안 같은 복귀의 변경 결과 시트와 하단 알림(SnackBar)을 띄우지 않고, 이미 떠 있으면 닫는다. 대기 변경은 기록만 한다. 복귀 처리(`_runResumeNotices`)는 300ms 기다린 뒤 시트 → 하단 알림 순서로 돈다. 예전에는 누른 신고 대신 마지막 변경 건의 하단 알림이나 결과 시트가 상세를 가렸다.
  - **알림 태그:** 변경 알림은 `NativeNotifications.changeTag` 로 신고(`sr-report:<신고번호 대문자>`)·중복군(`sr-dup:<group_id>`) 태그와 고정 ID(`CHANGE_NOTIF_ID`)로 띄운다. WsService·MainActivity `showNotification`·NotificationWork 공통이다. 같은 신고의 새 변경 알림은 앞 알림을 대신한다. PendingIntent requestCode 는 따로 고유하게 둔다.
  - **읽음 → 시스템 알림 삭제:** `NotificationHistoryProvider` 의 읽음 처리(`markRead`·`markReportRead`·`markPayloadRead`·`markDuplicateGroupRead`·`markAllRead`·`clearAll`)는 MethodChannel `cancelChangeNotifications`(`report_numbers`·`group_ids`·`all`)로 해당 태그의 시스템 알림을 지운다. 기록을 모두 읽으면 `all` 이 되어 `ws-push`·`app`·`notification-result-*` 결과 알림도 지운다. 포그라운드 서비스 알림은 태그가 없어 지우지 않는다. 신고 상세 시트와 중복군 상세 시트를 열면 읽음 처리된다.
  - **하단 알림(SnackBar):** 한 번에 하나만 띄우고(`clearSnackBars`), `persist: false` 로 4초 뒤 스스로 닫힌다(Flutter 기본값은 버튼이 있으면 남김). 가리키는 변경을 다른 경로로 읽으면 기록 변경을 듣고 닫힌다. 같은 복귀에서 변경 결과 시트를 띄웠으면 `crawl_changes` 하단 알림은 생략한다.
단, `standaloneDemoMode=true` 이면 resume 시 refreshAll 만 수행하고 실제 drain/sync 는 생략.

### 3. Standalone drainIfPending (`StandaloneAutoSyncService`)

큐 영속성 보장을 위해 **성공한 항목만 ACK** 한다. 실패한 항목은 저장소에서 빼지 않는다.

```text
attempted = {}                         ── 이번 drain에서 처리한 번호(메모리만)
consecutiveItemFailures = 0
while (중지·실행 시간 끝·소유권 상실이 아님):
  native 큐를 현재 scope로 동기화(prefer: 사용자 선택)
  claim(prefer: 사용자 선택, exclude: attempted)
  처리할 번호가 없으면 종료             ── 남은 실패 항목을 완료로 세지 않음
  attempted에 번호 추가
  DB 조회 + 상세 API + capture/저장
  DB에 없으면 해당 접수 연도 목록 증분   ── 연도 묶음마다 1회, 완료한 목록만 인정
  증분 후에도 없거나 상세 한 건 실패:
    ACK하지 않고 다음 번호로            ── 3건 연속이면 이번 drain 종료
  연결·로그인·429 대기 소진·저장소 불가, 목록 실패·미완료·바쁨:
    ACK하지 않고 이번 drain 종료
  성공:
    consecutiveItemFailures = 0
    claim에 담긴 event key만 ACK         ── 처리 도중 온 같은 번호의 새 event는 보존

→ FGS acquireFgs("개별 동기화 중...") wrapped (ref counting)
→ 종료 시 emitChanges(_singleFetchChanges) + emitDone
```

한 번호는 이번 drain에서 다시 꺼내지 않는다(처음에 DB에 없어 목록 증분 뒤 다시 조회하는 절차는 한 번의 항목 처리에 포함한다). 실패한 번호와 처리 도중 도착한 같은 번호의 새 event는 다음 drain에서 다시 확인한다. `exclude`는 Dart의 메모리 필터이며 native claim·ACK 계약, 큐 저장 형식, DB 스키마는 바꾸지 않는다.

항목별 실패가 **3건 연속**이면 전체 장애일 수 있어 멈춘다. 한두 건만의 오류는 넘기면서 장애 때 큐 전체에 요청을 보내지 않도록 정한 보수적인 상한이다. 성공한 신고가 있으면 연속 횟수를 0으로 돌린다. 상한에 걸렸을 때는 넘겨받은 사용자 선택이 남았어도 자동으로 새 drain을 시작하지 않는다. 아직 차례가 오지 않은 선택은 `notReached`로 안내하고 큐에 둔다. 공식 요청 간격·429 대기·재시도는 기존 관문을 그대로 거친다.

**앱 죽임 → 다음 launch 자동 재시도 보장**: 처리 도중 앱이 죽으면 항목이 큐에 남아 있어 다음 init drain 이 처리.  
**과거 버그**: drain 진입 즉시 큐를 비웠던 옛 코드는 처리 도중 죽으면 항목 영구 손실 → 현재 per-item 제거로 해결.

**코드 대조 정정(2026-11-11, N3-QUEUESKIP):** 예전 문서의 성공/포기 무관 제거 설명을 현재 코드에 맞췄다. 성공한 항목만 ACK한다. `notFound`(완료한 목록에도 없음)와 `other`(상세 비정상 응답·해석 실패·`DetailFailed`)는 남겨 두고 다음 항목을 확인하며, 연결·로그인·저장 불가·429 대기 소진은 멈춘다. `OfficialRateLimitedException`은 `AuthTemporarilyUnavailableException`을 상속해 `connection`으로 안내되며, 항목별 실패로 넘기지 않는다.
- **오류 분류(후속 보완):** 포털 상세의 `OfficialApiException.requiresImmediateLogin`(401·419)은 `login`으로 즉시 멈춘다. 403은 항목 실패로 남겨 다음 신고를 확인하고 기존 연속 항목 실패 상한 3건에 센다. 그 연속 실패가 모두 403이면 해당 결과들을 로그인 문제로 안내하고 멈춘다. 403 결과는 상한을 판단한 뒤 확정하므로 선택 결과 안내도 세 번째 거부에서 로그인 안내를 받는다. 성공 또는 다른 종류 실패는 연속 403 목록을 지운다. `requiresLogin`의 DB 상세 재조회 분류 계약은 그대로다. 일반 동기화의 상세 순회도 401·419는 기존 `TokenExpiredException` 중단 경로로 멈추며, 403은 신고별 오류로 세고 연속 3건일 때 같은 로그인 중단 경로로 멈춘다. 성공이나 다른 종류의 항목 실패는 일반 동기화의 연속 403 횟수를 초기화한다. 중단 전 저장된 신고와 진행 이벤트는 기존 토큰 만료 처리 그대로이고, 세 번째 403도 rebuild 항목 실패 기록을 남긴 뒤 멈춘다. 대기 목록은 혼합 항목 실패도 3건에서 멈추지만, 일반 동기화의 5xx 등은 기존처럼 항목 오류로 세고 계속하는 차이는 유지한다. 연결 문제는 `AuthTemporarilyUnavailableException`(공식 재시도 소진·429 포함), `SocketException`, `TimeoutException`, `http.ClientException`, `TlsException`, `NetworkRequestException` 타입으로 판단한다. 임의 해석 오류에 연결 관련 단어가 들어 있어도 연결 문제로 단정하지 않는다.
- **꺼내는 순서:** `StandalonePendingQueueStore.claim(prefs, prefer:)` 은 가장 오래된 항목을 꺼내되, 사용자가 꾹 눌러 고른 신고번호가 대기 목록에 있으면 그것을 먼저 꺼낸다. 예전에는 늘 가장 오래된 항목부터 꺼냈다. 그래서 앞선 항목이 매번 실패하면(폴드: 재시도 기록 쓰기 거절) 뒤에 넣은 사용자 요청과 새 알림이 한 번도 차례를 받지 못했다. 선호 없는 drain(알림·앱 복귀)은 오래된 순서로 꺼내며, 이번 drain에서 시도한 번호는 제외한다.
- **native 창(검수 fold209-7060def4):** Android 에서 Dart 는 native 가 claim·mirror 해 준 event 만 읽는다. `ProcessingInboxStore.read` 는 현재 scope 의 가장 오래된 eligible event 200개를 잡는데, 고른 신고가 그 창 밖이면 Dart 의 선호가 소용없었다. 이제 `PrefsInbox.synchronize(prefer:)` → `processingInboxRead` 의 `prefer` 인자(MainActivity·NotificationWork 둘 다)로 native 가 고른 신고의 eligible event 도 함께 잡는다(번호는 최대 50개, 그 event 는 따로 최대 200개). eligible 조건은 같다: 끝나지 않았고, 현재 scope 이며, 다른 owner 의 살아 있는 claim 이 아니다. 그래서 다른 owner 가 잡은 event 를 가져오지 않는다. ACK 는 예전처럼 claim 한 owner 만 할 수 있다.
- **바쁜 drain 의 인계(검수 fold209-7060def4):** 꾹 눌러 고른 번호는 엔진별 `_requested` 에 넣는다. 같은 엔진에서 drain 이 이미 돌고 있으면 새 호출은 바로 false 로 끝나지만 선택은 남는다. 도는 drain 은 다음 항목을 꺼낼 때 그 번호를 먼저 꺼낸다. 그 전에 끝나면, 끝난 직후 한 번 더 drain 해서 그 번호부터 확인한다. 그래도 차례가 오지 않은 번호(첫 drain 이 시작하지 못함·DB 최적화 보류·다른 엔진이 작업 소유권을 쥠·미리 할 일 실패 등)는 `SingleSyncOutcome.notReached` 로 끝내고 대기 목록에 그대로 둔다.
  - **중지는 실패가 아니다(검수 fold209-r1-6a7ae1d6):** drain 이 중지(사용자·알림의 중지, DB 닫기, 작업 소유권 취소 — `SyncEngine.stopRequested`)나 백그라운드 실행 시간 끝으로 멈췄으면 끝난 뒤 한 번 더 하는 drain 을 하지 않는다. 새 drain 의 `beginOperation` 이 중지 표시를 지워 사용자가 멈춘 확인·저장·ACK 를 다시 하게 되기 때문이다. 넘겨받은 번호는 `SingleSyncOutcome.stopped` 로 끝내고 대기 목록에 둔다. 중지 요청 뒤에 나는 실패(취소된 조회·닫힌 연결)도 그 신고의 실패로 기록하지 않는다. 안내는 '동기화를 멈춰서 고른 신고는 확인하지 않았어요. 대기 목록에 남아 있어요.'다.
- **결과 안내:** `_tryFetchSingle` 은 신고번호별 결과(`SingleSyncOutcome`: 확인함·바뀜 여부, 또는 실패 분류 storage/login/connection/notFound/other)를 남긴다. `SelectionActionBar._sync` 는 `waitForOutcomes` 로 고른 신고의 결과가 모두 나오거나 drain 이 끝나면 `SingleSyncSummary` 문구를 안내 줄로 보인다. 대기 목록의 나머지 항목까지 기다리지 않는다.
  - 같은 엔진의 drain 이 넘겨받은 경우에만 '그 확인이 끝나면 먼저 확인하고 결과를 알려 드릴게요'라고 안내하고, `idle` 이 끝나면 실제 결과를 한 번 더 보인다.
  - 넘겨받지 못하면 이어서 확인한다고 약속하지 않고 '대기 목록에 남아 있어요. 잠시 뒤 다시 눌러 주세요'라고 안내한다.
- **원인 기록:** `recordCaptureIntent` 오류에는 `captureRetryCause` 의 허용 목록만 남긴다(예외 종류, `PlatformException.code`, OS errno). 메시지·details·해석 실패 원문은 다른 기록의 내용을 옮길 수 있어 복사하지 않는다.

### 4. 변경사항 emit (SyncEngine)

```
SyncEngine.emitChanges(List<Map>)
  ├─ 대기 변경 수신함 `inbox.pending.*` 에 새 키로 추가 (main.dart 가 카드 시트로 표시)
  ├─ 20건 이하: 각 신고에 대해 MethodChannel showNotification (heads-up):
  │    ├─ ChangeType.newReport         → "🆕 신규 신고"
  │    ├─ ChangeType.statusChanged     → "🔄 처리 변경"
  │    └─ ChangeType.individualConfirm → "✅ 개별 동기화"
  ├─ 21건 이상: "n건의 변경사항이 있습니다" 알림 한 건 (개별 payload 없음)
  └─ changesEmittedController.add(null) → ReportProvider nonce++ → main.dart 트리거
```

`ChangeType` (sync_engine.dart) 가 모든 식별자의 single source of truth.  
`reportToChangeMap(report, changeType)` 가 표준 Map 형식 생성.
Client `WsService.showCrawlChangesNotif` 도 같은 20건 경계로 알림을 묶는다. 상세 변경은 대기 변경 수신함에 보존하고,
Android 알림 기록 수신함에는 기존 표시 한도인 최대 200건만 넣는다.

### 5. 커뮤니티 계정 로그인 복귀 딥링크 (2026-09-25)

```
Supabase Auth → com.fentanest.mysafetyreport://auth/callback?code=…   (MainActivity intent-filter VIEW/DEFAULT/BROWSABLE, path 정확히 일치)
  └─ MainActivity.captureCommunityAuthLink (onCreate·onNewIntent 에서 super 전에)
       ├ scheme/host/path/userInfo/port 정확히 일치할 때만, 프로세스 복원·최근 앱 재실행 intent 는 무시
       ├ companion 보관함(한 칸)에 넣고 intent.data = null
       └ Dart 준비됨이면 MethodChannel community_auth "onCommunityAuthLink"(신호만)
Dart CommunityAuthLinkChannel (main() 에서 등록) → "takePendingLink"(꺼내며 비움) → CommunityAuthService.handleCallbackLink
```

- 같은 activity 에 `flutter_deeplinking_enabled=false`: Flutter 기본 딥링크(기본값 true)가 intent data 를 Navigator 라우트로 보내지 않게.
- 기존 `handleNavIntent`(알림·바로가기 extras)는 그대로. `<queries>` 의 `appsafetyreport` 는 공식 앱 실행용 outbound 로, 이 수신 필터와 무관.
- 상세·보안 메모: [community-account.md](community-account.md).

## SharedPreferences 키 (Kotlin ↔ Flutter 공유)

저장소: `FlutterSharedPreferences` (Android XML)

| 키 | 타입 | 용도 |
|----|------|------|
| `flutter.appMode` | String | "server" / "standalone" |
| `flutter.baseUrl` / `flutter.apiKey` | String | Client 모드 서버 |
| `flutter.standaloneUsername` | String | Standalone ID |
| `flutter.standalonePhoneNumber` | String | Standalone 휴대폰번호 (또는 demo) |
| `flutter.standaloneDemoMode` | bool | Play review 데모 모드 여부 |
| `flutter.standaloneToken` / `flutter.standaloneTokenExpiresAt` | String / int | 구버전 키. 새 로그인 성공 뒤 제거하며 인증 요청에는 사용하지 않음 |
| `flutter.standaloneTokenUsername` | String | 구버전 토큰 계정 키. 토큰·쿠키·계정·만료는 현재 FlutterSecureStorage의 `official_session_v1`에 함께 저장. 백그라운드도 같은 Dart 서비스를 사용 |
| `flutter.inbox.queue.<ms>_<순번>` | String (신고번호 하나) | Standalone 감지 큐. Kotlin·Dart 모두 새 키에만 쓰고 `StandalonePendingQueueStore` 가 읽을 때 중복 제거, 처리한 값의 키만 지움 (G11-5) |
| `flutter.standalone_pending_reports` | **String (CSV)** | (G11-5 이전 큐) 남은 값만 읽고 지움 (아래 함정 주의) |
| `flutter.standalone_last_detected_at` | long | 디버그용 |
| `flutter.foreground_event` | String | WsService → 포그라운드 복귀 SnackBar |
| `flutter.inbox.pending.<ms>_<순번>` | String (JSON 배열) | 카드 시트 표시 대기. Kotlin·Dart 모두 **새 키에만** 쓰고 `PendingChangesStore.readAndClear` 가 합친 키만 지움 |
| `flutter.inbox.history.<ms>_<순번>` | String (JSON 배열) | Kotlin 이 넣는 새 알림. `NotificationHistoryProvider` 가 기록에 합치고 그 키만 지움. Kotlin 쪽 최대 200키 |
| `flutter.notifications_history` | String (JSON) | 알림 히스토리 (최대 200개). **Dart 만 씀** |
| `flutter.pending_crawl_changes` | String (JSON) | (R6 이전 값) 남아 있으면 한 번 읽고 지움 |
| `flutter.auto_enqueue_count` / `flutter.auto_enqueue_last_at` | int / long | Client 자동 enqueue 푸시 억제 |
| `flutter.standalone_auth_last_at` / `_outcome` / `_message` | long / String / String | 마지막 자동·수동 로그인 결과 (2026-09-24) |
| `flutter.standalone_auth_alert` | String | 백그라운드 로그인 점검 → Kotlin 알림 트리거 (`<epoch ms>|메시지`) |
| `flutter.review_*` | int / String | 스토어 별점 요청 조건(설치 시각·사용한 날·요청 횟수·마지막 요청) |

### FlutterSecureStorage 키 (Dart 만, Kotlin 은 읽지 않음)

`encryptedSharedPreferences: true`(Android Keystore). SharedPreferences 표와 별개 저장소이며 `allowBackup="false"`.

| 키 | 용도 |
|----|------|
| `standalone_password` | 안전신문고 재로그인용 비밀번호 |
| `community_session_v1` | Standalone 커뮤니티 계정 세션(Supabase access/refresh token·만료·표시 이름) — [community-account.md](community-account.md) |
| `community_pending_login_v1` | 브라우저로 보낸 커뮤니티 로그인(PKCE verifier·시작 시각) |
| `community_consumed_callback_v1` | 마지막으로 소비한 복귀 링크의 SHA-256(중복 교환 방지) |

### 같은 키를 두 쪽이 쓰지 않는다 (R6, M-29/M-31)
앱과 WsService 는 같은 프로세스의 같은 SharedPreferences 를 쓴다. 한 키를 둘 다 읽고-고쳐-쓰면 거의 동시에 쓸 때 한쪽이 사라진다.
그래서 서비스 → 앱 전달은 수신함(`lib/services/prefs_inbox.dart`, `WsService.putInbox`)으로: 넣는 쪽은 매번 고유한 새 키, 합치기·지우기는 앱이 하고 합친 키만 이름으로 지운다.
키 접두어는 두 파일에서 같아야 한다.

### ⚠️ Flutter SharedPreferences 큐 형식 함정

**문제**: 초기 Kotlin 코드는 큐를 `LIST_PREFIX (VGhpcyBpcyB0aGUgcHJlZml4IGZvciBhIGxpc3Qu) + JSON 배열` 로 저장했는데, Flutter 의 `LegacySharedPreferencesPlugin` 은 `LIST_PREFIX` 가 붙은 값을 Java `ObjectInputStream` 으로 디코딩 시도 → JSON 데이터에서 `StreamCorruptedException` → `getAll()` 전체 실패 → **모든 prefs 읽기 실패 → 로그인 풀림**.

**해결**:
- Kotlin `appendPendingReport`: 큐를 **CSV 문자열** (LIST_PREFIX 없음) 로 저장 → Flutter 가 일반 String 으로 읽음, deserialize 시도 안 함.
- `MainActivity.cleanupCorruptedPrefs()`: super.onCreate 전에 v1 (LIST_PREFIX+JSON) 데이터를 CSV 로 마이그레이션 (Kotlin 에서는 JSON 파싱 가능).
- Flutter `StandaloneAutoSyncService.readPendingQueue()` / `_writeQueue()`: CSV split/join.

## Foreground Service 정책

### `WsService` (Client 모드)
- 게이트 캐시가 `ok`이고 `/api/v1/server/version`이 v3 이상으로 확인된 뒤에만 WebSocket을 연다. 재연결 때도 다시 확인한다. `MainActivity` 자동 시작과 `NotificationService` 신고번호 전송에도 같은 게이트·버전 검사를 적용한다.
- WebSocket URL 은 `ServerContract.wsEventsUrl(baseUrl, apiKey)` 로 생성
- 지수 백오프 재연결 (3→6→12→24→60초)
- START_STICKY (OS 가 죽여도 자동 재시작)
- `connected`, `ping`, `crawl_started`, `crawl_finished`, `crawl_changes` 이벤트는 `ServerContract` 상수 기준으로 처리
- crawl_started/finished/changes 이벤트 수신 → push 알림
- `crawl_changes` 의 일반 신고 payload는 서버가 `notification_kind=report`, `synced_at`,
  `category` 를 포함해 준다는 계약을 전제로 한다.
  WsService / pending changes / 알림 히스토리 / 상세 시트는 이 값을 그대로 유지해야 한다.

### `SyncForegroundService` (Standalone 모드)
- `SyncEngine.start()` 또는 `drainIfPending()` 실행 동안 가동
- `SyncEngine.acquireFgs / releaseFgs` 가 ref counting (drain → SyncEngine.start 중첩 안전)
- "🔄 동기화 진행 중" 알림 (LOW priority)
- START_NOT_STICKY (작업 끝나면 정지)
- FGS는 프로세스 우선순위를 높이지만 FlutterEngine 생존·작업 완료를 보장하지 않는다. Activity 소유 엔진 파괴 시 작업 중단과 서비스 종료를 요청한다.
- 신고 내역 다시 불러오기(Standalone 1회 초기화, 2026-10-11 백그라운드 진행)의 수집 단계도 같은 FGS 를 쓴다
  (`SyncEngine.start(rebuildRunId:)`, 시작 문구 "신고 내역 다시 불러오기 진행 중..."). `StandaloneRebuildRunner` 가
  MethodChannel `updateSyncFgs`(owner·title·message·current·total)로 **이미 떠 있는** FGS 알림의 제목·문구·진행률만 바꾼다 —
  owner 가 다르거나 서비스가 없으면 아무것도 하지 않고, 서비스를 새로 시작하지 않는다(백그라운드 FGS 시작 제한과 무관).
  끝났을 때(완료·일부 누락·누락 확인 필요·중단)는 기존 `showNotification`(`app_push_v2`, 탭 → 대시보드)으로 한 번 알린다.
  사용자 일시정지는 알리지 않는다.
- `SyncEngine.runningListenable`은 전체 동기화와 개별 자동 동기화의 FGS 참조 수를 함께 반영한다. `SyncExitGuard`가 실행 화면과 앱 루트의 Android 뒤로 가기를 막아 Activity 종료를 방지한다. 작업이 끝나면 뒤로 가기가 다시 동작한다.

### 알림 채널

| 채널 ID | 중요도 | 용도 |
|---------|--------|------|
| `ws_service` | LOW | WsService 지속 알림 |
| `ws_push_v2` | HIGH | crawl_started/finished/changes heads-up |
| `enqueue_progress` | LOW | "📡 개별 크롤링 지시 중" 임시 |
| `standalone_detected_v2` | HIGH | "📬 신규 신고 감지" heads-up (탭 시 sync 트리거) |
| `sync_fgs` | LOW | "🔄 동기화 진행 중" Standalone FGS |
| `app_push_v2` | HIGH | Standalone 변경 알림 (Flutter → MethodChannel showNotification), 하루 1회 로그인 점검의 "🔐 재로그인 필요" 알림(id 7301) |

### 앱 아이콘 / 알림 아이콘 (2026-09-24)
- 앱 아이콘은 서버와 같은 카메라 아이콘. 원본 `assets/branding/app_icon.png`, Android 8+ 는 적응형 아이콘
  (`mipmap-anydpi-v26/ic_launcher.xml`, 전경 `drawable-*/ic_launcher_foreground.png`, 배경 `@color/ic_launcher_background` #0035B9).
  모두 `flutter_launcher_icons.yaml` 로 생성하므로 손으로 고치지 말고 원본을 바꾼 뒤 `dart run flutter_launcher_icons`.
- 코드 대조 정정: 알림 표시줄 `R.drawable.ic_stat_logo`는 사용자 원본 PNG(`drawable/ic_stat_logo.png`, `7aedf8d498a39291510543a96be5d802131389ab`의 파일)다. 같은 이름의 카메라 XML은 제거한다. 런처 아이콘은 카메라를 유지한다.

### `SafetyReportApplication` (2026-09-24)
- 매니페스트 `android:name` 을 Flutter 기본(`${applicationName}`)에서 `.SafetyReportApplication` 으로 바꿨다.
- WorkManager 백그라운드 Flutter 엔진(`workmanager` 플러그인)에는 MainActivity 의 MethodChannel 이 없어 Dart 가 직접 알림을 못 띄운다.
  그래서 Dart `BackgroundLoginCheck` 가 `flutter.standalone_auth_alert`(`<epoch ms>|메시지`) 를 쓰면,
  같은 프로세스의 `OnSharedPreferenceChangeListener`(Application.onCreate 에서 등록, 필드로 강한 참조 유지)가 알림을 띄운다.
- 에뮬레이터 확인(2026-09-24): 키 쓰기 → 알림 표시, 일회성 작업 강제 실행 → 백그라운드 엔진에서 Dart 작업 실행·`SUCCESS`(데모라 로그인은 건너뜀).
  주기 작업은 WorkManager 가 예정 시각 전 강제 실행을 막으므로 `cmd jobscheduler run` 으로는 확인되지 않는다.

## 자동 enqueue 알림 억제 로직 (Client 전용)

카카오톡 등 외부 알림 → `NotificationService.sendEnqueue()` 자동 트리거 시,
WsService 가 `crawl_started / crawl_finished` push 알림을 쌓는 게 지저분 → 억제.

1. `sendEnqueue` 호출 → `auto_enqueue_count++` + 타임스탬프 기록 + "📡 개별 크롤링 지시 중" ongoing 알림 표시
2. POST 완료/실패 시 finally 에서 ongoing 알림 소거
3. `WsService.showCrawlStartedNotif` / `showCrawlFinishedNotif`: `isAutoEnqueueActive()` true 면 return
4. `crawl_changes` (실제 결과) 는 억제 안 함 — 20건 이하면 auto_enqueue 활성 세션에 "🆕 개별 신규" / "🔄 개별 처리 변경" prefix 부착,
   21건 이상이면 신고별 푸시 대신 총건수 알림 한 건.
5. `auto_enqueue_count > 0` 이어도 `auto_enqueue_last_at` 10분 초과 시 만료 (서버 미응답 대비)

## ChangeType 상수 (sync_engine.dart)

모든 변경 종류 식별자의 single source of truth — magic string 금지.

```dart
class ChangeType {
  static const newReport = '신규';            // DB 에 없던 ID
  static const statusChanged = '처리변경';     // 처리상태 변동
  static const individualConfirm = '개별확인'; // 알림 탭 단건 fetch + 변동 없음
}
```

사용처: `sync_engine.dart`, `standalone_auto_sync_service.dart`, `main.dart` (카드 시트), `notification_history_provider.dart` (히스토리 아이콘).

## 버전 관리

**단일 소스: `VERSION` 파일** (예: `1.0.6+8`)

- `build-apk.yml` CI: `sed` 로 `pubspec.yaml` 의 `version:` 줄 자동 교체
- Flutter 빌드: `--build-name` / `--build-number` 플래그
- 런타임 표시: `package_info_plus` (settings_screen.dart)

### Android 빌드 도구 (2026-09-27)
- **Flutter 3.47.5 고정**(`tool/flutter-version`). 빌드 스크립트 `resolve_pinned_flutter` 가 `FLUTTER_BIN`(기본 `flutter`) 또는
  `~/development/flutter-<버전>/bin/flutter` 중 고정 버전을 찾고, 없으면 실패한다(전역 SDK 는 바꾸지 않는다). CI 는 저장소 변수 `FLUTTER_BIN` 으로 지정 가능.
- **AGP 9.1.0 · Gradle 9.3.1 · KGP 2.4.0 · JDK 17+**(Flutter 3.47.5 앱 템플릿 조합, Flutter 3.47 지원 상한 AGP 9.2). 앱은 kotlin-android 를
  적용하지 않고 `kotlin { compilerOptions { jvmTarget = JVM_17 } }` 를 쓴다.
- **D384에 따라 출시 빌드는 OpenJDK 17, 사전 검사는 Temurin 21을 유지한다.** 모두 자체 러너 234에서 실행한다.
  [production AAB 잡](../../.github/workflows/production.yml#L256-L345)과
  [alpha AAB 잡](../../.github/workflows/build-apk.yml#L196-L350)은 `build_android_release.sh`를,
  [dev APK 잡](../../.github/workflows/build-dev-apk.yml#L19-L74)은 `build_test_apk.sh --release`를 실행한다.
  두 스크립트의 [공통 Java 선택 함수](../../build_android_common.sh#L25-L58)는 유효한 `JAVA_HOME`을 먼저 사용하고,
  없으면 Android Studio JBR → 시스템 JDK 17 → JDK 21 순으로 찾는다.
  234의 빌드 잡은 모바일 러너 서비스의 기본 OpenJDK 17을 사용한다. [러너 운영 절차](../../tool/ci_runner/README.md)
- [사전 검사 잡](../../.github/workflows/verify.yml#L44-L52)은 `actions/setup-java@v5`로 Temurin 21을 선택하고
  `verify_java_runtime.py --ci`로 정확히 JDK 21인지 확인한다.
  [로컬 사전 검사](../../tool/verify_refactoring.sh#L25-L38)는 SDK 36 Robolectric 시험 때문에 JDK 21 이상을 요구한다.
  Gradle의 Java·Kotlin 바이트코드 출력 대상은 JVM 17이다.
- 서명 AAB 빌드는 실제로 선택된 JDK를 `build-meta.json`의 `jdk` 필드에 남긴다. 빌드 직후 `java -version` 출력을 읽어
  ([build_android_common.sh](../../build_android_common.sh#L298-L304)) 메타에 기록한다
  ([같은 파일의 `"jdk": java`](../../build_android_common.sh#L347)). CI 사전 검사는 `verify_java_runtime.py --ci`가 JAVA_HOME·PATH·`java.home`이
  모두 같은 Temurin 21인지 확인하고, 로컬 사전 검사는 같은 스크립트로 JDK 21 이상인지만 확인한다.
- 추후 JDK 선택을 다시 논의할 때는 같은 커밋에서 다음 세 가지를 대조한다.
  1. **실제 선택된 JDK**: 출시 빌드의 `build-meta.json` `jdk` 필드와 사전 검사의 `verify_java_runtime.py` 출력으로 확인한다.
  2. **서명 AAB 빌드·사전 검사 호환성**: 같은 커밋의 서명 AAB를 두 JDK로 빌드해 R8·서명·Play 업로드 호환성을 대조하고, 사전 검사도 각 JDK에서 통과하는지 본다.
  3. **234 러너 캐시 영향**: 234의 Gradle 캐시(위 러너 운영 절차의 상한·정리 절차)를 JDK 변경 때 다시 받아야 하는지와 용량 변화를 확인한다.
- `android/gradle.properties` 의 `android.newDsl=false`·`android.builtInKotlin=false` 는 Flutter 공식 임시 opt-out 이다. 근거·제거 조건은 그 파일 주석
  (KGP 를 적용하는 플러그인 7개, 최신판도 4개가 아직 적용). AGP 10 에서 opt-out 이 없어진다.
- `android/build.gradle.kts` 는 file_picker 11.0.2 에만 kotlin-android 를 붙인다(그 플러그인은 AGP 9 이면 built-in Kotlin 을 가정해 KGP 를 빼는데,
  이 앱은 builtInKotlin=false 라 그대로면 `FilePickerPlugin` 이 컴파일되지 않는다). builtInKotlin=true 로 바꾸거나 file_picker 를 올리면 지운다.
- AGP 9 는 필요한 Build-Tools 36 을 SDK 에 자동 설치한다(2026-09-27 이 기계에 설치됨 — 기존 패키지는 바꾸지 않음).

### R8·리소스 축소·서명
- release: `isMinifyEnabled = true`, `isShrinkResources = true` 명시(Flutter Gradle Plugin 기본값과 같음, AGP 9 optimized resource shrinking).
  끄거나 전체 keep·광범위 dontwarn 으로 우회하지 않는다. keep 규칙은 `proguard-rules.pro` 의 `-assumenosideeffects Window.set*Color` 하나뿐(위 절).
- 서명: `android/key.properties` 가 없으면 release 패키징(`packageRelease`·`signReleaseBundle`)이 실패한다 — debug 키로 조용히 대체하지 않는다.
  검증 전용 빌드만 `ALLOW_DEBUG_SIGNED_RELEASE=1`(산출물 이름 `-DEBUG-SIGNED`, 메타 `signing=debug` — 배포·업로드에 쓰지 않는다).

### 이미지 디코딩·Play `H2.h.b` / `je0.d`

- 신고 상세 사진은 기존 `ResizeImage`·`photoDecodeSize` 제한을 유지한다.
- 2.1.3 AAB의 `je0.d`는 file_picker 11.0.2 `FileUtils.compressImage`의 옵션 없는 `BitmapFactory.decodeStream`이다.
- BL-1 구현은 file_picker 13.1.0(Android 구현 android_file_picker 2.0.1)을 쓴다. 업스트림 코드는
  `inJustDecodeBounds`로 크기를 조사한 뒤 `inSampleSize`를 설정해 다시 연 스트림을 디코딩한다.
  앱의 파일 선택은 압축 기본값 0을 유지한다. `pickFiles`는 이제 `List<PlatformFile>`과 취소 시 빈 목록을 반환하며,
  DB·WAL·SHM 다중 선택을 유지한다. 공유는 `SharePlus.instance.share(ShareParams(...))`를 쓴다.
- 앱 Kotlin 및 현재 Android Flutter 플러그인 소스에서 다른 `BitmapFactory.decode*` 호출은 발견하지 않았다.
  release DEX에는 전이 의존성 Media3의 옵션 없는 `decodeByteArray([BII)` 두 곳이 남는다:
  `Cue.fromBundle`(R8 `rb.apply`)와 `TtmlNode.getCues`/`TtmlSubtitle.getCues`(R8 `i30.p`).
  앱 자체 코드가 아니므로 이 작업에서 영상 의존성을 추가 업그레이드하거나 바이트코드를 수정하지 않았다.
- 로컬 debug 서명 release의 `FileUtils.compressImage`는 R8 `f90.h`에 인라인된다.
  DEX의 `decodeStream(InputStream)` 호출은 0개, `decodeStream(InputStream, Rect, Options)`는 2개다.
  변경 전 같은 SDK/ABI 빌드에는 `je0.d`의 옵션 없는 호출이 있었다.
- 로컬 mapping/DEX 검사는 Play Console 경고 해소의 증거가 아니다. 업로드 후 Console에서 따로 확인해야 한다.

### Android SQLite 번들 (BL-1)

- Android의 Dart DB 연결은 `BundledSqlite.initialize()`로 `sqflite_common_ffi 2.4.3`로 바꾼다.
  `sqflite 2.4.4+1`의 API와 기존 파일을 유지하며, **교체 전에** Android plugin의 `getDatabasesPath()`를 읽어
  FFI factory에 지정한다. FFI 기본 경로로 이동하거나 새 빈 DB를 만들지 않는다.
- 포그라운드 `main`과 WorkManager `backgroundTaskDispatcher` 각각 첫 DB 접근 전에 초기화한다.
  `resetLegacyDatabase`, 개인 DB·community.db, 스냅샷·가져오기·백업/복원은 같은 isolate의 global factory를 사용한다.
  SQL 실행은 FFI worker isolate에서 수행하며, WorkManager 엔진도 별도 FFI worker/연결로 같은 파일을 연다.
- 엔진은 `sqlite3 3.7.0` native-assets hook과 공식 SQLite **3.53.4** amalgamation이다.
  `third_party/sqlite/README.md`에 출처·SHA3-256·public-domain 근거를 둔다. 원문은 변경하지 않는다.
  hook 진입 소스는 `sqlite3_flutter.c`이며, 원문을 include하는 작은 POSIX sleep 래퍼다.
  SQLite `unixSleep`의 `nanosleep`이 Dart 프로파일러 `SIGPROF`로 중단되면 남은 시간을 이어서 잔다.
  원문의 sleep은 EINTR을 무시하여 debug/profile에서 5초 busy_timeout이 수십 ms 만에 소진될 수 있다.
  Windows의 sleep은 바꾸지 않으며, SQLite 원문·FTS 옵션·DB 파일 형식은 그대로다.
  `sqlite3_flutter_libs >=0.6.0`은 더 이상 라이브러리를 제공하지 않으므로 채택하지 않는다.
- sqlite3의 기본 precompiled binary는 FTS5만 제공한다. 기존 Android FTS3/4 가상 표가 열리지 않는 것을 테스트로 확인하여
  소스 빌드에 `SQLITE_ENABLE_FTS3`와 `SQLITE_ENABLE_FTS3_PARENTHESIS`를 추가했다(FTS4도 활성화).
  기본 FTS5 옵션은 유지한다. 별도 DB 암호화나 스키마·파일 형식 변환은 도입하지 않는다.
- 앱 Dart SQL의 최소 엔진은 Android 번들 **3.53.4**로 고정한다. 새 SQL은 이 엔진으로 검사하며,
  서버와 교환하는 DB의 스키마·값 계약은 `data-contracts.md`를 계속 따른다.
  Kotlin `ProcessingInboxStore`의 **별도** `processing_inbox.db`는 Android SQLite를 계속 쓴다.
  Kotlin은 Dart의 개인 DB·community.db를 직접 열지 않는다. 이 네이티브 inbox의 SQL은 기존 3.9 호환 구문을 유지한다.
- 잠금 대기 래퍼 반영 전 측정한 동일 SDK·세 ABI·debug 서명 release APK는 75,525,411 → 81,450,707바이트,
  +5,925,296바이트(+5.65 MiB, +7.85%)다. SQLite .so 세 개의 합은 5,763,560바이트이며 APK에 비압축 저장된다.
  이 차이는 모든 패키지 업그레이드와 번들의 **합계**이고 엔진만 바꾼 A/B 측정은 아니다.
  arm64-v8a·armeabi-v7a·x86_64 모두 SQLite 3.53.4, FTS3/FTS5 및 ELF LOAD 0x4000 정렬을 산출물에서 확인했다.
- 선택 근거: [sqflite_common_ffi](https://pub.dev/packages/sqflite_common_ffi),
  [sqlite3 hook 설정](https://pub.dev/documentation/sqlite3/latest/topics/hook-topic.html),
  [폐기된 sqlite3_flutter_libs](https://pub.dev/packages/sqlite3_flutter_libs),
  [SQLite 3.53.4/소스 해시](https://sqlite.org/releaselog/3_53_4.html).
- 패키지 변경과 엔진 교체는 별도 커밋으로 검토할 수 있다. 엔진 변경 묶음은 `bundled_sqlite.dart`, main/WorkManager 초기화,
  pubspec의 sqflite/FFI/sqlite3·hook 설정, `third_party/sqlite/`, SQLite 검증 파일이다.
  기존 FTS와 별도 엔진 간 잠금·백업 무결성이 걸려 있어 단순 패키지 버전 변경보다 위험이 높다.
- **앱 캐시 정리(2026-10-17)**: Android 앱 프로세스의 `TMPDIR`·`Directory.systemTemp`는 AOSP `ActivityThread` 설정상 앱 캐시 폴더다(실기기 미확인 — 정리는 두 경로를 모두 본다). 가져오기·복원·중복 재계산의
  스테이징 폴더와 백업 내보내기 사본은 `finally`에서 지우지만 도중에 프로세스가 끝나면 DB 사본 크기 그대로 남고, 첨부 캐시
  (`attachments/`)는 지우는 코드가 없었다. `CacheHygiene.runAtStartup()`(main, `StartupLoadingApp` 직후, 기다리지 않음)이
  6시간 넘은 스테이징·사본, 14일 넘은 첨부, 300MB를 넘는 첨부(오래된 것부터)를 지운다. 최근에 바뀐 항목은 다른 엔진이 쓰는 중일 수 있어 남긴다.
  DB 파일(databases 폴더)·Documents 산출물·플러그인 캐시(share_plus·file_picker)는 건드리지 않는다.

### 로컬 테스트 빌드 (`build_test_apk.sh`)
고정 Flutter 로컬 CLI.

```bash
./build_test_apk.sh           # debug
./build_test_apk.sh --release # release (~/mysafetyreport-android/ 키스토어 필요)
```

### 로컬 정식 Android 릴리즈 빌드 (`build_android_release.sh`)
`build-apk.yml` 과 같은 순서:
- 고정 Flutter 확인, `VERSION` 읽기, `pubspec.yaml version:` 동기화, 서명키 임시 배치
- `flutter build apk --release` → **곧바로** APK 와 그 빌드의 R8 출력(mapping·configuration·usage·seeds·resources)을 `dist/<버전>-<커밋>/apk/` 에 보존
- `flutter build appbundle --release` → 같은 방식으로 `dist/…/aab/` (AAB 빌드가 `build/…/mapping` 을 덮어쓰기 전에 APK 것을 따로 둔다)
- 산출물별 서명 인증서(공개 지문 — 배포용인데 Android Debug 인증서면 실패)·SHA256SUMS, `dist/…/build-meta.json`(버전·커밋·작업트리 변경 여부·서명 종류·
  Flutter/Dart/AGP/KGP/Gradle/JDK·파일 해시·pg_map_id)
- 산출물 복사: `build/app/outputs/flutter-apk/mysafetyreport.apk`, `build/app/outputs/bundle/release/mysafetyreport.aab`

```bash
./build_android_release.sh                                # 배포용(서명키 필요, APK+AAB 둘 다)
ALLOW_DEBUG_SIGNED_RELEASE=1 ./build_android_release.sh   # 검증 전용(debug 서명, 배포 불가)
SKIP_APK_BUILD=1 ./build_android_release.sh               # AAB 만(build-apk.yml alpha 경로와 동일)
ANDROID_VERSION_CODE=171 ./build_android_release.sh       # versionCode 를 VERSION 파일의 +N 대신 이 값으로
ANDROID_VERSION_NAME=2.3.0 ./build_android_release.sh     # versionName 을 VERSION 파일의 이름 대신 이 값으로(production.yml 이 씀)
```

### CI `build-apk.yml` — alpha 전용 수동 실행 (2026-10-13 재개정: push 트리거 제거)

`push(main)` 트리거는 없앴다 — main 에 push 해도 이 워크플로는 아무것도 하지 않는다. `workflow_dispatch` 로만
실행하며, 입력 `action`(alpha/release 선택)도 없앴다 — 항상 alpha 다. 순서: `verify` → `next-version-code`(Play
최대 versionCode+1) → `build-aab`(AAB만, `SKIP_APK_BUILD=1`, APK 빌드 없음, artifact 1일) →
`play-upload`(Google Play 비공개 테스트 alpha 트랙). 태그·GitHub Release·Play production 업로드는 이 파일에서
하지 않는다(아래 `production.yml`).

- versionCode(빌드 번호)는 VERSION 파일의 `+N` 이 아니라 **Play 에 이미 올라간 최대 versionCode + 1**(`next-version-code`
  job 이 Play Developer API 로 번들·APK 전체를 조회)로 계산해 `ANDROID_VERSION_CODE` 로 `build_android_release.sh` 에
  전달한다(GitHub run_number 에 기대지 않으므로 워크플로 이름 변경·재생성에도 번호가 내려가지 않는다. 연속 실행은
  `concurrency` 로 직렬화 — `production.yml` 과 같은 group 을 써서 두 워크플로도 서로 직렬화된다). **VERSION 파일의
  `+N` 은 이 경로에서 더 이상 실제 빌드 번호로 쓰이지 않는다**(파일 형식은 유지하므로 다른 파싱 스크립트는 그대로
  동작한다).
- `play-upload`는 같은 태그 존재로 건너뛰지 않는다 — 매 실행이 Play 최대+1 을 쓰므로 항상 새 versionCode다.
  Play "새로운 기능" 문구는 실행 때 입력한 `whatsnew` → `docs/releases/unreleased.md`(비었으면 건너뜀) →
  (`WHATSNEW_ALLOW_MISSING=1`) `scripts/generate_whatsnew.mjs` 가 실패하지 않고 "테스트 빌드 <이름> (<versionCode>) ·
  <커밋>" 으로 대체하는 순서로 정해진다. 버전별 노트(`v<이름>.md`)는 alpha 에 쓰지 않는다.
- 이전(2026-10-13 이전 개정)의 `action=release`(`create-release` job — 태그+릴리스 노트+소스 zip)는
  `production.yml` 로 옮겼다. 그보다 더 이전의 입력 `verify_only`도 이미 정리된 상태였다.
- **운영 서버용 internal 트랙 승격(`alpha_to_internal=true`)은 206 기기 확인 허용 목록 게이트를 통과해야 한다.**
  입력 `integrity_loaded_version_codes`에 206에서 읽은 로드 목록을 넣고, 이번 versionCode가 없거나 입력이 비면
  `build-aab`가 빌드 전에 실패한다(`tool/check_integrity_allowlist.py`). `staging-internal`·`preview-internal`은
  staging 서버 목록을 쓰므로 이 게이트를 건너뛴다.

### CI `production.yml` — 정식 릴리즈 (2026-10-13 신설)

`workflow_dispatch`로 실행한다. `version`에는 SemVer `x.y.z`를 입력한다. `github.ref == 'refs/heads/main'` 인 job 만 돈다.
`build-apk.yml` 과 같은 concurrency group 을 써서 alpha 실행과 직렬화한다. group 은 2026-10-16 부터 브랜치와 무관한 고정값
`mobile-play-version-code` 다(예전 `mobile-build-${{ github.ref }}` 는 다른 브랜치의 alpha 와 main 정식 릴리스가 같은
'Play 최대 versionCode + 1' 을 동시에 읽을 수 있었다). GitHub concurrency 는 group 당 실행 1 + 대기 1 이라 대기 중 새 실행이
들어오면 앞 대기 실행은 취소된다 — 다시 실행한다.
앞 단계가 실패하면 뒤 단계는 건너뛴다:

1. **prepare**: `version` 형식(`^[0-9]+\.[0-9]+\.[0-9]+$`) 검사, 태그 `v<version>` 중복 검사(있으면 실패),
   `docs/releases/unreleased.md` 가 HTML 주석을 빼고 비어 있으면 실패("미출시 노트가 비어 있습니다"), 직전
   릴리스 태그(가장 큰 semver `v*`, `sort -V`)를 구해 Full Changelog 비교 링크에 쓴다. unreleased.md 본문은
   base64 로 job output 에 실어 `finalize` 로 넘긴다.
2. **검증**. `verified_run_id`를 비워 두면 `verify.yml`을 실행한다. 실행 번호를 지정하면 수동 `verify.yml`이
   main에서 빌드할 SHA와 같은지, 검사 13단계가 모두 성공했는지, `staging_contracts=false`로 실행했는지 확인한다.
   Preview 빌드에 사용한 검증도 SHA가 같고 결과 파일이 유효하면 정식 출시에서 재사용할 수 있다.
3. **next-version-code**(environment: play). 검증 성공 뒤 Play 최대 versionCode에 1을 더한다.
   - **기기 확인 허용 목록 검사(이슈 155)**: `check-integrity-allowlist` job 이 3단계의 versionCode 가 입력
     `integrity_loaded_version_codes`(206에서 실제로 로드된 목록)에 있는지 확인한다. 없거나 입력이 비면
     `build-aab` 전에 실패한다. 입력을 비워 두어도 통과하지 않는다.
4. **build-aab**(자체 러너 234): AAB만 빌드(`SKIP_APK_BUILD=1`). versionName 은 VERSION 파일이 아니라 입력
   `version`을 `ANDROID_VERSION_NAME` 으로, versionCode 는 3단계 값을 `ANDROID_VERSION_CODE` 로 전달한다 —
   VERSION 파일은 아직 건드리지 않는다(6단계가 마지막에 갱신). artifact(AAB·mapping) 보관 1일.
5. **play-production**(environment: play): Google Play **production** 트랙에 업로드(alpha 가 아니다).
   "새로운 기능"은 `docs/releases/unreleased.md` 본문을 `scripts/generate_whatsnew.mjs`(`WHATSNEW_UNRELEASED=1`,
   `WHATSNEW_ALLOW_MISSING` 미설정 — 비어 있으면 그대로 실패)로 변환한다. 스토어 안내 줄·Full Changelog 는
   unreleased.md 에 없으므로 Play 노트에 섞이지 않는다. 500자 초과 시 기존 규칙(문장 단위로 자름, 말줄임표
   없음)을 그대로 따른다.
   `send_for_review` 기본값은 `true`다. `false`로 실행하면 Play에 심사 제출 보류를 요청한다. 업로드에 성공하면
   `finalize`가 이어서 실행되므로 GitHub에 출시 기록이 먼저 생길 수 있다. Play Console 게시 개요에서 출시와 함께 심사받을
   항목을 확인하고 제출한다.
6. **finalize**(permissions: contents: write): 실행 커밋(`github.sha`) 위에 커밋 하나를 만들어 main 에 push한다 —
   `docs/releases/v<version>.md`(1단계 직전 태그로 Full Changelog 링크를 채운 최종 노트: 제목+빌드 번호 → unreleased
   본문 → 스토어 안내 → Full Changelog), `docs/releases/unreleased.md`(안내 주석 한 줄만 남기고 비움),
   `VERSION`(`<version>+<versionCode>`). 커밋 메시지 `chore(release): <version>+<code> — 프로덕션 출시 노트 확정`.
   push 가 fast-forward 가 아니면 실패하고 안내만 하고 끝낸다(태그·Release 는 만들지 않는다). dev 가 같은 커밋으로
   fast-forward 가능하면 push, 아니면 경고만 하고 계속한다(실패시키지 않음). 그 다음 태그 `v<version>` 을
   **빌드한 커밋(`github.sha`, finalize 커밋이 아니다)**에 만들고, `softprops/action-gh-release`로 GitHub Release
   를 만든다(`body_path`=최종 노트, `generate_release_notes: false`, `prerelease: false`, `files:` 미지정 —
   소스 zip/tar.gz 만 붙는다. APK/AAB 는 Play 로만 배포한다).

### 출시 전 206 기기 확인 허용 목록 절차 (이슈 155)

Play 업로드 전에, 올릴 versionCode가 206 Edge 함수에 **실제로 로드된** `PLAY_INTEGRITY_VERSION_CODES`에 있어야 한다.
파일만 고치고 컨테이너를 다시 만들지 않으면 로드된 값은 그대로다(2026-12-03~05 지도 업로드가 막힌 원인).

1. 206에서 로드된 목록을 읽는다(읽기 전용).
   ```sh
   ssh -i ~/.ssh/206_ed25519 -l better0101 10.20.10.206 \
     'docker exec supabase-edge-functions printenv PLAY_INTEGRITY_VERSION_CODES'
   ```
2. 이번 출시 versionCode(Play 최대+1)와 내부 트랙 후보(RC) 코드가 목록에 있는지 확인한다. 없으면 **사용자 승인**을
   받은 뒤 206에서 `.env.functions`를 백업하고 `PLAY_INTEGRITY_VERSION_CODES`만 갱신한 뒤
   `docker compose up -d --force-recreate functions`로 다시 올린다. 다시 읽어 로드된 값을 확인한다.
   **한 번에 다음 여유 구간(예: 316~330)까지 미리 넣어** 매 빌드마다 갱신하지 않도록 한다. 구간이 소진되면
   게이트가 막으므로 그때 다음 구간을 승인받는다.
3. `production.yml`(또는 `build-apk.yml`의 `alpha_to_internal=true`)을 실행할 때 1번 출력을 입력
   `integrity_loaded_version_codes`에 그대로 붙여넣는다. 목록에 없거나 비어 있으면 CI가 빌드·업로드 전에 실패한다.
4. 출시 기록(`.team/release/<version>/README.md`)에 로드된 목록과 확인 시각을 남긴다. 비밀값은 남기지 않는다.

### 출시 뒤 기기 확인 결과 확인

출시 당일·다음 날·7일 뒤에 `reports/206-install/observe.sql`(지도 레포)을 읽기 전용으로 실행한다.
`private.community_v3_attestation_attempts`의 `code`(앱이 본 코드)·`reason_code`(서버 사유) 집계가 들어 있다.
`build_not_allowed`가 새로 보이면 경보를 기다리지 말고 즉시 206 로드 목록을 확인한다.

빌드 전 검증은 `build-dev-apk.yml`(dev, 수동) 또는 `build-apk.yml`/`production.yml` 의 `verify` job 으로 한다.

CI `build-dev-apk.yml`(2026-09-27): `dev` push(문서만 바뀐 push 제외)·수동 실행 때 같은 셀프호스트 러너에서 `build_test_apk.sh --release` 로
릴리즈 모드 APK 를 만들어 artifact `mysafetyreport-dev-<VERSION>-<sha8>`(APK·mapping·SHA-256, 30일)로만 올린다. 서명은 러너의 업로드 키
(GitHub Release APK 와 같은 서명이라 그 위에 덮어 설치된다), 태그·Release·AAB 없음 — 시험용이며 배포에 쓰지 않는다.

기본 키 경로:
- `~/mysafetyreport-android/key.properties`
- `~/mysafetyreport-android/upload-keystore.jks`


### 코드 대조 정정: Client 인증 확인 만료와 WebSocket 알림

(2026-10-17 다시 정정 — 아래 첫 문단은 4e4e41eb 이전 동작이었다.) 인증·동의 캐시(`community_gate_cache_v1`)는 10분(`ClientGateGuard.VALID_MS`) 동안만 열려 있고,
화면의 게이트는 앱이 앞에 있을 때만 5분마다 다시 확인한다. 그래서 앱을 백그라운드에 두면 10분 뒤 캐시가 만료되고, 연결된 WebSocket 은 다음 서버 메시지(30초 ping)에서
스스로 끊긴다(`onMessage` 의 `current()`). 만료는 철회가 아니므로(`canRenew`: state ok + owner) 서비스는 멈추지 않고 화면 없는 갱신(`NotificationWork` → `refreshGateHeadless(clientMode: true)`)을 기다렸다 다시 연결한다.
철회(state ≠ ok)·owner 없음이면 서비스를 종료하고 지속 알림을 지운다.

2026-10-17 사용자 제보("서버 연결 중 #0 #1 #2" 뒤 "인증 확인 후 서버에 다시 연결합니다", 서버는 항상 켜져 있음)로 고친 것:
- **만료 전 갱신**: 연결 중(그리고 연결 직전) 30초마다 캐시 나이를 보고 7분(`RENEW_AFTER_MS`)을 넘으면 갱신을 요청한다. 유효 시간은 늘리지 않는다.
  갱신이 제때 끝나면 연결이 끊기지 않는다. 요청 간격은 2분, 만료된 채 갱신이 안 되면 30분까지 두 배씩 늘린다(실패가 이어질 때 화면 없는 엔진을 계속 띄우지 않게). 캐시가 다시 열리면 되돌린다.
- **KEEP 대기 회피**: 갱신은 `NotificationWork.scheduleGateRenewal`(`scheduleFresh` 규칙: 대기 중이면 REPLACE, 실행 중이면 APPEND_OR_REPLACE)로 예약한다.
  예전 `schedule(renewGate=true)` 는 KEEP 이라 앞선 실패의 지수 대기(최대 5시간) 뒤에 묶여 그동안 '인증 확인 후…' 에서 멈췄다.
- **처리 신원 갱신은 지수 대기를 끊지 않는다(2026-11-09, 폴드 알파 207)**: `community_processing_identity_v1` 은 커뮤니티 확인이 성공할 때마다(앱·커뮤니티 Worker·NotificationWork 모두) `last_success_at` 이 바뀌어 다시 쓰인다.
  `SafetyReportApplication` 의 리스너는 대기 항목이 있고 Worker 가 돌지 않으면 매번 `scheduleFresh`(REPLACE)를 불러, 실패한 NotificationWork 의 재시도 대기를 없애고 곧바로 다시 돌렸다.
  그 결과 NotificationWork(처리 실패) → 커뮤니티 업로드 깨우기 → 커뮤니티 확인 → 신원 다시 쓰기 → NotificationWork 가 몇 초마다 밤새 돌았고, 실행마다 FlutterEngine 을 새로 만들었다.
  이제 `NotificationWork.identitySchedule` 이 정한다: 대기열 소유자(`ownerScope`)나 실행 신원(`ClientGateGuard.configStamp` — 로그인 identity·연결·동의·writer·정책·권한 revision, 마지막 성공 시각은 빠짐)이 바뀐 경우만 `scheduleReplace`, 마지막 성공 시각만 바뀐 갱신은 `schedule`(KEEP — 대기 중 재시도는 그대로, 작업이 없을 때만 새로 넣음), Worker 실행 중이거나 대기 항목이 없으면 아무것도 하지 않는다.
  같은 회원·자료로 다시 로그인하면 대기열 소유자는 보존되지만(`AccessEvidence.confirm` sameData) 실행 신원이 바뀌므로 바로 다시 실행한다(검수 notifbackoff-84a66082 P2).
  새 답변 알림(`NotificationService`)은 예전처럼 `scheduleFresh` 로 바로 돈다(대기 중이면 REPLACE, 실행 중이면 APPEND_OR_REPLACE — 실행 중 작업이 새 항목을 못 봤을 수 있어서 끝난 뒤 한 번 더).
- **실행 중에 바깥에서 신원이 바뀌면 그 실행을 대체한다(검수 notifbackoff-75526eb3 P2)**: 실행 중인 NotificationWork 는 옛 신원에 묶여 있어 결과가 무효다(신원이 바뀌면 `finish` 의 stamp 비교로 실패 → `Result.retry`).
  예전처럼 `scheduleFresh` 의 APPEND_OR_REPLACE 로 뒤에 붙이면 새 실행이 옛 실행의 재시도 대기 전체 동안 BLOCKED 로 남았다.
  `scheduleReplace` 는 실행 중이어도 REPLACE 한다. WorkManager(2.11.2 `EnqueueRunnable`)는 옛 작업을 이름으로 취소한 뒤 그 행을 지우므로 옛 실행의 재시도 결과가 남을 곳이 없고, 새 작업은 의존 없이 ENQUEUED 다.
  취소된 옛 Worker 는 `onStopped` → `finish(false)` 로 FlutterEngine 을 먼저 없애고, isolate 가 사라진 뒤에 claim 을 풀며, 끝나지 않은 항목은 ACK 하지 않는다(종료 순서·미완료 보존은 예전과 같다).
  옛 Worker 가 정리하는 동안(`active`) 새 Worker 가 시작하면 보통처럼 곧바로 재시도로 끝나 30초 대기를 물려받게 된다. 그래서 `scheduleReplace` 가 `superseded` 를 켜 두고, 새 Worker 는 그때만 `admit` 에서 200ms 간격으로 최대 1분 기다렸다 들어간다. 평소처럼 두 Worker 가 겹치면 예전대로 재시도로 끝난다.
  실행 중인 Worker 가 `notificationWorkCommitIdentity` 로 새 신원을 스스로 저장한 경우는 바깥 변화가 아니다: 저장 직전에 `ownIdentity` 를 적어 두고, 리스너는 `NotificationWork.isOwnCommit` 이면 아무것도 예약하지 않는다(그 Worker 가 새 stamp 로 이어서 돈다). `ownIdentity` 는 그 Worker 가 끝날 때 지운다.
  `queue_owner` 는 바꾸지 않고, 확인 갱신(마지막 성공 시각만 바뀜)은 예전처럼 대체하지 않는다.
- **앱 안의 확인 대기는 서버 실패로 보이지 않는다**: 다른 확인이 같은 상태 조회 잠금을 쥐고 있어 서버에 묻지 않은 경우(합성 `cloud_cooldown` 503, 공유 서버 대기 없음) 게이트는 `CommunityGate.localCheckNotice`('공유 동의 상태를 확인하고 있어요…')를 두고 `localCheckPending` 이 참이 된다. `CloudDelayBanner` 는 그때 '서버에 연결하지 못했어요' 대신 그 문구를 보인다. 실제 서버 429/503 대기의 안내는 그대로다.
- 만료 대기 중에는 네트워크 없이 로컬 캐시만 5초마다 다시 보고, 화면 문구는 "로그인 확인 중입니다. 확인되면 서버에 다시 연결합니다", 재시도 번호를 0으로 되돌린다.
  연결 문구는 첫 시도 "서버 연결 중...", 실패 뒤 "서버 연결 재시도 중... (N회째)", 성공 "서버 연결됨 ✓". 실패 로그에 HTTP 상태를 남긴다.
- `MainActivity.onResume` 은 만료만 된 캐시(`canRenew`)로 서비스를 멈추지 않는다(예전에는 앱을 열 때마다 멈췄다 Flutter 확인 뒤 처음부터 다시 연결했다).
  `startWsService`(Flutter 호출)는 여전히 열린 캐시만 받는다.
- 서비스가 멈춘 뒤 루프 스레드가 늦게 지속 알림을 다시 올려 서비스 없는 알림이 남던 경로를 막았다(`updateForegroundNotif` 가 `running` 확인, 종료·`onDestroy` 에서 알림 취소).
- 남은 한계: 화면 없는 갱신이 실패하면(카카오 세션·네트워크·서버 5xx) 그동안은 연결하지 않는다. 실패 원인은 기기 로그로 확인해야 한다.
  코드 대조 정정(2026-10-24): Dart·Kotlin의 WebSocket URL도 REST와 같은 baseUrl 하위 경로를 보존한다. 인코딩된 경로·IPv6·명시 포트와 기존 인증/프로토콜 쿼리를 유지한다.

`MainActivity.startWsService`는 닫힌 캐시로 시작을 거부한다. Flutter는 캐시 저장 완료 뒤 서비스를 시작하며, 메인 화면 복귀 때 다시 검증하고
Client 연결을 재개한다. 지속 알림 갱신은 `setOnlyAlertOnce(true)`로 반복 알림음을 막는다.

### DB 완료 알림의 파일 앱 fallback

`DbExportLocation.notifyCompleted`는 finalize한 실제 content URI·파일명·위치를 PendingIntent에 넣는다. foreground 완료는 Dart에서 위치를 열고, background 완료는 알림 탭의 MainActivity만 위치 앱을 연다. location intent를 처리할 앱이 없으면 native Activity dialog로 정확한 파일명/위치와 파일 열기·공유·닫기를 제공한다. 파일 열기/공유도 실패하면 dialog를 유지한다. 오래된 알림 metadata는 content provider에서 조회하며 SAF URI나 document ID를 조립하지 않는다. intent extras는 한 번 소비해 회전/재생성에서 자동 반복 실행하지 않는다.

## 코드 대조 정정: 처리 큐와 실행 수명

- `ProcessingInboxStore`는 앱 전용 SQLite이며 교환 DB 스키마와 독립적이다. 새 이벤트마다 UUID를 사용하고 ACK는 처리 전에 claim한 event key와 owner·lease에 한정한다. 보관 상한 200은 알림 이력에만 적용하며 미완료 의도를 자르지 않는다. 한 번 읽는 native batch는 200개다.
- 기존 prefs 이벤트는 복사·영수증 확인 후에도 원본을 남긴다. 소유권을 알 수 없는 기존 작업은 `legacy-unverified`로 격리하고 개수를 반환한다. 격리 항목의 존재는 현재 scope 처리의 오류가 아니며 정상 작업은 계속 처리한다. Android의 구형 단일 prefs 큐도 native claim을 우회해 소비하지 않는다. 계정 변경으로 기존 작업을 새 계정에 넘기지 않는다. 네이티브 이관의 종료 지점별 기기 검증 전에는 legacy 삭제를 활성화하지 않는다.
- 새 private processing DB와 capture retry `.events-v1`는 이전 바이너리가 읽지 못한다. 코드 롤백만으로 미완료 의무를 이전 prefs/JSON로 되돌릴 수 없다. 미완료 작업이 있는 상태의 바이너리 다운그레이드는 지원하지 않으며, 동일 reader를 유지한 수정 배포 또는 검증된 역이관이 필요하다. 재설치·앱 데이터 초기화로 복구하지 않는다.
- 잘못된 Flutter List 원문은 앱 전용 quarantine 파일에 flush·sync·rename으로 보존한 뒤에만 원래 키를 정리한다. 해석 실패나 저장 실패는 recovery flag를 남기며 빈 큐로 완료시키지 않는다. 이 flag와 격리 자료의 복구·소유권 확인은 검증된 별도 복구 경로가 필요하다.
- native FGS 시작은 `startForeground` 성공 receipt 이후 true다. Flutter의 작업 실행 상태와 실제 FGS 상태를 별도로 표시하고 native timeout·종료를 owner에 전달한다. 새 headless 엔진은 만들지 않는다. 서비스가 Activity 소유 엔진보다 오래 살아 동기화를 이어 간다고 가정하지 않는다.
- 알림 builder·channel·device name은 실제 최소 API24/25에서 사용할 수 있는 분기로 나눈다. producer별 notification tag와 PendingIntent data URI를 쓰고 기존 nav5/6 매핑은 보존한다.
- `verify.yml`/`tool/verify_refactoring.sh`는 고정 Flutter 버전·lockfile, 분석·fixture 테스트·Kotlin 단위 테스트·Android lint를 서명/패키징 전에 검사한다. 외부 fork PR은 개인 self-hosted runner에서 실행하지 않는다. 정식 mapping 보관은 90일이며 APK/AAB 보관 1일, dev 산출물 30일과 구분한다. 모바일 사전 검사와 dev APK·alpha AAB·production AAB 빌드는 모두 자체 러너 234에서 실행한다. 사전 검사는 한 job 안의 두 분리된 checkout에서 병렬 실행한다. [러너 운영 절차](../../tool/ci_runner/README.md)

### 보안 저장소 미이관 설치의 확인형 복구

`SecureStorageRecoveryScreen`의 초기화 버튼 → 삭제·보존 범위를 설명하는 확인창 → 명시적 동의 순서로만
`com.fentanest.mysafetyreport/secure_storage`의 `resetSecureStorageForReauthentication`을 호출한다.
`SecureStorageRecovery.reset`은 플러그인 전용 **FlutterSecureStorage**, **FlutterSecureKeyStorage**,
**FlutterSecureStorageConfiguration**, **FlutterSecureStorageConfiguration:FlutterSecureStorage**만
`clear().commit()`한다. 구형 암호화 설정과 wrapped AES key까지 비워 v11 초기화를 막지 않도록 한다.
v9 암호문·ESP keyset을 읽거나 v11 플러그인을 먼저 초기화하지 않는다. FlutterSharedPreferences,
신고 DB, 커뮤니티 DB 및 서버 자료는 변경하지 않는다. commit 실패는 false로 반환하며 자동 초기화하지 않는다.
Dart가 빈 보안 저장소를 확인하고 v11 준비 표시를 저장한 뒤 정상 시작(기존 로그인·연결 게이트)으로 돌아간다.
미이관 설치용 경로이며, 일반 Keystore 읽기 오류 화면에는 초기화 버튼을 노출하지 않는다.

### Play alpha 업로드 / 정식 릴리즈 절차 (2026-10-13 재개정)
- main push 는 아무것도 하지 않는다(트리거 없음). Play alpha 업로드는 `build-apk.yml` 수동 실행(`workflow_dispatch`,
  입력은 `whatsnew` 뿐 — `action` 선택은 없앴다, 항상 alpha)으로만 한다.
- alpha 출시 노트: 실행 때 입력한 `whatsnew` → `docs/releases/unreleased.md`(미출시 누적 노트, 비었으면 건너뜀) →
  `테스트 빌드 <이름> (<versionCode>) · <커밋>` 순. 버전별 노트(`v<이름>.md`)는 alpha 에 쓰지 않는다.
- 다음 버전 번호는 정식 릴리스 때 정한다(버그 수정/기능 추가 판단). 그 사이 사용자에게 보이는 변경은
  `docs/releases/unreleased.md` 한 파일에 쌓는다. **기본 설정에서는 정식 릴리스 절차가 `production.yml` workflow_dispatch 실행
  하나로 끝난다**: 버전(SemVer) 입력 → 그 워크플로가 빌드·Play production 업로드·`docs/releases/v<버전>.md` 확정
  (unreleased.md 본문 + 직전 태그 Full Changelog 링크)·`unreleased.md` 비우기·`VERSION` 갱신·main(+가능하면 dev)
  커밋·태그·GitHub Release 를 전부 한다. 사람이 미리 `docs/releases/v<버전>.md` 를 직접 쓰거나 `VERSION` 을 손으로
  올릴 필요가 없다 — `unreleased.md` 만 사실대로 채워 두면 된다. alpha 를 몇 번 올렸든 노트가 `unreleased.md`
  한 파일에 모여 있으므로 릴리스 노트에서 빠지지 않는다.

### 코드 대조 정정 — 공식 세션 저장

공식 OAuth 토큰은 더 이상 위 구형 SharedPreferences 키에 새로 쓰지 않는다. `StandaloneAuthService`의 보안 세션 항목과 `official_session_epoch` 검사가 정본이며, Kotlin이 공식 토큰을 직접 읽는 경로는 없다. 인증 쿠키 수명·업데이트 이행은 [data-contracts.md](data-contracts.md)의 공식 로그인 세션 쿠키 절을 따른다.


## 기존 연결 방식 전환 화면의 취소 경계

`ClientRetirementScreen`은 연결 확인 → 받기 → 형식 판별 → 가져오기 사전 검사까지 취소를 보인다. 취소는 다운로드 클라이언트를 닫고 시도 번호를 바꿔 실패 화면(다시 시도·나중에 하기)으로 간다. 모든 대기 지점과 진행 콜백이 시도 번호·mounted를 확인하므로 취소·화면 종료 후의 성공/실패가 다음 시도나 설정을 바꾸지 않는다. 연결 확인 자체는 기존 제한 시간 안에 끝나며 결과를 버린다. 로컬 검사는 제한 시간을 추가하지 않고 끝난 뒤 결과를 버린다.

대기 작업을 저장하기 직전에 취소를 숨기고, 저장·기존 설정 정리를 끝까지 마친다. 이 구간은 중간 취소나 추가 제한 시간을 두지 않는다. 임시 파일은 `PreparedDbImports`가 소유·정리할 수 있는 `server_db_<숫자>.db` 이름을 사용한다(이전 `pc_db_`는 정리 대상 이름에서 빠졌다). 취소된 받기·검사가 끝나면 그 시도의 파일만 release하며 기존 DB·설정·기존 대기 작업은 건드리지 않는다. 파일이 다른 작업에서 사용 중이거나 복구 증거로 보호 중이면 기존 정리 규칙에 따라 보존한다.


## 동기화 HTTP 오류 코드의 표시

`server_error_message.dart`의 `httpStatusMessage`가 모든 응답 코드 접미사를 만든다(`문구 (403)`, 여러 응답이면 `문구 (401·503)`). 중복 코드는 합치며 실제 HTTP 응답이 없는 연결·시간 초과·중지·저장된 로그인 정보 없음에는 코드를 추정하지 않는다. 앱용 프로토콜이 HTTP 200 본문에 업무 오류를 보냈으면 HTTP 상태는 200이다. 업무 코드를 HTTP 상태로 바꾸지 않는다.

`UserFacingError`는 표시용 쉬운 문구와 선택적 `httpStatus`를 운반한다. 공식 오류 예외의 종류·분류 조건은 유지한다. 앱용 → 공통 공식 API, 자동 재로그인 → 인증 예외로 바꿀 때에도 실제 상태를 전달한다. 포털/앱용 429 대기 안내도 같은 함수를 쓴다. `OfficialApiException.toString`의 진단용 표현·appCode는 사용자 로그로 보내지 않고 표시용 문구를 쓴다.

`SingleSyncOutcome.httpStatus`, `SyncRunResult.httpStatuses`, 대기 목록의 목록 동기화 실패 표시 힌트는 메모리의 표시 정보다. ACK·멈춤·건너뛰기·요청·재시도·DB/큐 저장 계약 판단에는 사용하지 않는다. 일반 동기화의 목록·상세 `[오류]` 줄, 최종 오류 이벤트·완료 안내, 단건/선택 결과 안내에 전달한다. 옛 서버의 HTTP 오류와 연결 검사도 같은 접미사를 쓰고, 전환 화면은 그 안내를 그대로 표시한다. 정상 빈 결과나 내부 기능 미지원 폴백 자체를 새 오류로 만들지는 않는다.
