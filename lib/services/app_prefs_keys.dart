/// SharedPreferences 키 단일 소스.
///
/// 화면/위젯/서비스 어디서든 raw 문자열 대신 이 상수를 사용한다.
/// Kotlin 측은 `flutter.` prefix 가 붙은 동일 이름을 직접 알고 있으므로,
/// 여기서 키를 바꾸면 Kotlin 쪽도 같이 바꿔야 한다 (CLAUDE.md 의 키 표 참고).
class AppPrefsKeys {
  AppPrefsKeys._();

  // 모드 / 자격증명
  static const appMode = 'appMode';
  static const notificationSources = 'notificationSourcesV1';
  static const iosSmsRecognitionEnabled = 'iosSmsRecognitionEnabledV1';
  static const themeMode = 'themeMode';
  static const showMapAddressLabels = 'showMapAddressLabels';

  /// 상세검색 시트의 "주요 검색"에 올린 항목 이름 목록(순서 포함).
  static const searchFilterPrimarySlots = 'searchFilterPrimarySlotsV1';
  static const baseUrl = 'baseUrl';
  static const apiKey = 'apiKey';
  static const standaloneUsername = 'standaloneUsername';
  static const officialSessionEpoch = 'official_session_epoch';
  static const standalonePhoneNumber = 'standalonePhoneNumber';
  static const standaloneDemoMode = 'standaloneDemoMode';

  /// flutter_secure_storage 10 이관(v9 EncryptedSharedPreferences → 새 cipher)을 포그라운드 앱이 끝냈다는 표시.
  /// 백그라운드 작업은 이 표시 전에는 보안 저장소를 열지 않고, v11은 이 표시가 없는 기존 설치본을 재로그인 안내로 보낸다.
  static const secureStorageV10Migrated = 'secureStorageV10Migrated';

  /// v11 신규 설치 또는 Android 이외 저장소 확인. v10 이관 표시와 구분한다.
  static const secureStorageV11Initialized = 'secureStorageV11Initialized';

  /// 서버 변경 기록의 기기별 읽은 위치에 쓰는 식별자(설치마다 한 번 만듦, 개인정보 아님 — 저장 계층 재설계 R5).
  static const deviceInstallId = 'deviceInstallId';
  static const standaloneKakaoRestApiKey = 'standaloneKakaoRestApiKey';

  /// 공식 앱용 기관 이름 검색(`api/sys/insttSub3`) 결과 캐시: 기관 전체명 → 기관코드(JSON). 공개 기관 목록이라 계정과 무관하다.
  static const nativeAgencyCodeCache = 'nativeAgencyCodeCacheV1';

  /// 이름 검색으로 못 찾아 포털로 받은 신고의 답변에서 배운 기관 전체명 → 기관코드(JSON, 값 'conflict' 는 같은 이름에 다른 코드가 보여 쓰지 않음).
  /// 같은 옛 기관의 다른 신고가 포털로 가지 않게 한다(2026-10-25 사용자 결정). 공개 기관 코드라 계정과 무관하다.
  static const nativeAgencyLearnedCodes = 'nativeAgencyLearnedCodesV1';

  /// 모바일 일원화: 기존 Client 사용자가 전환 안내에서 '나중에 하기'를 고르면 true. 첫 로그인 뒤
  /// 이전 버전에서 저장한 복원 안내 키. 앱 진입 시 정리한다.
  static const pcRestoreHintPending = 'pcRestoreHintPending';
  static const standaloneToken = 'standaloneToken';
  static const standaloneTokenExpiresAt = 'standaloneTokenExpiresAt';

  /// 토큰을 받은 안전신문고 아이디. [standaloneUsername] 과 다르면 토큰은 무효다(기술일지 A2-01, 서버 auth_token.json username 과 같음).
  static const standaloneTokenUsername = 'standaloneTokenUsername';

  /// FlutterSecureStorage (Keystore) 에 저장하는 비밀번호 키.
  static const standalonePassword = 'standalone_password';

  // Standalone 커뮤니티 계정(Supabase Auth, 카카오) — 모두 FlutterSecureStorage 키다.
  // SharedPreferences·sqflite 에 넣지 않는다(docs/architecture/community-account.md).
  /// 연결된 세션(access/refresh token, 만료, 표시 이름) JSON 한 덩어리.
  static const communitySession = 'community_session_v1';

  /// 브라우저로 보낸 로그인(PKCE verifier, 시작 시각, attempt id). 복귀 링크를 받으면 지운다.
  static const communityPendingLogin = 'community_pending_login_v1';

  /// 마지막으로 소비한 복귀 링크의 SHA-256(중복 전달 방지). 코드 원문은 저장하지 않는다.
  static const communityConsumedCallback = 'community_consumed_callback_v1';

  /// DB 주인을 확인하지 못한 채 세션만 로그아웃했다. 주인 없는 기존 자료를 다음 계정에 자동 귀속하지 않는다.
  static const communityOwnerQuarantined = 'communityOwnerQuarantined';

  // 큐 / 이벤트 (Kotlin 과 공유)
  static const standalonePendingReports = 'standalone_pending_reports';
  static const standaloneLastDetectedAt = 'standalone_last_detected_at';
  static const foregroundEvent = 'foreground_event';
  static const pendingCrawlChanges = 'pending_crawl_changes';
  static const notificationsHistory = 'notifications_history';

  // 자동 enqueue 알림 억제
  static const autoEnqueueCount = 'auto_enqueue_count';
  static const autoEnqueueLastAt = 'auto_enqueue_last_at';

  // 구서버 호환(2026-10, redroid 실측: 운영 PC 서버에 /crawl/notification 이 없어 404).
  // notification_background.dart 가 이 baseUrl·시각을 기억해 재확인 없이 /crawl/enqueue 로 보낸다.
  static const crawlNotificationUnsupportedBaseUrl =
      'crawl_notification_unsupported_base_url';
  static const crawlNotificationUnsupportedAt =
      'crawl_notification_unsupported_at';

  /// /crawl/enqueue(request_id 없음)로 이미 보낸 알림 의도의 키. pending 제거가 끝나지 못한 채
  /// 다시 돌 때도 같은 신고번호를 또 접수시키지 않는다 — pending 키를 지우면 같이 지운다.
  static const crawlLegacyEnqueueSentKeys = 'crawl_legacy_enqueue_sent_keys';

  // DB 모드 전환 시 setup_screen 이 적용할 임시 액션
  static const pendingDbImport = 'pending_db_import';

  /// 지도 탭의 "자료 공유" 버튼으로 연동을 선택했는가(FLOW 공유 상태 서비스).
  /// 서버를 물어도 되는지를 정할 뿐, 이 값으로 업로드를 허용하지 않는다.
  static const sharingSelected = 'sharing_selected_v1';

  /// 서버가 유효 동의를 확인한 적이 있는가(FLOW 공유 상태 서비스).
  /// 값을 전부 ok로 바꾸는 migration으로 세우지 않는다.
  static const sharingHadValidConsent = 'sharing_had_valid_consent_v1';

  // Standalone 자동 로그인 결과 기록 (설정 계정 카드·대시보드 경고용)
  static const standaloneAuthLastAt = 'standalone_auth_last_at';
  static const standaloneAuthLastOutcome = 'standalone_auth_last_outcome';
  static const standaloneAuthLastMessage = 'standalone_auth_last_message';

  /// 하루 1회 백그라운드 로그인 점검이 "재로그인 필요"를 알릴 때만 쓴다(값: `<epoch ms>|<메시지>`).
  /// Kotlin `SafetyReportApplication` 이 이 키 변경을 듣고 알림을 띄운다 — 이름을 바꾸면 Kotlin 도 같이.
  static const standaloneAuthAlert = 'standalone_auth_alert';

  // 스토어 별점 요청 조건 (ReviewPromptService)
  static const reviewFirstOpenAt = 'review_first_open_at';
  static const reviewActiveDays = 'review_active_days';
  static const reviewLastActiveDay = 'review_last_active_day';
  static const reviewRequestCount = 'review_request_count';
  static const reviewLastRequestAt = 'review_last_request_at';

  // 자동 별점 규칙(JSON 문자열). 기능 제안 32-1.
  static const autoRatingConfig = 'autoRatingConfigV1';
}
